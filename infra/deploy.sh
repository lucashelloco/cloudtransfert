#!/usr/bin/env bash
# Déploiement de CloudTransfert, jalon par jalon (X4). Chaque étape peut être rejouée.
#
#   ./infra/deploy.sh 1          # un jalon : 1 à 6
#   ./infra/deploy.sh tout       # jalons 1 à 6 à la suite
#   ./infra/deploy.sh adresse    # après un redémarrage du tunnel : CORS + notifier à jour
#   ./infra/deploy.sh verifier   # vérifications des jalons
#
# Prérequis : la clé JSON du compte de service fournie par l'intervenant, dans secrets/cle.json
# (ou CLE_JSON=/chemin/vers/cle.json). Suppression complète : ./infra/destroy.sh

set -euo pipefail
source "$(dirname "$0")/config.sh"

ssh_vm() {
  gcloud compute ssh "$VM" --zone="$ZONE" --tunnel-through-iap --quiet --command="$1"
}

existe() { "$@" >/dev/null 2>&1; }

REFUS=()
# Tente une liaison IAM ; si elle est refusée, la note pour la demander à l'intervenant au lieu d'arrêter.
essayer() {
  local libelle="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "    ok      ${libelle}"
  else
    echo "    REFUSÉ  ${libelle}"
    REFUS+=("$libelle")
  fi
}

exiger_cle() {
  [ -f "$CLE_JSON" ] || { echo "Clé du compte de service introuvable : ${CLE_JSON}" >&2; exit 1; }
  [ -n "$SA_EMAIL" ] || { echo "client_email absent de ${CLE_JSON}" >&2; exit 1; }
}

# ---------------------------------------------------------------------------
API_REQUISES=(
  compute.googleapis.com          # VM, VPC, Cloud Router et Cloud NAT
  iap.googleapis.com              # SSH par IAP vers la VM sans IP publique
  storage.googleapis.com          # buckets, URL signées, notifications d'objets
  pubsub.googleapis.com           # sujets et abonnements de la chaîne d'événements
  logging.googleapis.com          # courriel simulé écrit par notifier
)

