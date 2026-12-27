// ==========================================================================
// r2-sign: hands out short-lived Cloudflare R2 links so imagery and results
// never pass through Supabase and the R2 keys never reach a browser.
//
//   POST { action: "upload",   job_id, files: [{ name, size }], role?: "raw" | "custom" }
//     -> { uploads: [{ name, key, url }] }        presigned PUT links, 2 h
//     role "custom" (admin only): finished files you add yourself, any type,
//     stored under custom/<job>/ until the watcher moves them to the NAS.
//   POST { action: "delete_custom", job_id, key }   (admin only)
//     removes a custom file that hasn't been moved to the NAS yet
//   POST { action: "download", job_id }
//     -> { files: [{ name, size, kind, url }], preview: { url, bounds } | null }
//                                                  presigned GET links, 1 h
//
// Secrets (supabase secrets set ...): R2_ACCOUNT_ID, R2_ACCESS_KEY_ID,
// R2_SECRET_ACCESS_KEY, R2_BUCKET, and optionally ALLOWED_ORIGIN.
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided
// by Supabase automatically.
// ==========================================================================

import { createClient } from "npm:@supabase/supabase-js@2";
import { AwsClient } from "npm:aws4fetch@1.0.20";

const env = (k: string, fallback?: string) => {
  const v = Deno.env.get(k) ?? fallback;
  if (v === undefined) throw new Error(`Missing secret ${k}`);
  return v;
};

