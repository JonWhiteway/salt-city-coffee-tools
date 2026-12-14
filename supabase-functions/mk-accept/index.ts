// Salt City Coffee — Market events: proposal acceptance + Square invoices
//
//   POST { action: "accept", token, name, agree: true }   (public, from /market-events-quote)
//        -> marks the quote accepted and the event booked (which creates the Market store event + checklist),
//           creates the Square customer/order/invoice (deposit + balance) at the Market location and publishes it
//           so Square emails it, queues the confirmation email, schedules reminders + survey.
//   POST { action: "sync" }  header x-sync-secret            (pg_cron, hourly)
//        -> pulls invoice status for booked events: deposit/balance paid, ticks checklist items, logs to the conversation.
//   POST { action: "check" } header x-sync-secret            -> read-only: can the Square token reach the Market location's invoices?
//   POST { action: "retry_invoice", inquiry_id }  signed in, Market manager or COO/CEO/CBO -> create the invoice again if it failed.
//
// verify_jwt is off: "accept" is public (the quote token is the credential), cron uses the shared secret.

import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const SQUARE_TOKEN = Deno.env.get("SQUARE_ACCESS_TOKEN")!;
const SQ = "https://connect.squareup.com/v2";
const SQ_VERSION = "2025-06-18";
const TZ = "America/New_York";
const MARKET_LOCATION = "L312K5NPSAM3Q";

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-sync-secret", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
class HttpError extends Error { status: number; constructor(s: number, m: string) { super(m); this.status = s; } }
const db = () => createClient(SUPABASE_URL, SERVICE_ROLE_KEY);
const cents = (n: number) => Math.round(Number(n || 0) * 100);
const today = () => new Intl.DateTimeFormat("en-CA", { timeZone: TZ }).format(new Date());
const addDays = (d: string, n: number) => { const x = new Date(d + "T12:00:00Z"); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };

async function sq(path: string, body?: unknown, method?: string) {
  for (let i = 0; i < 4; i++) {
    const r = await fetch(SQ + path, {
      method: method || (body ? "POST" : "GET"),
      headers: { "Square-Version": SQ_VERSION, Authorization: `Bearer ${SQUARE_TOKEN}`, "Content-Type": "application/json" },
      body: body ? JSON.stringify(body) : undefined,
    });
    if (r.status === 429 || r.status >= 500) { await new Promise((res) => setTimeout(res, 700 * (i + 1))); continue; }
    const d = await r.json().catch(() => ({}));
    if (!r.ok) throw new HttpError(502, `Square ${path}: ${(d.errors || []).map((e: any) => e.detail || e.code).join("; ") || r.status}`);
    return d;
  }
  throw new HttpError(502, `Square ${path} kept rate-limiting`);
}

async function setting(key: string) {
  const { data } = await db().from("mk_settings").select("value").eq("key", key).maybeSingle();
  return data?.value;
}
async function log(inquiry_id: string, subject: string, body?: string) {
  await db().from("mk_messages").insert({ inquiry_id, kind: "system", status: "logged", subject, body_text: body ?? null });
}
async function checkSecret(req: Request) {
  const s = req.headers.get("x-sync-secret");
  const { data } = await db().from("internal_job_secrets").select("secret").eq("name", "market_events").maybeSingle();
  if (!s || !data?.secret || s !== data.secret) throw new HttpError(401, "Bad secret");
}
async function requireEditor(req: Request) {
  const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const caller = createClient(SUPABASE_URL, ANON_KEY, { global: { headers: { Authorization: `Bearer ${jwt}` } } });
  const { data: u } = await caller.auth.getUser();
  if (!u?.user) throw new HttpError(401, "Not signed in.");
  const { data: ok } = await caller.rpc("mk_can_edit");
  if (ok !== true) throw new HttpError(403, "Only the Market manager or the CBO, COO or CEO can do this.");
}

