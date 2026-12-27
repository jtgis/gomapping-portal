"""Settings for the watcher, read from a YAML file with environment overrides.

Secrets can live in the environment instead of the file:
  SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY,
  R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET,
  NODEODM_TOKEN, SMTP_PASSWORD
"""
from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import yaml

# What the customer ticks in the portal -> OpenDroneMap options.
PRODUCT_OPTIONS: dict[str, dict[str, Any]] = {
    "orthophoto": {},
    "dsm": {"dsm": True},
    "dtm": {"dtm": True},
    "pointcloud": {},
    "model": {},
    "contours": {"dtm": True},
}

DEFAULT_PUBLISH = [
    # path relative to the ODM results folder, name the customer sees, kind
    {"path": "odm_orthophoto/odm_orthophoto.tif", "name": "orthophoto.tif", "kind": "orthophoto"},
    {"path": "odm_dem/dsm.tif", "name": "surface_model_dsm.tif", "kind": "dsm"},
    {"path": "odm_dem/dtm.tif", "name": "terrain_model_dtm.tif", "kind": "dtm"},
    {"path": "odm_georeferencing/odm_georeferenced_model.laz", "name": "point_cloud.laz", "kind": "pointcloud"},
    {"path": "odm_texturing/odm_textured_model_geo.glb", "name": "3d_model.glb", "kind": "model"},
    {"path": "_extra/contours.gpkg", "name": "contours.gpkg", "kind": "contours"},
    {"path": "odm_report/report.pdf", "name": "processing_report.pdf", "kind": "report"},
]


@dataclass
class Config:
    supabase_url: str
    supabase_key: str
    r2_account_id: str
    r2_access_key_id: str
    r2_secret_access_key: str
    r2_bucket: str
    nas_root: Path
    work_dir: Path
    nodeodm_host: str = "localhost"
    nodeodm_port: int = 3000
    nodeodm_token: str = ""
    poll_seconds: int = 60
    sweep_minutes: int = 30
    delete_raw_from_r2: bool = True
    odm_options: dict[str, Any] = field(default_factory=lambda: {
        "orthophoto-resolution": 2,     # cm/pixel floor; ODM uses the GSD if coarser
        "cog": True,
        "pc-quality": "medium",
        "feature-quality": "high",
    })
    publish: list[dict[str, str]] = field(default_factory=lambda: list(DEFAULT_PUBLISH))
    publish_only_requested: bool = True  # only upload the products the customer asked for (+ report)
    preview_enabled: bool = True
    preview_size: int = 2048
    contour_interval: float = 1.0       # metres
    portal_url: str = ""
    ntfy_server: str = "https://ntfy.sh"
    ntfy_topic: str = ""
    smtp_host: str = ""
    smtp_port: int = 587
    smtp_user: str = ""
    smtp_password: str = ""
    smtp_from: str = ""
    admin_email: str = ""
    notify_customer_on_delivery: bool = False

    @property
    def state_file(self) -> Path:
        return self.work_dir / "watcher-state.json"


def _get(d: dict, dotted: str, default=None):
    cur: Any = d
    for part in dotted.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return default
        cur = cur[part]
    return cur


def load(path: str | os.PathLike | None) -> Config:
    raw: dict = {}
    if path:
        with open(path, encoding="utf-8") as fh:
            raw = yaml.safe_load(fh) or {}
    env = os.environ.get

    def req(value, name):
        if not value:
            raise SystemExit(f"Missing setting: {name}")
        return value

    cfg = Config(
        supabase_url=req(env("SUPABASE_URL") or _get(raw, "supabase.url"), "supabase.url").rstrip("/"),
        supabase_key=req(env("SUPABASE_SERVICE_ROLE_KEY") or _get(raw, "supabase.service_role_key"),
                         "supabase.service_role_key"),
        r2_account_id=req(env("R2_ACCOUNT_ID") or _get(raw, "r2.account_id"), "r2.account_id"),
        r2_access_key_id=req(env("R2_ACCESS_KEY_ID") or _get(raw, "r2.access_key_id"), "r2.access_key_id"),
        r2_secret_access_key=req(env("R2_SECRET_ACCESS_KEY") or _get(raw, "r2.secret_access_key"),
                                 "r2.secret_access_key"),
        r2_bucket=req(env("R2_BUCKET") or _get(raw, "r2.bucket"), "r2.bucket"),
        nas_root=Path(req(_get(raw, "paths.nas_root"), "paths.nas_root")),
        work_dir=Path(_get(raw, "paths.work_dir", "/var/lib/gomapping/work")),
        nodeodm_host=_get(raw, "nodeodm.host", "localhost"),
        nodeodm_port=int(_get(raw, "nodeodm.port", 3000)),
        nodeodm_token=env("NODEODM_TOKEN") or _get(raw, "nodeodm.token", "") or "",
        poll_seconds=int(_get(raw, "poll_seconds", 60)),
        sweep_minutes=int(_get(raw, "sweep_minutes", 30)),
        delete_raw_from_r2=bool(_get(raw, "delete_raw_from_r2", True)),
        publish_only_requested=bool(_get(raw, "publish_only_requested", True)),
        preview_enabled=bool(_get(raw, "preview.enabled", True)),
        preview_size=int(_get(raw, "preview.size", 2048)),
        contour_interval=float(_get(raw, "contour_interval_m", 1.0)),
        portal_url=_get(raw, "notify.portal_url", "") or "",
        ntfy_server=(_get(raw, "notify.ntfy_server", "https://ntfy.sh") or "").rstrip("/"),
        ntfy_topic=_get(raw, "notify.ntfy_topic", "") or "",
        smtp_host=_get(raw, "notify.smtp.host", "") or "",
        smtp_port=int(_get(raw, "notify.smtp.port", 587)),
        smtp_user=_get(raw, "notify.smtp.user", "") or "",
        smtp_password=env("SMTP_PASSWORD") or _get(raw, "notify.smtp.password", "") or "",
        smtp_from=_get(raw, "notify.smtp.from", "") or "",
        admin_email=_get(raw, "notify.admin_email", "") or "",
        notify_customer_on_delivery=bool(_get(raw, "notify.customer_on_delivery", False)),
    )
    if isinstance(_get(raw, "odm_options"), dict):
        cfg.odm_options = {**cfg.odm_options, **_get(raw, "odm_options")}
    if isinstance(_get(raw, "publish"), list):
        cfg.publish = _get(raw, "publish")
    return cfg
