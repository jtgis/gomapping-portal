/* ==========================================================================
   admin.js - your side: all jobs, quoting, scheduling, the approval step,
   itemized bills and payments, custom files, expiry dates, putting results
   back up, your price list, and settings
   ========================================================================== */

const Admin = (function () {
    'use strict';

    const $ = (id) => document.getElementById(id);
    const esc = U.esc;
    let filter = 'needs';
    let settingsCache = null;

    const FILTERS = {
        needs:  ['Needs you', ['requested', 'accepted', 'awaiting_approval', 'failed']],
        unpaid: ['Unpaid', ['awaiting_payment']],
        active: ['In progress', ['quoted', 'scheduled', 'uploading', 'submitted', 'downloading', 'processing', 'approved', 'publishing', 'republish']],
        done:   ['Delivered', ['delivered', 'flown']],
        all:    ['All', null]
    };

    async function settings() {
        if (!settingsCache) settingsCache = await Api.admin.settings();
        return settingsCache;
    }

    // ---- Job list ----
    async function list() {
        PortalMap.stopDraw(); PortalMap.clearDrawn(); PortalMap.clearFocus();
        Views.panel('Admin', '', '<div class="report-loading"><div class="spinner-ring"></div></div>');
        let rows;
        try { rows = await Api.admin.jobs(); }
        catch (err) { Views.panel('Admin', '', '<div class="msg error">' + esc(err.message) + '</div>'); return; }
        const f = FILTERS[filter][1];
        const shown = f ? rows.filter(r => f.includes(r.status)) : rows;
        const chips = Object.entries(FILTERS).map(([k, [label, st]]) => {
            const n = st ? rows.filter(r => st.includes(r.status)).length : rows.length;
            return '<button class="chip' + (k === filter ? ' active' : '') + '" data-f="' + k + '">' + esc(label) + ' ' + n + '</button>';
        }).join('');
        const cards = shown.map(r => `
            <button class="job-card" data-id="${esc(r.id)}">
                <div class="top"><span class="title">${esc(r.title)}</span>${U.badge(r.status, true)}</div>
                <div class="meta">${esc(r.customer_name || r.customer_email)}${r.customer_company ? ' · ' + esc(r.customer_company) : ''} · ${r.kind === 'flight' ? 'Flight' : (r.processing === 'none' ? 'Custom' : 'Processing')}${r.bill_amount != null ? ' · ' + esc(U.money(r.bill_amount)) + (r.billing === 'paid' ? ' paid' : '') : ''} · ${esc(U.date(r.created_at))}</div>
            </button>`).join('');
        Views.panel('Admin', rows.length + ' jobs', `
            <div class="filter-row">${chips}</div>
            <div class="job-list">${cards || '<div class="empty">Nothing here.</div>'}</div>
            <div class="btn-row" style="margin-top:12px">
                <button class="btn secondary" id="a-new">New job for a customer</button>
                <button class="btn secondary" id="a-settings">Settings and price list</button>
            </div>`);
        document.querySelectorAll('.chip').forEach(c => c.onclick = () => { filter = c.dataset.f; list(); });
        document.querySelectorAll('.job-card').forEach(b => b.onclick = () => job(b.dataset.id));
        $('a-settings').onclick = settingsView;
        $('a-new').onclick = newJobForm;
    }

    // ---- A job you start yourself (custom work, or photos you upload for them) ----
    function newJobForm() {
        PortalMap.clearFocus();
        Views.panel('New job for a customer', 'They need an account first', `
            <form id="a-nj" class="form">
                <label>Customer's email <input name="email" type="email" required></label>
                <label>Name for this job <input name="title" required maxlength="120"></label>
                <label>What's in it?
                    <select name="processing">
                        <option value="none">Only files I add myself (no OpenDroneMap run)</option>
                        <option value="odm">Drone photos I'll upload for them to process</option>
                    </select></label>
                <label>Notes <span class="hint">the customer sees these</span><textarea name="notes" maxlength="4000"></textarea></label>
                <button class="btn wide" type="submit">Create job</button>
                <div id="m"></div>
            </form>`, list);
        $('a-nj').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            Views.guard(f.querySelector('button'), async () => {
                try {
                    const id = await Api.admin.createJob(f.email.value.trim(), f.title.value.trim(), f.notes.value.trim(), f.processing.value);
                    U.toast('Job created. Add your files to it.');
                    job(id);
                } catch (err) { Views.msg($('m'), 'error', err.message); }
            });
        };
    }

    // ---- Bill editor: lines from your price list or typed in, with tax and total ----
    function billEditor(el, lines, s) {
        const priceList = s.price_list || [];
        const rate = Number(s.tax_rate) || 0;
        let rows = lines.map(l => Object.assign({ qty: 1 }, l));
        const draw = () => {
            const opts = priceList.map((p, i) => '<option value="' + i + '">' + esc(p.label) + ' (' + esc(U.money(p.price)) + ')</option>').join('');
            el.innerHTML = `<table class="report-table bill-edit"><thead><tr><th>Item</th><th>Qty</th><th>Price</th><th class="num">Amount</th><th></th></tr></thead><tbody>
                ${rows.map((r, i) => `<tr data-i="${i}">
                    <td><input data-k="description" maxlength="200" value="${esc(r.description || '')}" placeholder="Description"></td>
                    <td><input data-k="qty" type="number" min="0.001" step="any" value="${esc(r.qty)}"></td>
                    <td><input data-k="unit_price" type="number" min="0" step="0.01" value="${esc(r.unit_price ?? '')}"></td>
                    <td class="num" data-amt></td>
                    <td><button type="button" class="link-btn" data-del title="Remove line">Remove</button></td></tr>`).join('')}
                </tbody></table>
                <div class="btn-row">
                    <button type="button" class="btn secondary" data-add>Add a line</button>
                    ${opts ? '<select data-pick><option value="">Add from your price list…</option>' + opts + '</select>' : ''}
                </div>
                <div class="bill-totals" data-totals></div>`;
            el.querySelectorAll('tr[data-i] input').forEach(inp => inp.oninput = () => {
                const r = rows[Number(inp.closest('tr').dataset.i)];
                r[inp.dataset.k] = inp.dataset.k === 'description' ? inp.value : (inp.value === '' ? null : Number(inp.value));
                totals();
            });
            el.querySelectorAll('[data-del]').forEach(b => b.onclick = () => { rows.splice(Number(b.closest('tr').dataset.i), 1); draw(); });
            el.querySelector('[data-add]').onclick = () => { rows.push({ description: '', qty: 1, unit_price: null }); draw(); };
            const pick = el.querySelector('[data-pick]');
            if (pick) pick.onchange = () => {
                const p = priceList[Number(pick.value)];
                if (p) rows.push({ description: p.label, qty: 1, unit_price: Number(p.price), product_id: p.id });
                draw();
            };
            totals();
        };
        const amount = (r) => U.cents(U.cents(r.qty) * U.cents(r.unit_price));
        const totals = () => {
            el.querySelectorAll('tr[data-i]').forEach(tr => {
                tr.querySelector('[data-amt]').textContent = U.money(amount(rows[Number(tr.dataset.i)]));
            });
            const sub = U.cents(rows.reduce((a, r) => a + amount(r), 0));
            const tax = U.cents(sub * rate / 100);
            el.querySelector('[data-totals]').innerHTML = (rate ? 'Subtotal ' + esc(U.money(sub)) + ' · ' + esc(s.tax_label || 'Tax') + ' ' + rate + '% ' + esc(U.money(tax)) + ' · ' : '') +
                '<strong>Total ' + esc(U.money(sub + tax)) + '</strong>' + (rate ? '' : ' <span class="hint">(no tax set in Settings)</span>');
        };
        draw();
        return {
            items: () => rows.filter(r => (r.description || '').trim() || r.unit_price)
                .map(r => ({ description: (r.description || '').trim(), qty: r.qty, unit_price: r.unit_price, product_id: r.product_id || null }))
        };
    }

    // What to start a bill with: the accepted quote, plus any extras the customer ticked.
    function startingLines(j, s) {
        const lines = [];
        if (j.quote_amount != null) lines.push({ description: 'Drone flight and mapping (as quoted)', qty: 1, unit_price: Number(j.quote_amount) });
        (j.products || []).filter(p => p.startsWith('x:')).forEach(p => {
            const item = (s.price_list || []).find(x => 'x:' + x.id === p);
            if (item) lines.push({ description: item.label, qty: 1, unit_price: Number(item.price), product_id: item.id });
        });
        if (!lines.length) lines.push({ description: j.processing === 'none' ? 'Custom mapping work' : 'Processing', qty: 1, unit_price: null });
        return lines;
    }

    // Files you add yourself: they go to the NAS and are published with the results.
    async function customFiles(j) {
        const box = $('a-custom');
        if (!box) return;
        let files = [];
        try { files = await Api.admin.customFiles(j.id); } catch (err) { box.innerHTML = '<div class="msg error">' + esc(err.message) + '</div>'; return; }
        const after = ['delivered', 'expired'].includes(j.status);
        box.innerHTML = `<h4>Custom results</h4>
            <p class="hint">Add finished files of your own (maps, PDFs, edited rasters, anything). They're moved to the NAS and published with the
            rest of the results${after ? '. These results are already up, so press Put back up afterwards to include new files' : ''}.
            Put each one on the bill too if you're charging for it.</p>
            ${files.length ? '<div class="download-list">' + files.map(f => `<div class="file-row"><span>${esc(f.name)}</span><span class="size">${esc(U.bytes(f.size))}</span>
                <button type="button" class="link-btn" data-key="${esc(f.key)}">Remove</button></div>`).join('') + '</div>' : ''}
            <form id="a-cf" class="form">${Views.fileDrop('cf', true)}
                <button class="btn secondary" type="submit">Upload custom files</button><div id="cfm"></div></form>`;
        box.querySelectorAll('[data-key]').forEach(b => b.onclick = () => Views.guard(b, async () => {
            try { await Api.admin.deleteCustom(j.id, b.dataset.key); customFiles(j); } catch (err) { Views.msg($('cfm'), 'error', err.message); }
        }));
        const picker = Views.wireFileDrop('cf');
        $('a-cf').onsubmit = (e) => {
            e.preventDefault();
            const chosen = picker.files();
            if (!chosen.length) return Views.msg($('cfm'), 'error', 'Choose some files first');
            Views.guard(e.target.querySelector('button[type=submit]'), async () => {
                try {
                    await Uploader.uploadAll(j.id, chosen, (done, total) => {
                        $('cfm').innerHTML = '<div class="msg info">Uploading ' + esc(U.bytes(done)) + ' of ' + esc(U.bytes(total)) + '</div>';
                    }, 'custom');
                    U.toast('Custom files uploaded');
                    customFiles(j);
                } catch (err) { Views.msg($('cfm'), 'error', err.message); }
            });
        };
    }

    // ---- One job, with your controls ----
    async function job(id) {
        let extra = null, s = null;
        try { [extra, s] = await Promise.all([Api.admin.extra(id), settings()]); }
        catch (err) { return U.toast(err.message); }
        const contact = extra ? `<div class="report-section"><h4>Customer</h4><table class="report-table kv">
            <tr><th>Name</th><td>${esc(extra.customer_name)}</td></tr>
            ${extra.customer_company ? '<tr><th>Company</th><td>' + esc(extra.customer_company) + '</td></tr>' : ''}
            <tr><th>Email</th><td><a href="mailto:${esc(extra.customer_email)}">${esc(extra.customer_email)}</a></td></tr>
            ${extra.customer_phone ? '<tr><th>Phone</th><td><a href="tel:' + esc(extra.customer_phone) + '">' + esc(extra.customer_phone) + '</a></td></tr>' : ''}
            ${extra.nas_path ? '<tr><th>NAS</th><td><code>' + esc(extra.nas_path) + '</code></td></tr>' : ''}
            </table></div>` : '';

        Views.job(id, {
            admin: true,
            back: list,
            adminHtml: contact + '<div class="report-section"><h4>Your actions</h4><div id="admin-actions"></div><div id="am"></div></div>',
            after: (j) => renderActions(j, extra, s)
        });
    }

    function renderActions(j, extra, s) {
        const box = $('admin-actions');
        const m = $('am');
        const days = s.default_expiry_days;
        const parts = [];
        const st = j.status;

        if (j.kind === 'flight' && ['requested', 'quoted'].includes(st)) {
            parts.push(`<form id="a-quote" class="form">
                <div class="row">
                    <label>Quote (CAD) <input name="amount" type="number" min="0" step="5" required value="${j.quote_amount ?? ''}"></label>
                    <label>&nbsp;<button type="button" class="btn secondary" id="a-suggest">Suggest a price</button></label>
                </div>
                <div id="a-breakdown" class="hint"></div>
                <label>Note to the customer <textarea name="note" maxlength="2000">${esc(j.quote_note || '')}</textarea></label>
                <button class="btn" type="submit">${st === 'quoted' ? 'Send updated quote' : 'Send quote'}</button>
            </form>`);
        }
        if (j.kind === 'flight' && ['accepted', 'scheduled'].includes(st)) {
            parts.push(`<form id="a-sched" class="form">
                <label>Flight date <input name="d" type="date" value="${esc(j.scheduled_for || '')}"></label>
                <div class="btn-row">
                    <button class="btn secondary" type="submit">Save flight date</button>
                    <button class="btn" type="button" id="a-flown">Flown: start a processing job</button>
                </div></form>`);
        }
        if (j.kind === 'flight' && st === 'flown' && j.linked_job_id) {
            parts.push('<button class="btn secondary" id="a-linked">Open the processing job</button>');
        }
        if (j.kind === 'process' && j.processing === 'none' && st === 'uploading') {
            parts.push('<p>Add your files under Custom results below, then send the job for your final check.</p>' +
                '<button class="btn" id="a-ready">Files are all added</button>');
        }
        if (j.kind === 'process' && j.processing !== 'none' && ['uploading', 'submitted'].includes(st)) {
            parts.push(`<form id="a-odm" class="form">
                <label>OpenDroneMap options for this job <span class="hint">JSON, e.g. {"dsm": true, "orthophoto-resolution": 2}</span>
                <textarea name="o" spellcheck="false">${esc(JSON.stringify(extra?.odm_options || {}, null, 1))}</textarea></label>
                <button class="btn secondary" type="submit">Save options</button></form>`);
        }
        if (st === 'awaiting_approval') {
            parts.push(`<form id="a-approve" class="form">
                <p>${j.processing === 'none' ? 'Your files are' : 'Processing is done and'} copied to the NAS. Check the results there, then bill the customer or let it go free.
                Results upload once the bill is paid.</p>
                <label>Keep results online for (days) <span class="hint">counted from when they go up</span>
                    <input name="days" type="number" min="1" max="3650" value="${days}" required></label>
                <label class="check"><input type="checkbox" name="free"> Free job: no bill, upload right away</label>
                <div id="a-bill-wrap"><div id="a-bill"></div>
                    <label>Note on the bill <span class="hint">optional, the customer sees it</span><textarea name="note" maxlength="2000"></textarea></label></div>
                <div class="btn-row">
                    <button class="btn" type="submit" id="a-approve-btn">Approve and send the bill</button>
                    <button class="btn danger" type="button" id="a-reject">Reject</button>
                </div></form>`);
        }
        if (st === 'awaiting_payment') {
            parts.push(`<p>The customer can pay ${esc(U.money(j.bill_amount))} by card or bank in the portal. If they pay you another way, mark it paid here.</p>
                <form id="a-paid" class="form"><div class="row">
                    <label>Paid by <select name="method"><option>e-Transfer</option><option>Cash</option><option>Cheque</option><option>Card in person</option><option>Other</option></select></label>
                    <label>Note <span class="hint">optional</span><input name="note" maxlength="200"></label></div>
                    <div class="btn-row"><button class="btn" type="submit">Mark paid and upload</button>
                    <button class="btn secondary" type="button" id="a-rebill-open">Change the bill</button>
                    <button class="btn secondary" type="button" id="a-free">Make it free</button></div></form>
                <form id="a-rebill" class="form" hidden><div id="a-bill2"></div>
                    <label>Note on the bill <textarea name="note" maxlength="2000">${esc(j.bill_note || '')}</textarea></label>
                    <button class="btn" type="submit">Save the new bill</button></form>`);
        }
        if (st === 'delivered') {
            const cur = j.results_expires_at ? new Date(j.results_expires_at).toISOString().slice(0, 10) : '';
            parts.push(`<form id="a-expiry" class="form">
                <label>Results online until <input name="d" type="date" value="${cur}" required></label>
                <div class="btn-row">
                    <button class="btn secondary" type="submit">Change date</button>
                    <button class="btn danger" type="button" id="a-expire-now">Take down now</button>
                </div></form>`);
        }
        if (['delivered', 'expired', 'rejected'].includes(st)) {
            parts.push(`<form id="a-repub" class="form">
                <label>Put results back up from the NAS for (days) <input name="days" type="number" min="1" max="3650" value="${days}" required></label>
                <button class="btn secondary" type="submit">Put back up</button></form>`);
        }
        if (st === 'failed') {
            const pubFail = (extra?.error || '').startsWith('Upload of results failed');
            parts.push('<p class="hint">' + esc(extra?.error || '') + '</p><button class="btn" id="a-retry" data-to="' +
                (pubFail ? 'approved' : 'submitted') + '">' + (pubFail ? 'Retry the upload' : 'Retry processing') + '</button>');
        }
        if (j.kind === 'process' && !['cancelled', 'publishing', 'failed'].includes(st)) {
            parts.push('<div id="a-custom" class="report-section"></div>');
        }
        if (!['cancelled', 'delivered', 'expired'].includes(st)) {
            parts.push('<div class="btn-row"><button class="btn secondary" id="a-cancel">Cancel job</button></div>');
        }
        box.innerHTML = parts.join('') || '<div class="hint">Nothing to do on this job right now.</div>';
        customFiles(j);
        let editor = null, editor2 = null;
        if ($('a-bill')) {
            editor = billEditor($('a-bill'), startingLines(j, s), s);
            const f = $('a-approve');
            f.free.onchange = () => {
                $('a-bill-wrap').hidden = f.free.checked;
                $('a-approve-btn').textContent = f.free.checked ? 'Approve and upload' : 'Approve and send the bill';
            };
        }

        const done = (text) => { settingsCache = null; U.toast(text); job(j.id); };
        const fail = (err) => Views.msg(m, 'error', err.message);
        const on = (id, ev, fn) => { const el = $(id); if (el) el[ev] = (e) => { if (e) e.preventDefault(); fn(e); }; };

        on('a-quote', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            const f = e.target;
            try { await Api.admin.sendQuote(j.id, Number(f.amount.value), f.note.value.trim()); done('Quote sent'); } catch (err) { fail(err); }
        }));
        on('a-suggest', 'onclick', () => Views.guard($('a-suggest'), async () => {
            try {
                const q = await Quote.estimate(j.area, s);
                $('a-quote').amount.value = q.total;
                $('a-breakdown').innerHTML = q.parts.map(p => esc(p.label) + ': ' + esc(U.money(p.amount))).join('<br>') +
                    (q.notes.length ? '<br>' + q.notes.map(esc).join('<br>') : '');
            } catch (err) { fail(err); }
        }));
        on('a-sched', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            try { await Api.admin.setSchedule(j.id, e.target.d.value); done('Flight date saved'); } catch (err) { fail(err); }
        }));
        on('a-flown', 'onclick', () => Views.guard($('a-flown'), async () => {
            try { const id = await Api.admin.createProcessJob(j.id); U.toast('Processing job created. Upload your photos to it.'); job(id); } catch (err) { fail(err); }
        }));
        on('a-linked', 'onclick', () => job(j.linked_job_id));
        on('a-odm', 'onsubmit', (e) => Views.guard(e.target.querySelector('button'), async () => {
            let o;
            try { o = JSON.parse(e.target.o.value || '{}'); } catch (err) { return Views.msg(m, 'error', 'That isn\'t valid JSON'); }
            try { await Api.admin.setOdmOptions(j.id, o); Views.msg(m, 'ok', 'Saved'); } catch (err) { fail(err); }
        }));
        on('a-approve', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            const f = e.target;
            const free = f.free.checked;
            const items = free ? [] : editor.items();
            if (!free && !items.length) return fail(new Error('Add a line to the bill, or tick Free job'));
            try {
                await Api.admin.approve(j.id, Number(f.days.value), items, free, f.note.value.trim());
                done(free ? 'Approved. The watcher will upload the results.' : 'Bill sent. Results upload once it is paid.');
            } catch (err) { fail(err); }
        }));
        on('a-ready', 'onclick', () => Views.guard($('a-ready'), async () => {
            try { await Api.submitUpload(j.id); done('Sent for your final check'); } catch (err) { fail(err); }
        }));
        on('a-paid', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            try { await Api.admin.markPaid(j.id, e.target.method.value, e.target.note.value.trim()); done('Marked paid. The watcher will upload the results.'); } catch (err) { fail(err); }
        }));
        on('a-rebill-open', 'onclick', () => {
            $('a-rebill').hidden = false;
            editor2 = billEditor($('a-bill2'), j.bill_items || [], s);
        });
        on('a-rebill', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            const items = editor2.items();
            if (!items.length) return fail(new Error('A bill needs at least one line. Use Make it free instead.'));
            try { await Api.admin.changeBill(j.id, items, e.target.note.value.trim()); done('Bill updated'); } catch (err) { fail(err); }
        }));
        on('a-free', 'onclick', () => {
            if (!confirm('Drop the bill and upload the results for free?')) return;
            Views.guard($('a-free'), async () => {
                try { await Api.admin.makeFree(j.id); done('No charge. The watcher will upload the results.'); } catch (err) { fail(err); }
            });
        });
        on('a-reject', 'onclick', () => {
            const why = prompt('Why are you rejecting these results? (The customer sees "needs attention", not this note.)');
            if (why === null) return;
            Views.guard($('a-reject'), async () => {
                try { await Api.admin.setStatus(j.id, 'rejected', 'Rejected: ' + why); done('Rejected'); } catch (err) { fail(err); }
            });
        });
        on('a-expiry', 'onsubmit', (e) => Views.guard(e.target.querySelector('button[type=submit]'), async () => {
            // end of the chosen day, Atlantic time
            const iso = new Date(e.target.d.value + 'T23:59:00-04:00').toISOString();
            try { await Api.admin.setExpiry(j.id, iso); done('Expiry date changed'); } catch (err) { fail(err); }
        }));
        on('a-expire-now', 'onclick', () => {
            if (!confirm('Take these results down now? The watcher deletes them from the web on its next check. The NAS copy stays.')) return;
            Views.guard($('a-expire-now'), async () => {
                try { await Api.admin.setExpiry(j.id, new Date().toISOString()); done('Results will come down on the next check'); } catch (err) { fail(err); }
            });
        });
        on('a-repub', 'onsubmit', (e) => Views.guard(e.target.querySelector('button'), async () => {
            try { await Api.admin.republish(j.id, Number(e.target.days.value)); done('Queued to go back up'); } catch (err) { fail(err); }
        }));
        on('a-retry', 'onclick', () => Views.guard($('a-retry'), async () => {
            try { await Api.admin.setStatus(j.id, $('a-retry').dataset.to, 'Retry requested'); done('Back in the queue'); } catch (err) { fail(err); }
        }));
        on('a-cancel', 'onclick', () => {
            if (!confirm('Cancel this job?')) return;
            Views.guard($('a-cancel'), async () => {
                try { await Api.admin.setStatus(j.id, 'cancelled', 'Cancelled by admin'); done('Cancelled'); } catch (err) { fail(err); }
            });
        });
    }

    // ---- Settings ----
    async function settingsView() {
        settingsCache = null;
        const s = await settings();
        const num = (name, label, step, hint) =>
            `<label>${esc(label)}${hint ? ' <span class="hint">' + esc(hint) + '</span>' : ''}<input name="${name}" type="number" step="${step}" value="${s[name] ?? ''}"></label>`;
        Views.panel('Settings', 'Only you can see these', `
            <form id="a-set" class="form">
                <div class="row">${num('default_expiry_days', 'Results online (days)', 1)}${num('max_upload_gb', 'Max upload per job (GB)', 1)}</div>
                <h4 style="margin-top:8px">Home base, for travel in quotes</h4>
                <div class="row">${num('home_lat', 'Latitude', 'any')}${num('home_lon', 'Longitude', 'any')}</div>
                <button type="button" class="btn secondary" id="pick-home">Pick on the map</button>
                <h4 style="margin-top:8px">Quote rates (CAD)</h4>
                <div class="row">${num('quote_base_fee', 'Base fee', 1)}${num('quote_free_km', 'Free km', 1, 'one way')}</div>
                <div class="row">${num('quote_per_ha', 'Per hectare', 0.5)}${num('quote_min_ha', 'Minimum ha', 0.5)}</div>
                <div class="row">${num('quote_per_km', 'Per km driven', 0.05)}${num('quote_road_per_100m', 'Per 100 m from road', 1)}</div>
                <h4 style="margin-top:8px">Tax on bills</h4>
                <div class="row">${num('tax_rate', 'Tax rate (%)', 0.01, '0 until you register; NB HST is 15')}
                    <label>Tax name <input name="tax_label" maxlength="20" value="${esc(s.tax_label || 'HST')}"></label></div>
                <h4 style="margin-top:8px">Price list and extra products</h4>
                <p class="hint">Use these for quick lines on bills. Tick "Customers see it" to let customers ask for it when they make a request.</p>
                <div id="pl"></div>
                <button type="button" class="btn secondary" id="pl-add">Add a product</button>
                <button class="btn wide" type="submit">Save settings</button>
                <div id="m"></div>
            </form>`, list);
        $('pick-home').onclick = () => {
            U.toast('Click your home base on the map');
            PortalMap.map.once('click', (e) => {
                const f = $('a-set');
                f.home_lat.value = e.latlng.lat.toFixed(6);
                f.home_lon.value = e.latlng.lng.toFixed(6);
            });
        };
        const items = (s.price_list || []).map(x => Object.assign({}, x));
        const drawList = () => {
            $('pl').innerHTML = items.length ? '<table class="report-table bill-edit"><thead><tr><th>Product</th><th>Price</th><th>Unit</th><th>Customers see it</th><th></th></tr></thead><tbody>' +
                items.map((x, i) => `<tr data-i="${i}">
                    <td><input data-k="label" maxlength="120" value="${esc(x.label || '')}" placeholder="e.g. Printed map, 24x36"></td>
                    <td><input data-k="price" type="number" min="0" step="0.01" value="${esc(x.price ?? '')}"></td>
                    <td><input data-k="unit" maxlength="20" value="${esc(x.unit || '')}" placeholder="each"></td>
                    <td><input data-k="customer" type="checkbox"${x.customer ? ' checked' : ''}></td>
                    <td><button type="button" class="link-btn" data-del>Remove</button></td></tr>`).join('') + '</tbody></table>'
                : '<div class="hint">No products yet.</div>';
            $('pl').querySelectorAll('input').forEach(inp => inp.oninput = inp.onchange = () => {
                const x = items[Number(inp.closest('tr').dataset.i)];
                const k = inp.dataset.k;
                x[k] = k === 'customer' ? inp.checked : (k === 'price' ? (inp.value === '' ? null : Number(inp.value)) : inp.value);
            });
            $('pl').querySelectorAll('[data-del]').forEach(b => b.onclick = () => { items.splice(Number(b.closest('tr').dataset.i), 1); drawList(); });
        };
        drawList();
        $('pl-add').onclick = () => { items.push({ label: '', price: null, unit: 'each', customer: false }); drawList(); };
        $('a-set').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            const val = (n) => f[n].value === '' ? null : Number(f[n].value);
            const out = {};
            ['default_expiry_days', 'max_upload_gb', 'home_lat', 'home_lon', 'quote_base_fee', 'quote_free_km',
                'quote_per_ha', 'quote_min_ha', 'quote_per_km', 'quote_road_per_100m', 'tax_rate'].forEach(n => { out[n] = val(n); });
            out.tax_rate = out.tax_rate || 0;
            out.tax_label = f.tax_label.value.trim() || 'Tax';
            const bad = items.find(x => !(x.label || '').trim() || x.price == null || x.price < 0);
            if (bad) return Views.msg($('m'), 'error', 'Each product needs a name and a price (0 or more)');
            // Keep each product's id once it has one, so jobs that asked for it still match.
            out.price_list = items.map(x => ({
                id: x.id || ((x.label.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 30) || 'item') + '-' + Math.random().toString(36).slice(2, 6)),
                label: x.label.trim(), price: Number(x.price), unit: (x.unit || '').trim(), customer: !!x.customer
            }));
            Views.guard(f.querySelector('button[type=submit]'), async () => {
                try { await Api.admin.saveSettings(out); settingsCache = null; Views.msg($('m'), 'ok', 'Saved'); }
                catch (err) { Views.msg($('m'), 'error', err.message); }
            });
        };
    }

    return { list, job, settingsView };
})();
