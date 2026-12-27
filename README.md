# gomapping-portal

The customer portal for **gomapping** drone mapping. Customers make an account, then either draw the area they want flown or upload photos they already took. Flight requests come to you for a quote. Uploads are processed with OpenDroneMap on your own Proxmox VM, copied to your NAS, and put back on the portal for download only after you approve and the customer pays (or you make the job free), with an expiry date you control.

**Address:** drone.gomapping.ca

The look (wordmark, colours, type) is described in [brand/README.md](brand/README.md). To check it without accounts, open `docs/style-preview.html`.

---

## Features

- **Accounts**: email and password sign-up, password reset, profile with name, company and phone.
- **Private by default**: signed-out visitors see only the sign-in screen, with no map or menu. The data is guarded by row-level security either way.
- **Request a flight**: draw an outline or a box on the map, add a wanted-by date, the products wanted and notes.
- **Quotes**: you send a price and a note from the admin side; the customer accepts or declines in the portal.
- **Upload for processing**: drag in JPG, TIFF, DNG or ZIP files (GCP and geo files too); uploads go straight to storage and can be resumed.
- **Your approval step**: when processing is done the watcher pings you; nothing goes back online until you approve.
- **Expiry**: pick how many days results stay up per job, change the date later, take them down now, or put them back up from the NAS.
- **Results page**: download links, a preview of the orthophoto on the map, and a job history.
- **NAS copies**: raw photos and full results are always copied to the NAS, and removed from the VM and the cloud.
- **Itemized bills**: when you approve a job you build the bill line by line (quantity and price), with an optional tax line. Results upload only once it's paid.
- **Payments with Stripe**: the customer presses Pay and gets a Stripe page listing every line. Card or Canadian bank debit, no monthly fee. A webhook marks the job paid and the watcher publishes.
- **Free jobs and other ways to pay**: tick Free job at approval, or mark a bill paid by e-Transfer, cash or cheque, change the bill, or make it free later.
- **Custom results**: add any files of your own to a job (reports, edited maps, PDFs). They're kept on the NAS and delivered with the rest. You can also make a job that has only your own files, with no processing.
- **Price list and extras**: keep a list of products and fees. Tick the ones customers may ask for, and they show as extras on request forms. Any item drops onto a bill with one click.
- **Quote helper (early)**: a "Suggest a price" button from area, driving distance from home and walk-in distance from the nearest road.

## How it works

| Part | Runs on | Does |
|------|---------|------|
| Portal (`index.html`, `js/`, `css/`) | GitHub Pages | The map site customers and you use |
| Database and accounts (`supabase/schema.sql`) | Supabase free plan | Sign-in, jobs, quotes, history, row-level security |
| Upload and download links (`supabase/functions/r2-sign`) | Supabase Edge Function | Hands out short-lived links to Cloudflare R2 |
| Payments (`supabase/functions/payments`, `stripe-webhook`) | Supabase Edge Functions | Makes the Stripe payment page for a bill, and marks the job paid when Stripe says so |
| Payments | Stripe | Takes the card or bank payment, pays out to your bank |
| File storage | Cloudflare R2 | Raw photos on the way in, results on the way out |
| Watcher (`watcher/`) | Proxmox VM | Polls for work, runs NodeODM, copies to the NAS, uploads approved results, takes down expired ones |

The VM only makes outgoing connections, so nothing on your home network is opened to the internet.

**To set it up**, start with [docs/QUICK-START.md](docs/QUICK-START.md) (also in `docs/pdf/`), then follow [docs/BUILD-BOOK.md](docs/BUILD-BOOK.md) start to finish. The processing side is one installer you run on the Proxmox host: `bash setup/install-proxmox.sh`. See [docs/PLAN.md](docs/PLAN.md) for the design.

## Development

The portal is plain HTML and JavaScript with no build step. Serve the folder (for example `python3 -m http.server`) after filling in `js/config.js`.

Watcher tests (no network needed):

```
cd watcher
python3 -m pytest tests
```

## License

[MIT](LICENSE)
