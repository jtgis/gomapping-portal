-- ==========================================================================
-- gomapping drone portal (gomapping-portal): Supabase schema
-- Run once in the Supabase SQL editor (Dashboard > SQL Editor > New query).
-- Safe to re-run: it creates what's missing and replaces functions/policies.
-- ==========================================================================

-- --------------------------------------------------------------------------
-- Profiles: one row per auth user. is_admin is set by hand for your account.
-- --------------------------------------------------------------------------
create table if not exists public.profiles (
    id          uuid primary key references auth.users (id) on delete cascade,
    email       text,
    full_name   text,
    company     text,
    phone       text,
    is_admin    boolean not null default false,
    created_at  timestamptz not null default now()
);

-- Create a profile row whenever someone signs up.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
    insert into public.profiles (id, email, full_name, company, phone)
    values (
        new.id,
        new.email,
        new.raw_user_meta_data ->> 'full_name',
        new.raw_user_meta_data ->> 'company',
        new.raw_user_meta_data ->> 'phone'
    )
    on conflict (id) do nothing;
    return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
    after insert on auth.users
    for each row execute function public.handle_new_user();

-- True when the signed-in user is an admin. security definer so policies on
-- profiles can call it without recursing into their own RLS.
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
    select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

-- --------------------------------------------------------------------------
-- Settings: a single row, admin only. Used for expiry defaults and quoting.
-- --------------------------------------------------------------------------
create table if not exists public.settings (
    id                       int primary key default 1 check (id = 1),
    default_expiry_days      int     not null default 30,
    max_upload_gb            numeric not null default 20,
    home_lat                 double precision,
    home_lon                 double precision,
    quote_base_fee           numeric not null default 150,     -- call-out fee ($)
    quote_per_ha             numeric not null default 8,       -- $ per hectare flown
    quote_min_ha             numeric not null default 2,       -- charge at least this many ha
    quote_per_km             numeric not null default 0.75,    -- $ per km driven (round trip)
    quote_road_per_100m      numeric not null default 10,      -- $ per 100 m walk-in from the nearest road
    quote_free_km            numeric not null default 25,      -- one-way km included in the base fee
    tax_rate                 numeric not null default 0,       -- % added to bills, e.g. 15 for NB HST once you are registered
    tax_label                text    not null default 'HST',
    -- Your price list: extra products and services. Each item is
    -- {"id": "...", "label": "...", "price": 0, "unit": "each", "customer": true}.
    -- customer = true lets customers tick it when they make a request.
    price_list               jsonb   not null default '[]'::jsonb check (jsonb_typeof(price_list) = 'array'),
    updated_at               timestamptz not null default now()
);
insert into public.settings (id) values (1) on conflict (id) do nothing;
-- Upgrades for databases made from an earlier version of this file.
alter table public.settings add column if not exists tax_rate  numeric not null default 0;
alter table public.settings add column if not exists tax_label text    not null default 'HST';
alter table public.settings add column if not exists price_list jsonb  not null default '[]'::jsonb
    check (jsonb_typeof(price_list) = 'array');

