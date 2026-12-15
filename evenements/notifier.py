"""notifier : conteneur sur la VM, abonné au sujet « fichier prêt ».

Pour chaque message, écrit le courriel simulé :
- toujours sur la sortie standard du conteneur (docker compose logs notifier) ;
- dans Cloud Logging (journal « cloudtransfert-notifier », gravité INFO) si le compte de service
  a le droit d'y écrire (roles/logging.logWriter). Sans ce droit, le message est quand même traité :
  un refus de Cloud Logging ne doit pas faire relivrer le message indéfiniment.
"""

import json
import os

from google.cloud import logging as cloud_logging
from google.cloud import pubsub_v1

ABONNEMENT = os.environ.get("ABONNEMENT_PRET", "")  # conteneur seulement ; inutile en Cloud Run function
ADRESSE_PUBLIQUE = os.environ["ADRESSE_PUBLIQUE"].rstrip("/")
NOM_JOURNAL = "cloudtransfert-notifier"

journal_cloud = None  # créé dans main() : les tests le remplacent par un faux


def sortie(severite: str, message: str, **champs) -> None:
    print(json.dumps({"severity": severite, "message": message, **champs}, ensure_ascii=False), flush=True)


def texte_courriel(transfert: dict) -> str:
    texte = (
        f"[COURRIEL SIMULÉ] À {transfert['destinataire']} : {transfert['nom']} vous attend "
        f"sur {ADRESSE_PUBLIQUE}/t.html?id={transfert['id']}"
    )
    if transfert.get("message"):
        texte += f"\n{transfert['message']}"
    return texte


def rappel(message) -> None:
    try:
        transfert = json.loads(message.data)
        texte = texte_courriel(transfert)
    except Exception as err:  # message illisible : inutile de le relivrer
        sortie("ERROR", "Message illisible, ignoré", erreur=str(err))
        message.ack()
        return

    sortie("INFO", texte)
    if journal_cloud is not None:
        try:
            journal_cloud.log_text(texte, severity="INFO", labels={"transfert": transfert["id"]})
        except Exception as err:  # droit manquant ou panne passagère : le courriel est déjà dans les journaux Docker
            sortie("WARNING", "Cloud Logging indisponible, courriel gardé dans les journaux du conteneur", erreur=str(err))
    message.ack()


def main() -> None:
    global journal_cloud
    try:
        journal_cloud = cloud_logging.Client().logger(NOM_JOURNAL)
    except Exception as err:
        sortie("WARNING", "Client Cloud Logging indisponible", erreur=str(err))
    abonne = pubsub_v1.SubscriberClient()
    sortie("INFO", "notifier à l'écoute", abonnement=ABONNEMENT)
    abonne.subscribe(ABONNEMENT, callback=rappel).result()


if __name__ == "__main__":
    main()
