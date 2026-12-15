# Variables communes, chargées par deploy.sh et destroy.sh.
# Une session Cloud Shell expirée efface les variables : tout est recalculé ici.

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
: "${PROJECT_ID:?Définis PROJECT_ID ou lance : gcloud config set project <projet>}"

REGION="europe-west9"          # Paris (X3)
ZONE="europe-west9-b"

BUCKET_FICHIERS="${PROJECT_ID}-ct-fichiers"
BUCKET_META="${PROJECT_ID}-ct-meta"
SUJET="ct-fichier-pret"

SA_API="ct-api"
SA_EVT="ct-evenements"
SA_API_EMAIL="${SA_API}@${PROJECT_ID}.iam.gserviceaccount.com"
SA_EVT_EMAIL="${SA_EVT}@${PROJECT_ID}.iam.gserviceaccount.com"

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
RACINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ETAT="${RACINE}/infra/.etat"       # adresse publique du tunnel (non versionné)
mkdir -p "$ETAT"

gcloud config set project "$PROJECT_ID" >/dev/null 2>&1
