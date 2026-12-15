"""API de CloudTransfert.

L'API ne voit jamais les fichiers : elle écrit les métadonnées d'un transfert
dans le bucket des métadonnées et signe des URL Cloud Storage temporaires.
Le navigateur dépose et télécharge ensuite le fichier directement dans Cloud Storage.

Toute la configuration vient des variables d'environnement (voir .env.example).
"""

import functools
import json
import os
import re
import secrets
import threading
import unicodedata
from datetime import datetime, timedelta, timezone

import google.auth
from flask import Flask, jsonify, request
from google.api_core.exceptions import NotFound
from google.auth.transport.requests import Request as AuthRequest
from google.cloud import storage
from google.oauth2 import service_account


def env_obligatoire(nom: str) -> str:
    valeur = os.environ.get(nom, "").strip()
    if not valeur:
        raise RuntimeError(f"Variable d'environnement manquante : {nom}")
    return valeur


BUCKET_FICHIERS = env_obligatoire("BUCKET_FICHIERS")
BUCKET_META = env_obligatoire("BUCKET_META")
# Préfixe des JSON : vide avec deux buckets, « meta/ » quand fichiers et métadonnées partagent un bucket.
PREFIXE_META = os.environ.get("PREFIXE_META", "")
TAILLE_MAX_OCTETS = int(os.environ.get("TAILLE_MAX_OCTETS", 5 * 1024**3))  # 5 Go
DUREE_JOURS = int(os.environ.get("DUREE_JOURS", 7))
# Bonus : imposer dans l'URL signée que le corps envoyé fasse exactement la taille annoncée.
LIMITE_A_L_ENVOI = os.environ.get("LIMITE_A_L_ENVOI", "0") == "1"

URL_ENVOI_MINUTES = 30
URL_LECTURE_MINUTES = 15
MESSAGE_MAX = 500

# 16 octets aléatoires = 128 bits, encodés en 22 caractères base64url.
ID_REGEX = re.compile(r"^[A-Za-z0-9_-]{22}$")
EMAIL_REGEX = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
MIME_REGEX = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9!#$&^_.+-]*/[a-zA-Z0-9][a-zA-Z0-9!#$&^_.+-]*$")

app = Flask(__name__)


# Clients créés au premier besoin : l'API démarre et répond sur /sante même sans identifiants (jalon 0).
@functools.cache
def client() -> storage.Client:
    return storage.Client()


def bucket_fichiers() -> storage.Bucket:
    return client().bucket(BUCKET_FICHIERS)


def bucket_meta() -> storage.Bucket:
    return client().bucket(BUCKET_META)


# Deux façons de signer une URL, choisies selon les identifiants trouvés :
# - clé JSON du compte de service (GOOGLE_APPLICATION_CREDENTIALS, choix de l'intervenant) :
#   la bibliothèque signe elle-même avec la clé privée ;
# - sinon, compte de service de la VM, sans clé : Cloud Storage fait signer par l'API IAM (signBlob),
#   ce qui demande roles/iam.serviceAccountTokenCreator du compte sur lui-même.
_verrou = threading.Lock()


@functools.cache
def identifiants():
    creds, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
    return creds


def options_signature() -> dict:
    creds = identifiants()
    if isinstance(creds, service_account.Credentials):
        return {"credentials": creds}
    with _verrou:
        if not creds.valid:
            creds.refresh(AuthRequest())
        return {"service_account_email": creds.service_account_email, "access_token": creds.token}


def erreur(message: str, code: int):
    return jsonify({"erreur": message}), code


def nettoyer_nom(nom: str) -> str:
    """Nom sûr pour un chemin d'objet et un en-tête Content-Disposition."""
    nom = unicodedata.normalize("NFKD", nom)
    nom = "".join(c for c in nom if not unicodedata.combining(c))
    nom = re.sub(r"[^A-Za-z0-9._ ()-]+", "_", nom)
    nom = re.sub(r"\.{2,}", ".", nom).strip(" ._")
    return nom[:120] or "fichier"


def maintenant() -> datetime:
    return datetime.now(timezone.utc)