const ALLOWED_ORIGIN = Deno.env.get("ALLOWED_ORIGIN") ?? "*";
const cors = {
  "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });

// What customers may upload: drone photos, RAW/TIFF, ground control files, zips.
const ALLOWED_EXT = new Set([
  "jpg", "jpeg", "tif", "tiff", "png", "dng", "zip", "txt", "csv", "mrk", "obs", "srt", "json",
]);
const MAX_FILE_BYTES = 4.9 * 1024 ** 3;   // R2 single PUT limit is just under 5 GiB
const MAX_FILES_PER_JOB = 5000;
const UPLOAD_TTL = 2 * 3600;
const DOWNLOAD_TTL = 3600;

// Keep keys to plain characters so signing never has to deal with encoding.
export function safeName(name: string): string {
  const base = name.split(/[\\/]/).pop() ?? "file";
  const cleaned = base.replace(/[^A-Za-z0-9._-]+/g, "_").replace(/^\.+/, "");
  return cleaned.slice(0, 180) || "file";
}

function extOf(name: string) {
  const i = name.lastIndexOf(".");
  return i < 0 ? "" : name.slice(i + 1).toLowerCase();
}

let aws: AwsClient | null = null;
function r2() {
  aws ??= new AwsClient({
    accessKeyId: env("R2_ACCESS_KEY_ID"),
    secretAccessKey: env("R2_SECRET_ACCESS_KEY"),
    service: "s3",
    region: "auto",
  });
  return aws;
}
const objectUrl = (key: string) =>
  new URL(`https://${env("R2_ACCOUNT_ID")}.r2.cloudflarestorage.com/${env("R2_BUCKET")}/${key}`);

async function presign(key: string, method: "PUT" | "GET", ttl: number, downloadName?: string) {
  const url = objectUrl(key);
  url.searchParams.set("X-Amz-Expires", String(ttl));
  if (downloadName) {
    url.searchParams.set("response-content-disposition", `attachment; filename="${safeName(downloadName)}"`);
  }
  const signed = await r2().sign(new Request(url, { method }), { aws: { signQuery: true } });
  return signed.url;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  try {
    const auth = req.headers.get("Authorization");
    if (!auth) return json({ error: "Please sign in" }, 401);

    const url = env("SUPABASE_URL");
    const asUser = createClient(url, env("SUPABASE_ANON_KEY"), {
      global: { headers: { Authorization: auth } },
      auth: { persistSession: false },
    });
    const service = createClient(url, env("SUPABASE_SERVICE_ROLE_KEY"), {
      auth: { persistSession: false },
    });

    const { data: userData, error: userErr } = await asUser.auth.getUser();
    if (userErr || !userData?.user) return json({ error: "Please sign in" }, 401);

    const body = await req.json().catch(() => ({}));
    const jobId = String(body.job_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(jobId)) return json({ error: "Bad job id" }, 400);

    // Row level security decides whether this user may see the job at all.
    const { data: job } = await asUser
      .from("jobs")
      .select("id, kind, status, results, preview, results_expires_at")
      .eq("id", jobId)
      .maybeSingle();
    if (!job) return json({ error: "Job not found" }, 404);

    const isAdmin = async () => {
      const { data } = await service.from("profiles").select("is_admin").eq("id", userData.user.id).maybeSingle();
      return data?.is_admin === true;
    };

    if (body.action === "upload" && body.role === "custom") {
      if (!(await isAdmin())) return json({ error: "Only the admin can add custom files" }, 403);
      if (job.kind !== "process" || ["cancelled", "publishing"].includes(job.status)) {
        return json({ error: "Custom files can't be added to this job right now" }, 409);
      }
      const files = Array.isArray(body.files) ? body.files : [];
      if (files.length === 0 || files.length > 200) return json({ error: "Add between 1 and 200 files" }, 400);
      const rows = [];
      for (const f of files) {
        const name = String(f?.name ?? "");
        const size = Number(f?.size ?? 0);
        if (!(size > 0 && size <= MAX_FILE_BYTES)) return json({ error: `${name}: files must be under 4.9 GB` }, 400);
        rows.push({ job_id: jobId, key: `custom/${jobId}/${safeName(name)}`, name: name.slice(0, 200), size, role: "custom" });
      }
      const { error: insErr } = await service.from("job_files").upsert(rows, { onConflict: "job_id,key" });
      if (insErr) throw insErr;
      const uploads = [];
      for (const r of rows) uploads.push({ name: r.name, key: r.key, url: await presign(r.key, "PUT", UPLOAD_TTL) });
      return json({ uploads });
    }

    if (body.action === "delete_custom") {
      if (!(await isAdmin())) return json({ error: "Admins only" }, 403);
      const key = String(body.key ?? "");
      if (!key.startsWith(`custom/${jobId}/`) || key.includes("..")) return json({ error: "Bad file" }, 400);
      const { data: row } = await service.from("job_files").select("id").eq("job_id", jobId).eq("key", key)
        .eq("role", "custom").maybeSingle();
      if (!row) return json({ error: "That file has already been moved to the NAS, or was removed" }, 404);
      const del = await r2().fetch(objectUrl(key), { method: "DELETE" });
      if (!del.ok && del.status !== 404) throw new Error(`R2 delete failed: ${del.status}`);
      await service.from("job_files").delete().eq("id", row.id);
      return json({ deleted: key });
    }

    if (body.action === "upload") {
      if (job.kind !== "process" || job.status !== "uploading") {
        return json({ error: "This job is not accepting uploads" }, 409);
      }
      const files = Array.isArray(body.files) ? body.files : [];
      if (files.length === 0) return json({ error: "No files" }, 400);

      const { data: settings } = await service.from("settings").select("max_upload_gb").eq("id", 1).single();
      const maxBytes = Number(settings?.max_upload_gb ?? 20) * 1024 ** 3;
      const { data: existing } = await service.from("job_files").select("key, size").eq("job_id", jobId)
        .eq("role", "raw");
      const known = new Map((existing ?? []).map((f) => [f.key, Number(f.size)]));

      const rows: { job_id: string; key: string; name: string; size: number; role: string }[] = [];
      for (const f of files) {
        const name = String(f?.name ?? "");
        const size = Number(f?.size ?? 0);
        if (!ALLOWED_EXT.has(extOf(name))) return json({ error: `${name}: this file type isn't accepted` }, 400);
        if (!(size > 0 && size <= MAX_FILE_BYTES)) return json({ error: `${name}: files must be under 4.9 GB` }, 400);
        const key = `raw/${jobId}/${safeName(name)}`;
        known.set(key, size);
        rows.push({ job_id: jobId, key, name, size, role: "raw" });
      }
      const total = [...known.values()].reduce((a, b) => a + b, 0);
      if (known.size > MAX_FILES_PER_JOB) return json({ error: `At most ${MAX_FILES_PER_JOB} files per job` }, 400);
      if (total > maxBytes) {
        return json({ error: `This upload would go over the ${settings?.max_upload_gb ?? 20} GB limit per job` }, 400);
      }

      const { error: insErr } = await service.from("job_files").upsert(rows, { onConflict: "job_id,key" });
      if (insErr) throw insErr;
      await service.from("jobs").update({ upload_count: known.size, upload_bytes: total }).eq("id", jobId);

      const uploads = [];
      for (const r of rows) uploads.push({ name: r.name, key: r.key, url: await presign(r.key, "PUT", UPLOAD_TTL) });
      return json({ uploads });
    }

    if (body.action === "download") {
      const live = job.status === "delivered" &&
        (!job.results_expires_at || new Date(job.results_expires_at) > new Date());
      if (!live) return json({ error: "These results are no longer available" }, 410);

      const out = [];
      for (const r of (job.results ?? []) as { name: string; key: string; size: number; kind: string }[]) {
        out.push({ name: r.name, size: r.size, kind: r.kind, url: await presign(r.key, "GET", DOWNLOAD_TTL, r.name) });
      }
      let preview = null;
      if (job.preview?.key) {
        preview = { url: await presign(job.preview.key, "GET", DOWNLOAD_TTL), bounds: job.preview.bounds };
      }
      return json({ files: out, preview, expires_at: job.results_expires_at });
    }

    return json({ error: "Unknown action" }, 400);
  } catch (e) {
    console.error(e);
    return json({ error: "Something went wrong on the server" }, 500);
  }
});
