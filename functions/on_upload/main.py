"""on-upload : déclenchée par Eventarc à la finalisation d'un objet dans le bucket des fichiers.

- ignore les objets hors de uploads/ ;
- au-delà de la limite : supprime le fichier et passe le transfert à « refuse » ;
- sinon : passe à « pret », enregistre la taille et publie un message sur le sujet.

Idempotence : un même événement peut arriver deux fois.
1. Seul un transfert « en_attente » est traité : une seconde livraison le trouve déjà traité.
2. La mise à jour utilise if_generation_match : si deux livraisons arrivent en même temps,
   une seule réussit à écrire, l'autre s'arrête sans publier.
"""

import json
import os
import re

import functions_framework
from google.api_core.exceptions import NotFound, PreconditionFailed
from google.cloud import pubsub_v1, storage

BUCKET_META = os.environ["BUCKET_META"]
SUJET = os.environ["SUJET"]  # projects/<projet>/topics/<sujet>
TAILLE_MAX_OCTETS = int(os.environ.get("TAILLE_MAX_OCTETS", 5 * 1024**3))

OBJET_REGEX = re.compile(r"^uploads/([A-Za-z0-9_-]{22})/[^/]+$")

stockage = storage.Client()
editeur = pubsub_v1.PublisherClient()


def journal(severite: str, message: str, **champs) -> None:
    print(json.dumps({"severity": severite, "message": message, **champs}, ensure_ascii=False), flush=True)


@functions_framework.cloud_event
def on_upload(evenement):
    donnees = evenement.data
    nom_objet = donnees.get("name", "")
    correspondance = OBJET_REGEX.match(nom_objet)
    if not correspondance:
        journal("DEBUG", "Objet ignoré", objet=nom_objet)
        return

    transfert_id = correspondance.group(1)
    taille = int(donnees.get("size", 0))
    generation_objet = int(donnees["generation"])

    blob_meta = stockage.bucket(BUCKET_META).blob(f"{transfert_id}.json")
    try:
        blob_meta.reload()
        meta = json.loads(blob_meta.download_as_text(if_generation_match=blob_meta.generation))
    except (NotFound, PreconditionFailed):
        journal("WARNING", "Objet sans transfert connu : suppression", objet=nom_objet)
        supprimer(donnees["bucket"], nom_objet, generation_objet)
        return

    if meta.get("objet") != nom_objet:
        journal("WARNING", "Objet inattendu pour ce transfert : suppression", objet=nom_objet, id=transfert_id)
        supprimer(donnees["bucket"], nom_objet, generation_objet)
        return
    if meta.get("statut") != "en_attente":
        journal("INFO", "Événement déjà traité", id=transfert_id, statut=meta.get("statut"))
        return

    if taille > TAILLE_MAX_OCTETS:
        supprimer(donnees["bucket"], nom_objet, generation_objet)
        meta.update(statut="refuse", taille=taille)
    else:
        meta.update(statut="pret", taille=taille)

    try:
        blob_meta.upload_from_string(
            json.dumps(meta, ensure_ascii=False),
            content_type="application/json",
            if_generation_match=blob_meta.generation,
        )
    except PreconditionFailed:
        journal("INFO", "Traitement concurrent déjà fait par une autre livraison", id=transfert_id)
        return

    journal("NOTICE", f"Transfert {meta['statut']}", id=transfert_id, taille=taille, limite=TAILLE_MAX_OCTETS)

    if meta["statut"] == "pret":
        message = {k: meta[k] for k in ("id", "nom", "destinataire", "message")}
        editeur.publish(SUJET, json.dumps(message, ensure_ascii=False).encode("utf-8")).result(timeout=30)


def supprimer(bucket: str, nom_objet: str, generation: int) -> None:
    try:
        stockage.bucket(bucket).blob(nom_objet).delete(if_generation_match=generation)
    except (NotFound, PreconditionFailed):
        pass  # déjà supprimé (livraison en double) ou remplacé entre-temps
