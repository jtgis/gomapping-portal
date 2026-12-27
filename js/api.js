/* ==========================================================================
   api.js - everything that talks to Supabase
   ========================================================================== */

const Api = (function () {
    'use strict';

    const C = PortalConfig;
    const sb = window.supabase.createClient(C.SUPABASE_URL, C.SUPABASE_ANON_KEY, {
        auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }
    });

    // Customers can't read every column (the NAS path is hidden), so list them.
    const JOB_COLS = 'id, customer_id, kind, status, title, notes, area, area_ha, wanted_by, products, ' +
        'quote_amount, quote_note, quoted_at, responded_at, scheduled_for, linked_job_id, upload_count, ' +
        'upload_bytes, progress, stage_note, results, preview, expiry_days, results_expires_at, processing, ' +
        'billing, bill_items, bill_tax_label, bill_tax_rate, bill_subtotal, bill_tax, bill_amount, bill_note, ' +
        'billed_at, paid_at, paid_method, created_at, updated_at';

    function check({ data, error }) {
        if (error) throw new Error(error.message || String(error));
        return data;
    }

    // ---- Auth ----
    const auth = {
        session: async () => (await sb.auth.getSession()).data.session,
        onChange: (fn) => sb.auth.onAuthStateChange(fn),
        signUp: (email, password, meta) => sb.auth.signUp({
            email, password,
            options: { data: meta, emailRedirectTo: location.origin + location.pathname }
        }).then(check),
        signIn: (email, password) => sb.auth.signInWithPassword({ email, password }).then(check),
        signOut: () => sb.auth.signOut(),
        sendReset: (email) => sb.auth.resetPasswordForEmail(email, {
            redirectTo: location.origin + location.pathname
        }).then(check),
        setPassword: (password) => sb.auth.updateUser({ password }).then(check)
    };

    // ---- Profile ----
    async function profile() {
        const s = await auth.session();
        if (!s) return null;
        return check(await sb.from('profiles').select('id, email, full_name, company, phone, is_admin')
            .eq('id', s.user.id).maybeSingle());
    }
    async function saveProfile(p) {
        const s = await auth.session();
        return check(await sb.from('profiles')
            .update({ full_name: p.full_name, company: p.company, phone: p.phone }).eq('id', s.user.id));
    }

    // ---- Jobs ----
    async function myJobs() {
        const s = await auth.session();
        return check(await sb.from('jobs').select(JOB_COLS).eq('customer_id', s.user.id)
            .order('created_at', { ascending: false }));
    }
    async function job(id) {
        return check(await sb.from('jobs').select(JOB_COLS).eq('id', id).maybeSingle());
    }
    async function events(id) {
        return check(await sb.from('job_events').select('at, actor, message').eq('job_id', id).order('at'));
    }
    async function createFlightRequest(r) {
        const s = await auth.session();
        const rows = check(await sb.from('jobs').insert({
            customer_id: s.user.id, kind: 'flight', status: 'requested',
            title: r.title, notes: r.notes || null, area: r.area, area_ha: r.area_ha,
            wanted_by: r.wanted_by || null, products: r.products
        }).select('id'));
        return rows[0].id;
    }
    async function createProcessJob(r) {
        const s = await auth.session();
        const rows = check(await sb.from('jobs').insert({
            customer_id: s.user.id, kind: 'process', status: 'uploading',
            title: r.title, notes: r.notes || null, area: r.area || null, area_ha: r.area_ha || null,
            products: r.products
        }).select('id'));
        return rows[0].id;
    }
    const submitUpload = (id) => sb.rpc('submit_upload', { p_job: id }).then(check);
    const respondToQuote = (id, accept) => sb.rpc('respond_to_quote', { p_job: id, p_accept: accept }).then(check);
    const cancelJob = (id) => sb.rpc('cancel_job', { p_job: id }).then(check);

    // Extra products from your price list that customers may tick.
    const customerProducts = () => sb.rpc('customer_products').then(check);

    // ---- Edge functions: signed R2 links, and Stripe payment pages ----
    async function invoke(fn, body) {
        const { data, error } = await sb.functions.invoke(fn, { body });
        if (error) {
            let msg = error.message;
            try { msg = (await error.context.json()).error || msg; } catch (e) { /* keep message */ }
            throw new Error(msg);
        }
        return data;
    }
    const sign = (body) => invoke(C.SIGN_FUNCTION, body);
    const signUploads = (jobId, files, role) => sign({ action: 'upload', job_id: jobId, files, role: role || 'raw' });
    const downloads = (jobId) => sign({ action: 'download', job_id: jobId });
    const payLink = (jobId) => invoke(C.PAY_FUNCTION, { action: 'checkout', job_id: jobId });

    // ---- Admin ----
    const admin = {
        jobs: () => sb.rpc('admin_jobs').then(check),
        settings: async () => check(await sb.from('settings').select('*').eq('id', 1).single()),
        saveSettings: async (s) => check(await sb.from('settings').update(Object.assign({}, s, { updated_at: new Date().toISOString() })).eq('id', 1)),
        sendQuote: (id, amount, note) => sb.rpc('admin_send_quote', { p_job: id, p_amount: amount, p_note: note }).then(check),
        setStatus: (id, status, message) => sb.rpc('admin_set_status', { p_job: id, p_status: status, p_message: message || null }).then(check),
        approve: (id, days, items, free, note) => sb.rpc('admin_approve', {
            p_job: id, p_expiry_days: days, p_items: items || [], p_free: !!free, p_note: note || null
        }).then(check),
        changeBill: (id, items, note) => sb.rpc('admin_change_bill', { p_job: id, p_items: items, p_note: note || null }).then(check),
        markPaid: (id, method, note) => sb.rpc('admin_mark_paid', { p_job: id, p_method: method, p_note: note || null }).then(check),
        makeFree: (id) => sb.rpc('admin_make_free', { p_job: id }).then(check),
        createJob: (email, title, notes, processing) => sb.rpc('admin_create_job', {
            p_customer_email: email, p_title: title, p_notes: notes || null, p_processing: processing
        }).then(check),
        customFiles: async (id) => check(await sb.from('job_files').select('key, name, size, created_at')
            .eq('job_id', id).eq('role', 'custom').order('id')),
        deleteCustom: (id, key) => sign({ action: 'delete_custom', job_id: id, key }),
        setExpiry: (id, iso) => sb.rpc('admin_set_expiry', { p_job: id, p_expires: iso }).then(check),
        republish: (id, days) => sb.rpc('admin_republish', { p_job: id, p_expiry_days: days }).then(check),
        createProcessJob: (flightId) => sb.rpc('admin_create_process_job', { p_flight: flightId }).then(check),
        setSchedule: async (id, dateStr) => check(await sb.from('jobs').update({ scheduled_for: dateStr || null, status: 'scheduled' }).eq('id', id)),
        setOdmOptions: async (id, opts) => check(await sb.from('jobs').update({ odm_options: opts }).eq('id', id)),
        extra: async (id) => {
            // NAS path, ODM options and contact details: admin-only columns
            const rows = await sb.rpc('admin_job_extra', { p_job: id }).then(check);
            return rows && rows[0];
        }
    };

    return {
        sb, auth, profile, saveProfile, myJobs, job, events, createFlightRequest, createProcessJob,
        submitUpload, respondToQuote, cancelJob, customerProducts, signUploads, downloads, payLink, admin
    };
})();
