"""on-upload : conteneur sur la VM, abonné aux notifications du bucket des fichiers.

Cloud Storage publie un message Pub/Sub à chaque objet finalisé (notification OBJECT_FINALIZE).
Ce conteneur lit l'abonnement et, pour chaque objet :
- ignore les objets hors de uploads/ ;
- au-delà de la limite : supprime le fichier et passe le transfert à « refuse » ;
- sinon : passe à « pret », enregistre la taille et publie un message sur le sujet « fichier prêt ».

Idempotence : Pub/Sub peut livrer deux fois le même message.
1. Seul un transfert « en_attente » est traité : une seconde livraison le trouve déjà traité.
2. La mise à jour utilise if_generation_match : si deux livraisons arrivent en même temps,
   une seule réussit à écrire, l'autre s'arrête sans publier.
"""

import json
import os
import re

from google.api_core.exceptions import NotFound, PreconditionFailed
from google.cloud import pubsub_v1, storage

BUCKET_META = os.environ["BUCKET_META"]
PREFIXE_META = os.environ.get("PREFIXE_META", "")      # « meta/ » si un seul bucket
ABONNEMENT = os.environ.get("ABONNEMENT_OBJETS", "")  # conteneur seulement ; inutile en Cloud Run function
SUJET_PRET = os.environ["SUJET_PRET"]          # projects/<projet>/topics/ct-fichier-pret
TAILLE_MAX_OCTETS = int(os.environ.get("TAILLE_MAX_OCTETS", 5 * 1024**3))

OBJET_REGEX = re.compile(r"^uploads/([A-Za-z0-9_-]{22})/[^/]+$")

# Créés dans main() : les tests les remplacent par des faux.
stockage = None
editeur = None


def journal(severite: str, message: str, **champs) -> None:
    print(json.dumps({"severity": severite, "message": message, **champs}, ensure_ascii=False), flush=True)


def supprimer(bucket: str, nom_objet: str, generation: int) -> None:
    try:
        stockage.bucket(bucket).blob(nom_objet).delete(if_generation_match=generation)
    except (NotFound, PreconditionFailed):
        pass  # déjà supprimé (livraison en double) ou remplacé entre-temps


def traiter(objet: dict) -> None:
    """Traite la description d'un objet finalisé, telle que Cloud Storage l'envoie."""
    nom_objet = objet.get("name", "")
    correspondance = OBJET_REGEX.match(nom_objet)
    if not correspondance:
        journal("DEBUG", "Objet ignoré", objet=nom_objet)
        return

    transfert_id = correspondance.group(1)
    taille = int(objet.get("size", 0))
    generation_objet = int(objet["generation"])

    blob_meta = stockage.bucket(BUCKET_META).blob(f"{PREFIXE_META}{transfert_id}.json")
    try:
        blob_meta.reload()
        meta = json.loads(blob_meta.download_as_text(if_generation_match=blob_meta.generation))
    except (NotFound, PreconditionFailed):
        journal("WARNING", "Objet sans transfert connu : suppression", objet=nom_objet)
        supprimer(objet["bucket"], nom_objet, generation_objet)
        return

    if meta.get("objet") != nom_objet:
        journal("WARNING", "Objet inattendu pour ce transfert : suppression", objet=nom_objet, id=transfert_id)
        supprimer(objet["bucket"], nom_objet, generation_objet)
        return
    if meta.get("statut") != "en_attente":
        journal("INFO", "Événement déjà traité", id=transfert_id, statut=meta.get("statut"))
        return

    if taille > TAILLE_MAX_OCTETS:
        supprimer(objet["bucket"], nom_objet, generation_objet)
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
        editeur.publish(SUJET_PRET, json.dumps(message, ensure_ascii=False).encode("utf-8")).result(timeout=30)


def rappel(message) -> None:
    """Appelé pour chaque message de l'abonnement. ack = traité ; nack = Pub/Sub le relivrera."""
    if message.attributes.get("eventType") != "OBJECT_FINALIZE":
        message.ack()
        return
    try:
        traiter(json.loads(message.data))
        message.ack()
    except Exception as err:  # erreur passagère : on laisse Pub/Sub relivrer
        journal("ERROR", "Échec du traitement, message relivré plus tard", erreur=str(err))
        message.nack()


def main() -> None:
    global stockage, editeur
    stockage = storage.Client()
    editeur = pubsub_v1.PublisherClient()
    abonne = pubsub_v1.SubscriberClient()
    journal("INFO", "on-upload à l'écoute", abonnement=ABONNEMENT, limite=TAILLE_MAX_OCTETS)
    flux = abonne.subscribe(ABONNEMENT, callback=rappel, flow_control=pubsub_v1.types.FlowControl(max_messages=10))
    flux.result()  # bloque ; en cas d'arrêt, Docker relance le conteneur (restart: unless-stopped)


if __name__ == "__main__":
    main()