// ---------- Square invoice for an accepted quote ----------
async function createInvoice(inquiryId: string) {
  const sb = db();
  const { data: ev } = await sb.from("market_event_inquiries").select("*").eq("id", inquiryId).single();
  const { data: q } = await sb.from("mk_quotes").select("*").eq("inquiry_id", inquiryId).eq("status", "accepted").order("version", { ascending: false }).limit(1).single();
  if (ev.square_invoice_id) return { invoice_id: ev.square_invoice_id, url: ev.invoice_url, existing: true };
  const location_id = (await setting("square_location_id")) || MARKET_LOCATION;
  const taxRate = Number(await setting("tax_rate") ?? 0.08);
  const gratPct = Number(await setting("gratuity_pct") ?? 0);
  const depositPct = Number(await setting("deposit_pct") ?? 0.5);
  const depDays = Number(await setting("deposit_due_days") ?? 7);
  const balBefore = Number(await setting("balance_due_days_before") ?? 7);

  let customerId = ev.square_customer_id;
  if (!customerId) {
    const found = await sq("/customers/search", { query: { filter: { email_address: { exact: ev.email } } }, limit: 1 });
    customerId = found.customers?.[0]?.id;
    if (!customerId) {
      const [given, ...rest] = String(ev.name).trim().split(/\s+/);
      const c = await sq("/customers", { idempotency_key: `mk-cust-${ev.id}`, given_name: given, family_name: rest.join(" ") || undefined, company_name: ev.company || undefined, email_address: ev.email, phone_number: ev.phone || undefined, note: "Market event client" });
      customerId = c.customer.id;
    }
  }

  const lines = (q.lines || []).filter((l: any) => Number(l.amount) !== 0);
  const order: any = {
    location_id, customer_id: customerId, reference_id: `MK-${String(ev.id).slice(0, 8)}`,
    line_items: lines.map((l: any, i: number) => ({
      uid: `l${i}`, name: String(l.label).slice(0, 255), quantity: "1",
      note: [Number(l.qty) !== 1 ? `${l.qty} × $${Number(l.unit_price).toFixed(2)}` : "", l.detail || ""].filter(Boolean).join(" · ").slice(0, 2000) || undefined,
      base_price_money: { amount: cents(l.amount), currency: "USD" },
      applied_taxes: l.taxable && !q.tax_exempt ? [{ tax_uid: "salestax" }] : undefined,
    })),
    taxes: q.tax_exempt ? undefined : [{ uid: "salestax", name: "Sales Tax", percentage: String(+(taxRate * 100).toFixed(4)), scope: "LINE_ITEM" }],
    service_charges: Number(q.gratuity) > 0 ? [{ uid: "grat", name: `Gratuity (${Math.round(gratPct * 100)}%)`, amount_money: { amount: cents(q.gratuity), currency: "USD" }, calculation_phase: "TOTAL_PHASE", taxable: false }] : undefined,
  };
  const o = await sq("/orders", { idempotency_key: `mk-order-${q.id}`, order });
  const orderTotal = o.order.total_money.amount;
  if (Math.abs(orderTotal - cents(q.total)) > 2) await log(ev.id, "Square total differs from quote", `Quote $${q.total}, Square order $${(orderTotal / 100).toFixed(2)} (tax rounding by line). The Square amount is what the client is billed.`);

  const t = today();
  const depDue = addDays(t, depDays);
  const balDue = addDays(ev.event_date, -balBefore);
  const reminders = [{ relative_scheduled_days: -3, message: "Friendly reminder from Salt City Coffee at the Market about your event payment." }, { relative_scheduled_days: 0, message: "Your Salt City Coffee event payment is due today." }];
  const payment_requests = balDue > depDue && depositPct > 0 && depositPct < 1
    ? [{ request_type: "DEPOSIT", due_date: depDue, percentage_requested: String(Math.round(depositPct * 100)), tipping_enabled: false, reminders },
       { request_type: "BALANCE", due_date: balDue, tipping_enabled: false, reminders }]
    : [{ request_type: "BALANCE", due_date: balDue > t ? balDue : t, tipping_enabled: false, reminders }];

  const inv = await sq("/invoices", {
    idempotency_key: `mk-inv-${q.id}`,
    invoice: {
      location_id, order_id: o.order.id, primary_recipient: { customer_id: customerId },
      payment_requests, delivery_method: "EMAIL", sale_or_service_date: ev.event_date,
      title: `Salt City Coffee at the Market: ${ev.event_type}`,
      description: `Thank you for booking your event with us on ${ev.event_date}. Proposal v${q.version}, accepted by ${q.accepted_name}.`,
      accepted_payment_methods: { card: true, bank_account: true, square_gift_card: false },
    },
  });
  const pub = await sq(`/invoices/${inv.invoice.id}/publish`, { version: inv.invoice.version, idempotency_key: `mk-pub-${q.id}` });
  await sb.from("market_event_inquiries").update({
    square_customer_id: customerId, square_order_id: o.order.id, square_invoice_id: pub.invoice.id,
    square_invoice_number: pub.invoice.invoice_number, invoice_status: pub.invoice.status, invoice_url: pub.invoice.public_url, updated_at: new Date().toISOString(),
  }).eq("id", ev.id);
  await log(ev.id, `Square invoice #${pub.invoice.invoice_number} sent`, `${payment_requests.length === 2 ? `Deposit due ${depDue}, balance due ${balDue}.` : `Full payment due ${payment_requests[0].due_date}.`} ${pub.invoice.public_url || ""}`);
  return { invoice_id: pub.invoice.id, url: pub.invoice.public_url };
}

