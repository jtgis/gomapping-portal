"""Runs a job on NodeODM with pyodm and downloads the results."""
from __future__ import annotations

import time
from pathlib import Path
from typing import Callable


class OdmRunner:
    def __init__(self, host: str, port: int, token: str = ""):
        self.host, self.port, self.token = host, port, token

    def run(self, files: list[Path], options: dict, name: str, out_dir: Path,
            on_progress: Callable[[str, int], None]) -> Path:
        from pyodm import Node            # imported here so tests can run without it
        from pyodm.types import TaskStatus

        node = Node(self.host, self.port, self.token)
        on_progress("Sending photos to the processing node", 0)
        task = node.create_task([str(f) for f in files], options, name=name)
        last = -1
        try:
            while True:
                info = task.info()
                if info.status == TaskStatus.COMPLETED:
                    break
                if info.status in (TaskStatus.FAILED, TaskStatus.CANCELED):
                    tail = "\n".join(task.output(-20) or [])
                    raise RuntimeError(f"OpenDroneMap {info.status.name.lower()}: {info.last_error or ''}\n{tail}")
                pct = int(info.progress or 0)
                if pct != last:
                    on_progress("Processing", pct)
                    last = pct
                time.sleep(20)
            on_progress("Downloading results from the processing node", 100)
            out_dir.mkdir(parents=True, exist_ok=True)
            task.download_assets(str(out_dir))
            return out_dir
        finally:
            try:
                task.remove()             # free the node's disk
            except Exception:
                pass
