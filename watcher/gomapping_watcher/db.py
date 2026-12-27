"""Talks to the portal's Supabase database through its REST API (PostgREST),
using the service role key. Only outbound HTTPS: nothing on the VM is exposed."""
from __future__ import annotations

from datetime import datetime, timezone
from typing import Any, Iterable

import requests


class Db:
    def __init__(self, url: str, key: str, timeout: int = 30):
        self.base = url.rstrip("/")
        self.timeout = timeout
        self.s = requests.Session()
        self.s.headers.update({"apikey": key, "Content-Type": "application/json"})
        if key.startswith("eyJ"):            # legacy JWT service_role key
            self.s.headers["Authorization"] = f"Bearer {key}"

    def _url(self, table: str) -> str:
        return f"{self.base}/rest/v1/{table}"

    def _check(self, r: requests.Response):
        if r.status_code >= 400:
            raise RuntimeError(f"Supabase {r.status_code}: {r.text[:300]}")
        return r.json() if r.content else None

    # ---- jobs ----
    def jobs(self, statuses: Iterable[str], extra: dict[str, str] | None = None) -> list[dict]:
        params = {"select": "*", "status": f"in.({','.join(statuses)})", "order": "created_at.asc"}
        params.update(extra or {})
        return self._check(self.s.get(self._url("jobs"), params=params, timeout=self.timeout)) or []

    def job(self, job_id: str) -> dict | None:
        rows = self._check(self.s.get(self._url("jobs"), params={"select": "*", "id": f"eq.{job_id}"},
                                      timeout=self.timeout))
        return rows[0] if rows else None

    def claim(self, job_id: str, from_status: str, to_status: str, fields: dict | None = None) -> dict | None:
        """Move a job from one status to another only if it is still in the first.
        Returns the updated row, or None if something else changed it first."""
        body = {"status": to_status, **(fields or {})}
        r = self.s.patch(self._url("jobs"), params={"id": f"eq.{job_id}", "status": f"eq.{from_status}"},
                         json=body, headers={"Prefer": "return=representation"}, timeout=self.timeout)
        rows = self._check(r) or []
        return rows[0] if rows else None

    def update(self, job_id: str, fields: dict[str, Any]) -> None:
        self._check(self.s.patch(self._url("jobs"), params={"id": f"eq.{job_id}"}, json=fields,
                                 headers={"Prefer": "return=minimal"}, timeout=self.timeout))

    def log(self, job_id: str, message: str, actor: str = "watcher") -> None:
        self._check(self.s.post(self._url("job_events"), json={"job_id": job_id, "actor": actor,
                                                                "message": message[:1000]},
                                headers={"Prefer": "return=minimal"}, timeout=self.timeout))

    def settings(self) -> dict:
        rows = self._check(self.s.get(self._url("settings"), params={"select": "*", "id": "eq.1"},
                                      timeout=self.timeout))
        return rows[0] if rows else {}

    def customer_email(self, customer_id: str) -> str | None:
        rows = self._check(self.s.get(self._url("profiles"),
                                      params={"select": "email", "id": f"eq.{customer_id}"},
                                      timeout=self.timeout))
        return rows[0]["email"] if rows else None

    def custom_files(self, job_id: str) -> list[dict]:
        """Files you added yourself in the portal that are still waiting in R2."""
        return self._check(self.s.get(self._url("job_files"),
                                      params={"select": "id,key,name,size", "job_id": f"eq.{job_id}",
                                              "role": "eq.custom", "order": "id.asc"},
                                      timeout=self.timeout)) or []

    def delete_file_row(self, row_id: int) -> None:
        self._check(self.s.delete(self._url("job_files"), params={"id": f"eq.{row_id}"},
                                  headers={"Prefer": "return=minimal"}, timeout=self.timeout))

    def expired_deliveries(self) -> list[dict]:
        now = datetime.now(timezone.utc).isoformat()
        return self.jobs(["delivered"], {"results_expires_at": f"lt.{now}"})
