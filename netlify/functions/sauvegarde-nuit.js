// BioDex v2.22 — Sauvegarde nocturne de la base dans le bucket privé « sauvegardes ».
// Fonction PLANIFIÉE (voir netlify.toml) : elle ne répond pas aux visiteurs.
const { exporter, deposer } = require("../lib/sauvegarde");

exports.handler = async () => {
  try {
    const exp = await exporter();
    const { effaces } = await deposer(exp);
    console.log("sauvegarde :", exp.nom, Math.round(exp.gz.length / 1024) + " ko", JSON.stringify(exp.comptes), "anciennes effacées :", effaces);
    return { statusCode: 200, body: "ok" };
  } catch (e) {
    console.error("sauvegarde : échec", String(e).slice(0, 300));
    return { statusCode: 500, body: "échec" };
  }
};
