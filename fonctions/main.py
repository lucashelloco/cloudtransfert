"""Points d'entrée Cloud Run functions de la chaîne d'événements.

Les deux fonctions reprennent la logique des conteneurs (on_upload.py et notifier.py, copiés
à côté de ce fichier au déploiement) ; seul le déclenchement change : Eventarc livre chaque
message Pub/Sub sous forme de CloudEvent au lieu d'un abonnement lu en continu.

- on_upload_fn : déclenchée par le sujet des objets (notification OBJECT_FINALIZE du bucket).
- notifier_fn  : déclenchée par le sujet « fichier prêt ».

Les fonctions tournent avec le compte de service de Cloud Run : aucune clé JSON ici.
Ce qu'elles écrivent sur la sortie standard part dans Cloud Logging (F5), sans rôle à ajouter.
"""

import base64
import json

import functions_framework
from google.cloud import pubsub_v1, storage

import notifier
import on_upload

on_upload.stockage = storage.Client()
on_upload.editeur = pubsub_v1.PublisherClient()


def message_pubsub(evenement) -> tuple[dict, dict]:
    """Renvoie (attributs, données décodées) du message Pub/Sub porté par le CloudEvent."""
    message = evenement.data["message"]
    donnees = json.loads(base64.b64decode(message["data"]).decode("utf-8"))
    return message.get("attributes") or {}, donnees


@functions_framework.cloud_event
def on_upload_fn(evenement):
    attributs, objet = message_pubsub(evenement)
    if attributs.get("eventType") != "OBJECT_FINALIZE":
        return
    # Une exception fait échouer l'appel : Eventarc et Pub/Sub relivrent le message plus tard.
    on_upload.traiter(objet)


@functions_framework.cloud_event
def notifier_fn(evenement):
    try:
        _, transfert = message_pubsub(evenement)
        texte = notifier.texte_courriel(transfert)
    except Exception as err:  # message illisible : inutile de le relivrer
        notifier.sortie("ERROR", "Message illisible, ignoré", erreur=str(err))
        return
    # Sortie standard d'une Cloud Run function = entrée Cloud Logging de gravité INFO.
    notifier.sortie("INFO", texte, transfert=transfert["id"])
