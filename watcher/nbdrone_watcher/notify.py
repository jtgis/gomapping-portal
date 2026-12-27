"""Tells you (and optionally the customer) when something happens.
ntfy gives free push notifications to your phone; SMTP sends email."""
from __future__ import annotations

import logging
import smtplib
from email.message import EmailMessage

import requests

log = logging.getLogger(__name__)


class Notifier:
    def __init__(self, cfg):
        self.cfg = cfg

    def admin(self, title: str, body: str, job_id: str | None = None, urgent: bool = False) -> None:
        link = f"{self.cfg.portal_url.rstrip('/')}/#job={job_id}" if (self.cfg.portal_url and job_id) else ""
        if self.cfg.ntfy_topic:
            try:
                headers = {"Title": title.encode("utf-8"), "Tags": "helicopter"}
                if link:
                    headers["Click"] = link
                if urgent:
                    headers["Priority"] = "high"
                requests.post(f"{self.cfg.ntfy_server}/{self.cfg.ntfy_topic}", data=body.encode("utf-8"),
                              headers=headers, timeout=15)
            except Exception as e:      # a missed notification must never stop a job
                log.warning("ntfy failed: %s", e)
        if self.cfg.admin_email:
            self.email(self.cfg.admin_email, title, body + (f"\n\n{link}" if link else ""))

    def email(self, to: str, subject: str, body: str) -> None:
        if not (self.cfg.smtp_host and self.cfg.smtp_from):
            return
        msg = EmailMessage()
        msg["From"], msg["To"], msg["Subject"] = self.cfg.smtp_from, to, subject
        msg.set_content(body)
        try:
            with smtplib.SMTP(self.cfg.smtp_host, self.cfg.smtp_port, timeout=30) as s:
                s.starttls()
                if self.cfg.smtp_user:
                    s.login(self.cfg.smtp_user, self.cfg.smtp_password)
                s.send_message(msg)
        except Exception as e:
            log.warning("email to %s failed: %s", to, e)
