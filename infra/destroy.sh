#!/usr/bin/env bash
# Jalon 8 · Supprime tout ce que deploy.sh a créé, puis affiche les listes de vérification.
#   ./infra/destroy.sh
# Chaque suppression ignore une ressource déjà absente : le script peut être rejoué.
# Le compte de service et sa clé appartiennent à l'intervenant : ils ne sont pas supprimés ici.

set -uo pipefail
source "$(dirname "$0")/config.sh"

echo "Projet : ${PROJECT_ID}. Tout CloudTransfert va être supprimé (fichiers compris)."
read -r -p "Confirmer en tapant « supprimer » : " reponse
[ "$reponse" = "supprimer" ] || { echo "Annulé."; exit 1; }

etape() { echo "==> $*"; }
silence() { "$@" --quiet >/dev/null 2>&1 && echo "    supprimé" || echo "    absent ou déjà supprimé"; }

etape "VM (conteneurs et copie de la clé compris), pare-feu, Cloud NAT, routeur, sous-réseau, VPC"
silence gcloud compute instances delete "$VM" --zone="$ZONE"
silence gcloud compute firewall-rules delete "$PAREFEU_SSH"
silence gcloud compute routers delete "$ROUTEUR" --region="$REGION"
silence gcloud compute networks subnets delete "$SOUS_RESEAU" --region="$REGION"
silence gcloud compute networks delete "$VPC"

etape "Buckets et leur contenu (la notification du bucket part avec lui)"
for b in "$BUCKET_FICHIERS" "$BUCKET_META"; do silence gcloud storage rm -r "gs://${b}"; done

etape "Abonnements et sujets Pub/Sub"
silence gcloud pubsub subscriptions delete "$ABO_OBJETS"
silence gcloud pubsub subscriptions delete "$ABO_PRET"
silence gcloud pubsub topics delete "$SUJET_OBJETS"
silence gcloud pubsub topics delete "$SUJET_PRET"

if [ -n "$SA_EMAIL" ]; then
  etape "Liaison IAM du projet (logging.logWriter du compte ${SA_EMAIL})"
  silence gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA_EMAIL}" --role=roles/logging.logWriter --condition=None
fi

rm -rf "$ETAT"

echo
echo "==================== Preuve du nettoyage ===================="
echo "--- Instances";    gcloud compute instances list --filter="name=${VM}"
echo "--- Réseaux";      gcloud compute networks list --filter="name=${VPC}"
echo "--- Routeurs";     gcloud compute routers list --filter="name=${ROUTEUR}"
echo "--- Sujets";       gcloud pubsub topics list --filter="name~(${SUJET_OBJETS}|${SUJET_PRET})"
echo "--- Abonnements";  gcloud pubsub subscriptions list --filter="name~(${ABO_OBJETS}|${ABO_PRET})"
echo "--- Buckets";      gcloud storage buckets list --format='value(name)' | grep -E 'ct-(fichiers|meta)' || echo "(aucun)"
echo
echo "Reste à faire hors du script : supprimer la clé locale (${CLE_JSON})"
echo "et demander à l'intervenant de révoquer cette clé du compte de service."
