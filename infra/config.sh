# Variables communes, chargées par deploy.sh et destroy.sh.
# Une session Cloud Shell expirée efface les variables : tout est recalculé ici.

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
: "${PROJECT_ID:?Définis PROJECT_ID ou lance : gcloud config set project <projet>}"

REGION="europe-west9"          # Paris (X3)
ZONE="europe-west9-b"

BUCKET_FICHIERS="${PROJECT_ID}-ct-fichiers"
BUCKET_META="${PROJECT_ID}-ct-meta"

# Chaîne d'événements, entièrement sur la VM :
# Cloud Storage -> SUJET_OBJETS -> ABO_OBJETS (on-upload) -> SUJET_PRET -> ABO_PRET (notifier)
SUJET_OBJETS="ct-objets"
ABO_OBJETS="ct-on-upload"
SUJET_PRET="ct-fichier-pret"
ABO_PRET="ct-notifier"

# Clé JSON du compte de service unique, fournie par l'intervenant. Hors du dépôt Git (.gitignore).
RACINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLE_JSON="${CLE_JSON:-${RACINE}/secrets/cle.json}"
# Adresse du compte, lue dans la clé (seul le champ client_email est lu, jamais la clé privée).
if [ -f "$CLE_JSON" ]; then
  SA_EMAIL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["client_email"])' "$CLE_JSON")"
else
  SA_EMAIL=""
fi

VPC="ct-vpc"
SOUS_RESEAU="ct-sous-reseau"
PLAGE="10.10.0.0/24"
ROUTEUR="ct-routeur"
NAT="ct-nat"
PAREFEU_SSH="ct-autoriser-ssh-iap"
VM="ct-vm"

TAILLE_MAX_OCTETS=$((5 * 1024 * 1024 * 1024))   # 5 Go (F3)
LIMITE_A_L_ENVOI="${LIMITE_A_L_ENVOI:-0}"         # 1 = bonus « limite dès l'envoi »

DOSSIER_VM="/opt/cloudtransfert"
UID_CONTENEURS=10001               # utilisateur des conteneurs Python : seul lecteur de la clé sur la VM
ETAT="${RACINE}/infra/.etat"       # adresse publique du tunnel (non versionné)
mkdir -p "$ETAT"

gcloud config set project "$PROJECT_ID" >/dev/null 2>&1
