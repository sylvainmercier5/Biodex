// BioDex v2.22 — Copie de la base HORS de Supabase.
// spotyserbe l'appelle chaque nuit (crontab) avec l'en-tête X-BioDex-Cle, égal au
// secret partagé du service BioCLIP (variable BIOCLIP_CLE). Sans lui : 401.
// Fait un export frais, le dépose aussi dans le bucket, et le renvoie (gzip).
const crypto = require("crypto");
const { exporter, deposer } = require("../lib/sauvegarde");

const CLE = process.env.BIOCLIP_CLE || "";

function cleValide(recue) {
  if (!CLE || !recue) return false;
  const a = Buffer.from(String(recue)), b = Buffer.from(CLE);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

exports.handler = async (event) => {
  const h = event.headers || {};
  if (event.httpMethod !== "GET") return { statusCode: 405, body: "" };
  if (!cleValide(h["x-biodex-cle"] || h["X-BioDex-Cle"])) return { statusCode: 401, body: "" };
  try {
    const exp = await exporter();
    try { await deposer(exp); } catch (e) { console.error("sauvegarde : dépôt bucket impossible", String(e).slice(0, 200)); }
    console.log("sauvegarde externe :", exp.nom, Math.round(exp.gz.length / 1024) + " ko");
    return {
      statusCode: 200,
      headers: { "Content-Type": "application/gzip", "Content-Disposition": `attachment; filename="${exp.nom}"`, "Cache-Control": "no-store" },
      body: exp.gz.toString("base64"),
      isBase64Encoded: true,
    };
  } catch (e) {
    console.error("sauvegarde : échec", String(e).slice(0, 300));
    // Le demandeur a prouvé qu'il détient le secret : on peut lui dire pourquoi.
    return { statusCode: 500, body: "échec : " + String(e).slice(0, 300) };
  }
};
