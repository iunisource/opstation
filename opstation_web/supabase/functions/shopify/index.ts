// Supabase Edge Function: shopify
// Connects Shopify stores to Opstation and keeps their orders in shop_orders
// (SQL 370) for Sales → Fulfillment.
//
// Callers
//   • Shopify notifications (orders created / updated / cancelled)
//       POST ?store=<store id>, signed with the app's client secret (HMAC).
//   • pg_cron every 10 min with the service key: {"action":"sync_all"}
//   • The app (signed-in user):
//       {action:"connect", shop_domain, client_id, client_secret, access_token?, name?, branch_id?, days?}
//       {action:"sync", store_id}
//       {action:"fulfill", order_id, company?, number?, url?, notify?}
//       {action:"refresh_order", order_id}
//       {action:"disconnect", store_id}
//       {action:"list_variants", store_id}   store items + suggested matches
//       {action:"rematch", store_id}         re-apply matches to open orders
//       {action:"set_cancel_pin", store_id, pin}            admins
//       {action:"cancel_item", order_id, line_id, comp?, qty, reason, pin}
//
// Deploy (Shopify's notifications carry no Supabase login, so JWT checking is
// done inside):
//   supabase functions deploy shopify --project-ref xgptodkasmytddmdnbtb --no-verify-jwt

// Pinned npm import: esm.sh's floating "@2" build broke bundling (Oct 2026).
import { createClient, SupabaseClient } from "npm:@supabase/supabase-js@2.45.4";
import { bookParcel, COURIERS, type Parcel } from "./couriers.ts";

const API_VERSION = "2026-07";
const FN_URL = "https://xgptodkasmytddmdnbtb.supabase.co/functions/v1/shopify";
const APP_URL = "https://opstation-f06c7.web.app";
const SCOPES = "read_orders,read_customers,read_products,read_merchant_managed_fulfillment_orders,write_merchant_managed_fulfillment_orders";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...cors, "Content-Type": "application/json" } });

// An org is live when it is not disabled and has not expired (view public.live_orgs).
// deno-lint-ignore no-explicit-any
async function orgIsLive(admin: any, orgId: string): Promise<boolean> {
  const { data } = await admin.from("live_orgs").select("id").eq("id", orgId).maybeSingle();
  return !!data;
}

type Store = { id: string; org_id: string; shop_domain: string; name: string | null; branch_id: string | null; is_active: boolean; match_groups?: string[] | null; sku_rules?: unknown };
type Secret = { store_id: string; client_id: string | null; client_secret: string | null; access_token: string | null; token_expires_at: string | null };

function jwtPayload(token: string): Record<string, unknown> | null {
  try {
    const p = token.split(".")[1];
    if (!p) return null;
    return JSON.parse(atob(p.replace(/-/g, "+").replace(/_/g, "/")));
  } catch {
    return null;
  }
}

