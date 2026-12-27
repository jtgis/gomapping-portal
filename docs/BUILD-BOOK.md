---
title: "gomapping drone portal: build book"
subtitle: "drone.gomapping.ca · from nothing to a working portal"
date: "December 27, 2026"
---

This takes you from nothing to a working portal: customers sign up, draw an area or upload photos, you quote, process on your Proxmox VM, bill them, and the results go up for download once they pay (or right away if you make the job free). Everything is copied to your NAS.

Do the steps in order. Each one says where you do it (a website, your own computer, the NAS or the Proxmox host) and what you'll have at the end. The scripts it mentions are in the `setup/` folder. The Quick start is the short version of steps 6 and 7.

Plan on an afternoon for the accounts (steps 2 to 5), half an hour for the NAS and the installer (steps 6 and 7), and an evening for the website and the test run.

The installer (step 7) does on its own what used to be four steps by hand: making the VM, installing everything in it, mounting the NAS, writing the watcher's config and starting it. It can also deploy the Supabase functions. It hasn't run on a real Proxmox box yet, so run it with `--dry-run` first and read what it prints.

---

## What it costs

| Part | Cost |
|------|------|
| GitHub Pages (the website) | Free (the repo must be public on a free GitHub plan; no secrets live in it) |
| Supabase (accounts, jobs, server functions) | Free plan |
| Cloudflare R2 (file storage) | Free for the first 10 GB stored a month, then about US$0.015 per GB a month. Needs a card on file. Downloads are free. |
| Stripe (payments) | No monthly fee. Per payment: 2.9% + $0.30 for a Canadian card, or 1% + $0.40 (capped at $5) for a Canadian bank debit. Read on stripe.com/en-ca/pricing on Dec 18, 2026. |
| Email sender for sign-up emails | Free tier at Resend, Brevo or similar |
| ntfy (push notifications to your phone) | Free |
| Your domain (gomapping.ca) | What you pay now |

The portal uses Stripe Checkout pages, not Stripe Invoicing, so there's no extra 0.4% invoicing fee.

---

## Key sheet

You'll collect these as you go. Keep them in your password manager. Only the first two ever go in the website code; the rest are secrets. The installer asks for the ones marked "installer" and keeps them in `/root/gomapping-install.conf` on the Proxmox host (root only), unless you tell it not to.

| # | Value | Looks like | Goes into |
|---|-------|-----------|-----------|
| K1 | Supabase project URL | `https://abcd.supabase.co` | Installer (step 7), `js/config.js` (step 8) |
| K2 | Supabase anon / publishable key | `eyJ...` or `sb_publishable_...` | `js/config.js` (step 8) only |
| K3 | Supabase service role / secret key | `eyJ...` or `sb_secret_...` | Installer only. Never in the website. |
| K4 | Supabase project ref | the `abcd` part of K1 | Worked out from K1 by the installer |
| K5 | Supabase database password | you choose it | Only for the dashboard; keep it safe |
| K6 | R2 account ID | 32 letters and numbers | Installer |
| K7 | R2 access key ID | | Installer |
| K8 | R2 secret access key | | Installer |
| K9 | R2 bucket name | `gomapping-portal` | Installer |
| K10 | SMTP host, port, user, password, from address | from your email sender | Supabase Auth (step 3), optionally the installer |
| K11 | Stripe secret key, test | `sk_test_...` | Installer (step 7) |
| K12 | Stripe webhook signing secret, test | `whsec_...` | Installer `--functions-only` (step 10) |
| K13 | Stripe secret key and webhook secret, live | `sk_live_...`, `whsec_...` | Installer `--functions-only` (step 14) |
| K14 | ntfy topic | a long random name | Made by the installer; ntfy app (step 12) |
| K15 | NAS address and share, and user and password if SMB | | Installer |
| K16 | Supabase access token | `sbp_...` | Installer, to deploy the functions. Used once, never saved. Delete it afterwards. |
| K17 | VM address | `192.168.1.60/24` | Installer |

---

## 1. Before you start

On your own computer:

- A copy of this `gomapping-portal` folder (or `gomapping-portal.zip`).
- Git and a GitHub account (you have `jtgis`), to publish the website.
- Python 3, for `setup/1-portal-config.sh` (or edit `js/config.js` by hand).
- The Supabase CLI is no longer needed if you let the installer deploy the functions.