-- --------------------------------------------------------------------------
-- Jobs: both flight requests (kind = 'flight') and processing requests
-- (kind = 'process').
--
-- Flight statuses:   requested -> quoted -> accepted | declined
--                    accepted -> scheduled -> flown (-> a linked process job)
--                    any -> cancelled
-- Process statuses:  uploading -> submitted -> downloading -> processing
--                    -> awaiting_approval -> (free) approved | (billed) awaiting_payment
--                    awaiting_payment -> (paid by card or marked paid) approved
--                    approved -> publishing -> delivered -> expired
--                    delivered/expired -> republish -> publishing
--                    awaiting_approval -> rejected;  any -> failed | cancelled
-- --------------------------------------------------------------------------
create table if not exists public.jobs (
    id                  uuid primary key default gen_random_uuid(),
    customer_id         uuid not null references public.profiles (id) on delete cascade,
    kind                text not null check (kind in ('flight', 'process')),
    status              text not null,
    title               text not null check (char_length(title) between 1 and 120),
    notes               text check (char_length(notes) <= 4000),
    area                jsonb,                 -- GeoJSON Polygon/MultiPolygon (flight requests, optional for process)
    area_ha             numeric,
    wanted_by           date,
    products            text[] not null default '{orthophoto}',  -- what the customer wants
    -- quoting
    quote_amount        numeric,
    quote_note          text,
    quoted_at           timestamptz,
    responded_at        timestamptz,
    scheduled_for       date,
    -- processing
    linked_job_id       uuid references public.jobs (id) on delete set null,
    upload_count        int not null default 0,
    upload_bytes        bigint not null default 0,
    odm_options         jsonb not null default '{}'::jsonb,   -- admin overrides, e.g. {"dsm": true}
    progress            int check (progress between 0 and 100),
    stage_note          text,                  -- short human-readable status from the watcher
    nas_path            text,                  -- set by the watcher; admin only in the UI
    results             jsonb not null default '[]'::jsonb,   -- [{name, key, size, kind}]
    preview             jsonb,                 -- {key, bounds:[[s,w],[n,e]]}
    expiry_days         int,                   -- chosen at approval; null means settings default
    results_expires_at  timestamptz,
    error               text,
    processing          text not null default 'odm' check (processing in ('odm', 'none')),
                                               -- 'none': no OpenDroneMap run, only files you upload yourself
    -- billing: results only upload once the bill is paid or the job is free
    billing             text not null default 'none' check (billing in ('none', 'free', 'due', 'paid')),
    bill_items          jsonb not null default '[]'::jsonb,   -- [{description, qty, unit_price, amount, product_id}]
    bill_tax_label      text,
    bill_tax_rate       numeric,
    bill_subtotal       numeric,
    bill_tax            numeric,
    bill_amount         numeric,               -- total the customer pays, CAD
    bill_note           text,
    billed_at           timestamptz,
    paid_at             timestamptz,
    paid_method         text,                  -- card, bank debit, e-Transfer, cash, cheque, other
    payment_ref         text,                  -- Stripe Checkout session id (admin only)
    created_at          timestamptz not null default now(),
    updated_at          timestamptz not null default now(),
    constraint jobs_status_ok check (
        (kind = 'flight' and status in
            ('requested','quoted','accepted','declined','scheduled','flown','cancelled'))
        or
        (kind = 'process' and status in
            ('uploading','submitted','downloading','processing','awaiting_approval','awaiting_payment',
             'approved','publishing','delivered','expired','republish','rejected','failed','cancelled'))
    )
);
-- Upgrades for databases made from an earlier version of this file.
alter table public.jobs add column if not exists billing text not null default 'none'
    check (billing in ('none', 'free', 'due', 'paid'));
alter table public.jobs add column if not exists processing text not null default 'odm'
    check (processing in ('odm', 'none'));
alter table public.jobs add column if not exists bill_items jsonb not null default '[]'::jsonb;
alter table public.jobs add column if not exists bill_tax_label text;
alter table public.jobs add column if not exists bill_tax_rate  numeric;
alter table public.jobs add column if not exists bill_subtotal numeric;
alter table public.jobs add column if not exists bill_tax      numeric;
alter table public.jobs add column if not exists bill_amount   numeric;
alter table public.jobs add column if not exists bill_note     text;
alter table public.jobs add column if not exists billed_at     timestamptz;
alter table public.jobs add column if not exists paid_at       timestamptz;
alter table public.jobs add column if not exists paid_method   text;
alter table public.jobs add column if not exists payment_ref   text;
alter table public.jobs drop constraint if exists jobs_status_ok;
alter table public.jobs add constraint jobs_status_ok check (
    (kind = 'flight' and status in
        ('requested','quoted','accepted','declined','scheduled','flown','cancelled'))
    or
    (kind = 'process' and status in
        ('uploading','submitted','downloading','processing','awaiting_approval','awaiting_payment',
         'approved','publishing','delivered','expired','republish','rejected','failed','cancelled')));
