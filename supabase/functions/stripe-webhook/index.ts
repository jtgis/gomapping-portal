// ==========================================================================
// stripe-webhook: Stripe calls this when a payment finishes. It checks that
// the call really came from Stripe (signature), then marks the job paid,
// which lets the watcher upload the results.
//
// Deploy with --no-verify-jwt (Stripe doesn't send a Supabase login).
// Secrets: STRIPE_WEBHOOK_SECRET (whsec_...). SUPABASE_URL and
// SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.
//
// Stripe events to send to this endpoint:
//   checkout.session.completed                 (card: paid straight away)
//   checkout.session.async_payment_succeeded   (bank debit: paid a few days later)
//   checkout.session.async_payment_failed      (bank debit bounced)
// ==========================================================================

import { createClient } from "npm:@supabase/supabase-js@2";

const TOLERANCE_SECONDS = 300;

function hex(buf: ArrayBuffer) {
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function safeEqual(a: string, b: string) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

// Stripe-Signature: t=<unix time>,v1=<hex hmac-sha256 of "t.payload">[,v1=...]
export async function verifyStripeSignature(payload: string, header: string | null, secret: string,
                                            now = Math.floor(Date.now() / 1000)): Promise<boolean> {
  if (!header) return false;
  const parts = header.split(",").map((p) => p.trim().split("="));
  const t = parts.find(([k]) => k === "t")?.[1];
  const sigs = parts.filter(([k]) => k === "v1").map(([, v]) => v);
  if (!t || sigs.length === 0 || !/^\d+$/.test(t)) return false;
  if (Math.abs(now - Number(t)) > TOLERANCE_SECONDS) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = hex(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${t}.${payload}`)));
  return sigs.some((s) => safeEqual(s, mac));
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  const secret = Deno.env.get("STRIPE_WEBHOOK_SECRET");
  if (!secret) return new Response("Webhook secret not set", { status: 500 });

  const payload = await req.text();
  if (!(await verifyStripeSignature(payload, req.headers.get("Stripe-Signature"), secret))) {
    return new Response("Bad signature", { status: 400 });
  }

  const event = JSON.parse(payload);
  const session = event?.data?.object ?? {};
  const jobId = session?.metadata?.job_id ?? session?.client_reference_id;
  if (!jobId) return new Response("ignored: no job id", { status: 200 });

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

  let method: string | null = null;
  if (event.type === "checkout.session.completed" && session.payment_status === "paid") method = "card";
  if (event.type === "checkout.session.async_payment_succeeded") method = "bank debit";

  if (method) {
    const { data, error } = await db.rpc("stripe_payment_received", {
      p_job: jobId,
      p_amount_cents: session.amount_total,
      p_currency: session.currency,
      p_ref: session.id,
      p_method: method,
    });
    if (error) {
      console.error(error);
      return new Response("database error", { status: 500 });   // Stripe will retry
    }
    console.log(`job ${jobId}: ${data}`);
    return new Response(String(data), { status: 200 });
  }

  if (event.type === "checkout.session.completed") {
    // Bank debit: started, not yet cleared. Note it on the job.
    await db.from("job_events").insert({
      job_id: jobId, actor: "system",
      message: "Bank payment started. Results upload once it clears (usually a few business days).",
    });
  } else if (event.type === "checkout.session.async_payment_failed") {
    await db.from("job_events").insert({
      job_id: jobId, actor: "system", message: "The bank payment didn't go through. The bill is still open.",
    });
  }
  return new Response("ok", { status: 200 });
});
