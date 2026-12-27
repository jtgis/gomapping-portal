"""The job pipeline.

  submitted  -> downloading -> processing -> awaiting_approval   (process_job)
  approved / republish -> publishing -> delivered                 (publish_job)
  delivered past its expiry -> expired                            (sweep)

Where files live at each step:
  1. The customer's photos arrive in R2 under raw/<job>/.
  2. The watcher downloads them to work_dir, copies them to the NAS, then
     deletes them from R2.
  3. NodeODM processes the local copy; results are copied to the NAS and the
     local work folder is deleted. Nothing stays on the VM.
  4. After you approve (and the bill is paid, or the job is free), the chosen
     results go from the NAS to R2 under results/<job>/, with an expiry date.
     The sweep deletes them from R2 once they expire. The NAS keeps
     everything, so you can put them back up.
  5. Files you add yourself in the portal (custom results) arrive in R2 under
     custom/<job>/. The watcher moves them to results/_custom/ on the NAS
     whenever it processes or publishes the job, and publishes them with the
     rest. A job with processing 'none' has only these files and skips ODM.
"""
from __future__ import annotations

import json
import logging
import re
import shutil
import subprocess
import time
import zipfile
from datetime import datetime, timedelta, timezone
from pathlib import Path, PurePosixPath

from .config import PRODUCT_OPTIONS, Config

log = logging.getLogger(__name__)

CUSTOM_DIR = "_custom"
IMAGE_EXT = {".jpg", ".jpeg", ".tif", ".tiff", ".png", ".dng"}
SIDECAR_NAMES = {"gcp_list.txt", "geo.txt", "image_groups.txt", "align.laz", "align.tif"}


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def slug(text: str, n: int = 40) -> str:
    s = re.sub(r"[^A-Za-z0-9]+", "-", text or "").strip("-").lower()
    return s[:n].strip("-") or "job"


def job_folder(cfg: Config, job: dict) -> Path:
    created = datetime.fromisoformat(job["created_at"].replace("Z", "+00:00"))
    return cfg.nas_root / f"{created:%Y}" / f"{created:%Y-%m-%d}_{job['id'][:8]}_{slug(job['title'])}"


def copy_tree_verified(src: Path, dst: Path) -> int:
    """Copy src into dst and check every file's size afterwards. Returns bytes copied."""
    dst.mkdir(parents=True, exist_ok=True)
    total = 0
    for f in src.rglob("*"):
        if f.is_file():
            target = dst / f.relative_to(src)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(f, target)
            if target.stat().st_size != f.stat().st_size:
                raise RuntimeError(f"NAS copy of {f.name} is the wrong size")
            total += f.stat().st_size
    return total


def safe_extract(zpath: Path, dest: Path) -> int:
    """Extract only photos and ODM sidecar files from a zip, never outside dest."""
    n = 0
    with zipfile.ZipFile(zpath) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            name = PurePosixPath(info.filename).name
            if not name or name.startswith("."):
                continue
            ext = Path(name).suffix.lower()
            if ext not in IMAGE_EXT and name.lower() not in SIDECAR_NAMES:
                continue
            target = dest / name
            i = 1
            while target.exists():
                target = dest / f"{Path(name).stem}_{i}{Path(name).suffix}"
                i += 1
            with z.open(info) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
            n += 1
    return n


def odm_inputs(raw: Path) -> list[Path]:
    """Flatten the raw folder into the list NodeODM expects: photos plus sidecars."""
    flat = raw.parent / "inputs"
    if flat.exists():
        shutil.rmtree(flat)
    flat.mkdir(parents=True)
    for f in sorted(raw.rglob("*")):
        if not f.is_file():
            continue
        if f.suffix.lower() == ".zip":
            safe_extract(f, flat)
        elif f.suffix.lower() in IMAGE_EXT or f.name.lower() in SIDECAR_NAMES:
            target = flat / f.name
            if not target.exists():
                try:
                    target.hardlink_to(f)
                except OSError:
                    shutil.copy2(f, target)
    return sorted(p for p in flat.iterdir() if p.is_file())


