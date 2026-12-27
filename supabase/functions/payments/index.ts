// ==========================================================================
// payments: makes a Stripe Checkout page for a job's unpaid bill.
//
//   POST { action: "checkout", job_id }  ->  { url }
//
// Called by the portal when the customer presses Pay now. The page is made
// fresh each time (Stripe pages expire after 24 hours), and lists every line
// of the bill plus tax, so the customer's Stripe receipt is itemized too.
// The job only moves on once Stripe tells the stripe-webhook function that
// the payment went through; nothing here marks anything paid.
//
// Secrets: STRIPE_SECRET_KEY (sk_test_... or sk_live_...), PORTAL_URL
// (e.g. https://drone.gomapping.ca/), optionally ALLOWED_ORIGIN.
// ==========================================================================

import { createClient } from "npm:@supabase/supabase-js@2";

const env = (k: string) => {
  const v = Deno.env.get(k);
  if (!v) throw new Error(`Missing secret ${k}`);
  return v;
};

const cors = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") ?? "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

type BillLine = { description: string; qty: number; unit_price: number; amount: number };

const cents = (n: number) => Math.round(Number(n) * 100);

function lineName(l: BillLine): string {
  const qty = Number(l.qty);
  const name = qty === 1 ? l.description : `${l.description} (${qty} x $${Number(l.unit_price).toFixed(2)})`;
  return name.slice(0, 250);
}

// Builds the form body Stripe's API expects (it takes form fields, not JSON).
export function checkoutForm(job: {
  id: string; title: string; bill_items: BillLine[]; bill_tax: number; bill_tax_label: string | null;
  bill_tax_rate: number | null; bill_amount: number; billed_at: string;
}, email: string | null, portal: string): URLSearchParams {
  const f = new URLSearchParams();
  const base = portal.replace(/#.*$/, "");
  f.set("mode", "payment");
  f.set("success_url", `${base}#job=${job.id}&paid=1`);
  f.set("cancel_url", `${base}#job=${job.id}`);
  f.set("client_reference_id", job.id);
  f.set("metadata[job_id]", job.id);
  f.set("payment_intent_data[metadata][job_id]", job.id);
  f.set("payment_intent_data[description]", job.title.slice(0, 200));
  if (email) f.set("customer_email", email);
  let i = 0;
  let total = 0;
  const add = (name: string, amountCents: number) => {
    f.set(`line_items[${i}][quantity]`, "1");
    f.set(`line_items[${i}][price_data][currency]`, "cad");
    f.set(`line_items[${i}][price_data][unit_amount]`, String(amountCents));
    f.set(`line_items[${i}][price_data][product_data][name]`, name);
    total += amountCents;
    i++;
  };
  for (const l of job.bill_items) {
    if (cents(l.amount) > 0) add(lineName(l), cents(l.amount));
  }
  if (cents(job.bill_tax) > 0) {
    const rate = Number(job.bill_tax_rate ?? 0);
    add(`${job.bill_tax_label || "Tax"}${rate ? ` (${rate}%)` : ""}`, cents(job.bill_tax));
  }
  if (i === 0 || total !== cents(job.bill_amount)) {
    throw new Error(`Bill lines (${total}) do not add up to the bill total (${cents(job.bill_amount)})`);
  }
  return f;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  try {
    const auth = req.headers.get("Authorization");
    if (!auth) return json({ error: "Please sign in" }, 401);
    const asUser = createClient(env("SUPABASE_URL"), env("SUPABASE_ANON_KEY"), {
      global: { headers: { Authorization: auth } },
      auth: { persistSession: false },
    });
    const { data: u } = await asUser.auth.getUser();
    if (!u?.user) return json({ error: "Please sign in" }, 401);

    const body = await req.json().catch(() => ({}));
    if (body.action !== "checkout") return json({ error: "Unknown action" }, 400);
    const jobId = String(body.job_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(jobId)) return json({ error: "Bad job id" }, 400);

    // Row level security: a customer only ever sees their own jobs.
    const { data: job } = await asUser.from("jobs")
      .select("id, title, status, billing, bill_items, bill_tax, bill_tax_label, bill_tax_rate, bill_amount, billed_at")
      .eq("id", jobId).maybeSingle();
    if (!job) return json({ error: "Job not found" }, 404);
    if (job.status !== "awaiting_payment" || job.billing !== "due") {
      return json({ error: "There is nothing to pay on this job" }, 409);
    }

    const form = checkoutForm(job, u.user.email ?? null, env("PORTAL_URL"));
    // Pressing Pay twice within a few hours gives the same Stripe page; a changed
    // bill, or a later visit (Stripe pages expire after 24 hours), gets a new one.
    const slot = Math.floor(Date.now() / (6 * 3600 * 1000));
    const idem = `checkout-${job.id}-${new Date(job.billed_at).getTime()}-${slot}`;
    const r = await fetch("https://api.stripe.com/v1/checkout/sessions", {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${env("STRIPE_SECRET_KEY")}`,
        "Content-Type": "application/x-www-form-urlencoded",
        "Idempotency-Key": idem,
      },
      body: form,
    });
    const session = await r.json();
    if (!r.ok) {
      console.error("Stripe error", r.status, session?.error?.message);
      return json({ error: "The payment page couldn't be made. Please try again later." }, 502);
    }
    return json({ url: session.url });
  } catch (e) {
    console.error(e);
    return json({ error: "Something went wrong on the server" }, 500);
  }
});
