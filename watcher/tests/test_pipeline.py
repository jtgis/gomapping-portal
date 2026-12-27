"""Runs the whole pipeline against in-memory stand-ins for Supabase, R2 and
NodeODM, with temporary folders for the NAS and work dir.

    cd watcher && python -m unittest -v
"""
from __future__ import annotations

import copy
import tempfile
import unittest
import uuid
import zipfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

from gomapping_watcher.config import Config
from gomapping_watcher.pipeline import Pipeline, safe_extract


class FakeDb:
    def __init__(self):
        self.rows: dict[str, dict] = {}
        self.events: list[tuple[str, str]] = []
        self.files: list[dict] = []
        self._settings = {"default_expiry_days": 30}

    def add(self, **kw) -> dict:
        row = {"id": str(uuid.uuid4()), "kind": "process", "status": "submitted", "title": "Back field",
               "customer_id": "c1", "products": ["orthophoto", "dsm"], "odm_options": {},
               "created_at": "2026-12-18T00:00:00+00:00", "results": [], "preview": None,
               "results_expires_at": None, "expiry_days": None, "nas_path": None, "area_ha": None,
               "updated_at": datetime.now(timezone.utc).isoformat()}
        row.update(kw)
        self.rows[row["id"]] = row
        return row

    def jobs(self, statuses, extra=None):
        out = [copy.deepcopy(r) for r in self.rows.values() if r["status"] in statuses]
        if extra and "results_expires_at" in extra:
            cutoff = extra["results_expires_at"][3:]
            out = [r for r in out if r["results_expires_at"] and r["results_expires_at"] < cutoff]
        return out

    def job(self, jid):
        return copy.deepcopy(self.rows.get(jid))

    def claim(self, jid, frm, to, fields=None):
        r = self.rows.get(jid)
        if not r or r["status"] != frm:
            return None
        r.update({"status": to, **(fields or {})})
        return copy.deepcopy(r)

    def update(self, jid, fields):
        self.rows[jid].update(fields)

    def log(self, jid, message, actor="watcher"):
        self.events.append((jid, message))

    def settings(self):
        return self._settings

    def customer_email(self, cid):
        return "customer@example.com"

    def custom_files(self, jid):
        return [dict(f) for f in self.files if f["job_id"] == jid and f["role"] == "custom"]

    def delete_file_row(self, row_id):
        self.files = [f for f in self.files if f["id"] != row_id]

    def expired_deliveries(self):
        now = datetime.now(timezone.utc).isoformat()
        return [copy.deepcopy(r) for r in self.rows.values()
                if r["status"] == "delivered" and r["results_expires_at"] and r["results_expires_at"] < now]


class FakeR2:
    def __init__(self):
        self.objects: dict[str, bytes] = {}

    def list(self, prefix):
        return [(k, len(v)) for k, v in sorted(self.objects.items()) if k.startswith(prefix)]

    def download(self, key, dest: Path):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(self.objects[key])

    def upload(self, src: Path, key):
        self.objects[key] = src.read_bytes()

    def delete(self, key):
        self.objects.pop(key, None)

    def delete_prefix(self, prefix):
        keys = [k for k in self.objects if k.startswith(prefix)]
        for k in keys:
            del self.objects[k]
        return len(keys)


class FakeOdm:
    def __init__(self, fail=False):
        self.fail = fail
        self.calls = []

    def run(self, files, options, name, out_dir: Path, on_progress):
        self.calls.append({"files": [f.name for f in files], "options": options})
        on_progress("Processing", 0)
        if self.fail:
            raise RuntimeError("OpenDroneMap failed: not enough overlap")
        on_progress("Processing", 100)
        for rel in ["odm_orthophoto/odm_orthophoto.tif", "odm_dem/dsm.tif", "odm_report/report.pdf",
                    "odm_georeferencing/odm_georeferenced_model.laz"]:
            p = out_dir / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(b"result " + rel.encode())
        return out_dir


class FakeNotify:
    def __init__(self):
        self.sent = []

    def admin(self, title, body, job_id=None, urgent=False):
        self.sent.append(title)

    def email(self, to, subject, body):
        self.sent.append(subject)


class PipelineTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.cfg = Config(supabase_url="x", supabase_key="x", r2_account_id="x", r2_access_key_id="x",
                          r2_secret_access_key="x", r2_bucket="b", nas_root=root / "nas", work_dir=root / "work",
                          preview_enabled=False)
        self.db, self.r2, self.odm, self.note = FakeDb(), FakeR2(), FakeOdm(), FakeNotify()
        self.p = Pipeline(self.cfg, self.db, self.r2, self.odm, self.note)

    def tearDown(self):
        self.tmp.cleanup()

    def upload_photos(self, job, n=6):
        for i in range(n):
            self.r2.objects[f"raw/{job['id']}/DJI_{i:04d}.JPG"] = b"jpeg" * (i + 1)

    def add_custom(self, job, name, data=b"custom file"):
        key = f"custom/{job['id']}/{name}"
        self.r2.objects[key] = data
        self.db.files.append({"id": len(self.db.files) + 1, "job_id": job["id"], "key": key, "name": name,
                              "size": len(data), "role": "custom"})

    def test_full_flow_process_approve_publish_expire(self):
        job = self.db.add()
        self.upload_photos(job)
        self.p.tick()

        row = self.db.rows[job["id"]]
        self.assertEqual(row["status"], "awaiting_approval")
        nas = Path(row["nas_path"])
        self.assertEqual(len(list((nas / "raw").iterdir())), 6)              # raw kept on the NAS
        self.assertTrue((nas / "results/odm_orthophoto/odm_orthophoto.tif").exists())
        self.assertTrue((nas / "job.json").exists())
        self.assertEqual(self.r2.list(f"raw/{job['id']}/"), [])              # raw gone from the web
        self.assertFalse((self.cfg.work_dir / job["id"]).exists())           # nothing left on the VM
        self.assertTrue(self.odm.calls[0]["options"]["dsm"])                 # product -> ODM option
        self.assertIn("Results ready for your approval", self.note.sent)

        # Nothing is uploaded until you approve.
        self.p.tick()
        self.assertEqual(self.r2.list(f"results/{job['id']}/"), [])

        self.db.claim(job["id"], "awaiting_approval", "approved", {"expiry_days": 7})
        self.p.tick()
        row = self.db.rows[job["id"]]
        self.assertEqual(row["status"], "delivered")
        names = sorted(r["name"] for r in row["results"])
        # orthophoto + dsm + report; the point cloud wasn't asked for
        self.assertEqual(names, ["orthophoto.tif", "processing_report.pdf", "surface_model_dsm.tif"])
        exp = datetime.fromisoformat(row["results_expires_at"])
        self.assertAlmostEqual((exp - datetime.now(timezone.utc)).days, 6, delta=1)

        # Expiry takes them down; the NAS copy stays and they can go back up.
        row["results_expires_at"] = (datetime.now(timezone.utc) - timedelta(minutes=1)).isoformat()
        self.p.sweep()
        self.assertEqual(self.db.rows[job["id"]]["status"], "expired")
        self.assertEqual(self.r2.list(f"results/{job['id']}/"), [])
        self.assertTrue((nas / "results/odm_dem/dsm.tif").exists())

        self.db.update(job["id"], {"status": "republish", "expiry_days": 3})
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "delivered")
        self.assertEqual(len(self.r2.list(f"results/{job['id']}/")), 3)

    def test_failure_keeps_raw_on_nas_and_retry_uses_it(self):
        job = self.db.add()
        self.upload_photos(job)
        self.p.odm = FakeOdm(fail=True)
        self.p.tick()
        row = self.db.rows[job["id"]]
        self.assertEqual(row["status"], "failed")
        self.assertIn("overlap", row["error"])
        self.assertIn("Processing failed", self.note.sent)
        self.assertEqual(len(list((Path(row["nas_path"]) / "raw").iterdir())), 6)

        # Retry: photos are no longer in R2, so they come from the NAS.
        self.p.odm = FakeOdm()
        self.db.update(job["id"], {"status": "submitted"})
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "awaiting_approval")

    def test_too_few_photos_fails_cleanly(self):
        job = self.db.add()
        self.upload_photos(job, n=2)
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "failed")
        self.assertEqual(self.odm.calls, [])

    def test_zip_upload_is_unpacked_safely(self):
        job = self.db.add()
        zpath = Path(self.tmp.name) / "photos.zip"
        with zipfile.ZipFile(zpath, "w") as z:
            for i in range(5):
                z.writestr(f"flight1/IMG_{i}.jpg", b"jpeg")
            z.writestr("../../evil.sh", b"nope")
            z.writestr("flight1/notes.docx", b"skip")
            z.writestr("gcp_list.txt", b"EPSG:2953")
        self.r2.objects[f"raw/{job['id']}/photos.zip"] = zpath.read_bytes()
        self.p.tick()
        files = self.odm.calls[0]["files"]
        self.assertEqual(sorted(files), ["IMG_0.jpg", "IMG_1.jpg", "IMG_2.jpg", "IMG_3.jpg", "IMG_4.jpg",
                                         "gcp_list.txt"])
        self.assertFalse((Path(self.tmp.name) / "evil.sh").exists())

    def test_safe_extract_never_writes_outside(self):
        root = Path(self.tmp.name)
        zpath = root / "x.zip"
        with zipfile.ZipFile(zpath, "w") as z:
            z.writestr("../../../outside.jpg", b"x")
        dest = root / "dest"
        dest.mkdir()
        self.assertEqual(safe_extract(zpath, dest), 1)
        self.assertTrue((dest / "outside.jpg").exists())
        self.assertFalse((root.parent / "outside.jpg").exists())

    def test_claim_prevents_double_processing(self):
        job = self.db.add()
        self.upload_photos(job)
        self.db.update(job["id"], {"status": "downloading"})    # another worker got it
        self.p.process_job(self.db.job(job["id"]) | {"status": "submitted"})
        self.assertEqual(self.odm.calls, [])

    def test_recover_requeues_interrupted_jobs(self):
        a = self.db.add(status="processing")
        b = self.db.add(status="publishing")
        self.p.recover()
        self.assertEqual(self.db.rows[a["id"]]["status"], "submitted")
        self.assertEqual(self.db.rows[b["id"]]["status"], "approved")

    def test_new_flight_request_notifies_once(self):
        self.db.add(kind="flight", status="requested", area_ha=12.5)
        self.p.announce_new()
        self.p.announce_new()
        self.assertEqual(self.note.sent.count("New flight request"), 1)


    def test_custom_only_job_skips_odm_and_publishes_files(self):
        job = self.db.add(processing="none", products=[])
        self.add_custom(job, "site_plan.pdf")
        self.add_custom(job, "volumes.xlsx", b"x" * 50)
        self.p.tick()
        row = self.db.rows[job["id"]]
        self.assertEqual(row["status"], "awaiting_approval")
        self.assertEqual(self.odm.calls, [])
        nas = Path(row["nas_path"])
        self.assertTrue((nas / "results/_custom/site_plan.pdf").exists())
        self.assertEqual(self.r2.list(f"custom/{job['id']}/"), [])          # moved off the web
        self.assertEqual(self.db.files, [])
        self.assertIn("Custom job ready for your approval", self.note.sent)

        self.db.update(job["id"], {"status": "approved", "billing": "free"})
        self.p.tick()
        row = self.db.rows[job["id"]]
        self.assertEqual(row["status"], "delivered")
        self.assertEqual(sorted(r["name"] for r in row["results"]), ["site_plan.pdf", "volumes.xlsx"])
        self.assertTrue(all(r["kind"] == "custom" for r in row["results"]))

    def test_custom_only_job_with_no_files_fails(self):
        job = self.db.add(processing="none", products=[])
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "failed")

    def test_custom_file_added_after_processing_is_published_too(self):
        job = self.db.add()
        self.upload_photos(job)
        self.p.tick()
        self.add_custom(job, "orthophoto.tif", b"my edited ortho")      # same name as an ODM product
        self.add_custom(job, "notes.pdf")
        self.db.update(job["id"], {"status": "approved"})
        self.p.tick()
        row = self.db.rows[job["id"]]
        names = sorted(r["name"] for r in row["results"])
        self.assertEqual(names, ["custom_orthophoto.tif", "notes.pdf", "orthophoto.tif",
                                 "processing_report.pdf", "surface_model_dsm.tif"])
        self.assertEqual(self.r2.objects[f"results/{job['id']}/custom_orthophoto.tif"], b"my edited ortho")

    def test_unpaid_bill_holds_results_and_emails_customer_once(self):
        self.cfg.notify_customer_on_delivery = True
        job = self.db.add()
        self.upload_photos(job)
        self.p.tick()
        self.db.update(job["id"], {"status": "awaiting_payment", "billing": "due", "bill_amount": 346.15})
        self.p.tick()
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "awaiting_payment")
        self.assertEqual(self.r2.list(f"results/{job['id']}/"), [])
        self.assertEqual(sum(1 for t in self.note.sent if t.startswith("Your results are ready once paid")), 1)

        # The webhook (or you) marks it paid: it uploads, and you hear about it.
        self.db.update(job["id"], {"status": "approved", "billing": "paid", "paid_method": "card"})
        self.p.tick()
        self.assertEqual(self.db.rows[job["id"]]["status"], "delivered")
        self.assertIn("Paid and delivered", self.note.sent)


if __name__ == "__main__":
    unittest.main()
