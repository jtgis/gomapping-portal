"""Cloudflare R2 through its S3-compatible API."""
from __future__ import annotations

import mimetypes
from pathlib import Path


class R2:
    def __init__(self, account_id: str, key_id: str, secret: str, bucket: str):
        import boto3                      # imported here so tests can run without it
        from botocore.config import Config as BotoConfig

        self.bucket = bucket
        self.c = boto3.client(
            "s3",
            endpoint_url=f"https://{account_id}.r2.cloudflarestorage.com",
            aws_access_key_id=key_id,
            aws_secret_access_key=secret,
            region_name="auto",
            config=BotoConfig(retries={"max_attempts": 8, "mode": "adaptive"}),
        )

    def list(self, prefix: str) -> list[tuple[str, int]]:
        out: list[tuple[str, int]] = []
        for page in self.c.get_paginator("list_objects_v2").paginate(Bucket=self.bucket, Prefix=prefix):
            out.extend((o["Key"], o["Size"]) for o in page.get("Contents", []))
        return out

    def download(self, key: str, dest: Path) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        self.c.download_file(self.bucket, key, str(dest))

    def upload(self, src: Path, key: str) -> None:
        ctype = mimetypes.guess_type(src.name)[0] or "application/octet-stream"
        self.c.upload_file(str(src), self.bucket, key, ExtraArgs={"ContentType": ctype})

    def delete(self, key: str) -> None:
        self.c.delete_object(Bucket=self.bucket, Key=key)

    def delete_prefix(self, prefix: str) -> int:
        keys = [k for k, _ in self.list(prefix)]
        for i in range(0, len(keys), 1000):
            self.c.delete_objects(Bucket=self.bucket,
                                  Delete={"Objects": [{"Key": k} for k in keys[i:i + 1000]], "Quiet": True})
        return len(keys)