jalon1() {
  echo "==> Jalon 1 · API du projet ${PROJECT_ID}"
  local actives manquantes=()
  actives="$(gcloud services list --enabled --format='value(config.name)')"
  for api in "${API_REQUISES[@]}"; do
    if grep -qx "$api" <<< "$actives"; then echo "    déjà activée  ${api}"; else manquantes+=("$api"); fi
  done
  if [ ${#manquantes[@]} -gt 0 ]; then
    echo "    activation : ${manquantes[*]}"
    gcloud services enable "${manquantes[@]}"
  fi
}

# ---------------------------------------------------------------------------
creer_bucket() {
  local bucket="$1" cycle="$2"
  if ! existe gcloud storage buckets describe "gs://${bucket}"; then
    gcloud storage buckets create "gs://${bucket}" \
      --location="$REGION" \
      --uniform-bucket-level-access \
      --public-access-prevention \
      --default-storage-class=STANDARD
  fi
  gcloud storage buckets update "gs://${bucket}" --lifecycle-file="${RACINE}/infra/${cycle}"
}

jalon2() {
  echo "==> Jalon 2 · Buckets privés (S1) avec cycle de vie (F4)"
  creer_bucket "$BUCKET_FICHIERS" cycle-fichiers.json   # fichiers : 7 jours
  creer_bucket "$BUCKET_META" cycle-meta.json           # métadonnées : 8 jours
}

# ---------------------------------------------------------------------------
jalon3() {
  exiger_cle
  echo "==> Jalon 3 · Sujets, abonnements et rôles du compte ${SA_EMAIL}"
  existe gcloud pubsub topics describe "$SUJET_OBJETS" || gcloud pubsub topics create "$SUJET_OBJETS"
  existe gcloud pubsub topics describe "$SUJET_PRET"   || gcloud pubsub topics create "$SUJET_PRET"
  existe gcloud pubsub subscriptions describe "$ABO_OBJETS" ||
    gcloud pubsub subscriptions create "$ABO_OBJETS" --topic="$SUJET_OBJETS" --ack-deadline=60
  existe gcloud pubsub subscriptions describe "$ABO_PRET" ||
    gcloud pubsub subscriptions create "$ABO_PRET" --topic="$SUJET_PRET" --ack-deadline=30

  local m="serviceAccount:${SA_EMAIL}"
  # Signer les URL d'envoi et de lecture, supprimer un fichier trop gros.
  essayer "objectUser sur gs://${BUCKET_FICHIERS}" \
    gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_FICHIERS}" --member="$m" --role=roles/storage.objectUser
  # Écrire, relire et mettre à jour les JSON de métadonnées.
  essayer "objectUser sur gs://${BUCKET_META}" \
    gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_META}" --member="$m" --role=roles/storage.objectUser
  # on-upload lit les notifications d'objets ; notifier lit les messages « fichier prêt ».
  essayer "subscriber sur ${ABO_OBJETS}" \
    gcloud pubsub subscriptions add-iam-policy-binding "$ABO_OBJETS" --member="$m" --role=roles/pubsub.subscriber
  essayer "subscriber sur ${ABO_PRET}" \
    gcloud pubsub subscriptions add-iam-policy-binding "$ABO_PRET" --member="$m" --role=roles/pubsub.subscriber
  # on-upload publie « fichier prêt ».
  essayer "publisher sur ${SUJET_PRET}" \
    gcloud pubsub topics add-iam-policy-binding "$SUJET_PRET" --member="$m" --role=roles/pubsub.publisher
  # Facultatif : sans ce rôle (refusé par l'intervenant), notifier garde le courriel simulé
  # dans les journaux de son conteneur au lieu de Cloud Logging.
  if gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$m" --role=roles/logging.logWriter \
      --condition=None >/dev/null 2>&1; then
    echo "    ok      logging.logWriter sur le projet"
  else
    echo "    absent  logging.logWriter (facultatif : courriel simulé dans les journaux du conteneur)"
  fi

  # Cloud Storage publie ses notifications via son agent de service, sur ce sujet seulement.
  local agent_gcs
  agent_gcs="$(gcloud storage service-agent --project="$PROJECT_ID")"
  essayer "publisher de l'agent Cloud Storage sur ${SUJET_OBJETS}" \
    gcloud pubsub topics add-iam-policy-binding "$SUJET_OBJETS" --member="serviceAccount:${agent_gcs}" --role=roles/pubsub.publisher

  if [ ${#REFUS[@]} -gt 0 ]; then
    echo
    echo "Liaisons refusées, à demander à l'intervenant :"
    printf '  - %s\n' "${REFUS[@]}"
    return 1
  fi
}

# ---------------------------------------------------------------------------
jalon4() {
  echo "==> Jalon 4 · VPC dédié, Cloud NAT, VM sans IP publique (R1, R2)"
  existe gcloud compute networks describe "$VPC" ||
    gcloud compute networks create "$VPC" --subnet-mode=custom
  existe gcloud compute networks subnets describe "$SOUS_RESEAU" --region="$REGION" ||
    gcloud compute networks subnets create "$SOUS_RESEAU" --network="$VPC" --region="$REGION" \
      --range="$PLAGE" --enable-private-ip-google-access

  # Seule règle entrante : SSH depuis la plage des relais IAP.
  existe gcloud compute firewall-rules describe "$PAREFEU_SSH" ||
    gcloud compute firewall-rules create "$PAREFEU_SSH" --network="$VPC" --direction=INGRESS \
      --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20

  # Sortie vers Internet sans IP publique : Cloud Router + Cloud NAT.
  existe gcloud compute routers describe "$ROUTEUR" --region="$REGION" ||
    gcloud compute routers create "$ROUTEUR" --network="$VPC" --region="$REGION"
  existe gcloud compute routers nats describe "$NAT" --router="$ROUTEUR" --region="$REGION" ||
    gcloud compute routers nats create "$NAT" --router="$ROUTEUR" --region="$REGION" \
      --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges

  # La VM ne porte AUCUN compte de service : les conteneurs utilisent la clé du compte unique.
  if ! existe gcloud compute instances describe "$VM" --zone="$ZONE"; then
    gcloud compute instances create "$VM" \
      --zone="$ZONE" \
      --machine-type=e2-small \
      --subnet="$SOUS_RESEAU" \
      --no-address \
      --no-service-account --no-scopes \
      --image-family=debian-12 --image-project=debian-cloud \
      --boot-disk-size=20GB \
      --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
      --metadata-from-file=startup-script="${RACINE}/infra/vm-startup.sh"
  fi

  echo "    attente de Docker sur la VM (installation au premier démarrage)…"
  for _ in $(seq 1 30); do
    if ssh_vm "docker --version && docker compose version" 2>/dev/null; then return 0; fi
    sleep 10
  done
  echo "Docker ne répond pas : voir « sudo journalctl -u google-startup-scripts » sur la VM" >&2
  return 1
}

# ---------------------------------------------------------------------------
adresse_tunnel() {
  ssh_vm "sudo docker compose -f ${DOSSIER_VM}/docker-compose.yml logs cloudflared 2>&1 \
    | grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' | tail -1" 2>/dev/null | tr -d '\r'
}

maj_adresse() {
  echo "==> Adresse publique du tunnel"
  local adresse=""
  for _ in $(seq 1 20); do
    adresse="$(adresse_tunnel)"
    [ -n "$adresse" ] && break
    sleep 5
  done
  [ -n "$adresse" ] || { echo "Adresse du tunnel introuvable dans les journaux de cloudflared" >&2; return 1; }
  echo "$adresse" > "${ETAT}/adresse"
  echo "    ${adresse}"

  echo "==> CORS du bucket des fichiers : uniquement ${adresse} (S5)"
  cat > "${ETAT}/cors.json" <<EOF
[
  {
    "origin": ["${adresse}"],
    "method": ["PUT"],
    "responseHeader": ["Content-Type", "x-goog-content-length-range"],
    "maxAgeSeconds": 3600
  }
]
EOF
  gcloud storage buckets update "gs://${BUCKET_FICHIERS}" --cors-file="${ETAT}/cors.json"

  echo "==> notifier : nouvelle adresse dans le courriel simulé"
  ssh_vm "set -e
    sudo sed -i 's|^ADRESSE_PUBLIQUE=.*|ADRESSE_PUBLIQUE=${adresse}|' ${DOSSIER_VM}/.env
    cd ${DOSSIER_VM} && sudo docker compose up -d --force-recreate notifier" >/dev/null
}

jalon5() {
  exiger_cle
  echo "==> Jalon 5 · Conteneurs sur la VM et tunnel Cloudflare (R3, R4, X1, X2)"
  local tmp
  tmp="$(mktemp -d)"
  tar -C "$RACINE" --exclude='__pycache__' -czf "${tmp}/app.tgz" api frontend evenements docker-compose.yml
  cat > "${tmp}/env" <<EOF
BUCKET_FICHIERS=${BUCKET_FICHIERS}
BUCKET_META=${BUCKET_META}
TAILLE_MAX_OCTETS=${TAILLE_MAX_OCTETS}
DUREE_JOURS=7
LIMITE_A_L_ENVOI=${LIMITE_A_L_ENVOI}
ABONNEMENT_OBJETS=projects/${PROJECT_ID}/subscriptions/${ABO_OBJETS}
SUJET_PRET=projects/${PROJECT_ID}/topics/${SUJET_PRET}
ABONNEMENT_PRET=projects/${PROJECT_ID}/subscriptions/${ABO_PRET}
ADRESSE_PUBLIQUE=https://adresse-pas-encore-connue
EOF
  gcloud compute scp "${tmp}/app.tgz" "${tmp}/env" "${VM}:/tmp/" --zone="$ZONE" --tunnel-through-iap --quiet
  # La clé voyage seule, puis n'est lisible que par l'utilisateur des conteneurs (lecture seule).
  gcloud compute scp "$CLE_JSON" "${VM}:/tmp/cle.json" --zone="$ZONE" --tunnel-through-iap --quiet
  rm -rf "$tmp"

  ssh_vm "set -e
    sudo mkdir -p ${DOSSIER_VM}/secrets
    sudo tar -xzf /tmp/app.tgz -C ${DOSSIER_VM}
    sudo mv /tmp/env ${DOSSIER_VM}/.env
    sudo mv /tmp/cle.json ${DOSSIER_VM}/secrets/cle.json
    sudo chown ${UID_CONTENEURS}:${UID_CONTENEURS} ${DOSSIER_VM}/secrets/cle.json
    sudo chmod 400 ${DOSSIER_VM}/secrets/cle.json
    sudo chmod 700 ${DOSSIER_VM}/secrets
    sudo chown ${UID_CONTENEURS}:${UID_CONTENEURS} ${DOSSIER_VM}/secrets
    rm -f /tmp/app.tgz
    cd ${DOSSIER_VM} && sudo docker compose up -d --build
    sudo docker compose ps"

  maj_adresse
  local adresse
  adresse="$(cat "${ETAT}/adresse")"

  echo "==> Vérification : ${adresse}/api/sante"
  for _ in $(seq 1 20); do
    if [ "$(curl -fsS "${adresse}/api/sante" 2>/dev/null)" = "ok" ]; then
      echo "    ok"
      return 0
    fi
    sleep 5   # le nom *.trycloudflare.com met quelques secondes à exister
  done
  echo "    /api/sante ne répond pas encore : réessaie « curl ${adresse}/api/sante »" >&2
}

# ---------------------------------------------------------------------------
jalon6() {
  echo "==> Jalon 6 · Notification du bucket des fichiers vers ${SUJET_OBJETS}"
  if gcloud storage buckets notifications list "gs://${BUCKET_FICHIERS}" --format='value(topic)' 2>/dev/null \
      | grep -q "/topics/${SUJET_OBJETS}\$"; then
    echo "    déjà en place"
  else
    gcloud storage buckets notifications create "gs://${BUCKET_FICHIERS}" \
      --topic="$SUJET_OBJETS" --event-types=OBJECT_FINALIZE --payload-format=json
  fi
  echo "==> Conteneurs de la chaîne d'événements"
  ssh_vm "cd ${DOSSIER_VM} && sudo docker compose ps on-upload notifier && sudo docker compose logs --tail=5 on-upload notifier"
}

# ---------------------------------------------------------------------------
verifier() {
  echo "==> Jalon 1 : API activées"
  gcloud services list --enabled --format='value(config.name)' | grep -E "$(IFS='|'; echo "${API_REQUISES[*]}")" | sort
  for b in "$BUCKET_FICHIERS" "$BUCKET_META"; do
    echo "==> Jalon 2 : gs://${b}"
    gcloud storage buckets describe "gs://${b}" \
      --format='yaml(location,uniform_bucket_level_access,public_access_prevention,lifecycle_config,cors_config)'
    echo "==> Jalon 3 : IAM de gs://${b}"
    gcloud storage buckets get-iam-policy "gs://${b}" --format='yaml(bindings)'
  done
  for s in "$SUJET_OBJETS" "$SUJET_PRET"; do
    echo "==> Jalon 3 : IAM du sujet ${s}"; gcloud pubsub topics get-iam-policy "$s" --format='yaml(bindings)'
  done
  for a in "$ABO_OBJETS" "$ABO_PRET"; do
    echo "==> Jalon 3 : IAM de l'abonnement ${a}"; gcloud pubsub subscriptions get-iam-policy "$a" --format='yaml(bindings)'
  done
  echo "==> Jalon 4 : VM (aucune IP externe, aucun compte de service attendus)"
  gcloud compute instances describe "$VM" --zone="$ZONE" \
    --format='table(name,status,networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs[0].natIP:label=IP_EXTERNE,serviceAccounts[0].email:label=COMPTE)'
  echo "==> Jalon 4 : règles de pare-feu du VPC"
  gcloud compute firewall-rules list --filter="network~/${VPC}\$" \
    --format='table(name,direction,sourceRanges.list(),allowed[].map().firewall_rule().list())'
  echo "==> Jalon 5 : conteneurs (aucun port publié attendu)"
  ssh_vm "sudo docker compose -f ${DOSSIER_VM}/docker-compose.yml ps"
  [ -s "${ETAT}/adresse" ] && { printf '    %s/api/sante -> ' "$(cat "${ETAT}/adresse")"; curl -fsS "$(cat "${ETAT}/adresse")/api/sante"; echo; }
  echo "==> Jalon 6 : notification du bucket"
  gcloud storage buckets notifications list "gs://${BUCKET_FICHIERS}" --format='table(topic,event_types.list(),payload_format)'
  echo "==> Jalon 6 : derniers courriels simulés (journaux du conteneur notifier)"
  ssh_vm "sudo docker compose -f ${DOSSIER_VM}/docker-compose.yml logs --no-log-prefix notifier 2>&1 | grep 'COURRIEL' | tail -5"
  echo "==> Jalon 6 : derniers courriels simulés (Cloud Logging, si logWriter accordé)"
  gcloud logging read "logName=\"projects/${PROJECT_ID}/logs/cloudtransfert-notifier\"" \
    --limit=5 --freshness=1d --format='value(timestamp,textPayload)' 2>/dev/null || true
}

# ---------------------------------------------------------------------------
case "${1:-}" in
  1) jalon1 ;; 2) jalon2 ;; 3) jalon3 ;; 4) jalon4 ;; 5) jalon5 ;; 6) jalon6 ;;
  tout) jalon1; jalon2; jalon3; jalon4; jalon5; jalon6
        echo; echo "CloudTransfert : $(cat "${ETAT}/adresse")" ;;
  adresse) maj_adresse ;;
  verifier) verifier ;;
  *) echo "Usage : $0 {1|2|3|4|5|6|tout|adresse|verifier}" >&2; exit 1 ;;
esac