def make_preview(ortho: Path, out_png: Path, size: int) -> list[list[float]] | None:
    """Small web-mercator PNG of the orthophoto for the portal map, plus its
    [[south, west], [north, east]] bounds. Needs gdal-bin; skipped without it."""
    if not ortho.exists() or not shutil.which("gdalwarp"):
        return None
    tmp = out_png.with_suffix(".3857.tif")
    out_png.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["gdalwarp", "-q", "-overwrite", "-t_srs", "EPSG:3857", "-ts", str(size), "0",
                    "-r", "average", "-dstalpha", str(ortho), str(tmp)], check=True)
    info = json.loads(subprocess.run(["gdalinfo", "-json", str(tmp)], check=True,
                                     capture_output=True, text=True).stdout)
    subprocess.run(["gdal_translate", "-q", "-of", "PNG", str(tmp), str(out_png)], check=True)
    tmp.unlink(missing_ok=True)
    for aux in out_png.parent.glob(out_png.name + ".aux.xml"):
        aux.unlink()
    ring = info["wgs84Extent"]["coordinates"][0]
    lons, lats = [p[0] for p in ring], [p[1] for p in ring]
    return [[min(lats), min(lons)], [max(lats), max(lons)]]


def make_contours(dtm: Path, out: Path, interval: float) -> bool:
    """Contour lines from the terrain model, as a GeoPackage. Needs gdal-bin."""
    if not dtm.exists() or not shutil.which("gdal_contour"):
        return False
    out.parent.mkdir(parents=True, exist_ok=True)
    out.unlink(missing_ok=True)
    subprocess.run(["gdal_contour", "-q", "-a", "elev_m", "-i", str(interval), "-f", "GPKG",
                    str(dtm), str(out)], check=True)
    return True


