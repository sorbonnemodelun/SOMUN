// helloasso-sync : récupère les adhésions HelloAsso de la saison et les ajoute
// à public.helloasso_paid_emails. Les triggers SQL valident ensuite les comptes.
// Secrets requis : HELLOASSO_CLIENT_ID, HELLOASSO_CLIENT_SECRET.
// Optionnels : HELLOASSO_ORG (slug de l'asso).
import { createClient } from "npm:@supabase/supabase-js@2";

const API = "https://api.helloasso.com";
const ORG = Deno.env.get("HELLOASSO_ORG") || "sorbonne-model-united-nations-somun";
const MIN_INTERVAL_MS = 5 * 60 * 1000; // pas plus d'une synchro toutes les 5 min
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

const pad = (n: number) => String(n).padStart(2, "0");
// Même format que l'export CSV HelloAsso : JJ/MM/AAAA HH:MM (heure de Paris)
function frDate(iso?: string) {
  if (!iso) return null;
  const d = new Date(iso);
  if (isNaN(+d)) return null;
  const p = Object.fromEntries(
    new Intl.DateTimeFormat("fr-FR", {
      timeZone: "Europe/Paris", day: "2-digit", month: "2-digit", year: "numeric",
      hour: "2-digit", minute: "2-digit", hour12: false,
    }).formatToParts(d).map((x) => [x.type, x.value]),
  );
  return `${p.day}/${p.month}/${p.year} ${p.hour}:${p.minute}`;
}
const euros = (cents?: number) => (typeof cents === "number" ? (cents / 100).toFixed(2).replace(".", ",") : null);
function seasonStart() {
  const now = new Date();
  const y = now.getUTCMonth() >= 7 ? now.getUTCFullYear() : now.getUTCFullYear() - 1;
  return `${y}-08-01T00:00:00`;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const id = Deno.env.get("HELLOASSO_CLIENT_ID");
  const secret = Deno.env.get("HELLOASSO_CLIENT_SECRET");
  if (!id || !secret) return json({ error: "Secrets HELLOASSO_CLIENT_ID / HELLOASSO_CLIENT_SECRET manquants" }, 500);

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

  // Anti-abus : la fonction est publique (appelée par le cron), on limite la fréquence.
  const { data: last } = await db.from("site_settings").select("value").eq("key", "helloasso_last_sync").maybeSingle();
  const lastMs = last?.value ? Date.parse(last.value) : 0;
  if (lastMs && Date.now() - lastMs < MIN_INTERVAL_MS) return json({ skipped: true, last: last!.value });

  // 1. Jeton OAuth2
  const tok = await fetch(`${API}/oauth2/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "client_credentials", client_id: id, client_secret: secret }),
  });
  if (!tok.ok) return json({ error: "Connexion HelloAsso refusée", status: tok.status }, 502);
  const { access_token } = await tok.json();

  // 2. Adhésions de la saison (tous formulaires d'adhésion de l'asso)
  const rows: Record<string, unknown>[] = [];
  const seen = new Set<string>();
  let token: string | null = null, pages = 0;
  for (let page = 1; page <= 50; page++) {
    const q = new URLSearchParams({
      from: seasonStart(), pageSize: "100", pageIndex: String(page), withDetails: "true",
      tierTypes: "Membership", itemStates: "Processed",
    });
    if (token) { q.delete("pageIndex"); q.set("continuationToken", token); }
    const r = await fetch(`${API}/v5/organizations/${ORG}/items?${q}`, {
      headers: { Authorization: `Bearer ${access_token}`, Accept: "application/json" },
    });
    if (!r.ok) return json({ error: "Lecture HelloAsso impossible", status: r.status, page }, 502);
    const body = await r.json();
    const items: any[] = body?.data || [];
    const before = seen.size;
    for (const it of items) {
      const ref = it?.order?.id;
      if (!ref || seen.has(String(ref))) continue; // une ligne par commande, comme l'export CSV
      seen.add(String(ref));
      const cf = (n: RegExp) =>
        (it.customFields || []).find((f: any) => n.test(String(f?.name || "")))?.answer ?? null;
      rows.push({
        "Référence commande": ref,
        "Date de la commande": frDate(it.order?.date),
        "Statut de la commande": "Validé",
        "Nom adhérent": it.user?.lastName ?? null,
        "Prénom adhérent": it.user?.firstName ?? null,
        "Nom payeur": it.payer?.lastName ?? null,
        "Prénom payeur": it.payer?.firstName ?? null,
        "Email payeur": it.payer?.email ?? null,
        "Raison sociale": it.payer?.company ?? null,
        "Tarif": it.name ?? null,
        "Montant tarif": euros(it.amount),
        "Adresse email": cf(/e-?mail/i) ?? it.payer?.email ?? null,
        "Université fréquentée": cf(/universit/i),
        "Date de naissance": cf(/naissance/i),
      });
    }
    pages = page;
    // On continue tant que la page est pleine (totalPages n'est pas fiable)
    if (items.length < 100 || seen.size === before) break;
    token = body?.pagination?.continuationToken || null;
  }

  // 3. Ajout des nouvelles commandes (les déjà présentes sont ignorées)
  let added = 0;
  for (let i = 0; i < rows.length; i += 200) {
    const { data, error } = await db.from("helloasso_paid_emails")
      .upsert(rows.slice(i, i + 200), { onConflict: '"Référence commande"', ignoreDuplicates: true })
      .select("id");
    if (error) return json({ error: error.message }, 500);
    added += data?.length || 0;
  }
  await db.from("site_settings").upsert({ key: "helloasso_last_sync", value: new Date().toISOString() }, { onConflict: "key" });
  return json({ read: rows.length, pages, added });
});
