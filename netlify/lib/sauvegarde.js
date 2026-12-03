// BioDex v2.22 — Export de la base (toutes les tables publiques + identités).
// Utilisé par deux fonctions :
//   • sauvegarde-nuit (planifiée, 3 h 30 heure de Paris) : dépose l'export dans le
//     bucket privé « sauvegardes » de Supabase, garde 14 jours ;
//   • sauvegarde (appelée par spotyserbe chaque nuit avec le secret BioCLIP) :
//     même export, renvoyé pour être gardé HORS de Supabase.
// Les photos ne sont pas dedans (elles sont dans le stockage, et sur les téléphones) :
// l'export contient leurs adresses.
const zlib = require("zlib");

const SB_URL = (process.env.SUPABASE_URL || "").replace(/\/$/, "");
const SB_SERVICE = (process.env.SUPABASE_SERVICE_ROLE_KEY || "").trim();
const GARDER_JOURS = 14;

function enTetes(extra) {
  const h = { apikey: SB_SERVICE, ...extra };
  if (SB_SERVICE.split(".").length === 3) h.Authorization = "Bearer " + SB_SERVICE;
  return h;
}

async function appel(chemin, options = {}) {
  const r = await fetch(SB_URL + chemin, { ...options, headers: enTetes(options.headers) });
  if (!r.ok) {
    const t = await r.text().catch(() => "");
    throw new Error(chemin.split("?")[0] + " : " + r.status + " " + t.slice(0, 120));
  }
  return r;
}

async function rpc(nom) {
  const r = await appel("/rest/v1/rpc/" + nom, { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" });
  return r.json();
}

// Lit une table entière, par pages de 1000 lignes.
async function lireTable(nom) {
  const lignes = [];
  for (let debut = 0; ; debut += 1000) {
    const r = await appel(`/rest/v1/${encodeURIComponent(nom)}?select=*`, {
      headers: { "Range-Unit": "items", Range: `${debut}-${debut + 999}` },
    });
    const page = await r.json();
    lignes.push(...page);
    if (page.length < 1000) break;
    if (debut > 200000) throw new Error("table " + nom + " trop grosse pour cet export");
  }
  return lignes;
}

async function exporter() {
  if (!SB_URL || !SB_SERVICE) throw new Error("SUPABASE_URL ou SUPABASE_SERVICE_ROLE_KEY absente");
  const noms = (await rpc("tables_a_sauvegarder")).map((x) => (typeof x === "string" ? x : x.tables_a_sauvegarder));
  const tables = {};
  const comptes = {};
  for (const nom of noms) {
    tables[nom] = await lireTable(nom);
    comptes[nom] = tables[nom].length;
  }
  const utilisateurs = await rpc("export_utilisateurs");
  comptes["(identités)"] = utilisateurs.length;
  const quand = new Date();
  const contenu = { biodex: "export", format: 1, date: quand.toISOString(), comptes, utilisateurs, tables };
  const gz = zlib.gzipSync(Buffer.from(JSON.stringify(contenu)), { level: 9 });
  const jour = quand.toLocaleDateString("sv-SE", { timeZone: "Europe/Paris" }); // AAAA-MM-JJ
  return { nom: `biodex-${jour}.json.gz`, gz, comptes };
}

// Dépose l'export dans le bucket privé et efface ceux de plus de GARDER_JOURS jours.
async function deposer(exp) {
  await appel(`/storage/v1/object/sauvegardes/${exp.nom}`, {
    method: "POST",
    headers: { "Content-Type": "application/gzip", "x-upsert": "true" },
    body: exp.gz,
  });
  const r = await appel("/storage/v1/object/list/sauvegardes", {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ prefix: "", limit: 1000, sortBy: { column: "name", order: "asc" } }),
  });
  const limite = new Date(Date.now() - GARDER_JOURS * 864e5).toISOString().slice(0, 10);
  const vieux = (await r.json()).map((f) => f.name)
    .filter((n) => /^biodex-\d{4}-\d{2}-\d{2}\.json\.gz$/.test(n) && n.slice(7, 17) < limite);
  if (vieux.length) {
    await appel("/storage/v1/object/sauvegardes", {
      method: "DELETE", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ prefixes: vieux }),
    });
  }
  return { effaces: vieux.length };
}

module.exports = { exporter, deposer };
