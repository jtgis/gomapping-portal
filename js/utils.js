/* ==========================================================================
   utils.js - small shared helpers
   ========================================================================== */

const U = (function () {
    'use strict';

    // Escape anything that came from a person or the database before it goes
    // into innerHTML.
    function esc(v) {
        return String(v == null ? '' : v)
            .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
            .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    }

    function bytes(n) {
        n = Number(n) || 0;
        const u = ['B', 'KB', 'MB', 'GB', 'TB'];
        let i = 0;
        while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
        return (i === 0 ? n : n.toFixed(n < 10 ? 1 : 0)) + ' ' + u[i];
    }

    function date(d) {
        if (!d) return '';
        return new Date(d).toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' });
    }

    function dateTime(d) {
        if (!d) return '';
        return new Date(d).toLocaleString(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
    }

    function money(n) {
        if (n == null) return '';
        return Number(n).toLocaleString(undefined, { style: 'currency', currency: 'CAD' });
    }

    // Round to cents the same way the database does.
    function cents(n) { return Math.round((Number(n) || 0) * 100) / 100; }

    // A bill as a table: each line, then subtotal, tax and total.
    function billTable(j) {
        const items = j.bill_items || [];
        if (!items.length) return '';
        const lines = items.map(l => {
            const qty = Number(l.qty);
            const detail = qty === 1 ? '' : '<div class="hint">' + esc(String(qty)) + ' x ' + esc(money(l.unit_price)) + '</div>';
            return '<tr><td>' + esc(l.description) + detail + '</td><td class="num">' + esc(money(l.amount)) + '</td></tr>';
        }).join('');
        const tax = Number(j.bill_tax) > 0
            ? '<tr><td>' + esc(j.bill_tax_label || 'Tax') + (j.bill_tax_rate ? ' (' + esc(String(Number(j.bill_tax_rate))) + '%)' : '') +
              '</td><td class="num">' + esc(money(j.bill_tax)) + '</td></tr>' : '';
        return '<table class="report-table bill"><tbody>' + lines +
            (tax ? '<tr class="sub"><td>Subtotal</td><td class="num">' + esc(money(j.bill_subtotal)) + '</td></tr>' + tax : '') +
            '<tr class="total"><td>Total</td><td class="num">' + esc(money(j.bill_amount)) + '</td></tr></tbody></table>';
    }

    function ha(n) {
        if (n == null) return '';
        const v = Number(n);
        return v.toFixed(v < 10 ? 2 : 1) + ' ha (' + (v * 2.47105).toFixed(v < 10 ? 1 : 0) + ' ac)';
    }

    let toastTimer = null;
    function toast(msg, ms) {
        const el = document.getElementById('toast');
        el.textContent = msg;
        el.classList.remove('toast-hidden');
        clearTimeout(toastTimer);
        toastTimer = setTimeout(() => el.classList.add('toast-hidden'), ms || 3500);
    }

    function loading(on) {
        document.getElementById('loading').classList.toggle('hidden', !on);
    }

    // Status -> [label for customers, badge class]
    const STATUS = {
        requested:         ['Waiting for a quote', 'wait'],
        quoted:            ['Quote ready', 'you'],
        accepted:          ['Quote accepted', 'work'],
        declined:          ['Quote declined', 'off'],
        scheduled:         ['Flight scheduled', 'work'],
        flown:             ['Flown', 'done'],
        uploading:         ['Waiting for upload', 'you'],
        submitted:         ['In the queue', 'wait'],
        downloading:       ['Receiving imagery', 'work'],
        processing:        ['Processing', 'work'],
        awaiting_approval: ['Final check', 'work'],
        awaiting_payment:  ['Payment due', 'you'],
        approved:          ['Final check', 'work'],
        publishing:        ['Preparing downloads', 'work'],
        republish:         ['Preparing downloads', 'work'],
        delivered:         ['Results ready', 'done'],
        expired:           ['Expired', 'off'],
        rejected:          ['Needs attention', 'bad'],
        failed:            ['Needs attention', 'bad'],
        cancelled:         ['Cancelled', 'off']
    };
    // What the admin sees (more exact)
    const ADMIN_STATUS = Object.assign({}, STATUS, {
        awaiting_approval: ['Awaiting your approval', 'you'],
        awaiting_payment: ['Waiting for payment', 'wait'],
        approved: ['Approved, uploading soon', 'work'],
        rejected: ['Rejected', 'bad'],
        failed: ['Failed', 'bad']
    });

    function badge(status, admin) {
        const s = (admin ? ADMIN_STATUS : STATUS)[status] || [status, ''];
        return '<span class="badge ' + s[1] + '">' + esc(s[0]) + '</span>';
    }

    return { esc, bytes, date, dateTime, money, cents, billTable, ha, toast, loading, badge, STATUS, ADMIN_STATUS };
})();
