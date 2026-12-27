/* ==========================================================================
   upload.js - sends imagery straight to Cloudflare R2 with signed links,
   several files at a time, with overall progress
   ========================================================================== */

const Uploader = (function () {
    'use strict';

    function putFile(url, file, onProgress) {
        return new Promise((resolve, reject) => {
            const xhr = new XMLHttpRequest();
            xhr.open('PUT', url);
            xhr.setRequestHeader('Content-Type', file.type || 'application/octet-stream');
            xhr.upload.onprogress = (e) => { if (e.lengthComputable) onProgress(e.loaded); };
            xhr.onload = () => (xhr.status >= 200 && xhr.status < 300)
                ? resolve()
                : reject(new Error(file.name + ': upload failed (' + xhr.status + ')'));
            xhr.onerror = () => reject(new Error(file.name + ': network error'));
            xhr.send(file);
        });
    }

    async function withRetry(fn, tries) {
        let last;
        for (let i = 0; i < tries; i++) {
            try { return await fn(); } catch (e) { last = e; await new Promise(r => setTimeout(r, 1500 * (i + 1))); }
        }
        throw last;
    }

    // files: File[]; onProgress(doneBytes, totalBytes, doneFiles); role 'raw' (photos) or 'custom' (admin only)
    async function uploadAll(jobId, files, onProgress, role) {
        const C = PortalConfig;
        const total = files.reduce((a, f) => a + f.size, 0);
        const loaded = new Map();
        let doneFiles = 0;
        const report = () => onProgress([...loaded.values()].reduce((a, b) => a + b, 0), total, doneFiles);

        for (let i = 0; i < files.length; i += C.UPLOAD_SIGN_BATCH) {
            const batch = files.slice(i, i + C.UPLOAD_SIGN_BATCH);
            const signed = await Api.signUploads(jobId, batch.map(f => ({ name: f.name, size: f.size })), role);
            const byName = new Map(signed.uploads.map(u => [u.name, u.url]));

            let next = 0;
            const worker = async () => {
                while (next < batch.length) {
                    const f = batch[next++];
                    await withRetry(() => putFile(byName.get(f.name), f, (b) => { loaded.set(f, b); report(); }), 3);
                    loaded.set(f, f.size);
                    doneFiles++;
                    report();
                }
            };
            await Promise.all(Array.from({ length: Math.min(C.UPLOAD_CONCURRENCY, batch.length) }, worker));
        }
    }

    return { uploadAll };
})();