create index if not exists jobs_customer_idx on public.jobs (customer_id, created_at desc);
create index if not exists jobs_status_idx   on public.jobs (status);

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;

drop trigger if exists jobs_touch on public.jobs;
create trigger jobs_touch before update on public.jobs
    for each row execute function public.touch_updated_at();

-- Files uploaded for a process job (written by the r2-sign edge function).
-- role 'raw': the customer's (or your) drone photos, under raw/<job>/ in R2.
-- role 'custom': finished files you add yourself, under custom/<job>/ in R2.
-- The watcher moves custom files to the NAS and deletes these rows once moved.
create table if not exists public.job_files (
    id          bigint generated always as identity primary key,
    job_id      uuid not null references public.jobs (id) on delete cascade,
    key         text not null,
    name        text not null,
    size        bigint not null,
    role        text not null default 'raw' check (role in ('raw', 'custom')),
    created_at  timestamptz not null default now(),
    unique (job_id, key)
);
alter table public.job_files add column if not exists role text not null default 'raw'
    check (role in ('raw', 'custom'));

-- Event log shown on each job (customer sees their own; admin sees all).
create table if not exists public.job_events (
    id          bigint generated always as identity primary key,
    job_id      uuid not null references public.jobs (id) on delete cascade,
    at          timestamptz not null default now(),
    actor       text not null default 'system',   -- 'customer' | 'admin' | 'watcher' | 'system'
    message     text not null check (char_length(message) <= 1000)
);
create index if not exists job_events_job_idx on public.job_events (job_id, at);

-- --------------------------------------------------------------------------
-- Row level security
-- Customers can read their own rows and create new requests. Every other
-- change a customer makes goes through the functions further down, so they
-- can't edit prices, statuses or expiry dates directly.
-- The watcher uses the service_role key, which bypasses RLS.
-- --------------------------------------------------------------------------
alter table public.profiles   enable row level security;
alter table public.settings   enable row level security;
alter table public.jobs       enable row level security;
alter table public.job_files  enable row level security;
alter table public.job_events enable row level security;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select
    using (id = auth.uid() or public.is_admin());

drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles for update
    using (id = auth.uid() or public.is_admin())
    with check (id = auth.uid() or public.is_admin());

-- Customers may only change their own contact details, never is_admin.
revoke update on public.profiles from authenticated;
grant update (full_name, company, phone) on public.profiles to authenticated;

drop policy if exists settings_admin on public.settings;
create policy settings_admin on public.settings for all
    using (public.is_admin()) with check (public.is_admin());

drop policy if exists jobs_select on public.jobs;
create policy jobs_select on public.jobs for select
    using (customer_id = auth.uid() or public.is_admin());

drop policy if exists jobs_insert on public.jobs;
create policy jobs_insert on public.jobs for insert
    with check (
        customer_id = auth.uid()
        and (
            (kind = 'flight'  and status = 'requested' and area is not null)
            or (kind = 'process' and status = 'uploading')
        )
        and quote_amount is null and results = '[]'::jsonb and nas_path is null
        and results_expires_at is null and upload_count = 0 and upload_bytes = 0
        and odm_options = '{}'::jsonb and linked_job_id is null
        and processing = 'odm' and billing = 'none' and bill_items = '[]'::jsonb
        and bill_amount is null and paid_at is null and payment_ref is null
    );

drop policy if exists jobs_admin_update on public.jobs;
create policy jobs_admin_update on public.jobs for update
    using (public.is_admin()) with check (public.is_admin());

drop policy if exists jobs_admin_delete on public.jobs;
create policy jobs_admin_delete on public.jobs for delete
    using (public.is_admin());

drop policy if exists job_files_select on public.job_files;
create policy job_files_select on public.job_files for select
    using (public.is_admin() or (role = 'raw' and exists (select 1 from public.jobs j
                   where j.id = job_id and j.customer_id = auth.uid())));

