"""notifier : déclenchée par chaque message du sujet Pub/Sub « fichier prêt ».

Écrit le courriel simulé dans Cloud Logging (gravité INFO). Cloud Run lit la sortie
standard : une ligne JSON avec « severity » devient une entrée structurée.
"""

import base64
import json
import os

import functions_framework

ADRESSE_PUBLIQUE = os.environ["ADRESSE_PUBLIQUE"].rstrip("/")


@functions_framework.cloud_event
def notifier(evenement):
    brut = evenement.data["message"]["data"]
    transfert = json.loads(base64.b64decode(brut).decode("utf-8"))

    texte = (
        f"[COURRIEL SIMULÉ] À {transfert['destinataire']} : {transfert['nom']} vous attend "
        f"sur {ADRESSE_PUBLIQUE}/t.html?id={transfert['id']}"
    )
    if transfert.get("message"):
        texte += f"\n{transfert['message']}"

    print(json.dumps({"severity": "INFO", "message": texte, "id": transfert["id"]}, ensure_ascii=False), flush=True)
