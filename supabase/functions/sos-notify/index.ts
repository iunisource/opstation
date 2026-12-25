// supabase/functions/sos-notify/index.ts
// Sends a driver's SOS to the company's SOS contacts by SMS, WhatsApp and email, then writes how each
// channel went on the alert (sos_alerts.sms_status / wa_status / email_status).
//
// Deploy:  supabase functions deploy sos-notify      (JWT check stays ON: the driver's phone and the web
//          portal call it signed in; the alert is read with the caller's own rights, so only a member of
//          the alert's company can trigger it)
// Secrets: GMAIL_USER, GMAIL_APP_PASSWORD (already set for punch-notify). SUPABASE_URL, SUPABASE_ANON_KEY and
//          SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
// Company settings (app_config, same table as the SMS ones):
//   SMS      org.sms_enabled, org.sms_api_url, org.sms_api_method, org.sms_api_headers, org.sms_api_body,
//            org.sms_api_key, org.sms_sender_id   (the gateway the app already uses for customer SMS)
//   WhatsApp org.sos_wa_api_url, org.sos_wa_api_method, org.sos_wa_api_headers, org.sos_wa_api_body,
//            org.sos_wa_api_key   (any HTTP WhatsApp gateway; {phone} {message} {api_key} are replaced,
//            the same way as for SMS). Not set: WhatsApp is reported "not_configured".
//
// Body: { alert_id: string, kind?: "sos" | "safe" }   ("safe" = the driver says he is safe)

import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

// The web portal calls this function from the browser (the "Send a test message" button), so it must
// answer the browser's CORS check; the phone app does not need it but is not hurt by it.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...cors, "content-type": "application/json" } });

// 92XXXXXXXXXX: country code, no "+", no leading 0 (the same rule the app uses for SMS).
function phone92(raw: string): string {
  let p = (raw || "").replace(/[^0-9]/g, "");
  if (p.startsWith("00")) p = p.substring(2);
  if (p.startsWith("92")) return p;
  if (p.startsWith("0")) return "92" + p.substring(1);
  if (p.length == 10 && p.startsWith("3")) return "92" + p;
  return p;
}

type Cfg = Record<string, string>;

function fill(t: string, vars: Record<string, string>, enc: boolean): string {
  let out = t;
  for (const [k, v] of Object.entries(vars)) out = out.replaceAll(`{${k}}`, enc ? encodeURIComponent(v) : v);
  return out;
}

// One HTTP call to a gateway configured like the SMS one. Returns true when the gateway took it.
async function gatewaySend(
  prefix: string, cfg: Cfg, phone: string, message: string, wantSuccessWord: boolean,
): Promise<boolean> {
  const url = cfg[`${prefix}_url`] || "";
  if (!url) return false;
  const method = (cfg[`${prefix}_method`] || "POST").toUpperCase();
  const key = cfg[`${prefix}_key`] || "";
  const sender = cfg["org.sms_sender_id"] || "";
  const msg = message.replace(/[\r\n]+/g, " ").trim();
  let headers: Record<string, string> = {};
  try {
    const h = JSON.parse(cfg[`${prefix}_headers`] || "{}");
    headers = Object.fromEntries(Object.entries(h).map(([k, v]) => [k, String(v)]));
  } catch (_) { /* ignore */ }
  const vars = { phone, message: msg, api_key: key, sender_id: sender };
  try {
    let resp: Response;
    if (method === "GET") {
      resp = await fetch(fill(url, vars, true), { headers });
    } else {
      const body = fill(cfg[`${prefix}_body`] || "", vars, false);
      const isJson = body.trim().startsWith("{");
      headers["Content-Type"] = isJson ? "application/json" : "application/x-www-form-urlencoded";
      resp = await fetch(fill(url, vars, false), { method: "POST", headers, body });
    }
    const text = await resp.text();
    if (!(resp.status >= 200 && resp.status < 300)) return false;
    return wantSuccessWord ? text.toUpperCase().includes("SUCCESS") : true;
  } catch (_) {
    return false;
  }
}

function summary(ok: number, total: number): string {
  if (total === 0) return "none";
  if (ok === total) return "sent";
  return ok === 0 ? "failed" : "partial";
}

serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "invalid json" }, 400);
  }
  const alertId = String(body.alert_id ?? "").trim();
  const kind = String(body.kind ?? "sos") === "safe" ? "safe" : "sos";
  if (!alertId) return json({ error: "alert_id required" }, 400);

  const url = Deno.env.get("SUPABASE_URL")!;
  const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  // The alert is read with the caller's own rights: no access, no alert.
  const asCaller = createClient(url, anon, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
  });
  const { data: alert } = await asCaller.from("sos_alerts").select("*").eq("id", alertId).maybeSingle();
  if (!alert) return json({ error: "alert not found" }, 404);

  const admin = createClient(url, service);
  const [{ data: contacts }, { data: cfgRows }, { data: org }] = await Promise.all([
    admin.from("sos_contacts").select("*").eq("org_id", alert.org_id).eq("is_active", true),
    admin.from("app_config").select("key, value").eq("org_id", alert.org_id).is("branch_id", null)
      .in("key", [
        "org.sms_enabled", "org.sms_api_url", "org.sms_api_method", "org.sms_api_headers", "org.sms_api_body",
        "org.sms_api_key", "org.sms_sender_id",
        "org.sos_wa_api_url", "org.sos_wa_api_method", "org.sos_wa_api_headers", "org.sos_wa_api_body", "org.sos_wa_api_key",
      ]),
    admin.from("organizations").select("name").eq("id", alert.org_id).maybeSingle(),
  ]);
  const cfg: Cfg = {};
  for (const r of cfgRows ?? []) cfg[String(r.key)] = String(r.value ?? "");
  const list = contacts ?? [];

  const who = alert.user_name || "A driver";
  const veh = alert.vehicle_reg ? ` (${alert.vehicle_reg})` : "";
  const when = new Date(alert.created_at).toLocaleString("en-GB", { timeZone: "Asia/Karachi", hour12: false });
  const map = alert.lat != null && alert.lng != null
    ? `https://www.google.com/maps?q=${alert.lat},${alert.lng}` : "";
  const test = alert.is_test ? "TEST - " : "";
  const text = kind === "safe"
    ? `${test}SAFE: ${who}${veh} says he is safe now. ${when}`
    : `${test}SOS! ${who}${veh} needs help. ${when}.${map ? " Location: " + map : " Location not available."}`;

  const smsTo = list.filter((c: any) => c.by_sms && c.phone);
  const waTo = list.filter((c: any) => c.by_whatsapp && c.phone);
  const mailTo = list.filter((c: any) => c.by_email && c.email && String(c.email).includes("@"));

  // SMS
  let smsStatus = "none";
  if (smsTo.length > 0) {
    if (cfg["org.sms_enabled"] !== "true" || !cfg["org.sms_api_url"]) smsStatus = "not_configured";
    else {
      const res = await Promise.all(smsTo.map((c: any) =>
        gatewaySend("org.sms_api", cfg, phone92(c.phone), text, true)));
      smsStatus = summary(res.filter(Boolean).length, res.length);
    }
  }
  // WhatsApp
  let waStatus = "none";
  if (waTo.length > 0) {
    if (!cfg["org.sos_wa_api_url"]) waStatus = "not_configured";
    else {
      const res = await Promise.all(waTo.map((c: any) =>
        gatewaySend("org.sos_wa_api", cfg, phone92(c.phone), text, false)));
      waStatus = summary(res.filter(Boolean).length, res.length);
    }
  }
  // Email
  let emailStatus = "none";
  if (mailTo.length > 0) {
    const user = Deno.env.get("GMAIL_USER");
    const pass = Deno.env.get("GMAIL_APP_PASSWORD");
    if (!user || !pass) emailStatus = "not_configured";
    else {
      const client = new SMTPClient({
        connection: { hostname: "smtp.gmail.com", port: 465, tls: true, auth: { username: user, password: pass } },
      });
      const accent = kind === "safe" ? "#047857" : "#C81E1E";
      const isSafe = kind === "safe";
      const soft = isSafe ? "#ECFDF5" : "#FEF2F2";
      const title = isSafe ? "Driver is safe" : "SOS: driver needs help";
      const esc = (t: unknown) => String(t ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
      const row = (k: string, v: string) =>
        `<tr><td style="padding:9px 0;font-size:13px;color:#6b7385;width:96px;vertical-align:top;">${k}</td><td style="padding:9px 0;font-size:15px;font-weight:700;color:#0f1729;">${v}</td></tr>`;
      const coords = alert.lat != null && alert.lng != null
        ? `${Number(alert.lat).toFixed(5)}, ${Number(alert.lng).toFixed(5)}` : "";
      const html = `<!doctype html><html><body style="margin:0;padding:0;background:#eef2f9;font-family:Arial,Helvetica,sans-serif;color:#0f1729;">
<div style="max-width:560px;margin:0 auto;padding:22px 14px;">
<div style="background:#ffffff;border-radius:16px;overflow:hidden;border:1px solid #dfe5f0;">
  <div style="background:${accent};padding:22px 24px;">
    <div style="font-size:11px;letter-spacing:2px;font-weight:700;color:#ffffff;opacity:.85;">OPSTATION ERP${org?.name ? " &middot; " + esc(String(org.name).toUpperCase()) : ""}</div>
    <div style="font-size:24px;line-height:1.25;font-weight:800;color:#ffffff;margin-top:8px;">${isSafe ? "&#10003; " : "&#9888; "}${title}${alert.is_test ? " (TEST)" : ""}</div>
  </div>
  <div style="padding:20px 24px 8px;">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;">
      ${row("Driver", esc(who))}
      ${alert.vehicle_reg ? row("Vehicle", esc(alert.vehicle_reg)) : ""}
      ${row("Time", esc(when))}
      ${coords ? row("Coordinates", esc(coords)) : row("Location", "Not available")}
    </table>
  </div>
  ${map ? `<div style="padding:8px 24px 6px;">
    <a href="${map}" style="display:block;text-align:center;background:${accent};color:#ffffff;text-decoration:none;font-weight:800;font-size:16px;padding:15px 18px;border-radius:12px;">&#128205; Open location in Google Maps</a>
  </div>
  <div style="padding:14px 24px 6px;">
    <div style="font-size:12px;color:#6b7385;margin-bottom:6px;">Link to share (press and hold to copy):</div>
    <div style="background:${soft};border:1px dashed ${accent};border-radius:10px;padding:11px 12px;font-family:Consolas,Menlo,monospace;font-size:13px;word-break:break-all;"><a href="${map}" style="color:#0f1729;text-decoration:none;">${map}</a></div>
  </div>` : ""}
  <div style="padding:18px 24px 22px;">
    <div style="border-top:1px solid #e6eaf2;padding-top:14px;font-size:12px;line-height:1.5;color:#8a93a3;">${isSafe ? "The driver has marked himself safe." : "Call the driver now. If you cannot reach him, call the emergency number 1122."}<br>Automated message from Opstation ERP. You are an SOS contact for this company.</div>
  </div>
</div>
</div></body></html>`;
      let ok = 0;
      for (const c of mailTo) {
        try {
          await client.send({
            from: `Opstation <${user}>`,
            to: String(c.email),
            subject: `${test}${kind === "safe" ? "SAFE" : "SOS"}: ${who}${veh}`,
            html,
          });
          ok++;
        } catch (_) { /* counted as failed */ }
      }
      try { await client.close(); } catch (_) { /* ignore */ }
      emailStatus = summary(ok, mailTo.length);
    }
  }

  // The first message decides the alert's statuses; an all-clear only adds to detail.
  const detail = { ...(alert.detail ?? {}), [kind]: { at: new Date().toISOString(), sms: smsStatus, wa: waStatus, email: emailStatus } };
  const patch: Record<string, unknown> = kind === "sos"
    ? { sms_status: smsStatus, wa_status: waStatus, email_status: emailStatus, detail }
    : { detail };
  await admin.from("sos_alerts").update(patch).eq("id", alertId);

  return json({ ok: true, kind, sms: smsStatus, wa: waStatus, email: emailStatus, contacts: list.length });
});
