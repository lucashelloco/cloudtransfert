# Variables communes, chargées par deploy.sh et destroy.sh.
# Une session Cloud Shell expirée efface les variables : tout est recalculé ici.

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
: "${PROJECT_ID:?Définis PROJECT_ID ou lance : gcloud config set project <projet>}"

# Cible : par défaut, tout est créé par les scripts (VM ct-vm, deux buckets).
# CIBLE=bitseater charge infra/cible-bitseater.env : VM et bucket existants, fournis pour le TP.
RACINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CIBLE="${CIBLE:-}"
if [ -n "$CIBLE" ]; then
  # shellcheck source=/dev/null
  source "${RACINE}/infra/cible-${CIBLE}.env"
fi

# Suffixe ajouté à tous les noms : le projet est partagé par la classe (ex. -lucas-h).
SUFFIXE="${SUFFIXE:-}"

REGION="europe-west9"          # Paris (X3)
ZONE="${ZONE:-europe-west9-b}"

BUCKET_FICHIERS="${BUCKET_FICHIERS:-${PROJECT_ID}-ct-fichiers${SUFFIXE}}"
BUCKET_META="${BUCKET_META:-${PROJECT_ID}-ct-meta${SUFFIXE}}"
PREFIXE_META="${PREFIXE_META:-}"                  # « meta/ » si un seul bucket
BUCKET_UNIQUE=0; [ "$BUCKET_FICHIERS" = "$BUCKET_META" ] && BUCKET_UNIQUE=1
VM_EXISTANTE="${VM_EXISTANTE:-0}"                 # 1 = ne pas créer la VM ni son réseau

# Chaîne d'événements, entièrement sur la VM :
# Cloud Storage -> SUJET_OBJETS -> ABO_OBJETS (on-upload) -> SUJET_PRET -> ABO_PRET (notifier)
SUJET_OBJETS="ct-objets${SUFFIXE}"
ABO_OBJETS="${SUJET_OBJETS}-sub"          # lu par on-upload
SUJET_PRET="ct-fichier-pret${SUFFIXE}"
ABO_PRET="${SUJET_PRET}-sub"              # lu par notifier

# Clé JSON du compte de service unique, fournie par l'intervenant. Hors du dépôt Git (.gitignore).
CLE_JSON="${CLE_JSON:-${RACINE}/secrets/cle.json}"
# Adresse du compte, lue dans la clé (seul le champ client_email est lu, jamais la clé privée).
if [ -f "$CLE_JSON" ]; then
  SA_EMAIL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["client_email"])' "$CLE_JSON")"
else
  SA_EMAIL=""
fi

# Chaîne d'événements : « conteneurs » (on-upload et notifier sur la VM)
# ou « fonctions » (Cloud Run functions déclenchées par Eventarc depuis les mêmes sujets).
MODE_EVENEMENTS="${MODE_EVENEMENTS:-conteneurs}"
FN_ON_UPLOAD="ct-on-upload${SUFFIXE}"
FN_NOTIFIER="ct-notifier${SUFFIXE}"
# Compte des fonctions et des déclencheurs : le compte Compute par défaut, le seul que nous
# pouvons attacher (iam.serviceAccounts.actAs). Aucune clé : Cloud Run fournit l'identité.
SA_FONCTIONS="${SA_FONCTIONS:-$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null)-compute@developer.gserviceaccount.com}"

VPC="ct-vpc${SUFFIXE}"
SOUS_RESEAU="ct-sous-reseau${SUFFIXE}"
PLAGE="10.10.0.0/24"
ROUTEUR="ct-routeur${SUFFIXE}"
NAT="ct-nat${SUFFIXE}"
PAREFEU_SSH="ct-autoriser-ssh-iap${SUFFIXE}"
VM="${VM:-ct-vm${SUFFIXE}}"

TAILLE_MAX_OCTETS=$((5 * 1024 * 1024 * 1024))   # 5 Go (F3)
LIMITE_A_L_ENVOI="${LIMITE_A_L_ENVOI:-0}"         # 1 = bonus « limite dès l'envoi »

# Code : la VM clone le dépôt GitHub public (aucun secret dedans) ; .env et clé sont copiés à part.
DEPOT_GIT="${DEPOT_GIT:-https://github.com/lucashelloco/cloudtransfert.git}"
BRANCHE="${BRANCHE:-main}"
DOSSIER_VM="/opt/cloudtransfert"
UID_CONTENEURS=10001               # utilisateur des conteneurs Python : seul lecteur de la clé sur la VM
ETAT="${RACINE}/infra/.etat"       # adresse publique du tunnel (non versionné)
mkdir -p "$ETAT"

gcloud config set project "$PROJECT_ID" >/dev/null 2>&1