async function accept(body: any, req: Request) {
  const sb = db();
  const name = String(body.name || "").trim();
  if (!body.token || name.length < 2 || body.agree !== true) throw new HttpError(400, "Type your full name and check the box to accept.");
  const { data: q } = await sb.from("mk_quotes").select("*").eq("public_token", body.token).maybeSingle();
  if (!q) throw new HttpError(404, "This proposal link isn't valid.");
  if (q.status === "accepted") return { ok: true, already: true };
  const contact = String((await setting("contact_name")) || "us").split(" ")[0];
  if (q.status !== "sent") throw new HttpError(409, q.status === "superseded" ? `This proposal was replaced by a newer version. Please use the latest link from ${contact}.` : "This proposal can't be accepted.");
  const validDays = Number(await setting("quote_valid_days") ?? 14);
  if (q.sent_at && Date.now() - new Date(q.sent_at).getTime() > (validDays + 1) * 864e5) throw new HttpError(409, `This proposal has expired. Reply to ${contact}'s email for an updated one.`);
  if (!(Number(q.total) > 0)) throw new HttpError(409, `This proposal doesn't have a price yet. Reply to ${contact}'s email and we'll fix it.`);

  const now = new Date().toISOString();
  const meta = { ip: req.headers.get("x-forwarded-for") || null, ua: (req.headers.get("user-agent") || "").slice(0, 300), terms_version: "2026-12" };
  const { data: upd, error: e1 } = await sb.from("mk_quotes").update({ status: "accepted", accepted_at: now, accepted_name: name.slice(0, 200), accepted_meta: meta, updated_at: now }).eq("id", q.id).eq("status", "sent").select("id");
  if (e1) throw new HttpError(500, e1.message);
  if (!upd?.length) return { ok: true, already: true };
  await sb.from("mk_quotes").update({ status: "superseded", updated_at: now }).eq("inquiry_id", q.inquiry_id).neq("id", q.id).in("status", ["draft", "sent"]);
  await sb.from("market_event_inquiries").update({ status: "booked", accepted_at: now, quote_amount: q.total, updated_at: now }).eq("id", q.inquiry_id);
  await log(q.inquiry_id, `Proposal v${q.version} accepted by ${name}`, `Total $${q.total}. Signed online ${now}.`);

  let invoice: any = null, invoiceError: string | null = null;
  try { invoice = await createInvoice(q.inquiry_id); }
  catch (e) { invoiceError = (e as Error).message; await log(q.inquiry_id, "Square invoice NOT created — action needed", invoiceError + "\nUse “Create the Square invoice now” on the event in the Market Events desk, or create it in Square."); }

  const { data: merge } = await sb.rpc("mk_merge", { p_inquiry: q.inquiry_id });
  const { data: s1 } = await sb.rpc("mb_render", { p_text: await setting("tpl_confirm_subject"), p_merge: merge });
  const { data: b1 } = await sb.rpc("mb_render", { p_text: await setting("tpl_confirm_body"), p_merge: merge });
  const { data: ev } = await sb.from("market_event_inquiries").select("email").eq("id", q.inquiry_id).single();
  await sb.from("mk_messages").insert({ inquiry_id: q.inquiry_id, kind: "email_out", status: "queued", purpose: "confirmation", to_email: ev.email, from_email: await setting("contact_email"), subject: s1, body_text: b1 });
  await sb.rpc("mk_schedule_followups", { p_inquiry: q.inquiry_id });
  return { ok: true, invoice_url: invoice?.url || null, invoice_error: invoiceError ? `Your booking is confirmed. ${contact} will send your invoice shortly.` : null };
}

