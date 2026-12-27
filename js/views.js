/* ==========================================================================
   views.js - the side panel: sign in, job list, new requests, job details
   ========================================================================== */

const Views = (function () {
    'use strict';

    const $ = (id) => document.getElementById(id);
    const esc = U.esc;
    let backFn = null;
    let state = { profile: null, extras: null };

    // ---- Panel plumbing ----
    function panel(title, subtitle, html, back) {
        $('panel-title').textContent = title;
        $('panel-subtitle').textContent = subtitle || '';
        $('panel-body').innerHTML = html;
        backFn = back || null;
        $('panel-back').hidden = !back;
        $('panel').classList.remove('hidden');
    }
    function initPanel() {
        $('panel-back').onclick = () => { if (backFn) backFn(); };
    }
    function msg(el, kind, text) {
        el.innerHTML = text ? '<div class="msg ' + kind + '">' + esc(text) + '</div>' : '';
    }
    async function guard(btn, fn) {
        btn.disabled = true;
        try { await fn(); } finally { btn.disabled = false; }
    }
    // Extra products from your price list (Settings) that customers may tick.
    // Stored on the job as "x:<id>" next to the standard map products.
    async function loadExtras() {
        if (state.extras === null) state.extras = await Api.customerProducts().catch(() => []);
        return state.extras;
    }
    function productLabel(k) {
        if (k.startsWith('x:')) {
            const x = (state.extras || []).find(e => 'x:' + e.id === k);
            return x ? x.label : k.slice(2);
        }
        return (PortalConfig.PRODUCTS.find(p => p[0] === k) || [k, k])[1];
    }
    function productChecks(selected) {
        const sel = selected || ['orthophoto'];
        const box = (k, label) => '<label><input type="checkbox" name="products" value="' + esc(k) + '"' +
            (sel.includes(k) ? ' checked' : '') + '> ' + esc(label) + '</label>';
        const extras = (state.extras || []).map(x => box('x:' + x.id,
            x.label + (x.price != null ? ' (' + U.money(x.price) + (x.unit ? ' ' + x.unit : '') + ')' : '')));
        return '<div class="checks">' + PortalConfig.PRODUCTS.map(([k, label]) => box(k, label)).join('') +
            (extras.length ? '<div class="hint" style="width:100%">Extras</div>' + extras.join('') : '') + '</div>';
    }
    function readProducts(form) {
        const p = [...form.querySelectorAll('input[name=products]:checked')].map(i => i.value);
        return p.length ? p : ['orthophoto'];
    }

    // ---- Sign in / sign up / reset ----
    function signIn(note) {
        PortalMap.clearFocus();
        panel('Welcome', 'Sign in to request a flight or send imagery for processing', `
            <form id="f-signin" class="form">
                <label>Email <input name="email" type="email" autocomplete="email" required></label>
                <label>Password <input name="password" type="password" autocomplete="current-password" required></label>
                <button class="btn wide" type="submit">Sign in</button>
                <div id="m"></div>
                <div class="btn-row">
                    <button type="button" class="link-btn" id="go-signup">Create an account</button>
                    <span class="hint">·</span>
                    <button type="button" class="link-btn" id="go-reset">Forgot your password?</button>
                </div>
            </form>`);
        if (note) msg($('m'), 'info', note);
        $('go-signup').onclick = signUp;
        $('go-reset').onclick = resetPassword;
        $('f-signin').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            guard(f.querySelector('button[type=submit]'), async () => {
                try { await Api.auth.signIn(f.email.value.trim(), f.password.value); }
                catch (err) { msg($('m'), 'error', err.message); }
            });
        };
    }

    function signUp() {
        panel('Create an account', 'You can track your jobs and download results here', `
            <form id="f-signup" class="form">
                <label>Your name <input name="full_name" autocomplete="name" required maxlength="120"></label>
                <div class="row">
                    <label>Company <span class="hint">optional</span><input name="company" autocomplete="organization" maxlength="120"></label>
                    <label>Phone <span class="hint">optional</span><input name="phone" type="tel" autocomplete="tel" maxlength="40"></label>
                </div>
                <label>Email <input name="email" type="email" autocomplete="email" required></label>
                <label>Password <span class="hint">at least 10 characters</span>
                    <input name="password" type="password" autocomplete="new-password" minlength="10" required></label>
                <button class="btn wide" type="submit">Create account</button>
                <div id="m"></div>
            </form>`, signIn);
        $('f-signup').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            guard(f.querySelector('button[type=submit]'), async () => {
                try {
                    const r = await Api.auth.signUp(f.email.value.trim(), f.password.value, {
                        full_name: f.full_name.value.trim(), company: f.company.value.trim(), phone: f.phone.value.trim()
                    });
                    if (!r.session) signIn('Check your email for a link to confirm your account, then sign in.');
                } catch (err) { msg($('m'), 'error', err.message); }
            });
        };
    }

    function resetPassword() {
        panel('Reset your password', '', `
            <form id="f-reset" class="form">
                <label>Email <input name="email" type="email" autocomplete="email" required></label>
                <button class="btn wide" type="submit">Email me a reset link</button>
                <div id="m"></div>
            </form>`, signIn);
        $('f-reset').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            guard(f.querySelector('button'), async () => {
                try { await Api.auth.sendReset(f.email.value.trim()); msg($('m'), 'ok', 'If that address has an account, a reset link is on its way.'); }
                catch (err) { msg($('m'), 'error', err.message); }
            });
        };
    }

    function newPassword() {
        panel('Choose a new password', '', `
            <form id="f-newpw" class="form">
                <label>New password <input name="password" type="password" autocomplete="new-password" minlength="10" required></label>
                <button class="btn wide" type="submit">Save password</button>
                <div id="m"></div>
            </form>`);
        $('f-newpw').onsubmit = (e) => {
            e.preventDefault();
            guard(e.target.querySelector('button'), async () => {
                try { await Api.auth.setPassword(e.target.password.value); U.toast('Password saved'); jobs(); }
                catch (err) { msg($('m'), 'error', err.message); }
            });
        };
    }

    // ---- Account ----
    async function account() {
        const p = await Api.profile();
        panel('Account', p.email, `
            <form id="f-acct" class="form">
                <label>Your name <input name="full_name" value="${esc(p.full_name)}" maxlength="120"></label>
                <div class="row">
                    <label>Company <input name="company" value="${esc(p.company)}" maxlength="120"></label>
                    <label>Phone <input name="phone" type="tel" value="${esc(p.phone)}" maxlength="40"></label>
                </div>
                <button class="btn wide" type="submit">Save</button>
                <div id="m"></div>
            </form>
            <div class="btn-row" style="margin-top:14px">
                <button class="btn secondary" id="signout">Sign out</button>
            </div>`, jobs);
        $('f-acct').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            guard(f.querySelector('button'), async () => {
                try {
                    await Api.saveProfile({ full_name: f.full_name.value.trim(), company: f.company.value.trim(), phone: f.phone.value.trim() });
                    msg($('m'), 'ok', 'Saved');
                } catch (err) { msg($('m'), 'error', err.message); }
            });
        };
        $('signout').onclick = () => Api.auth.signOut();
    }

    // ---- Job list ----
    async function jobs() {
        PortalMap.stopDraw(); PortalMap.clearDrawn(); PortalMap.clearFocus();
        panel('My jobs', '', '<div class="report-loading"><div class="spinner-ring"></div></div>');
        let list;
        try { list = await Api.myJobs(); }
        catch (err) { panel('My jobs', '', '<div class="msg error">' + esc(err.message) + '</div>'); return; }
        PortalMap.showJobs(list, job);
        const cards = list.map(j => `
            <button class="job-card" data-id="${esc(j.id)}">
                <div class="top"><span class="title">${esc(j.title)}</span>${U.badge(j.status)}</div>
                <div class="meta">${j.kind === 'flight' ? 'Flight request' : 'Processing'} · ${U.date(j.created_at)}${j.area_ha ? ' · ' + U.ha(j.area_ha) : ''}</div>
            </button>`).join('');
        panel('My jobs', list.length ? list.length + ' job' + (list.length === 1 ? '' : 's') : '', `
            <div class="btn-row" style="padding-top:10px">
                <button class="btn" id="nj-fly">Request a flight</button>
                <button class="btn secondary" id="nj-proc">Process my imagery</button>
            </div>
            <div class="job-list">${cards || '<div class="empty">No jobs yet. Draw an area to request a flight, or upload imagery you\'ve already flown.</div>'}</div>`);
        $('nj-fly').onclick = newFlight;
        $('nj-proc').onclick = newProcess;
        document.querySelectorAll('.job-card').forEach(b => b.onclick = () => job(b.dataset.id));
    }

    // ---- New flight request ----
    function newFlight() {
        PortalMap.clearFocus();
        panel('Request a flight', 'Step 1 of 2: show us the area', `
            <p style="padding-top:10px">Zoom to the property, then outline the area you want mapped.</p>
            <div class="btn-row">
                <button class="btn" id="d-poly">Draw an outline</button>
                <button class="btn secondary" id="d-rect">Draw a box</button>
            </div>`, () => { PortalMap.stopDraw(); jobs(); });
        const go = (shape) => PortalMap.startDraw(flightForm, shape);
        $('d-poly').onclick = () => go('polygon');
        $('d-rect').onclick = () => go('rectangle');
    }

    async function flightForm(geom) {
        await loadExtras();
        const ha = Quote.areaHa(geom);
        if (ha > PortalConfig.MAX_REQUEST_HA) {
            PortalMap.clearDrawn();
            U.toast('That area is over ' + PortalConfig.MAX_REQUEST_HA + ' ha. Please draw a smaller one or get in touch.', 6000);
            return newFlight();
        }
        panel('Request a flight', 'Step 2 of 2: a few details', `
            <form id="f-fly" class="form">
                <div class="msg info">Area: ${U.ha(ha)}</div>
                <label>Name for this job <input name="title" required maxlength="120" placeholder="e.g. Back field, 123 Main Rd"></label>
                <label>What do you need? ${productChecks()}</label>
                <label>Wanted by <span class="hint">optional</span><input name="wanted_by" type="date"></label>
                <label>Notes <span class="hint">access, gates, livestock, best contact times</span><textarea name="notes" maxlength="4000"></textarea></label>
                <div class="btn-row">
                    <button class="btn" type="submit">Send request</button>
                    <button class="btn secondary" type="button" id="redraw">Redraw area</button>
                </div>
                <div id="m"></div>
            </form>`, () => { PortalMap.clearDrawn(); newFlight(); });
        $('redraw').onclick = () => { PortalMap.clearDrawn(); newFlight(); };
        $('f-fly').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            guard(f.querySelector('button[type=submit]'), async () => {
                try {
                    const id = await Api.createFlightRequest({
                        title: f.title.value.trim(), notes: f.notes.value.trim(), area: geom,
                        area_ha: Math.round(ha * 100) / 100, wanted_by: f.wanted_by.value, products: readProducts(f)
                    });
                    PortalMap.clearDrawn();
                    U.toast('Request sent. You\'ll see the quote here.');
                    job(id);
                } catch (err) { msg($('m'), 'error', err.message); }
            });
        };
    }

    // ---- New processing job ----
    async function newProcess() {
        PortalMap.clearFocus();
        await loadExtras();
        panel('Process my imagery', 'Upload the photos from your flight', `
            <form id="f-proc" class="form">
                <label>Name for this job <input name="title" required maxlength="120" placeholder="e.g. Hay field, June flight"></label>
                <label>What do you need? ${productChecks()}</label>
                <label>Notes <span class="hint">drone model, overlap, anything we should know</span><textarea name="notes" maxlength="4000"></textarea></label>
                ${fileDrop()}
                <button class="btn wide" type="submit">Upload and submit</button>
                <div id="m"></div>
            </form>`, jobs);
        const picker = wireFileDrop();
        $('f-proc').onsubmit = (e) => {
            e.preventDefault();
            const f = e.target;
            const files = picker.files();
            if (!files.length) return msg($('m'), 'error', 'Add your photos first');
            guard(f.querySelector('button[type=submit]'), async () => {
                let id;
                try {
                    id = await Api.createProcessJob({ title: f.title.value.trim(), notes: f.notes.value.trim(), products: readProducts(f) });
                } catch (err) { return msg($('m'), 'error', err.message); }
                await runUpload(id, files, $('m'));
            });
        };
    }

    // id: a prefix, so two file pickers can share a page. custom: any file type.
    function fileDrop(id, custom) {
        id = id || 'file';
        return `
            <input type="file" id="${id}-input" multiple ${custom ? '' : 'accept="' + PortalConfig.ACCEPT + '"'} hidden>
            <div class="file-drop" id="${id}-drop" tabindex="0" role="button">
                ${custom ? 'Drop files here, or click to choose them' : 'Drop your photos here, or click to choose them'}<br>
                <span class="hint">${custom ? 'Any file type, up to 4.9 GB each' : 'JPG, TIFF or DNG, plus any ground control file. Zip files work too.'}</span>
            </div>
            <div class="file-summary" id="${id}-summary"></div>`;
    }

    // Returns { files() } and keeps a de-duplicated list of the chosen files.
    function wireFileDrop(id) {
        id = id || 'file';
        const chosen = new Map();
        const input = $(id + '-input'), drop = $(id + '-drop');
        const add = (list) => {
            let dupes = 0;
            for (const f of list) {
                const k = f.name.replace(/[^A-Za-z0-9._-]+/g, '_');
                if (chosen.has(k)) dupes++;
                chosen.set(k, f);
            }
            const total = [...chosen.values()].reduce((a, f) => a + f.size, 0);
            $(id + '-summary').textContent = chosen.size ? chosen.size + ' files, ' + U.bytes(total) +
                (dupes ? ' (' + dupes + ' with the same name were replaced; rename them if they are different photos)' : '') : '';
        };
        drop.onclick = () => input.click();
        drop.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); input.click(); } };
        input.onchange = () => add(input.files);
        drop.ondragover = (e) => { e.preventDefault(); drop.classList.add('over'); };
        drop.ondragleave = () => drop.classList.remove('over');
        drop.ondrop = (e) => { e.preventDefault(); drop.classList.remove('over'); add(e.dataTransfer.files); };
        return { files: () => [...chosen.values()] };
    }

    async function runUpload(id, files, msgEl) {
        msgEl.innerHTML = '<div class="msg info"><div id="up-text">Starting upload…</div><div class="progress"><div id="up-bar"></div></div><div class="hint">Keep this page open until it finishes.</div></div>';
        const leaveGuard = (e) => { e.preventDefault(); e.returnValue = ''; };
        window.addEventListener('beforeunload', leaveGuard);
        try {
            await Uploader.uploadAll(id, files, (done, total, n) => {
                const pct = total ? Math.round(done / total * 100) : 0;
                const bar = $('up-bar'), txt = $('up-text');
                if (bar) bar.style.width = pct + '%';
                if (txt) txt.textContent = 'Uploading ' + n + ' of ' + files.length + ' files · ' + U.bytes(done) + ' of ' + U.bytes(total) + ' (' + pct + '%)';
            });
            await Api.submitUpload(id);
            U.toast('Upload finished. Your job is in the queue.');
            job(id);
        } catch (err) {
            msg(msgEl, 'error', err.message + '. Your job is saved: open it from My jobs to add the missing files and try again.');
        } finally {
            window.removeEventListener('beforeunload', leaveGuard);
        }
    }

    // ---- Job details ----
    async function job(id, opts) {
        opts = opts || {};
        PortalMap.stopDraw();
        let j, ev;
        try { [j, ev] = await Promise.all([Api.job(id), Api.events(id)]); }
        catch (err) { U.toast(err.message); return; }
        if (!j) { U.toast('That job wasn\'t found'); return jobs(); }
        PortalMap.focusJob(j);

        const rows = [];
        const row = (k, v) => { if (v) rows.push('<tr><th>' + esc(k) + '</th><td>' + v + '</td></tr>'); };
        row('Status', U.badge(j.status, opts.admin));
        row('Type', j.kind === 'flight' ? 'Flight request' : (j.processing === 'none' ? 'Custom work' : 'Processing'));
        row('Area', j.area_ha ? esc(U.ha(j.area_ha)) : '');
        row('Wanted by', esc(U.date(j.wanted_by)));
        if ((j.products || []).some(p => p.startsWith('x:'))) await loadExtras();
        row('Products', esc((j.products || []).map(productLabel).join(', ')));
        row('Photos', j.upload_count ? j.upload_count + ' files, ' + U.bytes(j.upload_bytes) : '');
        row('Flight date', esc(U.date(j.scheduled_for)));
        row('Created', esc(U.date(j.created_at)));
        if (j.notes) row('Notes', esc(j.notes).replace(/\n/g, '<br>'));

        let action = '';
        if (j.status === 'quoted') {
            action = `<div class="report-section"><h4>Quote</h4>
                <div class="big-val">${esc(U.money(j.quote_amount))}</div>
                ${j.quote_note ? '<p>' + esc(j.quote_note).replace(/\n/g, '<br>') + '</p>' : ''}
                ${opts.admin ? '' : `<div class="btn-row"><button class="btn" id="q-yes">Accept quote</button><button class="btn secondary" id="q-no">Decline</button></div>`}</div>`;
        } else if (j.quote_amount != null) {
            row('Quote', esc(U.money(j.quote_amount)));
        }
        const customOnly = j.processing === 'none';
        if (j.status === 'uploading' && customOnly) {
            action = opts.admin ? '' : '<div class="msg info">We\'re preparing the files for this job.</div>';
        } else if (j.status === 'uploading') {
            action = `<div class="report-section"><h4>Upload photos</h4>
                <form id="f-more" class="form">${fileDrop()}
                <div class="btn-row"><button class="btn" type="submit">Upload</button>
                ${j.upload_count ? '<button class="btn secondary" type="button" id="submit-now">Submit what\'s uploaded</button>' : ''}</div>
                <div id="m"></div></form></div>`;
        }
        if (['processing', 'downloading', 'publishing', 'submitted', 'approved', 'awaiting_approval', 'republish'].includes(j.status)) {
            const pct = j.status === 'processing' && j.progress != null ? j.progress : null;
            action = `<div class="report-section"><h4>Progress</h4>
                <div>${esc(j.stage_note || U.STATUS[j.status][0])}</div>
                ${pct != null ? '<div class="progress"><div style="width:' + pct + '%"></div></div>' : ''}</div>`;
        }
        let bill = '';
        if (j.billing === 'due' || j.billing === 'paid') {
            let foot = '';
            if (j.billing === 'paid') {
                foot = '<div class="msg ok">Paid ' + esc(U.date(j.paid_at)) + (j.paid_method ? ' (' + esc(j.paid_method) + ')' : '') + '. Thank you.</div>';
            } else if (!opts.admin && j.status === 'awaiting_payment') {
                foot = (opts.paid ? '<div class="msg ok">Thanks! Your payment is going through. Your downloads open here as soon as it\'s confirmed, usually within a minute (a few business days for a bank payment).</div>' : '') +
                    '<div class="btn-row"><button class="btn" id="pay">Pay ' + esc(U.money(j.bill_amount)) + '</button>' +
                    (opts.paid ? '<button class="btn secondary" id="pay-refresh">Check again</button>' : '') + '</div>' +
                    '<div class="hint">Card or bank payment through Stripe. To pay another way, reply to your email from us.</div><div id="pm"></div>';
            }
            bill = '<div class="report-section"><h4>' + (j.billing === 'paid' ? 'Receipt' : 'Bill') + '</h4>' +
                U.billTable(j) + (j.bill_note ? '<p>' + esc(j.bill_note).replace(/\n/g, '<br>') + '</p>' : '') + foot + '</div>';
        } else if (j.billing === 'free' && opts.admin) {
            row('Bill', 'No charge');
        }
        if (j.status === 'awaiting_payment' && !opts.admin) {
            action = '<div class="msg info">Your results are ready. They\'ll be here to download as soon as the bill below is paid.</div>';
        }
        if (j.status === 'delivered') {
            action = `<div class="report-section"><h4>Results</h4>
                <p>Available until <strong>${esc(U.date(j.results_expires_at))}</strong>. Download anything you want to keep before then.</p>
                <div id="dl" class="download-list"><div class="report-loading"><div class="spinner-ring"></div></div></div></div>`;
        }
        if (j.status === 'expired') {
            action = '<div class="msg info">These results have expired. Get in touch if you need them again.</div>';
        }
        if (['failed', 'rejected'].includes(j.status) && !opts.admin) {
            action = '<div class="msg error">Something needs a closer look on this job. We\'ll be in touch.</div>';
        }
        const canCancel = !opts.admin && !customOnly && ['requested', 'quoted', 'uploading', 'submitted'].includes(j.status);

        const evHtml = ev.length ? '<div class="report-section"><h4>History</h4><ul class="events">' +
            ev.map(e => '<li><time>' + esc(U.dateTime(e.at)) + '</time>' + esc(e.message) + '</li>').join('') + '</ul></div>' : '';

        panel(j.title, j.kind === 'flight' ? 'Flight request' : 'Processing job',
            '<div class="report-section"><table class="report-table kv">' + rows.join('') + '</table></div>' +
            action + bill + (opts.adminHtml || '') + evHtml +
            (canCancel ? '<div class="btn-row" style="margin-top:12px"><button class="btn secondary" id="cancel">Cancel this job</button></div>' : ''),
            opts.back || jobs);

        // wire actions
        if ($('q-yes')) {
            $('q-yes').onclick = () => guard($('q-yes'), async () => { await Api.respondToQuote(j.id, true); U.toast('Thanks! We\'ll be in touch to book the flight.'); job(j.id); });
            $('q-no').onclick = () => guard($('q-no'), async () => { if (confirm('Decline this quote?')) { await Api.respondToQuote(j.id, false); job(j.id); } });
        }
        if ($('f-more')) {
            const picker = wireFileDrop();
            $('f-more').onsubmit = (e) => {
                e.preventDefault();
                const files = picker.files();
                if (!files.length) return msg($('m'), 'error', 'Add your photos first');
                guard(e.target.querySelector('button[type=submit]'), () => runUpload(j.id, files, $('m')));
            };
            if ($('submit-now')) $('submit-now').onclick = () => guard($('submit-now'), async () => {
                try { await Api.submitUpload(j.id); job(j.id, opts); } catch (err) { msg($('m'), 'error', err.message); }
            });
        }
        if ($('cancel')) $('cancel').onclick = () => {
            if (!confirm('Cancel this job?')) return;
            guard($('cancel'), async () => { try { await Api.cancelJob(j.id); job(j.id); } catch (err) { U.toast(err.message); } });
        };
        if ($('dl')) loadDownloads(j);
        if ($('pay')) $('pay').onclick = () => guard($('pay'), async () => {
            try {
                const r = await Api.payLink(j.id);
                location.href = r.url;              // Stripe's own checkout page
            } catch (err) { msg($('pm'), 'error', err.message); }
        });
        if ($('pay-refresh')) $('pay-refresh').onclick = () => job(j.id, opts);
        if (opts.after) opts.after(j);
    }

    async function loadDownloads(j) {
        try {
            const d = await Api.downloads(j.id);
            $('dl').innerHTML = d.files.map(f =>
                '<a href="' + esc(f.url) + '" rel="noopener"><span>' + esc(f.name) + '</span><span class="size">' + esc(U.bytes(f.size)) + '</span></a>'
            ).join('') + (d.preview ? '<button class="btn secondary" id="pv">Show on the map</button>' : '') +
                '<div class="hint">Download links work for one hour. Come back to this page for fresh ones.</div>';
            if (d.preview) {
                const show = () => PortalMap.showPreview(d.preview.url, d.preview.bounds);
                $('pv').onclick = show;
                show();
            }
        } catch (err) {
            $('dl').innerHTML = '<div class="msg error">' + esc(err.message) + '</div>';
        }
    }

    return {
        initPanel, panel, msg, guard, fileDrop, wireFileDrop, signIn, newPassword, account, jobs, job, newFlight, newProcess,
        set profile(p) { state.profile = p; }, get profile() { return state.profile; }
    };
})();
