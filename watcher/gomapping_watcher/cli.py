"""Command line for the watcher.

  python -m gomapping_watcher -c config.yaml run          # the service
  python -m gomapping_watcher -c config.yaml once         # one pass, then exit
  python -m gomapping_watcher -c config.yaml list [STATUS ...]
  python -m gomapping_watcher -c config.yaml approve JOB [--days 30]   # free; send bills from the portal
  python -m gomapping_watcher -c config.yaml reject JOB --reason "blurry photos"
  python -m gomapping_watcher -c config.yaml expire JOB --date 2027-02-01
  python -m gomapping_watcher -c config.yaml republish JOB [--days 14]
  python -m gomapping_watcher -c config.yaml check        # test the connections

JOB can be the full id or its first 8 characters.
"""
from __future__ import annotations

import argparse
import logging
import sys
from datetime import datetime, timedelta, timezone

from . import config as config_mod
from .db import Db


def _find(db: Db, ref: str) -> dict:
    if len(ref) >= 36:
        job = db.job(ref)
    else:
        rows = [j for j in db.jobs(["uploading", "submitted", "downloading", "processing", "awaiting_approval", "awaiting_payment",
                                    "approved", "publishing", "delivered", "expired", "republish", "rejected",
                                    "failed", "cancelled", "requested", "quoted", "accepted", "declined",
                                    "scheduled", "flown"]) if j["id"].startswith(ref)]
        if len(rows) > 1:
            raise SystemExit(f"{ref} matches more than one job; use more of the id")
        job = rows[0] if rows else None
    if not job:
        raise SystemExit(f"No job {ref}")
    return job


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="gomapping_watcher")
    ap.add_argument("-c", "--config", default="/etc/gomapping/config.yaml")
    ap.add_argument("-v", "--verbose", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("run")
    sub.add_parser("once")
    sub.add_parser("check")
    p = sub.add_parser("list"); p.add_argument("status", nargs="*")
    p = sub.add_parser("approve"); p.add_argument("job"); p.add_argument("--days", type=int)
    p = sub.add_parser("reject"); p.add_argument("job"); p.add_argument("--reason", required=True)
    p = sub.add_parser("expire"); p.add_argument("job"); p.add_argument("--date", required=True,
                                                                         help="YYYY-MM-DD, or 'now'")
    p = sub.add_parser("republish"); p.add_argument("job"); p.add_argument("--days", type=int)
    a = ap.parse_args(argv)

    logging.basicConfig(level=logging.DEBUG if a.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    cfg = config_mod.load(a.config)
    db = Db(cfg.supabase_url, cfg.supabase_key)

    if a.cmd in ("run", "once", "check"):
        from .notify import Notifier
        from .odm import OdmRunner
        from .pipeline import Pipeline
        from .storage import R2

        r2 = R2(cfg.r2_account_id, cfg.r2_access_key_id, cfg.r2_secret_access_key, cfg.r2_bucket)
        if a.cmd == "check":
            return _check(cfg, db, r2)
        pipe = Pipeline(cfg, db, r2, OdmRunner(cfg.nodeodm_host, cfg.nodeodm_port, cfg.nodeodm_token),
                        Notifier(cfg))
        if a.cmd == "once":
            pipe.recover()
            pipe.tick()
            pipe.sweep()
        else:
            pipe.run_forever()
        return 0

    if a.cmd == "list":
        statuses = a.status or ["requested", "accepted", "submitted", "downloading", "processing",
                                "awaiting_approval", "awaiting_payment", "approved", "publishing", "delivered", "failed"]
        for j in db.jobs(statuses):
            exp = (j.get("results_expires_at") or "")[:10]
            print(f"{j['id'][:8]}  {j['status']:<18} {j['kind']:<8} {exp:<10}  {j['title']}")
        return 0

    job = _find(db, a.job)
    jid = job["id"]
    if a.cmd == "approve":
        days = a.days or db.settings().get("default_expiry_days") or 30
        # From the command line this is always a free approval. Send bills from the portal.
        if not db.claim(jid, "awaiting_approval", "approved",
                        {"expiry_days": days, "billing": "free", "bill_items": [], "bill_amount": None,
                         "bill_subtotal": None, "bill_tax": None}):
            raise SystemExit(f"{jid[:8]} is {job['status']}, not awaiting approval")
        db.log(jid, f"No charge. Results approved for upload, available for {days} days", actor="admin")
    elif a.cmd == "reject":
        if not db.claim(jid, "awaiting_approval", "rejected"):
            raise SystemExit(f"{jid[:8]} is {job['status']}, not awaiting approval")
        db.log(jid, f"Rejected: {a.reason}", actor="admin")
    elif a.cmd == "expire":
        when = datetime.now(timezone.utc) if a.date == "now" else \
            datetime.fromisoformat(a.date).replace(hour=23, minute=59, tzinfo=timezone(timedelta(hours=-4)))
        if job["status"] != "delivered":
            raise SystemExit(f"{jid[:8]} is {job['status']}; only delivered results have an expiry date")
        db.update(jid, {"results_expires_at": when.isoformat()})
        db.log(jid, f"Results now available until {when:%Y-%m-%d}", actor="admin")
    elif a.cmd == "republish":
        if job["status"] not in ("delivered", "expired", "rejected"):
            raise SystemExit(f"{jid[:8]} is {job['status']}; nothing to put back up")
        db.update(jid, {"status": "republish", "expiry_days": a.days or job.get("expiry_days")})
        db.log(jid, "Results queued to be put back up from the NAS", actor="admin")
    print(f"{jid[:8]}: done")
    return 0


def _check(cfg, db: Db, r2) -> int:
    ok = True

    def step(name, fn):
        nonlocal ok
        try:
            print(f"  {name}: {fn()}")
        except Exception as e:
            ok = False
            print(f"  {name}: FAILED - {e}")

    print("Checking connections")
    step("Supabase", lambda: f"ok, default expiry {db.settings().get('default_expiry_days')} days")
    step("R2", lambda: f"ok, {len(r2.list('raw/'))} raw objects waiting")
    step("NAS", lambda: _nas_ok(cfg.nas_root))
    step("Work dir", lambda: _nas_ok(cfg.work_dir))

    def node():
        from pyodm import Node
        info = Node(cfg.nodeodm_host, cfg.nodeodm_port, cfg.nodeodm_token).info()
        return f"ok, NodeODM {info.version}, engine {info.engine} {info.engine_version}, queue {info.task_queue_count}"
    step("NodeODM", node)
    return 0 if ok else 1


def _nas_ok(path) -> str:
    path.mkdir(parents=True, exist_ok=True)
    probe = path / ".gomapping-write-test"
    probe.write_text("ok")
    probe.unlink()
    return f"ok, writable ({path})"


if __name__ == "__main__":
    sys.exit(main())