function normDomain(d: string): string {
  let s = (d || "").trim().toLowerCase().replace(/^https?:\/\//, "").replace(/\/.*$/, "");
  if (s && !s.includes(".")) s = `${s}.myshopify.com`;
  return s;
}

// ── Shopify access ────────────────────────────────────────────────────────────
async function getToken(admin: SupabaseClient, store: Store, sec: Secret): Promise<string> {
  const exp = sec.token_expires_at ? Date.parse(sec.token_expires_at) : null;
  if (sec.access_token && (exp === null || exp - Date.now() > 5 * 60 * 1000)) return sec.access_token;
  if (!sec.client_id || !sec.client_secret) throw new Error("No access key for this store — connect it again.");
  const r = await fetch(`https://${store.shop_domain}/admin/oauth/access_token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "client_credentials", client_id: sec.client_id, client_secret: sec.client_secret }),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`Shopify refused the app key (${r.status}): ${t.slice(0, 200)}`);
  const j = JSON.parse(t);
  const expiresAt = new Date(Date.now() + (Number(j.expires_in) || 86399) * 1000).toISOString();
  await admin.from("shop_store_secrets").update({ access_token: j.access_token, token_expires_at: expiresAt }).eq("store_id", store.id);
  sec.access_token = j.access_token;
  sec.token_expires_at = expiresAt;
  return j.access_token;
}

async function gql(admin: SupabaseClient, store: Store, sec: Secret, query: string, variables: Record<string, unknown> = {}) {
  const token = await getToken(admin, store, sec);
  const r = await fetch(`https://${store.shop_domain}/admin/api/${API_VERSION}/graphql.json`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Shopify-Access-Token": token },
    body: JSON.stringify({ query, variables }),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`Shopify ${r.status}: ${t.slice(0, 300)}`);
  const j = JSON.parse(t);
  if (j.errors) throw new Error(`Shopify: ${JSON.stringify(j.errors).slice(0, 300)}`);
  return j.data;
}

const ORDER_FIELDS = `
  id name createdAt updatedAt cancelledAt displayFinancialStatus displayFulfillmentStatus
  email phone note paymentGatewayNames
  totalPriceSet { shopMoney { amount currencyCode } }
  customer { displayName email phone }
  shippingAddress { name address1 address2 city province zip country phone }
  lineItems(first: 100) { nodes { id title variantTitle sku quantity currentQuantity
    originalUnitPriceSet { shopMoney { amount } } variant { id barcode sku } } }`;

// Extra details: money breakdown for the packing slip, and wherever a courier
// app may have put its booking (fulfilment tracking, order tags, note
// attributes, metafields) to prefill the courier + tracking number.
const ORDER_EXTRA = `
  tags customAttributes { key value }
  subtotalPriceSet { shopMoney { amount } } totalShippingPriceSet { shopMoney { amount } }
  totalDiscountsSet { shopMoney { amount } } totalOutstandingSet { shopMoney { amount } }
  fulfillments(first: 10) { status trackingInfo(first: 5) { company number url } }
  metafields(first: 30) { nodes { namespace key value } }`;
// Money exactly as Shopify shows it now (after edits): discount codes, tax,
// and the total after any changes made to the order.
const ORDER_MONEY = `
  discountCodes taxesIncluded
  currentSubtotalPriceSet { shopMoney { amount } } currentTotalDiscountsSet { shopMoney { amount } }
  currentTotalTaxSet { shopMoney { amount } } currentTotalPriceSet { shopMoney { amount } }`;
// Per item: the discount given on it (a promo code is shared across items).
const LINE_EXTRA = "variant { id barcode sku } image { url(transform: { maxWidth: 240, maxHeight: 240 }) }"
  + " discountAllocations { allocatedAmountSet { shopMoney { amount } } }";

/// Runs an orders query with as much detail as this connection is allowed:
/// full → without the extras → without product details.
async function gqlOrders(admin: SupabaseClient, store: Store, sec: Secret, build: (fields: string) => string,
    variables: Record<string, unknown>) {
  const tries = [
    // + item picture & discount, + Shopify's current money breakdown
    ORDER_FIELDS.replace("variant { id barcode sku }", LINE_EXTRA) + ORDER_EXTRA + ORDER_MONEY,
    ORDER_FIELDS.replace("variant { id barcode sku }", LINE_EXTRA) + ORDER_EXTRA,
    // + the item picture (packing slip fallback when the product has no photo)
    ORDER_FIELDS.replace("variant { id barcode sku }",
      "variant { id barcode sku } image { url(transform: { maxWidth: 240, maxHeight: 240 }) }") + ORDER_EXTRA,
    ORDER_FIELDS + ORDER_EXTRA,
    ORDER_FIELDS,
    ORDER_FIELDS.replace("variant { id barcode sku }", ""),
  ];
  let last: unknown = null;
  for (const f of tries) {
    try {
      return await gql(admin, store, sec, build(f), variables);
    } catch (e) {
      last = e;
      // Only fall back on "not allowed / unknown field" kinds of errors.
      if (!/access|denied|field|doesn't exist|undefined|permission|scope|metafield/i.test((e as Error).message)) throw e;
    }
  }
  throw last;
}

// ── Courier booking already on the Shopify order? ────────────────────────────
const COURIERS: Array<[RegExp, string]> = [
  [/post\s*ex/i, "PostEx"], [/leopard/i, "Leopards"], [/\btcs\b/i, "TCS"], [/trax/i, "Trax"],
  [/\bm\s*&\s*p\b|\bmnp\b|m\s*and\s*p/i, "M&P"], [/blue\s*ex/i, "BlueEx"], [/call\s*courier/i, "Call Courier"],
  [/\brider\b/i, "Rider"], [/swyft/i, "Swyft"], [/daewoo/i, "Daewoo"], [/pak(istan)?\s*post/i, "Pakistan Post"],
  [/\bdex\b|daraz/i, "DEX Logistics"], [/\bdhl\b/i, "DHL"], [/fed\s*ex/i, "FedEx"], [/\bups\b/i, "UPS"],
];
const courierIn = (s: string) => COURIERS.find(([re]) => re.test(s))?.[1] ?? null;
const TRACK_KEY = /track|consign|\bcn\b|cn_?no|awb|booking|waybill|airway|parcel|shipment/i;
const TRACK_NO = /^[A-Z0-9][A-Z0-9-]{5,29}$/i;
type ShipInfo = { company: string | null; number: string; url: string | null; source: string };

// deno-lint-ignore no-explicit-any
function findShipping(o: any): ShipInfo | null {
  // 1) A fulfilment with tracking (the courier app already fulfilled it)
  for (const f of o.fulfillments ?? []) {
    if (/CANCELLED|ERROR|FAILURE/i.test(String(f?.status ?? ""))) continue; // undone in Shopify
    for (const t of f.trackingInfo ?? []) {
      if (t?.number) {
        // Use our courier name when we recognise it ("Daraz Express" → DEX Logistics).
        const known = courierIn(`${t.company ?? ""} ${t.url ?? ""}`);
        const company = known ?? (t.company && !/^other$/i.test(t.company) ? t.company : null);
        return { company, number: String(t.number), url: t.url ?? null, source: "Shopify fulfilment" };
      }
    }
  }
  const pick = (key: string, value: string, where: string): ShipInfo | null => {
    const v = String(value ?? "").trim();
    if (!v) return null;
    // JSON blobs some apps store: look for a number + courier inside
    if (v.startsWith("{")) {
      try {
        const j = JSON.parse(v);
        for (const [k, x] of Object.entries(j)) {
          if (TRACK_KEY.test(k) && TRACK_NO.test(String(x))) {
            return { company: courierIn(`${key} ${v}`), number: String(x), url: null, source: where };
          }
        }
      } catch { /* not JSON */ }
      return null;
    }
    if (TRACK_KEY.test(key) && TRACK_NO.test(v) && /\d/.test(v)) {
      return { company: courierIn(`${key} ${v}`), number: v, url: /^https?:/.test(v) ? v : null, source: where };
    }
    return null;
  };
  // 2) Metafields written by courier apps
  for (const m of o.metafields?.nodes ?? []) {
    const r = pick(`${m.namespace} ${m.key}`, m.value, "courier app (order data)");
    if (r) return { ...r, company: r.company ?? courierIn(m.namespace ?? "") };
  }
  // 3) Note attributes ("Tracking Number: …")
  for (const a of o.customAttributes ?? []) {
    const r = pick(String(a.key ?? ""), String(a.value ?? ""), "order note attributes");
    if (r) return r;
  }
  // 4) Tags like "PostEx: 12345678" / "CN-12345678" / "TCS 1234567890"
  for (const t of (o.tags ?? []) as string[]) {
    const m = String(t).match(/^(.*?)[\s:#-]+([A-Z0-9]{6,30})$/i);
    if (!m || !/\d{5,}/.test(m[2])) continue;
    const c = courierIn(m[1]);
    if (c || TRACK_KEY.test(m[1])) return { company: c, number: m[2], url: null, source: "order tags" };
  }
  return null;
}

// ── Matching store items to Opstation products ───────────────────────────────
// Works with any store's SKU style — nothing is hard-wired to one brand:
//   • exact: store SKU / barcode = Opstation barcode or SKU
//   • code:  the store SKU is the start of an Opstation product name or equals
//            its SKU, ignoring spaces / dashes / case ("ALA301" = "ALA 301-…",
//            "TS-001" = "TS 001 Blue T-shirt")
//   • a qualifier in brackets — "X 12 (S)" — picks, among the same-code
//            products, the one with a word starting with it ("Special …")
//   • several codes joined with + , ; & | make a bundle; "2x CODE" / "CODE x2"
//   • every choice made by hand is remembered per code and reused everywhere
//     (also inside bundles), so the store teaches itself.
// Only products in the store's chosen main groups are considered (default:
// the finished-goods group), so boxes, raw and parts never get picked.
function toks(s: string): string[] {
  return String(s ?? "").toUpperCase()
    .replace(/([A-Z])(?=\d)|(\d)(?=[A-Z])/g, "$1$2 ")
    .split(/[^A-Z0-9]+/).filter(Boolean);
}
// How a store writes its SKUs — set per store in Match products → SKU rules
// (shop_stores.sku_rules). Missing keys fall back to these defaults.
type Rules = {
  separators: string;            // characters that join a bundle: "+,;&|"
  qty_before: boolean;           // "3x CODE"
  qty_after: boolean;            // "CODE x3"
  qty_brackets: boolean;         // "CODE (3)", "(3 pcs)"
  tags: Array<{ tag: string; word: string }>;  // "(S)" → product name has "special"
  auto_tags: boolean;            // unknown "(X)" → a name word starting with X
};
const DEFAULT_RULES: Rules = { separators: "+,;&|", qty_before: true, qty_after: true, qty_brackets: true, tags: [], auto_tags: true };
// deno-lint-ignore no-explicit-any
function rulesOf(raw: any): Rules {
  const r = { ...DEFAULT_RULES, ...(raw && typeof raw === "object" ? raw : {}) } as Rules;
  r.separators = typeof r.separators === "string" ? r.separators.replace(/\s/g, "") : DEFAULT_RULES.separators;
  r.tags = Array.isArray(r.tags)
    ? r.tags.filter((t) => t && String(t.tag ?? "").trim() && String(t.word ?? "").trim())
        .map((t) => ({ tag: String(t.tag).replace(/[()\s]/g, "").toUpperCase(), word: String(t.word).trim().toUpperCase() }))
    : [];
  return r;
}
const esc = (c: string) => c.replace(/[-\\^\]\[]/g, "\\$&");

type Seg = { code: string; core: string; key: string; base: string; q: string | null; qty: number };
function parseSegs(rules: Rules, s: string): Seg[] {
  const out: Seg[] = [];
  const sep = rules.separators ? new RegExp(`\\s*[${[...rules.separators].map(esc).join("")}]\\s*`) : null;
  for (let part of (sep ? String(s ?? "").split(sep) : [String(s ?? "")])) {
    part = part.trim();
    if (!part) continue;
    let qty = 1;
    let m: RegExpMatchArray | null = null;
    if (rules.qty_before && (m = part.match(/^(\d{1,3})\s*[xX×*]\s+|^(\d{1,3})\s*[xX×*](?=[A-Za-z])/))) {
      qty = Number(m[1] ?? m[2]); part = part.slice(m[0].length);
    } else if (rules.qty_after && (m = part.match(/\s*[xX×*]\s*(\d{1,3})$/)) && part.length > m[0].length) {
      qty = Number(m[1]); part = part.slice(0, -m[0].length);
    }
    // Trailing brackets: a number is the quantity — "(3)", "(x3)", "(3 pcs)";
    // anything else is a tag — "(S)". "ALA 111 (S) (3)" = 3 × ALA 111 (S).
    let q: string | null = null;
    for (let i = 0; i < 3; i++) {
      const qm = part.match(/\(\s*([^()]{1,12}?)\s*\)\s*$/);
      if (!qm) break;
      const n = rules.qty_brackets ? qm[1].match(/^(?:[xX×*]\s*)?(\d{1,3})\s*(?:[xX×*]|pcs?|pieces?|units?|nos?|sets?)?\.?$/i) : null;
      if (n) qty = Number(n[1]);
      else if (!q) q = qm[1].toUpperCase();
      part = part.slice(0, -qm[0].length).trim();
    }
    const base = toks(part).join(" ");
    if (!base) continue;
    const key = q ? `${base}|${toks(q).join(" ")}` : base;
    const ex = out.find((x) => x.key === key);
    if (ex) { ex.qty += Math.max(1, qty); continue; }
    out.push({ code: q ? `${part.trim()} (${q})` : part.trim(), core: part.trim(), key, base, q, qty: Math.max(1, qty) });
  }
  return out;
}

type Part = { product_id: string; qty: number };
type Mapped = { product_id: string | null; components: Part[] | null; manual_qty?: boolean };
type SuggestPart = { code: string | null; key: string | null; qty: number; product_id: string | null; choices: string[] };
type Suggestion = { how: string; parts: SuggestPart[] };
type Prod = { id: string; name: string; nt: string[]; words: string[]; sk: string; bc: string };
type Catalog = {
  byCode: Map<string, string>;          // exact barcode / SKU (any product)
  byFirst: Map<string, Prod[]>;         // first name/SKU token → finished products
  learned: Map<string, string>;         // code key → product chosen before
  claimed: Map<string, Set<string>>;    // base code → products taken by a qualifier
  map: Map<string, Mapped>;             // saved matches per store item
  groups: string[];
  allGroups: Record<string, number>;
  rules: Rules;
};

function finishedDefault(all: string[]): string[] {
  const f = all.filter((g) => /finish/i.test(g));
  return f.length ? f : all.filter((g) => !/raw|pre-?\s?produc|packag|marketing|promotion/i.test(g));
}

async function loadCatalog(admin: SupabaseClient, store: Store): Promise<Catalog> {
  // deno-lint-ignore no-explicit-any
  const prods: any[] = [];
  for (let from = 0; ; from += 1000) {
    const { data } = await admin.from("products").select("id, name, sku, barcode, product_main_group")
      .eq("org_id", store.org_id).eq("is_active", true).range(from, from + 999);
    prods.push(...(data ?? []));
    if (!data || data.length < 1000) break;
  }
  const grp = (p: { product_main_group?: string | null }) => String(p.product_main_group ?? "").trim() || "(none)";
  const allGroups: Record<string, number> = {};
  for (const p of prods) allGroups[grp(p)] = (allGroups[grp(p)] ?? 0) + 1;
  const chosen = Array.isArray(store.match_groups) && store.match_groups.length
    ? store.match_groups : finishedDefault(Object.keys(allGroups));
  const inGroup = new Set(chosen);

  const byCode = new Map<string, string>();
  const byFirst = new Map<string, Prod[]>();
  const push = (k: string, p: Prod) => { if (!byFirst.has(k)) byFirst.set(k, []); if (!byFirst.get(k)!.includes(p)) byFirst.get(k)!.push(p); };
  for (const p of prods) {
    if (p.barcode) byCode.set(`b:${String(p.barcode).trim().toLowerCase()}`, p.id);
    if (p.sku) byCode.set(`s:${String(p.sku).trim().toLowerCase()}`, p.id);
    if (!inGroup.has(grp(p))) continue;
    const nt = toks(p.name ?? "");
    const pr: Prod = { id: p.id, name: p.name ?? "", nt, words: nt, sk: toks(p.sku ?? "").join(" "),
      bc: String(p.barcode ?? "").trim().toUpperCase() };
    if (nt.length) push(nt[0], pr);
    const st = toks(p.sku ?? "");
    if (st.length) push(st[0], pr);
  }
  const map = new Map<string, Mapped>();
  const learned = new Map<string, string>();
  const claimed = new Map<string, Set<string>>();
  // manual_qty may not exist on older setups — fall back to the basic columns.
  let m: Array<Record<string, unknown>> | null = null;
  {
    const r1 = await admin.from("shop_product_map").select("ext_key, product_id, components, manual_qty").eq("store_id", store.id);
    if (!r1.error) m = r1.data as Array<Record<string, unknown>>;
    else m = (await admin.from("shop_product_map").select("ext_key, product_id, components").eq("store_id", store.id)).data as Array<Record<string, unknown>>;
  }
  for (const r of m ?? []) {
    if (String(r.ext_key).startsWith("code:")) {
      if (!r.product_id) continue;
      const key = String(r.ext_key).slice(5);
      learned.set(key, r.product_id);
      const [base, q] = key.split("|");
      if (q) { if (!claimed.has(base)) claimed.set(base, new Set()); claimed.get(base)!.add(r.product_id); }
      continue;
    }
    map.set(String(r.ext_key), { product_id: (r.product_id as string) ?? null, components: (r.components as Part[] | null) ?? null,
      manual_qty: r.manual_qty === true });
  }
  return { byCode, byFirst, learned, claimed, map, groups: chosen, allGroups, rules: rulesOf(store.sku_rules) };
}

// Finished products this code could be.
function candidates(cat: Catalog, s: Seg): Prod[] {
  const t = s.base.split(" ");
  const out: Prod[] = [];
  for (const p of cat.byFirst.get(t[0]) ?? []) {
    const starts = t.length <= p.nt.length && t.every((x, i) => p.nt[i] === x);
    if (starts || p.sk === s.base || (p.bc && p.bc === s.core.toUpperCase())) out.push(p);
  }
  return out;
}

function resolveSeg(cat: Catalog, s: Seg): SuggestPart {
  const part = (pid: string | null, choices: Prod[]): SuggestPart =>
    ({ code: s.code, key: s.key, qty: s.qty, product_id: pid, choices: choices.map((p) => p.id) });
  const known = cat.learned.get(s.key);
  if (known) return part(known, []);
  const cands = candidates(cat, s);
  if (cands.length <= 1) return part(cands[0]?.id ?? null, cands);
  if (s.q) {
    // A tag set in the store's rules: "(S)" → name has "special".
    const tag = cat.rules.tags.find((t) => t.tag === s.q!.replace(/[()\s]/g, ""));
    let has: ((p: Prod) => boolean) | null = null;
    if (tag) {
      has = (p: Prod) => p.name.toUpperCase().includes(tag.word);
    } else if (cat.rules.auto_tags) {
      // Otherwise: the one with a word starting with the tag that the others don't all share.
      const q = toks(s.q);
      has = (p: Prod) => q.every((x) => p.words.slice(s.base.split(" ").length).some((w) => w.startsWith(x)));
    }
    if (!has) return part(null, cands);
    const hit = cands.filter(has);
    if (hit.length && hit.length < cands.length) return part(hit.length === 1 ? hit[0].id : null, hit);
    return part(null, cands);
  }
  // Plain code: leave out the ones a qualifier already took ("ALA 301" vs "ALA 301 (S)").
  const taken = cat.claimed.get(s.base);
  const rest = taken ? cands.filter((p) => !taken.has(p.id)) : cands;
  if (rest.length === 1) return part(rest[0].id, rest);
  // Shortest name = the plain version, if the others only add words to it.
  const sorted = [...rest].sort((a, b) => a.nt.length - b.nt.length);
  return part(null, sorted.length ? sorted : cands);
}

// What a store item should be, without any saved choice.
function autoSuggest(cat: Catalog, sku: string, barcode: string, title: string): Suggestion {
  const one = (how: string, id?: string): Suggestion => ({ how, parts: [{ code: null, key: null, qty: 1, product_id: id ?? null, choices: [] }] });
  const b = barcode.toLowerCase(), s = sku.toLowerCase();
  if (b && cat.byCode.has(`b:${b}`)) return one("barcode", cat.byCode.get(`b:${b}`));
  if (s && cat.byCode.has(`b:${s}`)) return one("barcode", cat.byCode.get(`b:${s}`));
  if (s && cat.byCode.has(`s:${s}`)) return one("sku", cat.byCode.get(`s:${s}`));
  let parts = parseSegs(cat.rules, sku).map((x) => resolveSeg(cat, x));
  if (parts.length === 0 || parts.every((p) => !p.product_id && !p.choices.length)) {
    // No usable SKU: try the store title as one code, only if it clearly fits.
    const t = parseSegs({ ...cat.rules, separators: "" }, title).map((x) => resolveSeg(cat, x)).filter((p) => p.product_id);
    if (t.length) parts = t;
  }
  if (parts.length === 0) return { how: "none", parts: [] };
  if (parts.some((p) => !p.product_id)) return { how: parts.some((p) => p.choices.length) ? "unsure" : "none", parts };
  return { how: parts.length > 1 || parts[0].qty > 1 ? "bundle" : "code", parts };
}

// Two passes over a whole store list: qualified codes first, so the plain code
// knows which product the qualifier took.
function primeClaims(cat: Catalog, skus: string[]) {
  for (const sku of skus) {
    for (const s of parseSegs(cat.rules, sku)) {
      if (!s.q || cat.learned.has(s.key)) continue;
      const r = resolveSeg(cat, s);
      if (r.product_id) {
        if (!cat.claimed.has(s.base)) cat.claimed.set(s.base, new Set());
        cat.claimed.get(s.base)!.add(r.product_id);
      }
    }
  }
}

function savedFor(cat: Catalog, variantId: string | null, sku: string): Mapped | null {
  if (variantId && cat.map.has(variantId)) return cat.map.get(variantId)!;
  if (sku && cat.map.has(`sku:${sku.toLowerCase()}`)) return cat.map.get(`sku:${sku.toLowerCase()}`)!;
  return null;
}

function toMapped(s: Suggestion): Mapped | null {
  if (!s.parts.length || s.parts.some((p) => !p.product_id)) return null;
  if (s.parts.length === 1 && s.parts[0].qty === 1) return { product_id: s.parts[0].product_id, components: null };
  return { product_id: null, components: s.parts.map((p) => ({ product_id: p.product_id!, qty: p.qty })) };
}

function matchLine(cat: Catalog, variantId: string | null, sku: string, barcode: string, title: string): Mapped | null {
  const saved = savedFor(cat, variantId, sku);
  const auto = toMapped(autoSuggest(cat, sku, barcode, title));
  if (saved && (saved.product_id || saved.components?.length)) {
    // Same products as the SKU says → the quantities come from the SKU rules
    // (e.g. "(3)"), unless someone set the quantities by hand.
    if (auto && !saved.manual_qty) {
      const ids = (x: Mapped) => (x.components?.length ? x.components.map((c) => c.product_id) : [x.product_id]).sort().join("|");
      if (ids(auto) === ids(saved)) return auto;
    }
    return saved;
  }
  return auto;
}

type LineComp = { product_id: string; per: number; qty: number; picked: number };
// Builds a line's match, keeping picking progress already made on it.
// deno-lint-ignore no-explicit-any
function applyMatch(cat: Catalog, line: any, old: any | null) {
  const qty = Number(line.qty ?? 0);
  const progress = old && (Number(old.picked ?? 0) > 0 ||
    ((old.components ?? []) as LineComp[]).some((c) => Number(c.picked ?? 0) > 0));
  if (progress) {
    // Already being picked: don't change what is being picked.
    const comps = old.components
      ? (old.components as LineComp[]).map((c) => ({ product_id: c.product_id, per: Number(c.per ?? 1), qty: Number(c.per ?? 1) * qty,
          picked: Math.min(Number(c.picked ?? 0), Number(c.per ?? 1) * qty) }))
      : null;
    return { ...line, product_id: comps ? null : (old.product_id ?? null), components: comps, picked: Math.min(Number(old.picked ?? 0), qty) };
  }
  const m = matchLine(cat, line.variant_id ?? null, String(line.sku ?? ""), String(line.barcode ?? ""), String(line.title ?? ""));
  const comps = m?.components?.length
    ? m.components.map((c) => ({ product_id: c.product_id, per: c.qty, qty: c.qty * qty, picked: 0 }))
    : null;
  return { ...line, product_id: comps ? null : (m?.product_id ?? null), components: comps, picked: 0 };
}

// Items cancelled in Opstation (not available / changed) survive re-syncs.
// If the order was edited in Shopify meanwhile (its quantity dropped below the
// one we cancelled from), Shopify is the truth and our cancellation is dropped.
// deno-lint-ignore no-explicit-any
function keepCancels(l: any, old: any | null) {
  if (!old) return l;
  const shopQty = Number(l.qty ?? 0);
  const cancelled = Number(old.cancelled ?? 0);
  if (cancelled > 0) {
    const base = Number(old.cancel_base ?? (Number(old.qty ?? 0) + cancelled));
    if (shopQty >= base) {
      l.qty = Math.max(0, shopQty - cancelled);
      l.cancelled = cancelled;
      l.cancel_base = base;
    }
  }
  if (old.cancel_log) l.cancel_log = old.cancel_log;
  if (Array.isArray(l.components)) {
    // deno-lint-ignore no-explicit-any
    const oldC = new Map<string, any>(((old.components ?? []) as any[]).map((c) => [String(c.product_id), c]));
    for (const c of l.components) {
      const oc = oldC.get(String(c.product_id));
      const cc = Number(oc?.cancelled ?? 0);
      c.qty = Math.max(0, Number(c.per ?? 1) * Number(l.qty) - cc);
      if (cc > 0) c.cancelled = cc;
      c.picked = Math.min(Number(c.picked ?? 0), c.qty);
    }
  }
  l.picked = Math.min(Number(l.picked ?? 0), Number(l.qty));
  return l;
}

// deno-lint-ignore no-explicit-any
async function saveOrder(admin: SupabaseClient, store: Store, cat: Catalog, o: any): Promise<boolean> {
  const { data: prev } = await admin.from("shop_orders").select("id, status, lines, ext_updated_at, ext_fulfillment, financial_status, cancelled_at")
    .eq("store_id", store.id).eq("external_id", o.id).maybeSingle();
  // deno-lint-ignore no-explicit-any
  const prevLine = new Map<string, any>();
  for (const l of (prev?.lines ?? []) as Array<Record<string, unknown>>) prevLine.set(String(l.line_id), l);
  // deno-lint-ignore no-explicit-any
  const lines = (o.lineItems?.nodes ?? []).map((li: any) => applyMatch(cat, {
    line_id: li.id, title: li.title, variant_title: li.variantTitle ?? null,
    sku: String(li.sku ?? li.variant?.sku ?? "").trim(), barcode: String(li.variant?.barcode ?? "").trim(),
    variant_id: li.variant?.id ?? null,
    image: li.image?.url ?? null,
    qty: Number(li.currentQuantity ?? li.quantity ?? 0),
    price: Number(li.originalUnitPriceSet?.shopMoney?.amount ?? 0),
    // Discount per unit on this item (its share of any promo code), so a
    // cancelled item comes off at the price the customer actually pays.
    ...(Array.isArray(li.discountAllocations) ? {
      disc_each: Math.round(li.discountAllocations.reduce(
        (a: number, d: { allocatedAmountSet?: { shopMoney?: { amount?: string } } }) => a + Number(d.allocatedAmountSet?.shopMoney?.amount ?? 0), 0)
        / Math.max(1, Number(li.quantity ?? li.currentQuantity ?? 1)) * 100) / 100,
    } : {}),
  }, prevLine.get(li.id) ?? null))
    // deno-lint-ignore no-explicit-any
    .map((l: any) => keepCancels(l, prevLine.get(String(l.line_id)) ?? null))
    .filter((l: { qty: number; cancelled?: number }) => l.qty > 0 || Number(l.cancelled ?? 0) > 0);

  // Matches can't change once an order is shipped / cancelled.
  if (prev && (prev.status === "fulfilled" || prev.status === "cancelled")) {
    for (const l of lines) {
      const old = prevLine.get(String(l.line_id));
      if (old) { l.product_id = old.product_id ?? null; l.components = old.components ?? null; l.picked = old.picked ?? 0; }
    }
  }

  let status = prev?.status ?? "new";
  if (o.cancelledAt) status = "cancelled";
  else if (o.displayFulfillmentStatus === "FULFILLED" && status !== "fulfilled") {
    // Fulfilled in Shopify directly (by hand or by a courier app): it's done
    // there, so it's done here too — it leaves the work queue.
    status = "fulfilled";
  }
  const closedInShopify = !!prev && prev.status !== "fulfilled" && status === "fulfilled" && !o.cancelledAt;
  // Un-fulfilled again in Shopify (fulfilment cancelled / undone): bring it
  // back to the work queue so it can be shipped again.
  let reopened = false;
  const OPEN_AGAIN = ["UNFULFILLED", "PARTIALLY_FULFILLED", "OPEN", "IN_PROGRESS", "PENDING_FULFILLMENT", "ON_HOLD", "SCHEDULED"];
  // (Partly fulfilled because items were cancelled here is expected — not a reopen.)
  const hasCancels = lines.some((l: { cancelled?: number }) => Number(l.cancelled ?? 0) > 0);
  if (!o.cancelledAt && prev?.status === "fulfilled" && OPEN_AGAIN.includes(String(o.displayFulfillmentStatus ?? ""))
      && !(hasCancels && o.displayFulfillmentStatus === "PARTIALLY_FULFILLED")) {
    reopened = true;
    // Items already counted stay counted: all picked → Packed, some → Picking.
    // deno-lint-ignore no-explicit-any
    const done = (l: any) => l.components?.length
      // deno-lint-ignore no-explicit-any
      ? l.components.every((c: any) => Number(c.picked ?? 0) >= Number(c.qty ?? 0))
      : Number(l.picked ?? 0) >= Number(l.qty ?? 0);
    // deno-lint-ignore no-explicit-any
    const any = (l: any) => Number(l.picked ?? 0) > 0 || (l.components ?? []).some((c: any) => Number(c.picked ?? 0) > 0);
    status = lines.length && lines.every(done) ? "packed" : (lines.some(any) ? "picking" : "new");
  }

  const a = o.shippingAddress;
  const row = {
    org_id: store.org_id, store_id: store.id, external_id: o.id, order_no: o.name,
    placed_at: o.createdAt, ext_updated_at: o.updatedAt,
    financial_status: o.displayFinancialStatus, ext_fulfillment: o.displayFulfillmentStatus,
    payment_methods: (o.paymentGatewayNames ?? []).join(", "),
    cancelled_at: o.cancelledAt,
    customer_name: a?.name ?? o.customer?.displayName ?? null,
    email: o.email ?? o.customer?.email ?? null,
    phone: a?.phone ?? o.phone ?? o.customer?.phone ?? null,
    ship_to: a ?? null, note: o.note ?? null,
    total: Number(o.totalPriceSet?.shopMoney?.amount ?? 0),
    currency: o.totalPriceSet?.shopMoney?.currencyCode ?? null,
    lines, status, updated_at: new Date().toISOString(),
  };
  if (closedInShopify) {
    Object.assign(row, { fulfilled_at: new Date().toISOString(), fulfilled_by_name: "Shopify" });
  }
  if (reopened) {
    Object.assign(row, {
      reopened_at: new Date().toISOString(),
      fulfilled_at: null, fulfilled_by_name: null,
      tracking_company: null, tracking_number: null, tracking_url: null, fulfil_error: null,
    });
  }
  // Money breakdown + courier booking — only when Shopify sent the extras.
  if (o.subtotalPriceSet || o.fulfillments || o.tags) {
    const money = (x: { shopMoney?: { amount?: string } } | null | undefined) =>
      x?.shopMoney?.amount != null ? Number(x.shopMoney.amount) : null;
    const ship = findShipping(o);
    Object.assign(row, {
      subtotal: money(o.subtotalPriceSet), shipping_total: money(o.totalShippingPriceSet),
      discounts: money(o.totalDiscountsSet), outstanding: money(o.totalOutstandingSet),
      tags: Array.isArray(o.tags) ? o.tags.join(", ") : null,
      ship_info: ship,
    });
    if (o.currentTotalPriceSet) {
      Object.assign(row, {
        total: money(o.currentTotalPriceSet) ?? row.total,
        subtotal: money(o.currentSubtotalPriceSet),
        discounts: money(o.currentTotalDiscountsSet),
        tax_total: money(o.currentTotalTaxSet),
        taxes_included: o.taxesIncluded === true,
        discount_codes: Array.isArray(o.discountCodes) ? o.discountCodes.join(", ") : null,
      });
    }
    // Booked / fulfilled outside Opstation: keep its tracking on our side too.
    if (ship && status === "fulfilled") {
      const { data: cur } = await admin.from("shop_orders").select("tracking_number")
        .eq("store_id", store.id).eq("external_id", o.id).maybeSingle();
      if (!cur?.tracking_number) {
        Object.assign(row, { tracking_company: ship.company, tracking_number: ship.number, tracking_url: ship.url });
      }
    }
  }
  // Nothing changed since last time → don't write. Every write wakes up all
  // open Fulfillment screens, so re-syncing unchanged orders made them keep
  // refreshing.
  if (prev && !reopened
      && prev.ext_updated_at && o.updatedAt && Date.parse(prev.ext_updated_at) === Date.parse(o.updatedAt)
      && prev.status === status && prev.ext_fulfillment === o.displayFulfillmentStatus
      && prev.financial_status === o.displayFinancialStatus
      && JSON.stringify(prev.lines ?? []) === JSON.stringify(lines)) {
    return false;
  }
  const { error } = await admin.from("shop_orders").upsert(row, { onConflict: "store_id,external_id" });
  if (error) throw new Error(error.message);
  return true;
}

// Re-apply matches (saved choices + SKU rules) to open orders that aren't
// being picked yet. Cancelled quantities are kept. Returns how many changed.
async function rematchOpen(admin: SupabaseClient, store: Store): Promise<number> {
  const cat = await loadCatalog(admin, store);
  const { data: open } = await admin.from("shop_orders").select("id, lines")
    .eq("store_id", store.id).in("status", ["new", "picking", "packed"]);
  let changed = 0;
  for (const o of open ?? []) {
    const before = JSON.stringify(o.lines ?? []);
    // deno-lint-ignore no-explicit-any
    const lines = ((o.lines ?? []) as any[]).map((l) => keepCancels(
      applyMatch(cat, { ...l, qty: Number(l.qty ?? 0) + Number(l.cancelled ?? 0) }, l), l));
    if (JSON.stringify(lines) !== before) {
      await admin.from("shop_orders").update({ lines, updated_at: new Date().toISOString() }).eq("id", o.id);
      changed++;
    }
  }
  return changed;
}

async function syncStore(admin: SupabaseClient, store: Store, sec: Secret, sinceIso: string | null) {
  const { data: st } = await admin.from("shop_stores").select("last_sync_at").eq("id", store.id).single();
  const since = sinceIso ?? (st?.last_sync_at
    ? new Date(Date.parse(st.last_sync_at) - 15 * 60 * 1000).toISOString()
    : new Date(Date.now() - 7 * 86400000).toISOString());
  const started = new Date().toISOString();
  const cat = await loadCatalog(admin, store);
  let after: string | null = null;
  let n = 0;
  for (let page = 0; page < 40; page++) {
    const data = await gqlOrders(admin, store, sec,
      (f) => `query($q: String, $after: String) { orders(first: 50, after: $after, sortKey: UPDATED_AT, query: $q) {
         pageInfo { hasNextPage endCursor } nodes { ${f} } } }`,
      { q: `updated_at:>='${since}'`, after });
    for (const o of data.orders.nodes) { if (await saveOrder(admin, store, cat, o)) n++; }
    if (!data.orders.pageInfo.hasNextPage) break;
    after = data.orders.pageInfo.endCursor;
  }
  await admin.from("shop_stores").update({ last_sync_at: started, last_error: null }).eq("id", store.id);
  return n;
}

async function refreshOne(admin: SupabaseClient, store: Store, sec: Secret, gid: string) {
  const data = await gqlOrders(admin, store, sec, (f) => `query($id: ID!) { order(id: $id) { ${f} } }`, { id: gid });
  if (!data.order) return;
  await saveOrder(admin, store, await loadCatalog(admin, store), data.order);
}

async function registerWebhooks(admin: SupabaseClient, store: Store, sec: Secret): Promise<string | null> {
  const url = `${FN_URL}?store=${store.id}`;
  const problems: string[] = [];
  for (const topic of ["ORDERS_CREATE", "ORDERS_UPDATED", "ORDERS_CANCELLED"]) {
    let ok = false;
    for (const field of ["uri", "callbackUrl"]) {
      try {
        const d = await gql(admin, store, sec,
          `mutation($topic: WebhookSubscriptionTopic!, $sub: WebhookSubscriptionInput!) {
             webhookSubscriptionCreate(topic: $topic, webhookSubscription: $sub) {
               webhookSubscription { id } userErrors { message } } }`,
          { topic, sub: { [field]: url, format: "JSON" } });
        const errs = d.webhookSubscriptionCreate.userErrors ?? [];
        if (errs.length === 0 || errs.some((e: { message: string }) => /taken|already/i.test(e.message))) { ok = true; break; }
        problems.push(`${topic}: ${errs.map((e: { message: string }) => e.message).join("; ")}`);
      } catch (e) {
        if (field === "callbackUrl") problems.push(`${topic}: ${(e as Error).message}`);
      }
    }
    if (!ok && problems.length === 0) problems.push(`${topic}: not registered`);
  }
  const allOk = problems.length === 0;
  await admin.from("shop_stores").update({ webhooks_ok: allOk }).eq("id", store.id);
  return allOk ? null : problems.join(" | ");
}

async function fulfil(admin: SupabaseClient, store: Store, sec: Secret, gid: string,
    tracking: { company?: string; number?: string; url?: string }, notify: boolean,
    cancelled: Record<string, number> = {}) {
  const d = await gql(admin, store, sec,
    `query($id: ID!) { order(id: $id) { fulfillmentOrders(first: 20) { nodes { id status
       lineItems(first: 100) { nodes { id remainingQuantity lineItem { id } } } } } } }`, { id: gid });
  const open = (d.order?.fulfillmentOrders?.nodes ?? [])
    .filter((f: { status: string }) => ["OPEN", "IN_PROGRESS", "SCHEDULED"].includes(f.status));
  if (open.length === 0) return { already: true };
  // Items cancelled in Opstation are left out (they stay unfulfilled in Shopify).
  const left = { ...cancelled };
  // deno-lint-ignore no-explicit-any
  let byFo: any[] = open.map((f: { id: string }) => ({ fulfillmentOrderId: f.id }));
  if (Object.values(left).some((n) => n > 0)) {
    byFo = [];
    // deno-lint-ignore no-explicit-any
    for (const f of open as any[]) {
      const items: Array<{ id: string; quantity: number }> = [];
      for (const it of f.lineItems?.nodes ?? []) {
        const lid = String(it.lineItem?.id ?? "");
        let q = Number(it.remainingQuantity ?? 0);
        const skip = Math.min(q, left[lid] ?? 0);
        if (skip > 0) { q -= skip; left[lid] -= skip; }
        if (q > 0) items.push({ id: it.id, quantity: q });
      }
      if (items.length) byFo.push({ fulfillmentOrderId: f.id, fulfillmentOrderLineItems: items });
    }
    if (byFo.length === 0) throw new Error("Every item on this order was cancelled — nothing to ship.");
  }
  const trackingInfo: Record<string, string> = {};
  if (tracking.company) trackingInfo.company = tracking.company;
  if (tracking.number) trackingInfo.number = tracking.number;
  if (tracking.url) trackingInfo.url = tracking.url;
  const input = {
    lineItemsByFulfillmentOrder: byFo,
    notifyCustomer: notify,
    ...(Object.keys(trackingInfo).length ? { trackingInfo } : {}),
  };
  for (const m of ["fulfillmentCreate", "fulfillmentCreateV2"]) {
    try {
      const r = await gql(admin, store, sec,
        `mutation($f: FulfillmentInput!) { ${m}(fulfillment: $f) { fulfillment { id status } userErrors { field message } } }`,
        { f: input });
      const errs = r[m].userErrors ?? [];
      if (errs.length) throw new Error(errs.map((e: { message: string }) => e.message).join("; "));
      return { already: false };
    } catch (e) {
      const msg = (e as Error).message;
      if (m === "fulfillmentCreate" && /doesn't exist|undefinedField|Field 'fulfillmentCreate'/i.test(msg)) continue;
      throw e;
    }
  }
  throw new Error("Shopify did not accept the fulfilment.");
}

// ── Install / authorise (for stores outside the app's organisation, or any
//    install started from Shopify) ───────────────────────────────────────────
async function pinHash(storeId: string, pin: string): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`opstation-pin:${storeId}:${pin}`)));
  return [...d].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function hmacHex(secret: string, msg: string): Promise<string> {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(msg)));
  return [...sig].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function authorizeUrl(store: Store, sec: Secret): Promise<string> {
  const state = `${store.id}.${(await hmacHex(sec.client_secret ?? "", store.id)).slice(0, 24)}`;
  const q = new URLSearchParams({
    client_id: sec.client_id ?? "", scope: SCOPES, redirect_uri: `${FN_URL}/oauth`, state,
  });
  return `https://${store.shop_domain}/admin/oauth/authorize?${q}`;
}

/// Shopify signs install / callback links: hex HMAC of the sorted query minus hmac.
async function queryHmacOk(secret: string, params: URLSearchParams): Promise<boolean> {
  const given = params.get("hmac") ?? "";
  const pairs = [...params.entries()].filter(([k]) => k !== "hmac" && k !== "signature")
    .sort(([a], [b]) => a.localeCompare(b)).map(([k, v]) => `${k}=${v}`).join("&");
  const mine = await hmacHex(secret, pairs);
  return given.length === mine.length && given.toLowerCase() === mine;
}

const page = (title: string, text: string, status = 200) => new Response(
  `<!doctype html><html><head><meta charset="utf-8"><title>${title}</title></head>
   <body style="font-family:Segoe UI,Arial,sans-serif;background:#f4f6fa;padding:40px">
   <div style="max-width:520px;margin:auto;background:#fff;border:1px solid #e5e7eb;border-radius:14px;padding:24px">
   <h2 style="margin-top:0">${title}</h2><p>${text}</p>
   <p><a href="${APP_URL}/erp/fulfillment">Open Opstation → Fulfillment</a></p></div></body></html>`,
  { status, headers: { "Content-Type": "text/html; charset=utf-8" } });

// ── Notifications from Shopify ───────────────────────────────────────────────
async function verifyHmac(secret: string, raw: Uint8Array, header: string): Promise<boolean> {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, raw));
  let bin = "";
  for (const b of sig) bin += String.fromCharCode(b);
  const mine = btoa(bin);
  if (mine.length !== header.length) return false;
  let diff = 0;
  for (let i = 0; i < mine.length; i++) diff |= mine.charCodeAt(i) ^ header.charCodeAt(i);
  return diff === 0;
}