class Pipeline:
    def __init__(self, cfg: Config, db, r2, odm, notifier):
        self.cfg, self.db, self.r2, self.odm, self.notify = cfg, db, r2, odm, notifier
        self._last_sweep = 0.0
        self._seen = self._load_seen()

    # ------------------------------------------------------------------ loop
    def run_forever(self) -> None:
        self.recover()
        while True:
            try:
                self.tick()
            except Exception:
                log.exception("Watcher loop error")
            time.sleep(self.cfg.poll_seconds)

    def tick(self) -> None:
        self.announce_new()
        for job in self.db.jobs(["approved", "republish"]):
            self.publish_job(job)
        queued = self.db.jobs(["submitted"])
        if queued:
            self.process_job(queued[0])          # one at a time; the rest wait for the next tick
        if time.time() - self._last_sweep > self.cfg.sweep_minutes * 60:
            self.sweep()
            self._last_sweep = time.time()

    def recover(self) -> None:
        """After a crash or reboot, put half-finished jobs back where they can restart."""
        for job in self.db.jobs(["downloading", "processing"]):
            self.db.update(job["id"], {"status": "submitted", "stage_note": "Restarting after an interruption"})
            self.db.log(job["id"], "Processing restarted after the processing server was interrupted")
        for job in self.db.jobs(["publishing"]):
            back = "approved" if job.get("results_expires_at") is None else "republish"
            self.db.update(job["id"], {"status": back})

    # --------------------------------------------------------- notifications
    def _load_seen(self) -> set[str]:
        try:
            return set(json.loads(self.cfg.state_file.read_text()))
        except Exception:
            return set()

    def _save_seen(self) -> None:
        self.cfg.state_file.parent.mkdir(parents=True, exist_ok=True)
        self.cfg.state_file.write_text(json.dumps(sorted(self._seen)[-5000:]))

    def announce_new(self) -> None:
        """Ping you once about new flight requests and quote answers."""
        changed = False
        for job in self.db.jobs(["requested", "accepted", "declined", "awaiting_payment"]):
            key = f"{job['id']}:{job['status']}"
            if key in self._seen:
                continue
            self._seen.add(key)
            changed = True
            if job["status"] == "awaiting_payment":
                self.bill_sent(job)
                continue
            area = f" ({float(job['area_ha']):.1f} ha)" if job.get("area_ha") else ""
            title = {
                "requested": "New flight request",
                "accepted": "Quote accepted",
                "declined": "Quote declined",
            }[job["status"]]
            self.notify.admin(title, f"{job['title']}{area}", job["id"])
        if changed:
            self._save_seen()

    def bill_sent(self, job: dict) -> None:
        """Tell the customer their results are ready once they pay."""
        if not self.cfg.notify_customer_on_delivery:
            return
        to = self.db.customer_email(job["customer_id"])
        if to:
            amount = f"${float(job.get('bill_amount') or 0):,.2f}"
            self.notify.email(to, f"Your results are ready once paid: {job['title']}",
                              f"Your drone mapping results are ready. The bill is {amount}. "
                              "You can see each item and pay in the portal, and your downloads "
                              f"open as soon as the payment goes through.\n\n{self.cfg.portal_url}")

    # ---------------------------------------------------------- custom files
    def collect_custom(self, job: dict, nas: Path) -> int:
        """Move files you added in the portal from R2 to the NAS results folder."""
        jid = job["id"]
        rows = self.db.custom_files(jid)
        if not rows:
            return 0
        dest_dir = nas / "results" / CUSTOM_DIR
        dest_dir.mkdir(parents=True, exist_ok=True)
        tmp = self.cfg.work_dir / f"{jid}-custom"
        moved = 0
        try:
            for row in rows:
                key = row["key"]
                if not key.startswith(f"custom/{jid}/"):
                    continue
                if not any(k == key for k, _ in self.r2.list(key)):
                    log.warning("Custom file %s is listed but not in R2 (upload unfinished?)", key)
                    continue
                name = Path(key).name
                local = tmp / name
                self.r2.download(key, local)
                if local.stat().st_size != int(row["size"]):
                    log.warning("Custom file %s is not the size it should be; leaving it", key)
                    continue
                target = dest_dir / name
                shutil.copy2(local, target)
                if target.stat().st_size != local.stat().st_size:
                    raise RuntimeError(f"NAS copy of {name} is the wrong size")
                self.r2.delete(key)
                self.db.delete_file_row(row["id"])
                moved += 1
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        if moved:
            self.db.log(jid, f"Added {moved} custom file{'s' if moved != 1 else ''} to the results")
        return moved

    # ------------------------------------------------------------- processing
    def process_job(self, job: dict) -> None:
        jid = job["id"]
        nas = job_folder(self.cfg, job)
        claimed = self.db.claim(jid, "submitted", "downloading",
                                {"stage_note": "Receiving your photos", "progress": 0, "error": None,
                                 "nas_path": str(nas)})
        if not claimed:
            return
        work = self.cfg.work_dir / jid
        raw_local = work / "raw"
        try:
            if work.exists():
                shutil.rmtree(work)
            raw_local.mkdir(parents=True)

            if job.get("processing") == "none":
                # Custom work: no photos and no ODM, only the files you added.
                self.collect_custom(job, nas)
                custom = nas / "results" / CUSTOM_DIR
                files = [f for f in custom.rglob("*") if f.is_file()] if custom.is_dir() else []
                if not files:
                    raise RuntimeError("No custom files were found for this job")
                (nas / "job.json").write_text(json.dumps(
                    {"job": job, "processing": "none", "files": [f.name for f in files],
                     "prepared_at": utcnow().isoformat()}, indent=2, default=str))
                self.db.update(jid, {"status": "awaiting_approval", "stage_note": "Final check before delivery",
                                     "progress": 100})
                self.db.log(jid, f"{len(files)} custom file{'s' if len(files) != 1 else ''} ready; waiting for a final check")
                self.notify.admin("Custom job ready for your approval",
                                  f"{job['title']}: {len(files)} files.\nNAS: {nas}", jid, urgent=True)
                return

            # 1. Get the photos: from R2 if they're there, otherwise from the NAS copy (a retry).
            objects = self.r2.list(f"raw/{jid}/")
            if objects:
                for key, size in objects:
                    dest = raw_local / key.split("/", 2)[2]
                    self.r2.download(key, dest)
                    if dest.stat().st_size != size:
                        raise RuntimeError(f"Download of {dest.name} was incomplete")
                copied = copy_tree_verified(raw_local, nas / "raw")
                self.db.log(jid, f"Received {len(objects)} files ({copied / 1e9:.2f} GB) and copied them to storage")
                if self.cfg.delete_raw_from_r2:
                    self.r2.delete_prefix(f"raw/{jid}/")
            elif (nas / "raw").is_dir() and any((nas / "raw").iterdir()):
                copy_tree_verified(nas / "raw", raw_local)
                self.db.log(jid, "Using the stored copy of the photos")
            else:
                raise RuntimeError("No photos were found for this job")

            inputs = odm_inputs(raw_local)
            images = [p for p in inputs if p.suffix.lower() in IMAGE_EXT]
            if len(images) < 5:
                raise RuntimeError(f"Only {len(images)} photos were found; at least 5 overlapping photos are needed")

            # 2. Process.
            options = dict(self.cfg.odm_options)
            for product in job.get("products") or []:
                options.update(PRODUCT_OPTIONS.get(product, {}))
            options.update(job.get("odm_options") or {})
            self.db.update(jid, {"status": "processing", "stage_note": "Processing", "progress": 0})
            self.db.log(jid, f"Processing {len(images)} photos")

            last_push = [0.0]

            def progress(note: str, pct: int) -> None:
                if time.time() - last_push[0] > 30 or pct in (0, 100):
                    self.db.update(jid, {"stage_note": note, "progress": max(0, min(100, pct))})
                    last_push[0] = time.time()

            results_local = self.odm.run(inputs, options, f"{jid[:8]} {job['title']}"[:60],
                                         work / "results", progress)

            # 3. Keep the results on the NAS, with a preview for the portal.
            copy_tree_verified(results_local, nas / "results")
            self.collect_custom(job, nas)
            preview = None
            if self.cfg.preview_enabled:
                try:
                    bounds = make_preview(nas / "results/odm_orthophoto/odm_orthophoto.tif",
                                          nas / "results/_web/preview.png", self.cfg.preview_size)
                    if bounds:
                        preview = bounds
                        (nas / "results/_web/preview.json").write_text(json.dumps({"bounds": bounds}))
                except Exception as e:
                    log.warning("Preview failed for %s: %s", jid, e)
            if "contours" in (job.get("products") or []):
                try:
                    make_contours(nas / "results/odm_dem/dtm.tif", nas / "results/_extra/contours.gpkg",
                                  self.cfg.contour_interval)
                except Exception as e:
                    log.warning("Contours failed for %s: %s", jid, e)
            (nas / "job.json").write_text(json.dumps(
                {"job": job, "odm_options": options, "processed_at": utcnow().isoformat(),
                 "photos": len(images)}, indent=2, default=str))

            self.db.update(jid, {"status": "awaiting_approval", "stage_note": "Final check before delivery",
                                 "progress": 100})
            self.db.log(jid, "Processing finished; waiting for a final check")
            self.notify.admin("Results ready for your approval",
                              f"{job['title']}: {len(images)} photos processed.\nNAS: {nas}"
                              + ("\nPreview made." if preview else ""), jid, urgent=True)
        except Exception as e:
            log.exception("Job %s failed", jid)
            self.db.update(jid, {"status": "failed", "error": str(e)[:500], "stage_note": None})
            self.db.log(jid, "Processing stopped with an error")
            self.notify.admin("Processing failed", f"{job['title']}: {str(e)[:300]}", jid, urgent=True)
        finally:
            shutil.rmtree(work, ignore_errors=True)

    # ------------------------------------------------------------- publishing
    def publish_job(self, job: dict) -> None:
        jid = job["id"]
        prior = job["status"]
        claimed = self.db.claim(jid, prior, "publishing", {"stage_note": "Preparing your downloads"})
        if not claimed:
            return
        nas = Path(job["nas_path"]) if job.get("nas_path") else job_folder(self.cfg, job)
        results_dir = nas / "results"
        try:
            if not results_dir.is_dir():
                log.error("No results folder at %s", results_dir)
                raise RuntimeError("The results folder for this job wasn't found on the NAS")
            self.collect_custom(job, nas)          # anything you added since processing
            wanted = set(job.get("products") or []) | {"report"}
            if "contours" in wanted:
                wanted.add("dtm")

            self.r2.delete_prefix(f"results/{jid}/")
            uploaded = []
            for item in self.cfg.publish:
                if job.get("processing") == "none":
                    break
                if self.cfg.publish_only_requested and item.get("kind") not in wanted:
                    continue
                src = results_dir / item["path"]
                if not src.is_file():
                    continue
                key = f"results/{jid}/{item['name']}"
                self.r2.upload(src, key)
                uploaded.append({"name": item["name"], "key": key, "size": src.stat().st_size,
                                 "kind": item.get("kind", "")})
            custom_dir = results_dir / CUSTOM_DIR
            if custom_dir.is_dir():
                for src in sorted(custom_dir.rglob("*")):
                    if not src.is_file():
                        continue
                    name = src.name
                    if any(u["name"] == name for u in uploaded):
                        name = f"custom_{name}"
                    key = f"results/{jid}/{name}"
                    self.r2.upload(src, key)
                    uploaded.append({"name": name, "key": key, "size": src.stat().st_size, "kind": "custom"})
            if not uploaded:
                raise RuntimeError("None of the result files to publish were found")

            preview = None
            png, meta = results_dir / "_web/preview.png", results_dir / "_web/preview.json"
            if png.is_file() and meta.is_file():
                key = f"results/{jid}/preview.png"
                self.r2.upload(png, key)
                preview = {"key": key, "bounds": json.loads(meta.read_text())["bounds"]}

            days = job.get("expiry_days") or self.db.settings().get("default_expiry_days") or 30
            expires = utcnow() + timedelta(days=int(days))
            self.db.update(jid, {"status": "delivered", "results": uploaded, "preview": preview,
                                 "results_expires_at": expires.isoformat(), "stage_note": None})
            self.db.log(jid, f"Results ready to download until {expires.astimezone():%Y-%m-%d}")
            if prior == "approved" and job.get("billing") == "paid":
                self.notify.admin("Paid and delivered",
                                  f"{job['title']}: ${float(job.get('bill_amount') or 0):,.2f} paid "
                                  f"({job.get('paid_method') or 'card'}). Results are up.", jid)
            if self.cfg.notify_customer_on_delivery:
                to = self.db.customer_email(job["customer_id"])
                if to:
                    self.notify.email(to, f"Your results are ready: {job['title']}",
                                      "Your drone mapping results are ready to view and download until "
                                      f"{expires.astimezone():%B %-d, %Y}.\n\n{self.cfg.portal_url}")
        except Exception as e:
            log.exception("Publishing %s failed", jid)
            self.db.update(jid, {"status": "failed", "error": f"Upload of results failed: {str(e)[:400]}",
                                 "stage_note": None})
            self.db.log(jid, "Uploading the results stopped with an error")
            self.notify.admin("Uploading results failed", f"{job['title']}: {str(e)[:300]}", jid, urgent=True)

    # ------------------------------------------------------------------ sweep
    def sweep(self) -> None:
        """Take expired results off the web, and clear raw uploads of cancelled jobs."""
        for job in self.db.expired_deliveries():
            n = self.r2.delete_prefix(f"results/{job['id']}/")
            self.db.update(job["id"], {"status": "expired", "results": [], "preview": None})
            self.db.log(job["id"], "Results expired and were removed from the web")
            log.info("Expired %s (%d objects removed)", job["id"], n)
        since = (utcnow() - timedelta(days=30)).isoformat()
        for job in self.db.jobs(["cancelled"], {"updated_at": f"gt.{since}"}):
            self.r2.delete_prefix(f"raw/{job['id']}/")
            self.r2.delete_prefix(f"results/{job['id']}/")
            self.r2.delete_prefix(f"custom/{job['id']}/")