def lire_meta(transfert_id: str) -> dict | None:
    try:
        return json.loads(bucket_meta().blob(f"{PREFIXE_META}{transfert_id}.json").download_as_text())
    except NotFound:
        return None


@app.after_request
def sans_cache(reponse):
    # Les réponses contiennent des URL signées : aucun cache (navigateur ou Cloudflare).
    reponse.headers["Cache-Control"] = "no-store"
    return reponse


@app.get("/sante")
def sante():
    return "ok", 200, {"Content-Type": "text/plain; charset=utf-8"}


@app.post("/transferts")
def creer_transfert():
    donnees = request.get_json(silent=True)
    if not isinstance(donnees, dict):
        return erreur("Corps JSON attendu", 400)

    nom = donnees.get("nom")
    taille = donnees.get("taille")
    type_mime = donnees.get("type") or "application/octet-stream"
    destinataire = donnees.get("destinataire")
    message = donnees.get("message") or ""

    if not isinstance(nom, str) or not nom.strip():
        return erreur("Champ manquant : nom", 400)
    if not isinstance(taille, int) or isinstance(taille, bool) or taille <= 0:
        return erreur("Champ manquant ou invalide : taille", 400)
    if taille > TAILLE_MAX_OCTETS:
        return erreur(f"Fichier trop gros : {TAILLE_MAX_OCTETS} octets au plus", 400)
    if not isinstance(type_mime, str) or not MIME_REGEX.match(type_mime) or len(type_mime) > 200:
        return erreur("Champ invalide : type", 400)
    if not isinstance(destinataire, str) or not EMAIL_REGEX.match(destinataire) or len(destinataire) > 254:
        return erreur("Champ manquant ou invalide : destinataire", 400)
    if not isinstance(message, str) or len(message) > MESSAGE_MAX:
        return erreur(f"Message de {MESSAGE_MAX} caractères au plus", 400)

    transfert_id = secrets.token_urlsafe(16)
    nom_propre = nettoyer_nom(nom)
    objet = f"uploads/{transfert_id}/{nom_propre}"
    cree = maintenant()

    meta = {
        "id": transfert_id,
        "nom": nom_propre,
        "objet": objet,
        "destinataire": destinataire,
        "message": message,
        "statut": "en_attente",
        "taille": None,
        "cree": cree.isoformat(),
        "expire": (cree + timedelta(days=DUREE_JOURS)).isoformat(),
    }
    # if_generation_match=0 : l'écriture échoue si le fichier existe déjà (jamais d'écrasement).
    bucket_meta().blob(f"{PREFIXE_META}{transfert_id}.json").upload_from_string(
        json.dumps(meta, ensure_ascii=False),
        content_type="application/json",
        if_generation_match=0,
    )

    entetes = {"x-goog-content-length-range": f"0,{taille}"} if LIMITE_A_L_ENVOI else None
    upload_url = bucket_fichiers().blob(objet).generate_signed_url(
        version="v4",
        method="PUT",
        expiration=timedelta(minutes=URL_ENVOI_MINUTES),
        content_type=type_mime,
        headers=entetes,
        **options_signature(),
    )

    reponse = {"id": transfert_id, "upload_url": upload_url, "content_type": type_mime}
    if entetes:
        reponse["upload_headers"] = entetes
    return jsonify(reponse), 201


@app.get("/transferts/<transfert_id>")
def lire_transfert(transfert_id: str):
    if not ID_REGEX.match(transfert_id):
        return erreur("Transfert inconnu", 404)
    meta = lire_meta(transfert_id)
    if meta is None or datetime.fromisoformat(meta["expire"]) < maintenant():
        return erreur("Transfert inconnu", 404)

    reponse = {k: meta.get(k) for k in ("id", "nom", "taille", "statut", "expire")}
    if meta.get("statut") == "pret":
            # URL régénérée à chaque appel ; le navigateur propose d'enregistrer sous le nom d'origine.
        reponse["download_url"] = bucket_fichiers().blob(meta["objet"]).generate_signed_url(
            version="v4",
            method="GET",
            expiration=timedelta(minutes=URL_LECTURE_MINUTES),
            response_disposition=f'attachment; filename="{meta["nom"]}"',
            **options_signature(),
        )
    return jsonify(reponse), 200
