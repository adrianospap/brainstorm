// Brainstorm · web push notifications for new chat messages, offers and video calls.
// Called only by the database trigger on public.messages (checked with a shared secret).
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
let cfg: Record<string, string> | null = null;

const T = {
  el: { call: "σε καλεί σε βιντεοκλήση", offer: "Νέα προσφορά", share: "σου έστειλε μια αγγελία", msg: "Νέο μήνυμα" },
  en: { call: "is calling you", offer: "New offer", share: "sent you a listing", msg: "New message" },
};
const eur = (n: number) => new Intl.NumberFormat("el-GR", { style: "currency", currency: "EUR", maximumFractionDigits: 0 }).format(n);

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method", { status: 405 });
  if (!cfg) { const { data } = await admin.rpc("push_config"); cfg = data || {}; }
  if (!cfg?.push_hook || req.headers.get("x-push-secret") !== cfg.push_hook) return new Response("forbidden", { status: 403 });
  try {
    const { id } = await req.json();
    const { data: m } = await admin.from("messages").select("id,conversation_id,sender_id,kind,body,amount,eq").eq("id", id).single();
    if (!m || !["text", "offer", "share", "call"].includes(m.kind)) return new Response("skip");
    const { data: mem } = await admin.from("conversation_members").select("user_id").eq("conversation_id", m.conversation_id);
    const to = (mem || []).map((r) => r.user_id).filter((u) => u !== m.sender_id);
    if (!to.length) return new Response("none");
    const { data: subs } = await admin.from("push_subs").select("id,user_id,endpoint,p256dh,auth,prefs").in("user_id", to);
    if (!subs?.length) return new Response("nosubs");
    const { data: who } = await admin.from("profiles").select("full_name").eq("id", m.sender_id).single();
    const name = (who?.full_name || "Brainstorm").slice(0, 60);
    webpush.setVapidDetails("mailto:talosdigitalmedia@gmail.com", cfg.vapid_public, cfg.vapid_private);
    const pref = m.kind === "call" ? "call" : m.kind === "offer" ? "offer" : "msg";
    const gone: number[] = [];
    await Promise.all(subs.map(async (s) => {
      const p = s.prefs || {};
      if (p[pref] === false) return;
      const L = (p.lang === "en" ? T.en : T.el);
      let title = name, body = "";
      if (m.kind === "call") { title = "📹 " + name; body = L.call; }
      else if (m.kind === "offer") { title = L.offer + " · " + name; body = m.amount ? eur(+m.amount) + (m.eq ? " · " + m.eq + "%" : "") : ""; }
      else if (m.kind === "share") { body = L.share; }
      else { body = String(m.body || L.msg).slice(0, 140); }
      const payload = JSON.stringify({ title, body, url: "./#chat-s" + m.conversation_id, tag: (m.kind === "call" ? "call-" : "conv-") + m.conversation_id, call: m.kind === "call" });
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: m.kind === "call" ? 120 : 86400, urgency: m.kind === "call" ? "high" : "normal" });
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) gone.push(s.id);
      }
    }));
    if (gone.length) await admin.from("push_subs").delete().in("id", gone);
    return new Response("ok");
  } catch (e) {
    return new Response(String(e), { status: 500 });
  }
});
