// BioDex v2.22 — Surveillance des services, toutes les 10 minutes (fonction PLANIFIÉE).
// Note l'état de chaque service dans public.etat_services (lu par la page etat.html).
// Après 2 échecs d'affilée, la base crée un incident et les admins reçoivent une
// notification push ; une autre quand le service revient.
//   • bioclip : GET /etat du service sur spotyserbe (sans secret) ;
//   • claude  : liste des modèles de l'API Anthropic (gratuit, vérifie la clé) ;
//   • base    : une lecture simple dans Supabase ;
//   • budget  : part de l'enveloppe IA du mois déjà consommée (alerte à 90 %).
const SB_URL = (process.env.SUPABASE_URL || "").replace(/\/$/, "");
const SB_SERVICE = (process.env.SUPABASE_SERVICE_ROLE_KEY || "").trim();
const BIOCLIP_URL = (process.env.BIOCLIP_URL || "").replace(/\/$/, "");

function enTetesSb(extra) {
  const h = { apikey: SB_SERVICE, ...extra };
  if (SB_SERVICE.split(".").length === 3) h.Authorization = "Bearer " + SB_SERVICE;
  return h;
}

async function avecDelai(url, options = {}, ms = 8000) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), ms);
  const debut = Date.now();
  try {
    const r = await fetch(url, { ...options, signal: ctrl.signal });
    return { r, ms: Date.now() - debut };
  } finally { clearTimeout(t); }
}

const raison = (e) => (e && e.name === "AbortError" ? "pas de réponse en 8 s" : String((e && e.message) || e).slice(0, 120));

async function verifierBioclip() {
  if (!BIOCLIP_URL) return { ok: false, detail: "non configuré" };
  try {
    const { r, ms } = await avecDelai(BIOCLIP_URL + "/etat");
    if (!r.ok) return { ok: false, detail: "réponse " + r.status };
    const j = await r.json();
    if (!j.charge) return { ok: false, detail: "modèle pas encore chargé" };
    return { ok: true, detail: `BioCLIP ${j.modele || "?"} · seuil ${j.seuil || "?"} · ${ms} ms` };
  } catch (e) { return { ok: false, detail: raison(e) }; }
}

async function verifierClaude() {
  const cle = process.env.ANTHROPIC_API_KEY;
  if (!cle) return { ok: false, detail: "clé absente" };
  try {
    const { r, ms } = await avecDelai("https://api.anthropic.com/v1/models?limit=1", { headers: { "x-api-key": cle, "anthropic-version": "2023-06-01" } });
    if (!r.ok) return { ok: false, detail: "réponse " + r.status };
    return { ok: true, detail: `API joignable · ${ms} ms` };
  } catch (e) { return { ok: false, detail: raison(e) }; }
}

async function verifierBase() {
  try {
    const { r, ms } = await avecDelai(SB_URL + "/rest/v1/ia_budget?select=mois,micro_consommes,micro_plafond&order=mois.desc&limit=1", { headers: enTetesSb() });
    if (!r.ok) return { base: { ok: false, detail: "réponse " + r.status } };
    const [b] = await r.json();
    const base = { ok: true, detail: `lecture en ${ms} ms` };
    if (!b) return { base, budget: { ok: true, detail: "rien consommé ce mois-ci" } };
    const part = b.micro_plafond ? b.micro_consommes / b.micro_plafond : 0;
    const dollars = (n) => (n / 1e6).toFixed(2).replace(".", ",") + " $";
    return { base, budget: { ok: part < 0.9, detail: `${Math.round(part * 100)} % de l'enveloppe de ${b.mois} (${dollars(b.micro_consommes)} sur ${dollars(b.micro_plafond)})` } };
  } catch (e) { return { base: { ok: false, detail: raison(e) } }; }
}

async function noter(service, etat) {
  const r = await fetch(SB_URL + "/rest/v1/rpc/noter_etat", {
    method: "POST",
    headers: enTetesSb({ "Content-Type": "application/json" }),
    body: JSON.stringify({ p_service: service, p_ok: etat.ok, p_detail: etat.detail }),
  });
  if (!r.ok) throw new Error("noter_etat " + service + " : " + r.status);
}

exports.handler = async () => {
  if (!SB_URL || !SB_SERVICE) { console.error("surveiller : variables Supabase absentes"); return { statusCode: 500, body: "" }; }
  const [bioclip, claude, { base, budget }] = await Promise.all([verifierBioclip(), verifierClaude(), verifierBase()]);
  const etats = { bioclip, claude, base, ...(budget ? { budget } : {}) };
  for (const [service, etat] of Object.entries(etats)) {
    try { await noter(service, etat); } catch (e) { console.error("surveiller :", String(e).slice(0, 160)); }
  }
  console.log("surveiller :", Object.entries(etats).map(([s, e]) => s + "=" + (e.ok ? "ok" : "KO (" + e.detail + ")")).join(" "));
  return { statusCode: 200, body: "ok" };
};
