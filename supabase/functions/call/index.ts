// Brainstorm · video calls inside a conversation (LiveKit Cloud, free Build plan).
// Only members of a conversation can start or join its call. Free members get 20
// minutes per call, Premium 45. Each member can start 3 calls a day, and the whole
// site stops starting calls before the monthly free minutes run out.
import { createClient } from "npm:@supabase/supabase-js@2";

const URL = Deno.env.get("SUPABASE_URL")!;
const SRK = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const LK_KEY = Deno.env.get("LIVEKIT_API_KEY") || "";
const LK_SECRET = Deno.env.get("LIVEKIT_API_SECRET") || "";
const LK_HOST = Deno.env.get("LIVEKIT_HOST") || "brainstorm-8tpdgykm.livekit.cloud";
const FREE_MIN = 20, PREMIUM_MIN = 45, PER_DAY = 3;
const MONTH_CAP = 4500; // participant-minutes we allow ourselves out of the 5,000 free

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const admin = createClient(URL, SRK, { auth: { persistSession: false } });

const b64u = (b: Uint8Array | string) => {
  const s = typeof b === "string" ? btoa(unescape(encodeURIComponent(b))) : btoa(String.fromCharCode(...b));
  return s.replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
};
async function jwt(payload: Record<string, unknown>) {
  const head = b64u(JSON.stringify({ alg: "HS256", typ: "JWT" }));
  const body = b64u(JSON.stringify(payload));
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(LK_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(head + "." + body)));
  return head + "." + body + "." + b64u(sig);
}
const now = () => Math.floor(Date.now() / 1000);

async function joinToken(room: string, uid: string, name: string, endsAt: string) {
  const exp = Math.floor(Date.parse(endsAt) / 1000) + 60;
  return await jwt({ iss: LK_KEY, sub: uid, name, nbf: now() - 10, exp,
    video: { room, roomJoin: true, canPublish: true, canSubscribe: true, canPublishData: true } });
}
async function roomApi(method: string, body: Record<string, unknown>) {
  const tok = await jwt({ iss: LK_KEY, sub: "brainstorm-server", nbf: now() - 10, exp: now() + 120, video: { roomCreate: true, roomAdmin: true, roomList: true } });
  const r = await fetch(`https://${LK_HOST}/twirp/livekit.RoomService/${method}`, {
    method: "POST", headers: { Authorization: "Bearer " + tok, "Content-Type": "application/json" }, body: JSON.stringify(body) });
  if (!r.ok) throw new Error("livekit_" + method + "_" + r.status);
  return await r.json().catch(() => ({}));
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  try {
    if (!LK_KEY || !LK_SECRET) return json({ error: "not_configured" }, 503);
    const userClient = createClient(URL, ANON, { global: { headers: { Authorization: req.headers.get("Authorization") || "" } }, auth: { persistSession: false } });
    const { data: u } = await userClient.auth.getUser();
    const me = u?.user;
    if (!me) return json({ error: "auth" }, 401);
    const { data: prof } = await admin.from("profiles").select("full_name,premium,premium_until,banned,is_admin").eq("id", me.id).single();
    if (!prof || prof.banned) return json({ error: "forbidden" }, 403);
    const premium = !!prof.premium && (!prof.premium_until || Date.parse(prof.premium_until) > Date.now());
    const name = String(prof.full_name || "Μέλος").slice(0, 60);
    const body = await req.json().catch(() => ({}));

    const membersOf = async (conv: string) => {
      const { data } = await admin.from("conversation_members").select("user_id").eq("conversation_id", conv);
      return (data || []).map((r) => r.user_id as string);
    };

    if (body.action === "start") {
      const conv = String(body.conv || "");
      const members = await membersOf(conv);
      if (!members.includes(me.id)) return json({ error: "forbidden" }, 403);
      // an ongoing call in this conversation: just join it
      const { data: live } = await admin.from("calls").select("*").eq("conversation_id", conv).eq("status", "live").gt("ends_at", new Date().toISOString()).order("created_at", { ascending: false }).limit(1);
      if (live && live[0]) {
        const c = live[0];
        return json({ call: c.id, url: "wss://" + LK_HOST, token: await joinToken(c.room, me.id, name, c.ends_at), ends_at: c.ends_at, minutes: c.minutes, joined: true });
      }
      if (!prof.is_admin) {
        const { count } = await admin.from("calls").select("id", { count: "exact", head: true }).eq("started_by", me.id).gt("created_at", new Date(Date.now() - 864e5).toISOString());
        if ((count || 0) >= PER_DAY) return json({ error: "call_limit" }, 429);
      }
      const monthStart = new Date(); monthStart.setUTCDate(1); monthStart.setUTCHours(0, 0, 0, 0);
      const { data: mc } = await admin.from("calls").select("minutes,conversation_id").gt("created_at", monthStart.toISOString());
      const used = (mc || []).reduce((a, c) => a + c.minutes * 2, 0);
      const minutes = premium ? PREMIUM_MIN : FREE_MIN;
      if (used + minutes * members.length > MONTH_CAP) return json({ error: "call_quota" }, 429);

      const room = "bs-" + crypto.randomUUID();
      await roomApi("CreateRoom", { name: room, empty_timeout: 120, departure_timeout: 60, max_participants: Math.max(2, members.length) });
      const ends = new Date(Date.now() + minutes * 60000).toISOString();
      const { data: c, error } = await admin.from("calls").insert({ conversation_id: conv, started_by: me.id, room, minutes, ends_at: ends }).select("*").single();
      if (error) throw error;
      await admin.from("messages").insert({ conversation_id: conv, sender_id: me.id, kind: "call", body: c.id });
      return json({ call: c.id, url: "wss://" + LK_HOST, token: await joinToken(room, me.id, name, ends), ends_at: ends, minutes });
    }

    if (body.action === "join" || body.action === "end") {
      const { data: c } = await admin.from("calls").select("*").eq("id", String(body.call || "")).single();
      if (!c) return json({ error: "not_found" }, 404);
      const members = await membersOf(c.conversation_id);
      if (!members.includes(me.id)) return json({ error: "forbidden" }, 403);
      if (body.action === "end") {
        if (c.status === "live") {
          await admin.from("calls").update({ status: "ended", ends_at: new Date().toISOString() }).eq("id", c.id);
          await roomApi("DeleteRoom", { room: c.room }).catch(() => {});
        }
        return json({ ok: true });
      }
      if (c.status !== "live" || Date.parse(c.ends_at) <= Date.now()) return json({ error: "ended" }, 410);
      return json({ call: c.id, url: "wss://" + LK_HOST, token: await joinToken(c.room, me.id, name, c.ends_at), ends_at: c.ends_at, minutes: c.minutes });
    }
    return json({ error: "bad_request" }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