async function sync() {
  const sb = db();
  const { data: evs } = await sb.from("market_event_inquiries").select("id,square_invoice_id,invoice_status,deposit_paid_at,balance_paid_at,store_event_id,event_date,status")
    .not("square_invoice_id", "is", null).in("status", ["booked", "completed"]).gte("event_date", addDays(today(), -60));
  let n = 0;
  for (const ev of evs || []) {
    const { invoice } = await sq(`/invoices/${ev.square_invoice_id}`);
    const patch: any = {};
    if (invoice.status !== ev.invoice_status) patch.invoice_status = invoice.status;
    const reqs = invoice.payment_requests || [];
    const dep = reqs.find((r: any) => r.request_type === "DEPOSIT");
    const paid = (r: any) => r && r.total_completed_amount_money?.amount >= (r.computed_amount_money?.amount ?? Infinity);
    const now = new Date().toISOString();
    if (dep && paid(dep) && !ev.deposit_paid_at) { patch.deposit_paid_at = now; await log(ev.id, "Deposit paid in Square"); await tick(ev.store_event_id, "mk_deposit"); }
    if (invoice.status === "PAID" && !ev.balance_paid_at) {
      patch.balance_paid_at = now; if (!dep && !ev.deposit_paid_at) patch.deposit_paid_at = now;
      await log(ev.id, "Paid in full in Square"); await tick(ev.store_event_id, "mk_balance"); if (!dep) await tick(ev.store_event_id, "mk_deposit");
    }
    if (["CANCELED", "REFUNDED", "FAILED"].includes(invoice.status) && invoice.status !== ev.invoice_status) await log(ev.id, `Square invoice is ${invoice.status.toLowerCase()}`);
    if (Object.keys(patch).length) { patch.updated_at = now; await sb.from("market_event_inquiries").update(patch).eq("id", ev.id); n++; }
  }
  return { checked: (evs || []).length, updated: n };
}
async function tick(eventId: string | null, key: string) {
  if (!eventId) return;
  await db().from("store_event_tasks").update({ done_at: new Date().toISOString() }).eq("event_id", eventId).eq("template_key", key).is("done_at", null);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  try {
    const body = await req.json().catch(() => ({}));
    switch (body.action) {
      case "accept": return json(await accept(body, req));
      case "sync": await checkSecret(req); return json(await sync());
      case "check": {
        await checkSecret(req);
        const loc = await sq(`/locations/${(await setting("square_location_id")) || MARKET_LOCATION}`);
        const inv = await sq(`/invoices?location_id=${loc.location.id}&limit=1`);
        return json({ location: loc.location.name, status: loc.location.status, can_list_invoices: Array.isArray(inv.invoices) || inv.invoices === undefined });
      }
      case "retry_invoice": {
        await requireEditor(req);
        return json(await createInvoice(body.inquiry_id));
      }
      default: throw new HttpError(400, "Unknown action");
    }
  } catch (e) {
    return json({ error: (e as Error).message }, e instanceof HttpError ? e.status : 500);
  }
});