async function loadStore(admin: SupabaseClient, id: string): Promise<[Store, Secret] | null> {
  const { data: s } = await admin.from("shop_stores").select("*").eq("id", id).maybeSingle();
  if (!s) return null;
  const { data: k } = await admin.from("shop_store_secrets").select("*").eq("store_id", id).maybeSingle();
  if (!k) return null;
  return [s as Store, k as Secret];
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const url = new URL(req.url);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

  // 0) Install link / authorisation callback (browser comes back from Shopify)
  if (req.method === "GET" && url.pathname.endsWith("/install")) {
    const shop = normDomain(url.searchParams.get("shop") ?? "");
    const { data: rows } = await admin.from("shop_stores").select("*").eq("shop_domain", shop)
      .order("created_at", { ascending: false }).limit(1);
    const st = rows?.[0] as Store | undefined;
    if (!st) return page("Connect the store in Opstation first", `Open Opstation → Sales → Fulfillment → Connect store, enter ${shop || "the store"} with the app's Client ID and secret, then install again.`, 404);
    const loaded = await loadStore(admin, st.id);
    if (!loaded || !loaded[1].client_secret || !loaded[1].client_id) return page("Keys missing", "Enter the app's Client ID and secret in Opstation first.", 400);
    if (url.searchParams.get("hmac") && !(await queryHmacOk(loaded[1].client_secret!, url.searchParams))) {
      return page("Link not valid", "The Client secret saved in Opstation doesn't match this app. Reconnect the store in Opstation with the right secret.", 401);
    }
    return Response.redirect(await authorizeUrl(loaded[0], loaded[1]), 302);
  }
  if (req.method === "GET" && url.pathname.endsWith("/oauth")) {
    const p = url.searchParams;
    const [sid, sig] = (p.get("state") ?? "").split(".");
    const loaded = sid ? await loadStore(admin, sid) : null;
    if (!loaded || !loaded[1].client_secret) return page("Store not found", "Start again from Opstation → Fulfillment.", 404);
    const [store, sec] = loaded;
    const expect = (await hmacHex(sec.client_secret!, store.id)).slice(0, 24);
    if (sig !== expect || !(await queryHmacOk(sec.client_secret!, p)) || normDomain(p.get("shop") ?? "") !== store.shop_domain) {
      return page("Could not verify", "Shopify's reply could not be verified. Start again from Opstation.", 401);
    }
    const r = await fetch(`https://${store.shop_domain}/admin/oauth/access_token`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ client_id: sec.client_id, client_secret: sec.client_secret, code: p.get("code") }),
    });
    const t = await r.text();
    if (!r.ok) return page("Shopify refused", `Shopify did not give access (${r.status}). ${t.slice(0, 200)}`, 400);
    const j = JSON.parse(t);
    sec.access_token = j.access_token;
    sec.token_expires_at = j.expires_in ? new Date(Date.now() + Number(j.expires_in) * 1000).toISOString() : null;
    await admin.from("shop_store_secrets").update({ access_token: sec.access_token, token_expires_at: sec.token_expires_at }).eq("store_id", store.id);
    await admin.from("shop_stores").update({ is_active: true, last_error: null }).eq("id", store.id);
    let note = "";
    try {
      const hp = await registerWebhooks(admin, store, sec);
      const n = await syncStore(admin, store, sec, new Date(Date.now() - 7 * 86400000).toISOString());
      note = `${n} order(s) from the last 7 days brought in.${hp ? " Live updates could not be switched on; the 10-minute sync still runs." : ""}`;
    } catch (e) {
      note = `Connected, but the first sync had a problem: ${(e as Error).message}`;
    }
    return Response.redirect(`${APP_URL}/erp/fulfillment?connected=${encodeURIComponent(note)}`, 302);
  }

  // 1) Shopify notification
  const hmac = req.headers.get("X-Shopify-Hmac-Sha256");
  if (hmac) {
    const raw = new Uint8Array(await req.arrayBuffer());
    const sid = url.searchParams.get("store") ?? "";
    const loaded = await loadStore(admin, sid);
    if (!loaded || !loaded[1].client_secret) return new Response("unknown store", { status: 401 });
    const [store, sec] = loaded;
    if (!(await verifyHmac(sec.client_secret!, raw, hmac))) return new Response("bad signature", { status: 401 });
    try {
      const body = JSON.parse(new TextDecoder().decode(raw));
      const gid = body.admin_graphql_api_id ?? (body.id ? `gid://shopify/Order/${body.id}` : null);
      if (gid && store.is_active && (await orgIsLive(admin, store.org_id))) await refreshOne(admin, store, sec, gid);
    } catch (e) {
      await admin.from("shop_stores").update({ last_error: `Notification: ${(e as Error).message}`.slice(0, 500) }).eq("id", store.id);
    }
    return new Response("ok"); // always 200 so Shopify doesn't retry forever
  }

  // deno-lint-ignore no-explicit-any
  let body: any = {};
  try { body = await req.json(); } catch { /* none */ }
  const action = String(body.action ?? "");
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const claims = jwtPayload(token);

  // 2) Scheduled sync (service key)
  if (action === "sync_all") {
    if (claims?.role !== "service_role") return json({ error: "not allowed" }, 403);
    // Only stores of live orgs (not disabled, not expired) are synced.
    const { data: live } = await admin.from("live_orgs").select("id");
    const liveIds = new Set((live ?? []).map((o: { id: string }) => o.id));
    const { data: all } = await admin.from("shop_stores").select("id, org_id").eq("is_active", true);
    const stores = (all ?? []).filter((s: { org_id: string }) => liveIds.has(s.org_id));
    const out: Record<string, unknown> = {};
    for (const s of stores ?? []) {
      const loaded = await loadStore(admin, s.id);
      if (!loaded) continue;
      try { out[s.id] = await syncStore(admin, loaded[0], loaded[1], null); }
      catch (e) {
        out[s.id] = (e as Error).message;
        await admin.from("shop_stores").update({ last_error: (e as Error).message.slice(0, 500) }).eq("id", s.id);
      }
    }
    return json({ ok: true, synced: out });
  }

  // 3) Signed-in user
  const { data: u } = await admin.auth.getUser(token);
  const email = u?.user?.email;
  if (!email) return json({ error: "Please sign in again." }, 401);
  const { data: me } = await admin.from("users").select("id, name, org_id, role, is_active").ilike("email", email).limit(5);
  const meRows = (me ?? []).filter((r: { is_active: boolean | null }) => r.is_active !== false);
  const isAdminRole = (r: string) => ["admin", "masterAdmin", "superAdmin"].includes(r);
  const userFor = (org: string) => meRows.find((r: { org_id: string; role: string }) => r.org_id === org || r.role === "superAdmin");

  try {
    if (action === "connect") {
      const org = String(body.org_id ?? "");
      const mine = userFor(org);
      if (!mine || !isAdminRole(mine.role)) return json({ error: "Only an admin can connect a store." }, 403);
      const shop = normDomain(String(body.shop_domain ?? ""));
      if (!shop.endsWith(".myshopify.com")) return json({ error: "Enter the store's .myshopify.com address." }, 400);
      if (!body.client_secret) return json({ error: "The app's client secret is required." }, 400);
      if (!body.access_token && !body.client_id) return json({ error: "Enter the client ID (or an Admin API access token)." }, 400);

      const { data: existing } = await admin.from("shop_stores").select("*").eq("org_id", org).eq("shop_domain", shop).maybeSingle();
      let store: Store;
      if (existing) {
        await admin.from("shop_stores").update({
          name: body.name ?? existing.name, branch_id: body.branch_id ?? existing.branch_id, is_active: true,
        }).eq("id", existing.id);
        store = { ...existing, name: body.name ?? existing.name, branch_id: body.branch_id ?? existing.branch_id, is_active: true };
      } else {
        const { data: ins, error } = await admin.from("shop_stores").insert({
          org_id: org, shop_domain: shop, name: body.name || shop.replace(".myshopify.com", ""), branch_id: body.branch_id ?? null,
        }).select("*").single();
        if (error) throw new Error(error.message);
        store = ins as Store;
      }
      const sec: Secret = {
        store_id: store.id, client_id: body.client_id || null, client_secret: body.client_secret,
        access_token: body.access_token || null, token_expires_at: null,
      };
      await admin.from("shop_store_secrets").upsert(sec, { onConflict: "store_id" });
      // Test the key, then subscribe to order notifications and pull recent orders.
      // deno-lint-ignore no-explicit-any
      let shopInfo: any;
      try {
        shopInfo = await gql(admin, store, sec, `{ shop { name } }`);
      } catch (e) {
        // Keys saved, but no access yet (app not installed, or the store is not
        // in the app's organisation): finish by authorising in Shopify.
        if (sec.client_id) {
          return json({ ok: true, pending: true, store_id: store.id, authorize_url: await authorizeUrl(store, sec),
            reason: (e as Error).message.slice(0, 300) });
        }
        throw e;
      }
      if (!existing && !body.name && shopInfo?.shop?.name) {
        await admin.from("shop_stores").update({ name: shopInfo.shop.name }).eq("id", store.id);
      }
      const hookProblem = await registerWebhooks(admin, store, sec);
      const days = Math.max(1, Math.min(90, Number(body.days ?? 7)));
      const n = await syncStore(admin, store, sec, new Date(Date.now() - days * 86400000).toISOString());
      return json({ ok: true, store_id: store.id, shop: shopInfo?.shop?.name, imported: n, webhook_warning: hookProblem });
    }

    // Everything else acts on a store / order the user's org owns.
    let store: Store, sec: Secret;
    // deno-lint-ignore no-explicit-any
    let order: any = null;
    if (body.order_id) {
      const { data: o } = await admin.from("shop_orders").select("*").eq("id", body.order_id).maybeSingle();
      if (!o) return json({ error: "Order not found." }, 404);
      order = o;
      const l = await loadStore(admin, o.store_id);
      if (!l) return json({ error: "Store not connected." }, 404);
      [store, sec] = l;
    } else {
      const l = await loadStore(admin, String(body.store_id ?? ""));
      if (!l) return json({ error: "Store not found." }, 404);
      [store, sec] = l;
    }
    const mine = userFor(store.org_id);
    if (!mine) return json({ error: "Not allowed." }, 403);

    if (action === "sync") {
      const n = await syncStore(admin, store, sec, body.days ? new Date(Date.now() - Number(body.days) * 86400000).toISOString() : null);
      // Also bring open orders in line with the current matches / SKU rules.
      try { await rematchOpen(admin, store); } catch { /* not critical */ }
      const hookProblem = (await admin.from("shop_stores").select("webhooks_ok").eq("id", store.id).single()).data?.webhooks_ok
        ? null : await registerWebhooks(admin, store, sec);
      return json({ ok: true, synced: n, webhook_warning: hookProblem });
    }
    if (action === "refresh_order") {
      await refreshOne(admin, store, sec, order.external_id);
      return json({ ok: true });
    }
    if (action === "fulfill") {
      if (order.status === "cancelled") return json({ error: "This order was cancelled." }, 400);
      // Only ship what was actually picked: every item scanned in full first.
      const short = ((order.lines ?? []) as Array<Record<string, unknown>>).filter((l) => {
        const comps = l.components as Array<Record<string, unknown>> | null;
        if (comps && comps.length) return comps.some((c) => Number(c.picked ?? 0) < Number(c.qty ?? 0));
        return Number(l.picked ?? 0) < Number(l.qty ?? 0);
      });
      if (short.length > 0) {
        return json({ error: `Pick every item first — ${short.length} item(s) not fully picked.` }, 400);
      }
      // Store rule: the packing slip must have been scanned (box checked) first.
      const { data: rule } = await admin.from("shop_stores").select("*").eq("id", store.id).single();
      if (rule?.require_slip_scan && !order.slip_verified_at) {
        return json({ error: "Scan the packing slip on the box first (pack check)." }, 400);
      }
      if (rule?.require_label_scan && !order.label_verified_at) {
        return json({ error: "Scan the courier label on the box first (label check)." }, 400);
      }
      const cancelled: Record<string, number> = {};
      for (const l of (order.lines ?? []) as Array<Record<string, unknown>>) {
        if (Number(l.cancelled ?? 0) > 0) cancelled[String(l.line_id)] = Number(l.cancelled);
      }
      const r = await fulfil(admin, store, sec, order.external_id,
        { company: body.company, number: body.number, url: body.url }, body.notify !== false, cancelled);
      await admin.from("shop_orders").update({
        status: "fulfilled", fulfilled_at: new Date().toISOString(), fulfilled_by_name: mine.name ?? null,
        // Fulfilled straight after picking counts as packed too (for the courier handover list).
        packed_at: order.packed_at ?? new Date().toISOString(), packed_by_name: order.packed_by_name ?? mine.name ?? null,
        tracking_company: body.company ?? null, tracking_number: body.number ?? null, tracking_url: body.url ?? null,
        fulfil_error: null, updated_at: new Date().toISOString(),
      }).eq("id", order.id);
      return json({ ok: true, already: r.already });
    }
    if (action === "courier_settings") {
      // Admins: which courier books this store's parcels, and its API keys.
      // Keys are kept where app users can't read them; blank = keep current.
      if (!isAdminRole(mine.role)) return json({ error: "Only an admin can change courier settings." }, 403);
      const provider = body.provider ? String(body.provider) : null;
      if (provider && !COURIERS[provider]) return json({ error: "Unknown courier." }, 400);
      const { data: cur } = await admin.from("shop_courier_secrets").select("*").eq("store_id", store.id).maybeSingle();
      const keep = (k: string) => (body[k] === undefined || body[k] === null || String(body[k]).trim() === "")
        ? (body.clear_keys ? null : (cur?.[k] ?? null)) : String(body[k]).trim();
      const secret = {
        store_id: store.id, provider,
        api_key: keep("api_key"), api_secret: keep("api_secret"),
        account_id: keep("account_id"), pickup_id: keep("pickup_id"),
        updated_at: new Date().toISOString(),
      };
      const { error: se } = await admin.from("shop_courier_secrets").upsert(secret, { onConflict: "store_id" });
      if (se) throw new Error(se.message);
      await admin.from("shop_stores").update({
        courier_provider: provider,
        courier_ask: body.ask !== false,
        courier_test: body.test_mode === true,
        courier_key_set: !!secret.api_key,
      }).eq("id", store.id);
      return json({ ok: true, key_set: !!secret.api_key });
    }
    if (action === "courier_book") {
      // Book the parcel with the store's courier → tracking number, link, label.
      if (order.status === "cancelled") return json({ error: "This order was cancelled." }, 400);
      if (order.tracking_number && !body.force) {
        return json({ ok: true, already: true, company: order.tracking_company, number: order.tracking_number,
          url: order.tracking_url, label_url: order.label_url ?? null });
      }
      const { data: st } = await admin.from("shop_stores").select("courier_provider, courier_test").eq("id", store.id).single();
      const { data: cs } = await admin.from("shop_courier_secrets").select("*").eq("store_id", store.id).maybeSingle();
      const provider = String(st?.courier_provider ?? "");
      if (!provider) return json({ error: "Choose a courier in Courier settings first." }, 400);
      const a = (order.ship_to ?? {}) as Record<string, unknown>;
      // deno-lint-ignore no-explicit-any
      const lines = ((order.lines ?? []) as any[]).filter((l) => Number(l.qty ?? 0) > 0);
      const parcel: Parcel = {
        order_no: String(order.order_no ?? ""),
        name: String(a.name ?? order.customer_name ?? ""),
        phone: String(a.phone ?? order.phone ?? ""),
        email: order.email ?? null,
        address1: String(a.address1 ?? ""), address2: String(a.address2 ?? ""),
        city: String(a.city ?? ""), province: String(a.province ?? ""),
        zip: String(a.zip ?? ""), country: String(a.country ?? a.countryCodeV2 ?? ""),
        cod: Math.max(0, Number(body.cod ?? 0)),
        weight_kg: Math.max(0.1, Number(body.weight_kg ?? 0.5)),
        pieces: Math.max(1, Math.round(Number(body.pieces ?? 1))),
        items: lines.map((l) => `${Number(l.qty)} x ${l.title}`).join(", ").slice(0, 240),
        note: order.note ?? null,
      };
      if (!parcel.address1 || !parcel.city) return json({ error: "This order has no full delivery address — add it in Shopify first." }, 400);
      if (!parcel.phone) return json({ error: "This order has no phone number — the courier needs one." }, 400);
      const b = await bookParcel({
        provider, api_key: cs?.api_key, api_secret: cs?.api_secret,
        account_id: cs?.account_id, pickup_id: cs?.pickup_id, test_mode: st?.courier_test === true,
      }, parcel);
      await admin.from("shop_orders").update({
        tracking_company: b.company, tracking_number: b.number, tracking_url: b.url ?? null,
        label_url: b.label_url ?? null, courier_booked_at: new Date().toISOString(),
        courier_booking: { provider, by: mine.name ?? null, weight_kg: parcel.weight_kg, pieces: parcel.pieces, cod: parcel.cod, raw: b.raw ?? null },
        updated_at: new Date().toISOString(),
      }).eq("id", order.id);
      return json({ ok: true, company: b.company, number: b.number, url: b.url ?? null,
        label_url: b.label_url ?? null, label_pdf_base64: b.label_pdf_base64 ?? null });
    }
    if (action === "set_cancel_pin") {
      // Admins: the passcode needed to cancel an item while picking. Only a
      // fingerprint of it is kept, where app users can't read it.
      if (!isAdminRole(mine.role)) return json({ error: "Only an admin can set the passcode." }, 403);
      const pin = String(body.pin ?? "").trim();
      if (pin && !/^\d{4,8}$/.test(pin)) return json({ error: "Use 4 to 8 digits." }, 400);
      await admin.from("shop_store_secrets").update({ cancel_pin_hash: pin ? await pinHash(store.id, pin) : null }).eq("store_id", store.id);
      await admin.from("shop_stores").update({ cancel_pin_set: !!pin }).eq("id", store.id);
      return json({ ok: true });
    }
    if (action === "cancel_item") {
      // Cancel an item (or part of it) on an open order — passcode needed.
      const { data: k } = await admin.from("shop_store_secrets").select("cancel_pin_hash").eq("store_id", store.id).maybeSingle();
      if (!k?.cancel_pin_hash) return json({ error: "No passcode set yet — ask an admin (⋮ → Item cancel passcode)." }, 400);
      if (k.cancel_pin_hash !== await pinHash(store.id, String(body.pin ?? "").trim())) {
        return json({ error: "Wrong passcode." }, 403);
      }
      if (["fulfilled", "cancelled"].includes(order.status)) return json({ error: "This order is closed." }, 400);
      // deno-lint-ignore no-explicit-any
      const lines = (order.lines ?? []) as any[];
      const l = lines.find((x) => String(x.line_id) === String(body.line_id));
      if (!l) return json({ error: "Item not found on this order." }, 404);
      const want = Math.max(1, Math.floor(Number(body.qty ?? 1)));
      const comp = body.comp == null ? null : Number(body.comp);
      let done = 0;
      let what = String(l.title ?? "item");
      if (comp != null) {
        const c = (l.components ?? [])[comp];
        if (!c) return json({ error: "Item not found in this bundle." }, 404);
        done = Math.min(want, Number(c.qty ?? 0));
        c.qty = Number(c.qty) - done;
        c.cancelled = Number(c.cancelled ?? 0) + done;
        c.picked = Math.min(Number(c.picked ?? 0), c.qty);
        what = String(c.product_id);
      } else {
        done = Math.min(want, Number(l.qty ?? 0));
        if (!l.cancel_base) l.cancel_base = Number(l.qty ?? 0) + Number(l.cancelled ?? 0);
        l.qty = Number(l.qty) - done;
        l.cancelled = Number(l.cancelled ?? 0) + done;
        l.picked = Math.min(Number(l.picked ?? 0), l.qty);
        for (const c of l.components ?? []) {
          c.qty = Math.max(0, Number(c.per ?? 1) * l.qty - Number(c.cancelled ?? 0));
          c.picked = Math.min(Number(c.picked ?? 0), c.qty);
        }
      }
      if (done <= 0) return json({ error: "Nothing left to cancel on that item." }, 400);
      l.cancel_log = [...(l.cancel_log ?? []), {
        at: new Date().toISOString(), by: mine.name ?? null, qty: done, reason: String(body.reason ?? "").slice(0, 200),
        ...(comp != null ? { product_id: what } : {}),
      }];
      await admin.from("shop_orders").update({ lines, updated_at: new Date().toISOString() }).eq("id", order.id);
      return json({ ok: true, cancelled: done });
    }
    if (action === "slip_images") {
      // Pictures for packing slips, fetched here (not in the browser, which
      // other sites may block): the Opstation product photo per product, and
      // the Shopify picture per order line as the fallback.
      const ids = ((body.order_ids ?? []) as string[]).slice(0, 60);
      const { data: ords } = await admin.from("shop_orders").select("id, lines").in("id", ids).eq("store_id", store.id);
      // deno-lint-ignore no-explicit-any
      const lines: any[] = [];
      for (const o of ords ?? []) for (const l of (o.lines ?? [])) lines.push(l);
      const pids = new Set<string>();
      for (const l of lines) {
        if (l.product_id) pids.add(l.product_id);
        for (const c of l.components ?? []) if (c.product_id) pids.add(c.product_id);
      }
      const photo = new Map<string, string>();
      if (pids.size) {
        const { data: ps } = await admin.from("products").select("id, image_url").in("id", [...pids]).eq("org_id", store.org_id);
        for (const p of ps ?? []) if (p.image_url) photo.set(p.id, String(p.image_url));
      }
      // Lines that need the Shopify picture: bundles, or a product without a photo.
      const need = lines.filter((l) => (l.components?.length || !photo.has(l.product_id)));
      const lineUrl = new Map<string, string>();
      for (const l of need) if (l.image) lineUrl.set(l.line_id, String(l.image));
      const varIds = [...new Set(need.filter((l) => !lineUrl.has(l.line_id) && l.variant_id).map((l) => String(l.variant_id)))];
      if (varIds.length) {
        try {
          const d = await gql(admin, store, sec, `query($ids: [ID!]!) { nodes(ids: $ids) { ... on ProductVariant {
              id image { url } product { featuredImage { url } } } } }`, { ids: varIds.slice(0, 100) });
          const byVar = new Map<string, string>();
          for (const n of d.nodes ?? []) {
            const u = n?.image?.url ?? n?.product?.featuredImage?.url;
            if (n?.id && u) byVar.set(n.id, u);
          }
          for (const l of need) if (!lineUrl.has(l.line_id) && byVar.has(l.variant_id)) lineUrl.set(l.line_id, byVar.get(l.variant_id)!);
        } catch { /* no product access — skip the fallback */ }
      }
      const cache = new Map<string, string | null>();
      const grab = async (url: string): Promise<string | null> => {
        if (cache.has(url)) return cache.get(url)!;
        let u = url;
        if (/cdn\.shopify\.com|shopify/.test(u)) u += (u.includes("?") ? "&" : "?") + "width=240&format=jpg";
        let out: string | null = null;
        try {
          const r = await fetch(u, { headers: { Accept: "image/jpeg,image/png" }, signal: AbortSignal.timeout(8000) });
          const ct = r.headers.get("content-type") ?? "";
          if (r.ok && /jpe?g|png/i.test(ct)) {
            const b = new Uint8Array(await r.arrayBuffer());
            if (b.length < 1_500_000) {
              let bin = "";
              for (let i = 0; i < b.length; i += 0x8000) bin += String.fromCharCode(...b.subarray(i, i + 0x8000));
              out = btoa(bin);
            }
          }
        } catch { /* skip */ }
        cache.set(url, out);
        return out;
      };
      const products: Record<string, string> = {};
      const linePics: Record<string, string> = {};
      await Promise.all([
        ...[...photo.entries()].map(async ([id, u]) => { const b = await grab(u); if (b) products[id] = b; }),
        ...[...lineUrl.entries()].map(async ([id, u]) => { const b = await grab(u); if (b) linePics[id] = b; }),
      ]);
      return json({ ok: true, products, lines: linePics });
    }
    if (action === "granted_scopes") {
      // What the store has actually approved for this connection.
      const d = await gql(admin, store, sec, `{ currentAppInstallation { accessScopes { handle } } }`);
      return json({ ok: true, scopes: (d.currentAppInstallation?.accessScopes ?? []).map((x: { handle: string }) => x.handle) });
    }
    if (action === "list_variants") {
      // Every product variant in the store, for bulk matching to Opstation products.
      const out: Array<Record<string, unknown>> = [];
      let after: string | null = null;
      for (let page = 0; page < 30; page++) {
        const d = await gql(admin, store, sec,
          `query($after: String) { productVariants(first: 250, after: $after) {
             pageInfo { hasNextPage endCursor }
             nodes { id title sku barcode product { title status } } } }`, { after });
        for (const v of d.productVariants.nodes) {
          out.push({ id: v.id, product: v.product?.title ?? "", variant: v.title ?? "", sku: v.sku ?? "",
            barcode: v.barcode ?? "", status: v.product?.status ?? "" });
        }
        if (!d.productVariants.pageInfo.hasNextPage) break;
        after = d.productVariants.pageInfo.endCursor;
      }
      // Suggestions from the item codes (finished products only) + any saved choice.
      const cat = await loadCatalog(admin, store);
      primeClaims(cat, out.map((v) => String(v.sku ?? "")));
      for (const v of out) {
        const sku = String(v.sku ?? "").trim();
        const auto = autoSuggest(cat, sku, String(v.barcode ?? "").trim(), String(v.product ?? ""));
        const saved = savedFor(cat, String(v.id), sku);
        v.auto = auto;
        v.saved = saved && (saved.product_id || saved.components?.length)
          ? (saved.components?.length ? saved.components : [{ product_id: saved.product_id, qty: 1 }])
          : null;
      }
      return json({ ok: true, variants: out, groups: cat.groups, all_groups: cat.allGroups });
    }
    if (action === "test_sku") {
      // Try SKU rules (saved or not) on sample SKUs: how each one is read.
      const cat = await loadCatalog(admin, store);
      if (body.rules) cat.rules = rulesOf(body.rules);
      const ids = new Set<string>();
      const out = ((body.skus ?? []) as string[]).slice(0, 20).map((sku) => {
        const segs = parseSegs(cat.rules, String(sku ?? ""));
        const parts = segs.map((x) => { const r = resolveSeg(cat, x); [r.product_id, ...r.choices].forEach((i) => i && ids.add(i)); return r; });
        return { sku, parts };
      });
      const names: Record<string, string> = {};
      if (ids.size) {
        const { data } = await admin.from("products").select("id, name").in("id", [...ids]);
        for (const p of data ?? []) names[p.id] = p.name;
      }
      return json({ ok: true, results: out, names, rules: cat.rules });
    }
    if (action === "rematch") {
      return json({ ok: true, orders: await rematchOpen(admin, store) });
    }
    if (action === "authorize_url") {
      if (!isAdminRole(mine.role)) return json({ error: "Only an admin can do this." }, 403);
      if (!sec.client_id) return json({ error: "This store was connected with an access token — reconnect it with the Client ID instead." }, 400);
      return json({ ok: true, authorize_url: await authorizeUrl(store, sec) });
    }
    if (action === "disconnect") {
      if (!isAdminRole(mine.role)) return json({ error: "Only an admin can disconnect a store." }, 403);
      await admin.from("shop_stores").update({ is_active: false, webhooks_ok: false }).eq("id", store.id);
      await admin.from("shop_store_secrets").update({ access_token: null, token_expires_at: null }).eq("store_id", store.id);
      return json({ ok: true });
    }
    return json({ error: "Unknown action." }, 400);
  } catch (e) {
    const msg = (e as Error).message;
    if (body.order_id && action === "fulfill") {
      await admin.from("shop_orders").update({ fulfil_error: msg.slice(0, 500) }).eq("id", body.order_id);
    }
    return json({ error: msg }, 400);
  }
});
