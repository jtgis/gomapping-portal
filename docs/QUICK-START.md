---
title: "gomapping drone portal: quick start"
subtitle: "drone.gomapping.ca · one-run Proxmox installer"
date: "December 27, 2026"
---

# What this does

One script, run as root on your Proxmox host, sets up the whole processing side:

- makes a VM for OpenDroneMap (Ubuntu Server 24.04, a fixed address on your network),
- installs Docker, NodeODM, GDAL and the watcher inside it,
- mounts your NAS share where every job's photos and results are kept,
- writes the watcher's settings, tests every connection and starts it,
- and, if you want, stores the server-function secrets in Supabase and deploys the three functions, so you don't need the Supabase CLI on your own computer.

It asks only for what it can't work out. Your answers are kept in `/root/gomapping-install.conf` (readable by root only), so running it again asks nothing new.

**Not tested on real hardware yet.** The installer has been checked with a script checker and walked through in its dry-run mode, but it hasn't run on a real Proxmox box. Run `--dry-run` first, then the real thing, and read what it prints.

# Before you run the installer

These need your own accounts, so they're yours to do. Do them in this order. The Build book has the click-by-click steps for each.

| # | Do this | Build book | You'll have |
|---|---------|------------|-------------|
| 1 | Make the Supabase project, run `supabase/schema.sql` in the SQL Editor | Step 2 | Project URL, secret (service_role) key |
| 2 | Make the Cloudflare R2 bucket `gomapping-portal`, paste `setup/r2-cors.json` into its CORS policy, make an API token for it | Step 4 | R2 account ID, access key ID, secret access key |
| 3 | Make the Stripe account and stay in test mode | Step 5 | Stripe test secret key (`sk_test_...`) |
| 4 | Make a Supabase access token (only to deploy the functions from the VM) | Step 7 | A token starting `sbp_` |
| 5 | On the NAS, make a shared folder (for example `drone`) and allow NFS or SMB from the VM's address | Step 6 | NAS address and share or export path, plus user and password for SMB |
| 6 | Pick a free fixed address for the VM, outside your router's DHCP range | Step 7 | For example `192.168.1.60/24` |
| 7 | Copy the `gomapping-portal` folder (or `gomapping-portal.zip`) to the Proxmox host | Step 7 | The folder on the host |

The email sender (step 3), DNS for drone.gomapping.ca and the website (steps 8 and 9) don't block the installer. You can do them before or after.

# Run it

On your own computer, copy the zip to the Proxmox host:

```
scp gomapping-portal.zip root@YOUR-PROXMOX:/root/
```

Then, logged in to the Proxmox host as root:

```
cd /root
unzip gomapping-portal.zip          # if unzip is missing: apt install -y unzip
cd gomapping-portal
bash setup/install-proxmox.sh --dry-run     # walks the questions, changes nothing
bash setup/install-proxmox.sh               # the real run
```

It shows its plan and asks "Go ahead?" before it changes anything. The first run takes roughly 10 to 20 minutes, most of it downloading the Ubuntu image and Docker images.

# What it asks for

Answers in brackets are the defaults; press Enter to take them. Keys and passwords are typed without showing on screen.

| Question | Default | Notes |
|----------|---------|-------|
| New VM or one you have | create | "existing" uses a VM you made yourself (Ubuntu 24.04 or Debian 12/13, SSH as root or a user with no-password sudo) |
| VM ID, name | next free ID, `gomapping-odm` | |
| CPU cores, memory | half the host's cores (4 to 16), 16 GB (32 GB on a 48 GB+ host) | OpenDroneMap wants 4+ cores and 16 GB+ |
| Disk size | 100 GB | Scratch space; finished jobs go to the NAS |
| Proxmox storage, bridge | `local-lvm` (or `local-zfs`), `vmbr0` | |
| VM address, gateway, DNS | a free-looking address high in the host's network, the host's gateway and DNS | Type it with the /size, like `192.168.1.60/24` |
| NAS type, address, share | nfs | NFS asks for the export path (like `/volume1/drone`); SMB asks for the share name, user, password and SMB version |
| Supabase project URL and secret key | | The service_role or `sb_secret_` key. It refuses the public key. |
| R2 account ID, access key ID, secret key, bucket | bucket `gomapping-portal` | |
| Portal address | `https://drone.gomapping.ca/` | Used in approval links |
| ntfy topic | made for you | A long random name; subscribe to it in the ntfy app |
| Email notices | no | Yes asks for your email and the SMTP details from your email sender |
| Deploy the Supabase functions | yes | Asks for the access token (used once, never saved), the Stripe secret key, and the webhook secret (blank the first time) |
| Keep keys in the answers file | yes | No means a rerun asks for them again |

