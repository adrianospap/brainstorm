// Brainstorm · automatic EL <-> EN translation of listings and member profiles.
// Runs on Supabase Edge Functions. Uses the free MyMemory API (no key needed).
// The caller must be signed in; it can only translate its own listing / profile
// (admins can also run a backfill over existing content).
import { createClient } from "npm:@supabase/supabase-js@2";

const URL = Deno.env.get("SUPABASE_URL")!;
const SRK = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const EMAIL = Deno.env.get("MYMEMORY_EMAIL") || "talosdigitalmedia@gmail.com"; // raises MyMemory's daily limit

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

type L = "el" | "en";
const GR = /[Ͱ-Ͽἀ-῿]/g, LAT = /[A-Za-z]/g;
function detect(t: string): L {
  const g = (t.match(GR) || []).length, l = (t.match(LAT) || []).length;
  return g >= l * 0.5 && g > 0 ? "el" : "en";
}
async function hash(s: string) {
  const b = await crypto.subtle.digest("SHA-1", new TextEncoder().encode(s));
  return [...new Uint8Array(b)].slice(0, 8).map((x) => x.toString(16).padStart(2, "0")).join("");
}
// split into pieces MyMemory accepts (keep it under ~450 chars), keeping line breaks
function chunks(text: string): string[] {
  const out: string[] = [];
  for (const line of text.split("\n")) {
    if (line.length <= 450) { out.push(line); continue; }
    let cur = "";
    for (const s of line.split(/(?<=[.!;?·])\s+/)) {
      if ((cur + " " + s).trim().length > 450 && cur) { out.push(cur); cur = s; }
      else cur = (cur ? cur + " " : "") + s;
    }
    while (cur.length > 450) { out.push(cur.slice(0, 450)); cur = cur.slice(450); }
    if (cur) out.push(cur);
  }
  return out;
}
async function mm(q: string, from: L, to: L): Promise<string> {
  if (!q.trim()) return q;
  const u = `https://api.mymemory.translated.net/get?q=${encodeURIComponent(q)}&langpair=${from}|${to}&de=${encodeURIComponent(EMAIL)}`;
  const r = await fetch(u);
  if (!r.ok) throw new Error("translate_http_" + r.status);
  const j = await r.json();
  const t = j?.responseData?.translatedText;
  if (j?.responseStatus != 200 || typeof t !== "string" || /MYMEMORY WARNING|QUERY LENGTH LIMIT/i.test(t)) throw new Error("translate_quota");
  return t;
}
async function tr(text: string, from: L, to: L) {
  const parts = chunks(text);
  const res: string[] = [];
  for (const p of parts) res.push(await mm(p, from, to));
  return res.join("\n");
}
const str = (v: unknown, src: L): string => v == null ? "" : typeof v === "string" ? v : ((v as Record<string, string>)[src] ?? (v as Record<string, string>).el ?? (v as Record<string, string>).en ?? "");
const other = (l: L): L => (l === "el" ? "en" : "el");

const admin = createClient(URL, SRK, { auth: { persistSession: false } });

async function doListing(id: number, force = false) {
  const { data: l, error } = await admin.from("listings").select("id,title,descr,pitch,tr").eq("id", id).single();
  if (error || !l) throw new Error("not_found");
  // pick the language the owner wrote in
  const raw = [l.title, l.descr, l.pitch].map((v) => (v && typeof v === "object" ? (v.el ?? v.en ?? "") : v || "")).join("\n");
  const src = detect(raw), dst = other(src);
  const T = str(l.title, src), D = str(l.descr, src), P = str(l.pitch, src);
  const h = await hash([T, D, P].join("\u0001"));
  if (!force && l.tr && l.tr.h === h) return { id, skipped: true };
  const [Tt, Dt, Pt] = [await tr(T, src, dst), await tr(D, src, dst), P ? await tr(P, src, dst) : ""];
  const upd: Record<string, unknown> = {
    title: { [src]: T, [dst]: Tt },
    descr: { [src]: D, [dst]: Dt },
    tr: { src, auto: true, h },
  };
  if (P) upd.pitch = { [src]: P, [dst]: Pt };
  const { error: e2 } = await admin.from("listings").update(upd).eq("id", id);
  if (e2) throw e2;
  return { id, src };
}

async function doProfile(uid: string, force = false) {
  const { data: p, error } = await admin.from("member_profiles").select("user_id,headline,bio,tr").eq("user_id", uid).single();
  if (error || !p) throw new Error("not_found");
  const H = p.headline || "", B = p.bio || "";
  const src = detect(H + "\n" + B), dst = other(src);
  const h = await hash(H + "\u0001" + B);
  if (!force && p.tr && p.tr.h === h) return { uid, skipped: true };
  const tr2 = { src, auto: true, h, headline: { [src]: H, [dst]: await tr(H, src, dst) }, bio: { [src]: B, [dst]: await tr(B, src, dst) } };
  const { error: e2 } = await admin.from("member_profiles").update({ tr: tr2 }).eq("user_id", uid);
  if (e2) throw e2;
  return { uid, src };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  try {
    const auth = req.headers.get("Authorization") || "";
    const userClient = createClient(URL, ANON, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
    const { data: u } = await userClient.auth.getUser();
    const me = u?.user;
    if (!me) return json({ error: "auth" }, 401);
    const { data: prof } = await admin.from("profiles").select("is_admin,banned").eq("id", me.id).single();
    if (prof?.banned) return json({ error: "banned" }, 403);
    const isAdmin = !!prof?.is_admin;
    const body = await req.json().catch(() => ({}));

    if (body.kind === "listing") {
      const id = Number(body.id);
      if (!Number.isFinite(id)) return json({ error: "bad_id" }, 400);
      const { data: l } = await admin.from("listings").select("owner_id").eq("id", id).single();
      if (!l || (l.owner_id !== me.id && !isAdmin)) return json({ error: "forbidden" }, 403);
      return json(await doListing(id, !!body.force && isAdmin));
    }
    if (body.kind === "profile") {
      const uid = isAdmin && body.uid ? String(body.uid) : me.id;
      return json(await doProfile(uid, !!body.force && isAdmin));
    }
    if (body.kind === "backfill" && isAdmin) {
      const done: unknown[] = [], errs: unknown[] = [];
      const { data: ls } = await admin.from("listings").select("id,title,tr").is("tr", null).not("owner_id", "is", null).limit(15);
      for (const l of ls || []) { try { done.push(await doListing(l.id)); } catch (e) { errs.push({ id: l.id, e: String(e) }); } }
      const { data: ps } = await admin.from("member_profiles").select("user_id").is("tr", null).limit(15);
      for (const p of ps || []) { try { done.push(await doProfile(p.user_id)); } catch (e) { errs.push({ uid: p.user_id, e: String(e) }); } }
      return json({ done, errs });
    }
    return json({ error: "bad_request" }, 400);
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
