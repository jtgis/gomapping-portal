/* ==========================================================================
   app.js - start-up, sign-in state and the main navigation
   ========================================================================== */

(function () {
    'use strict';

    const $ = (id) => document.getElementById(id);
    let signedIn = false;
    let recovering = false;

    // Signed out: only the sign-in card shows (no map, no menu). The map is
    // made the first time someone signs in. The data itself is protected by
    // row level security in Supabase, whatever the page shows.
    function showSignedOut() {
        document.body.classList.add('signed-out');
        setActive(null);
    }
    function showApp() {
        document.body.classList.remove('signed-out');
        PortalMap.init();
        if (PortalMap.map) PortalMap.map.invalidateSize();
    }

    // Mark which main button's view is showing
    function setActive(id) {
        document.querySelectorAll('.bb-btn').forEach(b => b.classList.toggle('active', b.id === id));
    }

    function needSignIn(fn, id) {
        return () => {
            if (!signedIn) { setActive(null); return Views.signIn('Sign in first, or create an account.'); }
            setActive(id);
            return fn();
        };
    }

    async function refreshProfile() {
        const p = await Api.profile().catch(() => null);
        Views.profile = p;
        $('bb-admin').hidden = !(p && p.is_admin);
        return p;
    }

    async function onSession(session) {
        signedIn = !!session;
        if (!signedIn) {
            $('bb-admin').hidden = true;
            PortalMap.showJobs([]);
            PortalMap.clearFocus();
            showSignedOut();
            Views.signIn();
            return;
        }
        if (recovering) { showSignedOut(); return Views.newPassword(); }
        showApp();
        const p = await refreshProfile();
        // Links like #job=<id> (from the watcher's notifications) open that job.
        // Stripe sends customers back to #job=<id>&paid=1 after they pay.
        const m = location.hash.match(/^#job=([0-9a-f-]{36})(&paid=1)?$/i);
        if (m) {
            history.replaceState(null, '', location.pathname);
            setActive((p && p.is_admin) ? 'bb-admin' : 'bb-jobs');
            return (p && p.is_admin) ? Admin.job(m[1]) : Views.job(m[1], { paid: !!m[2] });
        }
        setActive('bb-jobs');
        Views.jobs();
    }

    function start() {
        showSignedOut();
        if (PortalConfig.SUPABASE_URL.includes('YOUR-PROJECT-REF')) {
            Views.initPanel();
            Views.panel('Almost there', '', '<div class="msg info">Add your Supabase project address and anon key to js/config.js. See docs/BUILD-BOOK.md, step 6.</div>');
            return;
        }
        Views.initPanel();

        $('bb-jobs').onclick = needSignIn(Views.jobs, 'bb-jobs');
        $('bb-fly').onclick = needSignIn(Views.newFlight, 'bb-fly');
        $('bb-process').onclick = needSignIn(Views.newProcess, 'bb-process');
        $('bb-account').onclick = needSignIn(Views.account, 'bb-account');
        $('bb-admin').onclick = needSignIn(Admin.list, 'bb-admin');

        let first = true;
        Api.auth.onChange((event, session) => {
            if (event === 'PASSWORD_RECOVERY') { recovering = true; signedIn = true; showSignedOut(); return Views.newPassword(); }
            if (event === 'USER_UPDATED' && recovering) { recovering = false; }
            // Only redraw on real changes, not on silent token refreshes.
            if (event === 'SIGNED_IN' && signedIn && !first) return;
            if (event === 'TOKEN_REFRESHED') return;
            first = false;
            onSession(session);
        });
    }

    document.addEventListener('DOMContentLoaded', start);
})();