drop policy if exists job_events_select on public.job_events;
create policy job_events_select on public.job_events for select
    using (exists (select 1 from public.jobs j
                   where j.id = job_id and (j.customer_id = auth.uid() or public.is_admin())));

drop policy if exists job_events_admin_insert on public.job_events;
create policy job_events_admin_insert on public.job_events for insert
    with check (public.is_admin());

-- Hide the NAS path from customers: column privileges apply on top of RLS.
revoke select on public.jobs from anon, authenticated;
grant select (
    id, customer_id, kind, status, title, notes, area, area_ha, wanted_by, products,
    quote_amount, quote_note, quoted_at, responded_at, scheduled_for, linked_job_id,
    upload_count, upload_bytes, progress, stage_note, results, preview, expiry_days,
    results_expires_at, processing, billing, bill_items, bill_tax_label, bill_tax_rate,
    bill_subtotal, bill_tax, bill_amount, bill_note, billed_at, paid_at, paid_method,
    created_at, updated_at
) on public.jobs to authenticated;
-- Admin-only columns (nas_path, odm_options, error, payment_ref) are read through
-- admin_jobs() and admin_job_extra() below.

-- --------------------------------------------------------------------------
-- Customer actions (security definer, each checks ownership and state)
-- --------------------------------------------------------------------------
create or replace function public.log_event(p_job uuid, p_actor text, p_message text)
returns void language sql security definer set search_path = public as $$
    insert into public.job_events (job_id, actor, message) values (p_job, p_actor, p_message);
$$;
revoke execute on function public.log_event(uuid, text, text) from public, anon, authenticated;

-- Called by the portal once every file of a process job has been uploaded.
create or replace function public.submit_upload(p_job uuid)
returns void language plpgsql security definer set search_path = public as $$
declare j public.jobs;
begin
    select * into j from public.jobs where id = p_job for update;
    if j.id is null or (j.customer_id is distinct from auth.uid() and not public.is_admin()) then
        raise exception 'Job not found';
    end if;
    if j.status <> 'uploading' then raise exception 'This job is not waiting for an upload'; end if;
    if j.processing = 'odm' and not exists (select 1 from public.job_files where job_id = p_job and role = 'raw') then
        raise exception 'No photos have been uploaded yet';
    end if;
    if j.processing = 'none' and not exists (select 1 from public.job_files where job_id = p_job and role = 'custom') then
        raise exception 'Add at least one file first';
    end if;
    update public.jobs set status = 'submitted', stage_note = 'Waiting in the processing queue'
        where id = p_job;
    perform public.log_event(p_job, case when j.customer_id = auth.uid() then 'customer' else 'admin' end,
        'Imagery uploaded and submitted for processing');
end $$;

create or replace function public.respond_to_quote(p_job uuid, p_accept boolean)
returns void language plpgsql security definer set search_path = public as $$
declare j public.jobs;
begin
    select * into j from public.jobs where id = p_job for update;
    if j.id is null or j.customer_id is distinct from auth.uid() then raise exception 'Job not found'; end if;
    if j.status <> 'quoted' then raise exception 'There is no open quote on this job'; end if;
    update public.jobs
        set status = case when p_accept then 'accepted' else 'declined' end,
            responded_at = now()
        where id = p_job;
    perform public.log_event(p_job, 'customer',
        case when p_accept then 'Quote accepted' else 'Quote declined' end);
end $$;

create or replace function public.cancel_job(p_job uuid)
returns void language plpgsql security definer set search_path = public as $$
declare j public.jobs;
begin
    select * into j from public.jobs where id = p_job for update;
    if j.id is null or j.customer_id is distinct from auth.uid() then raise exception 'Job not found'; end if;
    if j.status not in ('requested', 'quoted', 'uploading', 'submitted') then
        raise exception 'This job can no longer be cancelled from the portal';
    end if;
    update public.jobs set status = 'cancelled' where id = p_job;
    perform public.log_event(p_job, 'customer', 'Cancelled by the customer');
end $$;

