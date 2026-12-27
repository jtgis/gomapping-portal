# gomapping drone portal: plan

## Goal

One portal where a customer can either ask you to fly an area or send you drone photos to process. Processing happens at home on a Proxmox VM with OpenDroneMap. Results only go online after you approve and the bill is paid (or you make the job free), stay up for a set time, and are always kept on the NAS.

## Why this stack

| Need | Choice | Free tier (checked Dec 2026) | Watch out for |
|------|--------|------------------------------|---------------|
| Website | GitHub Pages | Free for public repos, custom domain and HTTPS | Private repos need a paid GitHub plan for Pages, so the portal repo is public or the site is published from a public copy. No secrets live in the site. |
| Accounts and job data | Supabase | 50,000 monthly users, 500 MB database, 5 GB egress, 500,000 function calls | Free projects pause after a week without activity. The watcher polls every minute, which counts as activity. Default email only reaches your own team, so customer sign-up emails need your own SMTP sender. |
| Photo and result files | Cloudflare R2 | 10 GB stored per month, free downloads | Turning on R2 needs a Cloudflare billing checkout. Past 10 GB it costs about US$0.015 to 0.0185 per GB per month. Photos are removed as soon as they reach the NAS, so it mostly holds results that are online. |
| Payments | Stripe (Canada) | No monthly fee. 2.9% + CA$0.30 per Canadian card payment; Canadian bank debit 1% + CA$0.40, capped at CA$5 | Stripe Invoicing would add 0.4% per paid invoice, so the portal uses Stripe Checkout pages instead. Bank debits take a few business days to clear. |
| Processing | NodeODM in Docker on a Proxmox VM | Your hardware | Big jobs need RAM: plan on 16 GB or more for a few hundred photos. |

Supabase Storage was ruled out for photos because its free plan caps single files at 50 MB and 1 GB total. Firebase Storage now needs the paid Blaze plan. R2 has no download fees, which matters for large orthophotos.

For payments, Square Canada (2.8% + 30¢ for invoices) and PayPal Canada (2.90% + 0.30 CAD) were also compared (prices read Dec 18, 2026). Stripe was picked because its Checkout pages need no invoicing add-on, it tells the portal automatically when a payment lands, and it takes Canadian bank debit with a $5 cap, which helps on large jobs.

## Jobs

Two kinds of job share one table.

**Flight request**: requested → quoted → accepted or declined → scheduled → flown. "Flown" creates a linked processing job that you upload the photos into.

**Processing job**: uploading → submitted → downloading → processing → awaiting approval → awaiting payment (skipped for free jobs) → approved → publishing → delivered → expired. You can also reject, retry a failed job, cancel, change the expiry, take results down now, or put them back up (republish) from the NAS.

A processing job can also be **custom only** (`processing = 'none'`): you make it for a customer from the admin page, add your own files, and it goes straight to awaiting approval with no OpenDroneMap run.

Every change writes a line to the job history the customer sees.

## Billing

- At approval you build an itemized bill: each line has a description, quantity and unit price. The approval form starts with a line for the accepted quote (or processing), plus any extras the customer ticked. Your price list adds lines with one click.
- Tax: one rate and label in Settings (0 until you register for HST; 15% HST in New Brunswick). The rate is saved with each bill, so changing it later doesn't change old bills.
- A bill with lines moves the job to `awaiting_payment`. An empty bill or "Free job" goes straight to `approved`.
- The customer sees the bill and a Pay button. The `payments` function makes a Stripe Checkout page with every line, checks the total matches the saved bill, and sends them there.
- Stripe calls `stripe-webhook` when the payment goes through. It checks Stripe's signature, then calls `stripe_payment_received`, which only accepts the exact amount in CAD for a job that's still waiting. The job becomes `approved` and the watcher publishes.
- You can also mark a bill paid (e-Transfer, cash, cheque, card in person), change it, or make the job free, while it waits.
- Expiry counts from the day results go up, not from approval.

## Data flow

1. The customer's browser asks the `r2-sign` function for upload links, then sends files straight to R2 under `raw/<job>/`.
2. The customer presses Submit. The job becomes `submitted`.
3. The watcher sees it, claims it, downloads the photos to its scratch folder and checks sizes.
4. It copies the raw photos to the NAS in `<nas_root>/<year>/<date>_<id>_<title>/raw` and deletes them from R2.
5. It runs NodeODM with the products the customer asked for, plus any options you set on the job.
6. Results go to the NAS `results/` folder with a small web preview and contours if asked. Local scratch is deleted.
7. The job becomes `awaiting_approval` and you get a push (ntfy) and/or email with a link to the job.
8. You look at it in the Admin page, add any custom result files, pick the number of days, and approve with a bill or as free (`gomapping approve` approves free).
9. If you sent a bill, the job waits as `awaiting_payment` until it's paid (by Stripe or marked paid by you). The customer can get an email that their results are ready once paid.
10. The watcher uploads only the files you'd publish to R2 `results/<job>/` and marks the job delivered with an expiry date.
11. Every 30 minutes the watcher removes results past their date and marks them expired. Republish copies them up again from the NAS.

If a step fails, the job shows `failed` with the reason in your admin view. Retry uses the NAS copy of the photos if R2 has already been cleared.

## Security

- Row-level security: customers only see their own jobs, files and history.
- Customers cannot see NAS paths, processing options or error text; those come through an admin-only function.
- Customers can't set prices, bills, payment status, statuses or expiry; those changes only happen through functions that check the admin flag.
- Only the Stripe webhook, using the service key after checking Stripe's signature, can mark a bill paid by card. It must match the bill to the cent.
- Custom result files are admin uploads only; customers can't see them until they're published.
- No card details ever touch the portal or Supabase; Stripe's own page takes them.
- Upload links last 2 hours, download links 1 hour, and only for that customer's own job.
- The watcher's service key stays on the VM. The site only has the public anon key.
- The VM makes outgoing connections only.

These rules were tested against a local Postgres copy of the schema: 115 checks across a customer, a second customer, an anonymous visitor, an admin and the service role, covering jobs, files, quotes, bills, payments, custom files and the price list.

## Quote calculator (later)

`js/quote.js` already suggests a price from:

- area flown (rate per hectare above a minimum),
- round-trip driving distance from home beyond a free radius (straight line times 1.3 for now),
- walking distance from the nearest OpenStreetMap road (rate per 100 m).

All rates live in Settings in the admin page. To make it better later:

1. Swap the 1.3 factor for real driving distance from a routing service (OSRM or OpenRouteService).
2. Add flight time from area, altitude and overlap, and a battery count.
3. Add minimum and rush fees (rush can already go on the price list).
4. Save the breakdown with the quote so you can see why a price came out the way it did.
5. When you trust it, show the estimate to the customer as a range before you send a firm quote.

## Not in this first version

- Customer emails for "quote sent" beyond the optional bill and delivery emails.
- Refunds from the portal (do them in Stripe's dashboard).
- Payment for flight jobs before flying; bills are sent at the approval step of the processing job.
- Viewing the point cloud or 3D model in the browser (they are downloads only).
- Splitting very large jobs across several machines.
