#!/usr/bin/env bash
# Jalon 8 · Supprime tout ce que deploy.sh a créé, puis affiche les listes de vérification.
#   ./infra/destroy.sh
# Chaque suppression ignore une ressource déjà absente : le script peut être rejoué.

set -uo pipefail
source "$(dirname "$0")/config.sh"

echo "Projet : ${PROJECT_ID}. Tout CloudTransfert va être supprimé (fichiers compris)."
read -r -p "Confirmer en tapant « supprimer » : " reponse
[ "$reponse" = "supprimer" ] || { echo "Annulé."; exit 1; }

etape() { echo "==> $*"; }
silence() { "$@" --quiet >/dev/null 2>&1 && echo "    supprimé" || echo "    absent ou déjà supprimé"; }

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"

etape "Fonctions (leurs déclencheurs Eventarc et abonnements Pub/Sub partent avec)"
for f in on-upload notifier; do silence gcloud functions delete "$f" --region="$REGION"; done

etape "Images des fonctions dans Artifact Registry (gcf-artifacts)"
for paquet in $(gcloud artifacts packages list --repository=gcf-artifacts --location="$REGION" \
    --format='value(name)' 2>/dev/null | grep -E '(on--upload|notifier)$'); do
  silence gcloud artifacts packages delete "$paquet" --repository=gcf-artifacts --location="$REGION"
done
if [ -z "$(gcloud artifacts packages list --repository=gcf-artifacts --location="$REGION" --format='value(name)' 2>/dev/null)" ]; then
  silence gcloud artifacts repositories delete gcf-artifacts --location="$REGION"
fi

etape "Sources des fonctions (buckets gcf-v2-* créés par le déploiement)"
for b in "gcf-v2-sources-${PROJECT_NUMBER}-${REGION}" "gcf-v2-uploads-${PROJECT_NUMBER}.${REGION}.cloudfunctions.appspot.com"; do
  gcloud storage rm -r "gs://${b}/on-upload" "gs://${b}/notifier" --quiet >/dev/null 2>&1
  if existe=$(gcloud storage ls "gs://${b}" 2>/dev/null) && [ -z "$existe" ]; then
    silence gcloud storage buckets delete "gs://${b}"
  fi
done

etape "Sujet Pub/Sub"
silence gcloud pubsub topics delete "$SUJET"

etape "VM, pare-feu, Cloud NAT, routeur, sous-réseau, VPC"
silence gcloud compute instances delete "$VM" --zone="$ZONE"
silence gcloud compute firewall-rules delete "$PAREFEU_SSH"
silence gcloud compute routers delete "$ROUTEUR" --region="$REGION"
silence gcloud compute networks subnets delete "$SOUS_RESEAU" --region="$REGION"
silence gcloud compute networks delete "$VPC"

etape "Buckets et leur contenu"
for b in "$BUCKET_FICHIERS" "$BUCKET_META"; do silence gcloud storage rm -r "gs://${b}"; done

etape "Liaisons IAM du projet"
silence gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EVT_EMAIL}" --role=roles/eventarc.eventReceiver --condition=None
AGENT_GCS="$(gcloud storage service-agent --project="$PROJECT_ID")"
# Attention : à ne retirer que si aucun autre déclencheur Cloud Storage du projet n'en a besoin.
silence gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${AGENT_GCS}" --role=roles/pubsub.publisher --condition=None

etape "Comptes de service"
silence gcloud iam service-accounts delete "$SA_API_EMAIL"
silence gcloud iam service-accounts delete "$SA_EVT_EMAIL"

rm -rf "$ETAT"

echo
echo "==================== Preuve du nettoyage ===================="
echo "--- Instances";         gcloud compute instances list --filter="name=${VM}"
echo "--- Réseaux";           gcloud compute networks list --filter="name=${VPC}"
echo "--- Routeurs";          gcloud compute routers list --filter="name=${ROUTEUR}"
echo "--- Fonctions";         gcloud functions list --regions="$REGION" --filter="name~(on-upload|notifier)"
echo "--- Sujets";            gcloud pubsub topics list --filter="name~${SUJET}"
echo "--- Buckets";           gcloud storage buckets list --format='value(name)' | grep -E 'ct-(fichiers|meta)|gcf-v2' || echo "(aucun)"
echo "--- Comptes de service"; gcloud iam service-accounts list --filter="email~^(${SA_API}|${SA_EVT})@"
echo "--- Liaisons projet";   gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
  --filter="bindings.members~(${SA_API}|${SA_EVT})@" --format='value(bindings.role)' || true
echo "--- Dépôts d'images";   gcloud artifacts repositories list --location="$REGION" --format='value(name)'