# What you'll see at the end

A summary with the VM's address and the command to log in to it, the NAS mount, whether the watcher is running, your ntfy topic, and the Stripe webhook address if the functions were deployed.

If a connection check fails, the watcher is installed but not started, and the summary says which check failed (Supabase, R2, NAS or NodeODM). Fix it and run the installer again.

# After it finishes

1. **Website settings**: put the Supabase URL and the public (anon) key in `js/config.js`, with `bash setup/1-portal-config.sh` on your computer (Build book step 8).
2. **Publish the site** on GitHub Pages and point `drone` at it in gomapping.ca's DNS (step 9).
3. **Stripe webhook**: add the webhook address from the summary in Stripe, then add its signing secret with `bash setup/install-proxmox.sh --functions-only` (step 10).
4. **Make yourself admin** and set your prices (step 11).
5. **Phone pings**: subscribe to your ntfy topic in the ntfy app (step 12).
6. **Test run** in Stripe test mode (step 13), then **go live** (step 14).
7. **Delete the Supabase access token** you made for the installer, in your Supabase account settings, once the functions are deployed. Make a new one when you need to deploy again.

# Running it again

| Command | When |
|---------|------|
| `bash setup/install-proxmox.sh` | After you copy a newer `gomapping-portal` folder to the host. It reuses the VM, updates the code and restarts the watcher. |
| `bash setup/install-proxmox.sh --reconfigure` | To change any answer (a new NAS, a new key). Every question comes back with your current answer as the default. |
| `bash setup/install-proxmox.sh --functions-only` | To add the Stripe webhook secret, switch to live Stripe keys, or redeploy the functions. |
| `bash setup/install-proxmox.sh --dry-run` | To see what it would do without changing anything. |
| `bash setup/install-proxmox.sh --yes` | To run without questions, using only the answers file. |

You can also edit `/root/gomapping-install.conf` by hand: one `NAME=value` per line. Delete a line to be asked that question again.

The installer never changes the VM's size after it's made. Change cores, memory or disk in the Proxmox web interface.

# If something goes wrong

| What you see | What to do |
|--------------|------------|
| "The VM didn't answer SSH" | Open the VM's console in Proxmox. Usually the address, gateway or bridge is wrong; fix it with `--reconfigure`. To start over, delete the VM in Proxmox and run again. |
| "Supabase refused the service_role key" | Copy the secret key again from Supabase > Project Settings > API keys. |
| "the settings table isn't there" | Run `supabase/schema.sql` in the Supabase SQL Editor (Build book step 2). |
| NAS FAILED, or "couldn't mount" | Check the NAS allows the VM's address, and the export or share name. For NFS, give the watcher's user id (printed) write access. |
| R2 FAILED | The API token must have Object Read and Write on the `gomapping-portal` bucket. |
| NodeODM FAILED | Log in to the VM and run `sudo docker compose -f /opt/gomapping-portal/nodeodm-compose.yml logs`. It can take a minute to start the first time. |
| Functions FAILED | Usually the access token. Make a new one and run `--functions-only`. |

To watch the watcher work: `ssh -i /root/.gomapping/id_ed25519 gmadmin@VM-ADDRESS sudo journalctl -u gomapping-watcher -f`
