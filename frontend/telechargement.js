// Page de téléchargement : l'URL signée de lecture est demandée à chaque affichage
// (elle n'est valable que 15 minutes), puis le navigateur télécharge depuis Cloud Storage.
"use strict";

const $ = (id) => document.getElementById(id);
const id = new URLSearchParams(location.search).get("id") || "";
const VALIDITE_MS = 10 * 60 * 1000; // on redemande une URL si la page est ouverte depuis plus de 10 min
let transfert = null;
let obtenuA = 0;

function erreur(texte) {
  $("erreur").textContent = texte;
  $("erreur").hidden = false;
}

function formaterTaille(octets) {
  if (octets == null) return "—";
  const go = octets / 1024 ** 3;
  if (go >= 1) return `${go.toLocaleString("fr-FR", { maximumFractionDigits: 2 })} Go`;
  return `${(octets / 1024 ** 2).toLocaleString("fr-FR", { maximumFractionDigits: 1 })} Mo`;
}

async function charger() {
  const rep = await fetch(`/api/transferts/${encodeURIComponent(id)}`);
  if (!rep.ok) return null;
  obtenuA = Date.now();
  return rep.json();
}

async function afficher() {
  transfert = id ? await charger().catch(() => null) : null;
  if (!transfert || transfert.statut === "refuse") {
    erreur("Fichier introuvable ou expiré");
    return;
  }
  $("nom").textContent = transfert.nom;
  $("taille").textContent = formaterTaille(transfert.taille);
  $("expire").textContent = new Date(transfert.expire).toLocaleDateString("fr-FR");
  $("infos").hidden = false;

  if (transfert.statut !== "pret") {
    erreur("Fichier pas encore prêt");
    return;
  }
  $("telecharger").hidden = false;
}

$("telecharger").addEventListener("click", async () => {
  if (Date.now() - obtenuA > VALIDITE_MS) transfert = await charger();
  if (!transfert || !transfert.download_url) {
    erreur("Fichier introuvable ou expiré");
    return;
  }
  location.href = transfert.download_url;
});

afficher();