-- Functions are callable by everyone by default; only signed-in users need these.
revoke execute on function public.submit_upload(uuid)            from public, anon;
revoke execute on function public.respond_to_quote(uuid, boolean) from public, anon;
revoke execute on function public.cancel_job(uuid)               from public, anon;
grant execute on function public.submit_upload(uuid)            to authenticated;
grant execute on function public.respond_to_quote(uuid, boolean) to authenticated;
grant execute on function public.cancel_job(uuid)               to authenticated;

-- --------------------------------------------------------------------------
-- Admin view: jobs with the customer's contact details and the NAS path.
-- --------------------------------------------------------------------------
drop function if exists public.admin_jobs();
create or replace function public.admin_jobs()
returns table (
    id uuid, kind text, status text, title text, customer_email text, customer_name text,
    customer_company text, customer_phone text, area_ha numeric, nas_path text,
    results_expires_at timestamptz, processing text, billing text, bill_amount numeric,
    created_at timestamptz, updated_at timestamptz
) language plpgsql stable security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    return query
        select j.id, j.kind, j.status, j.title, p.email, p.full_name, p.company, p.phone,
               j.area_ha, j.nas_path, j.results_expires_at, j.processing, j.billing, j.bill_amount,
               j.created_at, j.updated_at
        from public.jobs j join public.profiles p on p.id = j.customer_id
        order by j.created_at desc;
end $$;
grant execute on function public.admin_jobs() to authenticated;

-- Admin-only columns for one job.
drop function if exists public.admin_job_extra(uuid);
create or replace function public.admin_job_extra(p_job uuid)
returns table (nas_path text, odm_options jsonb, error text, customer_email text, customer_name text,
               customer_company text, customer_phone text, payment_ref text)
language plpgsql stable security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    return query
        select j.nas_path, j.odm_options, j.error, p.email, p.full_name, p.company, p.phone, j.payment_ref
        from public.jobs j join public.profiles p on p.id = j.customer_id
        where j.id = p_job;
end $$;
grant execute on function public.admin_job_extra(uuid) to authenticated;

