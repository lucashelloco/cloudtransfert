// Page d'envoi : demande une URL signée à l'API, puis envoie le fichier
// directement dans Cloud Storage (le fichier ne passe ni par le tunnel ni par la VM).
"use strict";

const TAILLE_MAX = 5 * 1024 ** 3; // 5 Go : refus immédiat côté navigateur (l'API et on-upload revérifient)
const ATTENTE_MAX_MS = 120_000;   // durée max de la vérification par on-upload

const $ = (id) => document.getElementById(id);
const fichier = $("fichier");
const destinataire = $("destinataire");
const message = $("message");
const envoyer = $("envoyer");
const progression = $("progression");
const pourcentage = $("pourcentage");
let envoiEnCours = false;

function fichierValide() {
  const f = fichier.files[0];
  const trop = f && f.size > TAILLE_MAX;
  $("erreur-fichier").hidden = !trop;
  $("erreur-fichier").textContent = trop ? "Fichier refusé : 5 Go au plus." : "";
  return Boolean(f) && f.size > 0 && !trop;
}

function majBouton() {
  envoyer.disabled = envoiEnCours || !fichierValide() || !destinataire.checkValidity();
}

function etat(texte) {
  $("etat").hidden = false;
  $("etat-texte").textContent = texte;
}

function majProgression(p) {
  progression.value = p;
  pourcentage.textContent = `${p} %`;
}

async function appelApi(chemin, options = {}) {
  const rep = await fetch(`/api${chemin}`, {
    ...options,
    headers: { "Content-Type": "application/json", ...(options.headers || {}) },
  });
  const corps = await rep.json().catch(() => ({}));
  if (!rep.ok) throw new Error(corps.erreur || `Erreur ${rep.status}`);
  return corps;
}

// PUT direct vers Cloud Storage ; XMLHttpRequest donne la progression de l'envoi.
function deposer(url, f, contentType, entetes) {
  return new Promise((resoudre, rejeter) => {
    const xhr = new XMLHttpRequest();
    xhr.open("PUT", url);
    xhr.setRequestHeader("Content-Type", contentType);
    for (const [cle, valeur] of Object.entries(entetes || {})) xhr.setRequestHeader(cle, valeur);
    xhr.upload.onprogress = (e) => {
      if (e.lengthComputable) majProgression(Math.floor((e.loaded / e.total) * 100));
    };
    xhr.onload = () => (xhr.status >= 200 && xhr.status < 300 ? resoudre() : rejeter(new Error(`Cloud Storage a répondu ${xhr.status}`)));
    xhr.onerror = () => rejeter(new Error("Envoi interrompu (réseau ou règle CORS du bucket)"));
    xhr.send(f);
  });
}

// on-upload passe le transfert à « pret » ou « refuse » : on interroge l'API jusqu'à la réponse.
async function attendreVerification(id) {
  const fin = Date.now() + ATTENTE_MAX_MS;
  while (Date.now() < fin) {
    const t = await appelApi(`/transferts/${encodeURIComponent(id)}`);
    if (t.statut !== "en_attente") return t.statut;
    await new Promise((r) => setTimeout(r, 2000));
  }
  return "en_attente";
}

$("formulaire").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (envoyer.disabled) return;
  const f = fichier.files[0];
  envoiEnCours = true;
  majBouton();
  $("lien-zone").hidden = true;
  majProgression(0);

  try {
    etat("Envoi en cours");
    const t = await appelApi("/transferts", {
      method: "POST",
      body: JSON.stringify({
        nom: f.name,
        taille: f.size,
        type: f.type || "application/octet-stream",
        destinataire: destinataire.value.trim(),
        message: message.value,
      }),
    });
    await deposer(t.upload_url, f, t.content_type, t.upload_headers);
    majProgression(100);

    etat("Vérification");
    const statut = await attendreVerification(t.id);
    if (statut === "refuse") {
      etat("Fichier refusé");
    } else if (statut === "pret") {
      etat("Fichier prêt.");
      $("lien").value = `${location.origin}/t.html?id=${encodeURIComponent(t.id)}`;
      $("lien-zone").hidden = false;
    } else {
      etat("Vérification plus longue que prévu : réessayez plus tard avec le lien.");
      $("lien").value = `${location.origin}/t.html?id=${encodeURIComponent(t.id)}`;
      $("lien-zone").hidden = false;
    }
  } catch (err) {
    etat(`Fichier refusé : ${err.message}`);
  } finally {
    envoiEnCours = false;
    majBouton();
  }
});

$("copier").addEventListener("click", async () => {
  await navigator.clipboard.writeText($("lien").value);
  $("copier").textContent = "Copié";
  setTimeout(() => ($("copier").textContent = "Copier"), 1500);
});

fichier.addEventListener("change", majBouton);
destinataire.addEventListener("input", majBouton);