On Proxmox VE 8 or newer: room for a VM with 4 or more cores, 16 GB RAM or more, and 100 GB or more of disk. Plan on 32 GB RAM if you'll process 500 or more photos at a time. The host needs internet access, and you need to log in to it as root (SSH or the web shell).

On the NAS: a shared folder for drone jobs, reachable from the VM by NFS or SMB (step 6).

## 2. Supabase: database and accounts

Where: supabase.com

1. Create a free account and a new project. Pick the region closest to you (Canada Central if it's offered). Save the database password (K5).
2. Open **SQL Editor > New query**, paste all of `supabase/schema.sql`, and press Run. It should finish without errors. It's safe to run again whenever this file changes; it keeps your data.
3. **Authentication > URL Configuration**: set **Site URL** to `https://drone.gomapping.ca/` and add the same address under **Redirect URLs**. (Use your own address if it's different.)
4. **Authentication > Sign In / Providers > Email**: leave email sign-up on, and leave **Confirm email** on so people have to prove the address is theirs.
5. **Project Settings > API** (or **API Keys**): copy the project URL (K1), the anon or publishable key (K2) and the service role or secret key (K3). The ref (K4) is the first part of the URL.

You now have: the database, with row-level security so customers only see their own jobs.

## 3. Email sender for sign-up and password emails

Where: an email provider, your DNS, then Supabase

Supabase's built-in email only reaches people on your Supabase team, so customers won't get their confirm or reset emails until you add your own sender.

1. Make a free account with an email sending service (Resend and Brevo both have free tiers).
2. Add `gomapping.ca` (or a subdomain like `mail.gomapping.ca`) as a sending domain. The service gives you DNS records (usually SPF, DKIM and sometimes DMARC); add them where gomapping.ca's DNS is managed, then wait for the service to say the domain is verified.
3. Copy the SMTP host, port, user name and password (K10).
4. In Supabase: **Authentication > Emails > SMTP Settings**, turn on custom SMTP and fill those in. Sender email: something like `drone@gomapping.ca`. Sender name: your business name.
5. Optional: under **Authentication > Emails > Templates**, change the wording of the confirm and reset emails.

You now have: sign-up and password reset emails that reach customers.

## 4. Cloudflare R2: file storage

Where: dash.cloudflare.com

1. Open **R2** and subscribe. This asks for a card even though the first 10 GB a month are free.
2. **Create bucket**: name it `gomapping-portal` (K9). Leave public access off.
3. Bucket **Settings > CORS policy > Edit**: paste the contents of `setup/r2-cors.json`. Change the origin if your portal isn't at `https://drone.gomapping.ca`.
4. Bucket **Settings > Object lifecycle rules > Add rule**: prefix `raw/`, delete objects 30 days after upload. This cleans up uploads that were started and never submitted. (The watcher already deletes photos as soon as they're safe on the NAS.)
5. Back on the R2 overview: **Manage API tokens > Create API token**. Permission: Object Read & Write. Limit it to the `gomapping-portal` bucket. Copy the access key ID (K7) and secret access key (K8). The account ID (K6) is on the R2 overview page.

You now have: private storage that photos pass through on the way in and results pass through on the way out.

## 5. Stripe: getting paid

Where: stripe.com

Stripe was picked because it charges only per payment, works for Canadian businesses, takes cards and Canadian bank debit, and tells the portal automatically when a bill is paid.

1. Make an account at stripe.com with Canada as the country.
2. Stay in **test mode** for now (the toggle is at the top of the dashboard). Test mode lets you try everything with fake cards.
3. **Developers > API keys** (in newer dashboards this is under **Workbench**): copy the test **Secret key**, `sk_test_...` (K11). You don't need the publishable key; the portal never talks to Stripe directly.
4. **Settings > Payment methods**: cards are on by default, which includes Apple Pay and Google Pay. If you'd like customers to be able to pay from their bank account, turn on **Canadian pre-authorized debits**. Bank payments take a few business days to clear, and results upload once they do.
5. When you're ready to take real money (step 14), Stripe asks for your business details, your identity and the bank account for payouts. That's in **Settings > Business** and the activation checklist on the home page.

About HST: you don't need to charge HST until you're registered for it. The CRA's small supplier limit is $30,000 of taxable sales over four calendar quarters in a row. Once you register, set the tax rate in Settings (15% in New Brunswick) and every new bill adds it as its own line. Check with the CRA or an accountant for your situation.

## 6. The NAS share

Where: your NAS

1. Make a shared folder for the jobs, for example `drone`.
2. Turn on NFS or SMB for it, allowed from the address you'll give the VM (K17). Pick that address now: a free one on your network, outside your router's DHCP range.
3. For SMB, make or pick a NAS user that can write to the folder (K15). For NFS, either map all users to one that can write, or be ready to give the watcher's user id write access (the installer prints it if the write test fails).

Each job gets a folder like `/mnt/nas/drone/2026/2026-12-18_3f2a9c01_back-field/` with `raw/` (the photos), `results/` (everything OpenDroneMap made, plus `_custom/` for files you added) and `job.json`.

## 7. Run the installer on Proxmox

Where: the Proxmox host, as root

1. Copy the folder to the host, for example `scp gomapping-portal.zip root@YOUR-PROXMOX:/root/`, then on the host `cd /root && unzip gomapping-portal.zip && cd gomapping-portal` (`apt install -y unzip` if it's missing).
2. If you want the installer to deploy the Supabase functions, make an access token (K16): supabase.com, your account menu > **Access Tokens** > **Generate new token**. It can change everything in your Supabase account, so delete it once the functions are deployed.
3. Walk through the questions without changing anything:
   ```
   bash setup/install-proxmox.sh --dry-run
   ```
4. Then the real run:
   ```
   bash setup/install-proxmox.sh
   ```

It checks it's on a Proxmox host as root, asks its questions (the Quick start lists them all, with defaults), checks the NAS answers and that Supabase accepts K3, shows its plan, and asks "Go ahead?". Then it:

- downloads the Ubuntu Server 24.04 cloud image and checks its checksum,
- makes the VM with cloud-init: your address, a user `gmadmin`, and an SSH key that only the Proxmox host has (`/root/.gomapping/id_ed25519`),
- copies the code in and installs Docker, NodeODM (OpenDroneMap's processing server, reachable only from the VM itself), GDAL, the QEMU guest agent and the watcher in `/opt/gomapping-portal/watcher`, with a `gomapping` user and a `gomapping` shortcut command,
- writes `/etc/gomapping/config.yaml` from your answers (readable by root and the watcher only, because the service key can read and change every job),
- mounts the NAS at `/mnt/nas/drone`, adds it to `/etc/fstab` so it comes back after a reboot, and checks the watcher user can write there. For SMB the password goes in `/etc/gomapping/nas-credentials`, readable by root only,
- runs `gomapping check` (Supabase, R2, NAS, work folder, NodeODM), and starts the watcher and turns it on at boot only if everything says ok,
- if you said yes, stores the functions' secrets in Supabase (K6 to K9, K11, the portal address) and deploys `r2-sign`, `payments` and `stripe-webhook`.

Why a VM and not an LXC container: Docker and NFS or SMB mounts work in a VM with no special container settings, and a big processing job can't starve the Proxmox host of memory.

The functions it deploys:

| Function | What it does |
|----------|--------------|
| `r2-sign` | Gives a signed-in customer short-lived upload and download links for their own job, and lets you add custom result files |
| `payments` | Makes the Stripe payment page for a job's bill, with every line of the bill on it |
| `stripe-webhook` | Hears from Stripe when a payment goes through, checks Stripe's signature, and marks the job paid |

At the end it prints a summary: the VM's address and login command, the NAS mount, whether the watcher is running, your ntfy topic (K14) and the Stripe webhook address. If a check failed, the watcher is installed but not started; fix what it names and run the installer again. Running it again is always safe: it reuses the VM it made and asks only what's missing.

The VM only makes outgoing connections. Nothing on your home network is opened to the internet.

Rather deploy the functions from your own computer? Answer no to that question and use `setup/2-supabase-functions.sh` with the Supabase CLI instead (it asks for the same values).

## 8. Point the portal at Supabase

Where: your computer

```
bash setup/1-portal-config.sh
```

It asks for K1 and K2 and writes them into `js/config.js`. It refuses a secret key by mistake. You can also edit `js/config.js` by hand. While you're in that file you can change `MAP_CENTER` and `MAP_ZOOM` to where you usually fly.

## 9. Publish the portal

Where: GitHub and your DNS

1. Make a new repository on GitHub, for example `jtgis/gomapping-portal`, and push this folder to it. On a free GitHub plan, Pages only publishes public repos. That's fine: no secret is in the code (the anon key is meant to be public, and row-level security protects the data). Double check `js/config.js` has only K1 and K2.
2. Repo **Settings > Pages**: Source **Deploy from a branch**, branch `main`, folder `/ (root)`. Custom domain: `drone.gomapping.ca`. Save.
3. At your DNS provider for gomapping.ca, add a **CNAME** record: name `drone`, target `jtgis.github.io`.
4. Back in **Settings > Pages**, once the DNS check passes, tick **Enforce HTTPS**. It can take up to an hour.

You now have: the portal at https://drone.gomapping.ca/.

## 10. Stripe webhook

Where: Stripe, then the Proxmox host

1. In Stripe (still test mode): **Developers > Webhooks > Add endpoint** (or **Workbench > Webhooks > Add destination**).
2. Endpoint URL: the address the installer printed, `https://<K4>.supabase.co/functions/v1/stripe-webhook`.
3. Events to send: `checkout.session.completed`, `checkout.session.async_payment_succeeded`, `checkout.session.async_payment_failed`.
4. Save, then reveal and copy the **Signing secret**, `whsec_...` (K12).
5. On the Proxmox host, run `bash setup/install-proxmox.sh --functions-only`. It asks for a fresh access token (K16), the Stripe key (press Enter to keep the saved one) and the webhook secret.

## 11. Make yourself the admin, and set your prices

Where: the portal, then Supabase

1. Open the portal and **Create an account** with your own email. Confirm it from the email.
2. In Supabase **SQL Editor**, run (with your email):
   ```sql
   update public.profiles set is_admin = true where email = 'you@example.com';
   ```
3. Reload the portal. An **Admin** button appears in the menu along the top (at the bottom on a phone).
4. **Admin > Settings and price list**:
   - **Results online (days)**: the default for how long results stay up after they're delivered. You can change it per job.
   - **Max upload per job (GB)**.
   - **Home base**: press **Pick on the map** and click your house. Used for travel in quotes.
   - **Quote rates**: base fee, free km, per hectare, minimum hectares, per km driven, per 100 m from the road.
   - **Tax rate** and **Tax name**: leave the rate at 0 until you're registered for HST.
   - **Price list and extra products**: add things you charge for, like "Printed map, 24x36" at $40 each, "Rush, under 48 hours", "Volume report". Tick **Customers see it** for anything customers may ask for when they make a request. Everything on the list can be added to a bill with one click.

## 12. Notifications on your phone

1. Install the **ntfy** app (Android or iPhone).
2. Subscribe to the topic the installer made (K14, shown in its summary and kept in `/root/gomapping-install.conf`), server `ntfy.sh`. Anyone who knows the name can read the messages, so keep it to yourself.
3. To use a different topic, run `bash setup/install-proxmox.sh --reconfigure` and type it in.

You'll get a ping for new flight requests, quote answers, results ready for your check, failures, and payments.

## 13. Test run, in Stripe test mode

1. **As a customer**: sign out, make a second account with another email, and upload 20 or more overlapping photos with **Process my imagery**. Tick an extra from your price list if you added one.
2. Within a minute the job moves to Receiving imagery, then Processing. Your phone gets "Results ready for your approval" when it's done.
3. **As you**: open the job in Admin. Check the NAS folder. Under **Custom results**, add a file of your own (a PDF works) to try that path.
4. In **Approve**, look at the bill: it starts with a Processing line (type its price) and any extras the customer ticked. Add a line from your price list, change a quantity, add a note, then **Approve and send the bill**. The job shows "Waiting for payment".
5. **As the customer**: open the job. The bill shows each line and the total. Press **Pay**. On Stripe's page use the test card `4242 4242 4242 4242`, any future date, any CVC and any postal code.
6. You come back to the portal. Within a minute or two the job shows "Preparing downloads", then the results, including your custom file. You get a "Paid and delivered" ping.
7. Try the other paths on more test jobs:
   - Tick **Free job** at approval: results go straight up.
   - On a job waiting for payment: **Mark paid** (e-Transfer), **Change the bill**, **Make it free**.
   - **New job for a customer** with "Only files I add myself": add files, press **Files are all added**, approve and bill.
   - On a delivered job: change the date, **Take down now**, then **Put back up**.
8. In Stripe test mode, **Payments** shows each test payment with its line items.

If a payment doesn't move the job on, check Stripe's webhook page for the delivery attempt, and **Supabase > Edge Functions > stripe-webhook > Logs**.

## 14. Go live

1. In Stripe, finish account activation (business details, identity, payout bank account).
2. Switch the dashboard to live mode. Copy the live secret key (`sk_live_...`) and add the same webhook endpoint and three events in live mode. Copy its live signing secret.
3. On the Proxmox host, run `bash setup/install-proxmox.sh --functions-only`, and type a fresh access token, the live Stripe key and the live webhook secret when asked.
4. Delete your test jobs in Supabase if you like (Table Editor > jobs).
5. Pay one real small bill yourself to confirm, then refund it in Stripe.

---

## Day to day

**A flight request**: you get a ping. Open it in Admin, press **Suggest a price** for a starting point, adjust, and **Send quote**. When they accept, set the flight date. After flying, press **Flown: start a processing job** and upload your photos into it. The accepted quote becomes the first line of the bill.

**A processing request**: it runs by itself. When you get "ready for your approval", check the results on the NAS, add any custom files, then bill or approve free.

**Getting paid another way**: if a customer pays by e-Transfer, cash or cheque, open the job and **Mark paid**. Results upload within a minute.

**Custom work with no drone photos to process**: **Admin > New job for a customer**, pick "Only files I add myself", upload your files, press **Files are all added**, then approve with a bill. The customer needs an account first.

**Adding files after delivery**: add them under **Custom results**, then **Put back up**.

**From the VM's command line** (log in with `ssh -i /root/.gomapping/id_ed25519 gmadmin@<K17>` from the Proxmox host, then put `sudo` before each):

```
gomapping list                       # jobs the watcher can see
gomapping approve 3f2a --days 30     # approve with no charge (send bills from the portal)
gomapping reject 3f2a --reason "Too blurry, please refly"
gomapping expire 3f2a --date 2027-02-01
gomapping republish 3f2a --days 14
gomapping check                      # test every connection
gomapping once                       # one pass, then exit
```

## Updating

- **Database**: paste the new `supabase/schema.sql` into the SQL Editor and run it. It upgrades in place.
- **Server functions and watcher**: copy the new `gomapping-portal` folder to the Proxmox host and run `bash setup/install-proxmox.sh` (add `--functions-only` to redeploy only the functions). It keeps your answers, copies the new code into the VM and restarts the watcher.
- **Website**: push to GitHub; Pages republishes in a minute or two.
- **A new NAS, key or address**: `bash setup/install-proxmox.sh --reconfigure`.

## Troubleshooting

| What you see | Look at |
|--------------|---------|
| Customers don't get sign-up emails | Step 3; Supabase **Authentication > Logs** |
| Uploads fail at once | R2 CORS (step 4, origin must match the portal exactly); `r2-sign` logs in Supabase |
| Jobs sit at "In the queue" | On the VM: `sudo journalctl -u gomapping-watcher -f`; `sudo gomapping check` |
| The installer says a check FAILED | The Quick start's "If something goes wrong" table; fix it and run the installer again |
| The installer can't reach the VM | The VM's console in Proxmox; check the address, gateway and bridge with `--reconfigure` |
| A job shows Failed | Admin view shows the reason; **Retry processing** uses the NAS copy of the photos |
| Pay button says the page couldn't be made | `payments` logs in Supabase; the Stripe secret key (step 7) |
| Paid, but the job still says Waiting for payment | Stripe webhook deliveries (step 10) and `stripe-webhook` logs. A bank debit stays pending for a few days. The job history says "A payment arrived that does not match the bill" if the amount was off. |
| Supabase project paused | The watcher wasn't running for a week. Restore it from the Supabase dashboard. |

## Where everything is

| Folder | What |
|--------|------|
| `index.html`, `css/`, `js/` | The portal |
| `supabase/schema.sql` | Database, security rules and all the admin and billing functions |
| `supabase/functions/` | `r2-sign`, `payments`, `stripe-webhook` |
| `watcher/` | The Python watcher, its tests, config template, systemd unit and NodeODM compose file |
| `setup/install-proxmox.sh` | The installer you run on the Proxmox host |
| `setup/vm-setup.sh`, `setup/deploy-functions.sh` | Run inside the VM by the installer |
| `setup/1-portal-config.sh`, `setup/2-supabase-functions.sh`, `setup/r2-cors.json` | Website config and functions deploy from your own computer; R2 CORS policy |
| `setup/manual/` | The old step-by-step VM scripts, replaced by the installer, kept for a VM you set up by hand |
| `docs/QUICK-START.md` | The short version of steps 6 and 7 |
| `docs/PLAN.md` | How it fits together |
