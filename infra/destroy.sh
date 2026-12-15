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

if [ "$VM_EXISTANTE" = 1 ]; then
  # VM fournie pour le TP (ex. bitseater) : on n'y retire que ce que deploy.sh y a mis.
  etape "VM ${VM} conservée : arrêt des conteneurs, suppression des images, du code et de la copie de la clé"
  gcloud compute ssh "$VM" --zone="$ZONE" --tunnel-through-iap --quiet --command="
    if [ -d ${DOSSIER_VM} ]; then
      cd ${DOSSIER_VM} && sudo docker compose down --rmi local --volumes --remove-orphans
      cd / && sudo rm -rf ${DOSSIER_VM}
      echo '    supprimé'
    else
      echo '    absent ou déjà supprimé'
    fi" 2>/dev/null | grep -E '^\s{4}'
else
  etape "VM (conteneurs et copie de la clé compris), pare-feu, Cloud NAT, routeur, sous-réseau, VPC"
  silence gcloud compute instances delete "$VM" --zone="$ZONE"
  silence gcloud compute firewall-rules delete "$PAREFEU_SSH"
  silence gcloud compute routers delete "$ROUTEUR" --region="$REGION"
  silence gcloud compute networks subnets delete "$SOUS_RESEAU" --region="$REGION"
  silence gcloud compute networks delete "$VPC"
fi

etape "Cloud Run functions et leurs déclencheurs Eventarc (abonnements push compris)"
for fn in "$FN_ON_UPLOAD" "$FN_NOTIFIER"; do
  silence gcloud eventarc triggers delete "${fn}-declencheur" --location="$REGION"
  silence gcloud run services delete "$fn" --region="$REGION"
done
etape "Images des fonctions (dépôt cloud-run-source-deploy, créé par le déploiement depuis les sources)"
for fn in "$FN_ON_UPLOAD" "$FN_NOTIFIER"; do
  silence gcloud artifacts docker images delete "${REGION}-docker.pkg.dev/${PROJECT_ID}/cloud-run-source-deploy/${fn}" --delete-tags
done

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
if [ "$VM_EXISTANTE" = 1 ]; then
  echo "--- Dossier ${DOSSIER_VM} sur ${VM}"
  gcloud compute ssh "$VM" --zone="$ZONE" --tunnel-through-iap --quiet \
    --command="ls -d ${DOSSIER_VM} 2>/dev/null || echo '(absent)'; sudo docker ps --filter name=cloudtransfert --format '{{.Names}}'" 2>/dev/null
else
  echo "--- Instances";  gcloud compute instances list --filter="name=${VM}"
  echo "--- Réseaux";    gcloud compute networks list --filter="name=${VPC}"
  echo "--- Routeurs";   gcloud compute routers list --filter="name=${ROUTEUR}"
fi
echo "--- Fonctions";    gcloud run services list --region="$REGION" --format='value(metadata.name)' | grep -xE "(${FN_ON_UPLOAD}|${FN_NOTIFIER})" || echo "(aucune)"
echo "--- Déclencheurs";  gcloud eventarc triggers list --location="$REGION" --format='value(name.basename())' 2>/dev/null | grep -E "^(${FN_ON_UPLOAD}|${FN_NOTIFIER})-declencheur$" || echo "(aucun)"
echo "--- Sujets";       gcloud pubsub topics list --filter="name~(${SUJET_OBJETS}|${SUJET_PRET})"
echo "--- Abonnements";  gcloud pubsub subscriptions list --filter="name~(${ABO_OBJETS}|${ABO_PRET})"
echo "--- Buckets";      gcloud storage buckets list --format='value(name)' | grep -xE "(${BUCKET_FICHIERS}|${BUCKET_META})" || echo "(aucun)"
echo
echo "Reste à faire hors du script : supprimer la clé locale (${CLE_JSON})"
echo "et demander à l'intervenant de révoquer cette clé du compte de service."