-- Admin actions that also write an event line.
create or replace function public.admin_set_status(p_job uuid, p_status text, p_message text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    update public.jobs set status = p_status where id = p_job;
    perform public.log_event(p_job, 'admin', coalesce(p_message, 'Status changed to ' || p_status));
end $$;
grant execute on function public.admin_set_status(uuid, text, text) to authenticated;

create or replace function public.admin_send_quote(p_job uuid, p_amount numeric, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    update public.jobs
        set status = 'quoted', quote_amount = p_amount, quote_note = p_note, quoted_at = now()
        where id = p_job and kind = 'flight' and status in ('requested', 'quoted');
    if not found then raise exception 'This job is not waiting for a quote'; end if;
    perform public.log_event(p_job, 'admin', 'Quote sent: $' || to_char(p_amount, 'FM999999990.00'));
end $$;
grant execute on function public.admin_send_quote(uuid, numeric, text) to authenticated;

-- --------------------------------------------------------------------------
-- Billing. A bill is a list of lines, each {description, qty, unit_price},
-- plus tax from settings. The customer sees every line, and so does the
-- Stripe checkout page and receipt.
-- --------------------------------------------------------------------------

-- Checks and tidies bill lines, and works out each line's amount.
create or replace function public.bill_clean(p_items jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
declare it jsonb; res jsonb := '[]'::jsonb; d text; q numeric; u numeric; total numeric := 0;
begin
    if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
        raise exception 'Add at least one line to the bill';
    end if;
    if jsonb_array_length(p_items) > 30 then raise exception 'A bill can have at most 30 lines'; end if;
    for it in select * from jsonb_array_elements(p_items) loop
        d := btrim(coalesce(it ->> 'description', ''));
        begin
            q := coalesce((it ->> 'qty')::numeric, 1);
            u := (it ->> 'unit_price')::numeric;
        exception when others then
            raise exception 'Each bill line needs a number for quantity and price';
        end;
        if char_length(d) not between 1 and 200 then raise exception 'Each bill line needs a description (up to 200 characters)'; end if;
        if q is null or q <= 0 or q > 10000 then raise exception 'Quantity on "%" must be more than 0', d; end if;
        if u is null or u < 0 or u > 100000 then raise exception 'Price on "%" must be between $0 and $100,000', d; end if;
        res := res || jsonb_build_object(
            'description', d, 'qty', round(q, 3), 'unit_price', round(u, 2),
            'amount', round(round(q, 3) * round(u, 2), 2),
            'product_id', nullif(btrim(coalesce(it ->> 'product_id', '')), ''));
        total := total + round(round(q, 3) * round(u, 2), 2);
    end loop;
    if total > 100000 then raise exception 'The bill must be under $100,000'; end if;
    return res;
end $$;
revoke execute on function public.bill_clean(jsonb) from public, anon;

-- Puts a bill on a job: lines, subtotal, tax and total. Internal helper.
create or replace function public.bill_set(p_job uuid, p_items jsonb, p_note text)
returns numeric language plpgsql security definer set search_path = public as $$
declare items jsonb; sub numeric; rate numeric; label text; tax numeric;
begin
    items := public.bill_clean(p_items);
    select coalesce(sum((x ->> 'amount')::numeric), 0) into sub from jsonb_array_elements(items) x;
    select tax_rate, tax_label into rate, label from public.settings where id = 1;
    tax := round(sub * coalesce(rate, 0) / 100, 2);
    update public.jobs set billing = 'due', bill_items = items, bill_subtotal = sub,
            bill_tax_rate = coalesce(rate, 0), bill_tax_label = label, bill_tax = tax,
            bill_amount = sub + tax, bill_note = p_note, billed_at = now(),
            paid_at = null, paid_method = null, payment_ref = null
        where id = p_job;
    return sub + tax;
end $$;
revoke execute on function public.bill_set(uuid, jsonb, text) from public, anon, authenticated;

-- The approval step. Free: the watcher uploads the results right away.
-- With bill lines: the job waits for payment, and only then uploads.
drop function if exists public.admin_approve(uuid, int);
drop function if exists public.admin_approve(uuid, int, numeric, boolean, text);
create or replace function public.admin_approve(p_job uuid, p_expiry_days int, p_items jsonb default '[]'::jsonb,
                                                p_free boolean default false, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare total numeric;
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    if p_expiry_days is null or p_expiry_days < 1 or p_expiry_days > 3650 then
        raise exception 'Expiry must be between 1 and 3650 days';
    end if;
    perform 1 from public.jobs where id = p_job and status = 'awaiting_approval' for update;
    if not found then raise exception 'This job is not waiting for approval'; end if;
    if p_free or p_items is null or jsonb_array_length(p_items) = 0 then
        update public.jobs set status = 'approved', expiry_days = p_expiry_days, billing = 'free',
                bill_items = '[]'::jsonb, bill_subtotal = null, bill_tax = null, bill_amount = null,
                bill_tax_rate = null, bill_tax_label = null, bill_note = p_note
            where id = p_job;
        perform public.log_event(p_job, 'admin',
            'No charge. Results approved for upload, available for ' || p_expiry_days || ' days');
    else
        total := public.bill_set(p_job, p_items, p_note);
        if total <= 0 then
            raise exception 'This bill comes to $0. Tick Free job instead';
        end if;
        update public.jobs set status = 'awaiting_payment', expiry_days = p_expiry_days where id = p_job;
        perform public.log_event(p_job, 'admin',
            'Bill sent: ' || '$' || to_char(total, 'FM999999990.00') || '. Results upload once it is paid.');
    end if;
end $$;
grant execute on function public.admin_approve(uuid, int, jsonb, boolean, text) to authenticated;

-- Change the lines on a bill that hasn't been paid yet.
drop function if exists public.admin_change_bill(uuid, numeric, text);
create or replace function public.admin_change_bill(p_job uuid, p_items jsonb, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare total numeric; old_note text;
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    select bill_note into old_note from public.jobs
        where id = p_job and status = 'awaiting_payment' and billing = 'due' for update;
    if not found then raise exception 'This job has no unpaid bill'; end if;
    total := public.bill_set(p_job, p_items, coalesce(p_note, old_note));
    if total <= 0 then raise exception 'This bill comes to $0. Use Make it free instead'; end if;
    perform public.log_event(p_job, 'admin', 'Bill changed to ' || '$' || to_char(total, 'FM999999990.00'));
end $$;
grant execute on function public.admin_change_bill(uuid, jsonb, text) to authenticated;

-- Paid some other way (e-Transfer, cash, cheque): record it and let the upload go ahead.
create or replace function public.admin_mark_paid(p_job uuid, p_method text, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    if p_method is null or char_length(p_method) not between 1 and 40 then raise exception 'Say how it was paid'; end if;
    update public.jobs set status = 'approved', billing = 'paid', paid_at = now(), paid_method = p_method
        where id = p_job and status = 'awaiting_payment' and billing = 'due';
    if not found then raise exception 'This job has no unpaid bill'; end if;
    perform public.log_event(p_job, 'admin', 'Payment received (' || p_method || '). Results are being uploaded.'
        || coalesce(' ' || p_note, ''));
end $$;
grant execute on function public.admin_mark_paid(uuid, text, text) to authenticated;

-- Drop the bill and upload for free.
create or replace function public.admin_make_free(p_job uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    update public.jobs set status = 'approved', billing = 'free', bill_items = '[]'::jsonb, bill_subtotal = null,
            bill_tax = null, bill_amount = null, bill_tax_rate = null, bill_tax_label = null, payment_ref = null
        where id = p_job and status = 'awaiting_payment' and billing = 'due';
    if not found then raise exception 'This job has no unpaid bill'; end if;
    perform public.log_event(p_job, 'admin', 'No charge for this job. Results are being uploaded.');
end $$;
grant execute on function public.admin_make_free(uuid) to authenticated;

-- Called only by the stripe-webhook function (service role) when Stripe says a
-- Checkout payment succeeded. Checks the job, the amount and the currency.
create or replace function public.stripe_payment_received(p_job uuid, p_amount_cents bigint, p_currency text,
                                                          p_ref text, p_method text)
returns text language plpgsql security definer set search_path = public as $$
declare j public.jobs;
begin
    select * into j from public.jobs where id = p_job for update;
    if j.id is null then return 'no such job'; end if;
    if j.billing = 'paid' then return 'already paid'; end if;
    if j.status <> 'awaiting_payment' or j.billing <> 'due' then
        perform public.log_event(p_job, 'system', 'A card payment arrived for a job with no open bill. Check Stripe.');
        return 'no open bill';
    end if;
    if lower(p_currency) <> 'cad' or p_amount_cents <> round(j.bill_amount * 100) then
        perform public.log_event(p_job, 'system', 'A payment arrived that does not match the bill. Check Stripe.');
        return 'amount mismatch';
    end if;
    update public.jobs set status = 'approved', billing = 'paid', paid_at = now(),
            paid_method = coalesce(p_method, 'card'), payment_ref = p_ref
        where id = p_job;
    perform public.log_event(p_job, 'system', 'Payment received. Results are being uploaded.');
    return 'ok';
end $$;
revoke execute on function public.stripe_payment_received(uuid, bigint, text, text, text) from public, anon, authenticated;
grant execute on function public.stripe_payment_received(uuid, bigint, text, text, text) to service_role;

-- Change the expiry date of results that are already up.
create or replace function public.admin_set_expiry(p_job uuid, p_expires timestamptz)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    update public.jobs set results_expires_at = p_expires
        where id = p_job and status = 'delivered';
    if not found then raise exception 'Only delivered results have an expiry date to change'; end if;
    perform public.log_event(p_job, 'admin',
        'Results now available until ' || to_char(p_expires at time zone 'America/Moncton', 'YYYY-MM-DD'));
end $$;
grant execute on function public.admin_set_expiry(uuid, timestamptz) to authenticated;

-- Put results back up from the NAS copy (after they expired, or to refresh).
create or replace function public.admin_republish(p_job uuid, p_expiry_days int)
returns void language plpgsql security definer set search_path = public as $$
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    update public.jobs set status = 'republish', expiry_days = p_expiry_days
        where id = p_job and status in ('delivered', 'expired', 'rejected');
    if not found then raise exception 'This job has no results to put back up'; end if;
    perform public.log_event(p_job, 'admin', 'Results queued to be put back up from the NAS');
end $$;
grant execute on function public.admin_republish(uuid, int) to authenticated;

-- After a flight: make a processing job for the same customer, linked to the
-- flight request, so you can upload your imagery into it from the portal.
create or replace function public.admin_create_process_job(p_flight uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare f public.jobs; new_id uuid;
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    select * into f from public.jobs where id = p_flight and kind = 'flight';
    if f.id is null then raise exception 'Flight request not found'; end if;
    insert into public.jobs (customer_id, kind, status, title, notes, area, area_ha, products, linked_job_id,
                             quote_amount, quote_note)
        values (f.customer_id, 'process', 'uploading', f.title || ' (processing)', f.notes,
                f.area, f.area_ha, f.products, f.id, f.quote_amount, f.quote_note)
        returning id into new_id;
    update public.jobs set status = 'flown', linked_job_id = new_id where id = f.id;
    perform public.log_event(f.id, 'admin', 'Area flown; processing job created');
    perform public.log_event(new_id, 'admin', 'Created from the flight request');
    return new_id;
end $$;
grant execute on function public.admin_create_process_job(uuid) to authenticated;

-- --------------------------------------------------------------------------
-- Price list items that customers can tick when they make a request.
-- --------------------------------------------------------------------------
create or replace function public.customer_products()
returns jsonb language sql stable security definer set search_path = public as $$
    select coalesce(jsonb_agg(jsonb_build_object('id', x ->> 'id', 'label', x ->> 'label',
                                                 'price', x -> 'price', 'unit', x ->> 'unit')), '[]'::jsonb)
    from public.settings s, jsonb_array_elements(s.price_list) x
    where s.id = 1 and coalesce((x ->> 'customer')::boolean, false);
$$;
revoke execute on function public.customer_products() from public, anon;
grant execute on function public.customer_products() to authenticated;

-- A job you start yourself for a customer who already has an account: for
-- custom work (processing 'none', you upload the finished files) or for
-- imagery you upload for them (processing 'odm').
create or replace function public.admin_create_job(p_customer_email text, p_title text, p_notes text default null,
                                                   p_processing text default 'none')
returns uuid language plpgsql security definer set search_path = public as $$
declare cust uuid; new_id uuid;
begin
    if not public.is_admin() then raise exception 'Admins only'; end if;
    if p_processing not in ('odm', 'none') then raise exception 'Processing must be odm or none'; end if;
    select id into cust from public.profiles where lower(email) = lower(btrim(p_customer_email));
    if cust is null then raise exception 'No account with that email. Ask the customer to sign up first.'; end if;
    insert into public.jobs (customer_id, kind, status, title, notes, processing, products)
        values (cust, 'process', 'uploading', btrim(p_title), nullif(btrim(coalesce(p_notes, '')), ''), p_processing,
                case when p_processing = 'none' then '{}'::text[] else '{orthophoto}'::text[] end)
        returning id into new_id;
    perform public.log_event(new_id, 'admin', 'Job created by ' ||
        case when p_processing = 'none' then 'the admin for custom files' else 'the admin' end);
    return new_id;
end $$;
revoke execute on function public.admin_create_job(text, text, text, text) from public, anon;
grant execute on function public.admin_create_job(text, text, text, text) to authenticated;

-- --------------------------------------------------------------------------
-- After the schema runs, make your own account an admin (sign up in the
-- portal first, then run this with your email):
--
--   update public.profiles set is_admin = true where email = 'you@example.com';
-- --------------------------------------------------------------------------
