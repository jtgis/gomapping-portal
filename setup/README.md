# Setup scripts

The [Quick start](../docs/QUICK-START.md) and the [build book](../docs/BUILD-BOOK.md) say when to run each one.

| Script | Where | Build book step | What it does |
|--------|-------|-----------------|--------------|
| `r2-cors.json` | Cloudflare dashboard | 4 | Paste into the R2 bucket's CORS policy so browsers can upload and download |
| `install-proxmox.sh` | The Proxmox host, as root | 7, 10, 14 | The installer. Makes the processing VM, installs NodeODM and the watcher in it, mounts the NAS, writes the watcher's config, checks every connection and starts it. Optionally stores the functions' secrets in Supabase and deploys them. Asks only for what it can't work out and keeps answers in `/root/gomapping-install.conf`. Safe to run again. Try `--dry-run` first; `--help` lists the options. |
| `vm-setup.sh` | Inside the VM (the installer runs it) | 7 | Packages, NodeODM, watcher, NAS mount, connection check, service start |
| `deploy-functions.sh` | Inside the VM (the installer runs it) | 7, 10, 14 | Installs the Supabase CLI (checksum checked), sets the functions' secrets, deploys `r2-sign`, `payments`, `stripe-webhook`, then deletes the token and keys from the VM |
| `1-portal-config.sh` | Your computer | 8 | Puts your Supabase URL and public key into `js/config.js`. Refuses a secret key. |
| `2-supabase-functions.sh` | Your computer | 7 (if you'd rather) | Deploys the functions with the Supabase CLI on your own computer, in place of the installer's optional step |
| `manual/` | A VM you set up yourself | | The old step-by-step scripts (`3-vm-install.sh`, `4-nas-mount.sh`, `5-vm-start.sh`, `update-watcher.sh`), replaced by the installer |

Things no script can do for you, because they need your own accounts: making the Supabase, Cloudflare, Stripe, email sender and GitHub accounts, adding DNS records, running `supabase/schema.sql` in the SQL editor, and setting yourself as admin. The build book walks through each one.
