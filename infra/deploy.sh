#!/usr/bin/env bash
# Déploiement de CloudTransfert, jalon par jalon (X4). Chaque étape peut être rejouée.
#
#   ./infra/deploy.sh 1          # un jalon : 1 à 6
#   ./infra/deploy.sh tout       # jalons 1 à 6 à la suite
#   ./infra/deploy.sh adresse    # après un redémarrage du tunnel : CORS + notifier à jour
#   ./infra/deploy.sh verifier   # vérifications des jalons
#
# Suppression complète : ./infra/destroy.sh

set -euo pipefail
source "$(dirname "$0")/config.sh"

ssh_vm() {
  gcloud compute ssh "$VM" --zone="$ZONE" --tunnel-through-iap --quiet --command="$1"
}

existe() { "$@" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
jalon1() {
  echo "==> Jalon 1 · API du projet ${PROJECT_ID}"
  # compute               : VM, VPC, routeur et Cloud NAT
  # iap                   : SSH par IAP vers la VM sans IP publique
  # storage               : buckets fichiers et métadonnées, URL signées
  # iamcredentials        : signature des URL sans fichier de clé (signBlob)
  # pubsub                : sujet « fichier prêt » entre on-upload et notifier
  # eventarc              : déclencheurs (finalisation d'objet, message Pub/Sub)
  # cloudfunctions        : déploiement des deux fonctions
  # run                   : les fonctions de 2e génération tournent sur Cloud Run
  # cloudbuild            : construction des fonctions à partir du code source
  # artifactregistry      : stockage des images des fonctions
  # logging               : courriel simulé et journaux
  gcloud services enable \
    compute.googleapis.com iap.googleapis.com storage.googleapis.com \
    iamcredentials.googleapis.com pubsub.googleapis.com eventarc.googleapis.com \
    cloudfunctions.googleapis.com run.googleapis.com cloudbuild.googleapis.com \
    artifactregistry.googleapis.com logging.googleapis.com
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
lier_bucket() {
  gcloud storage buckets add-iam-policy-binding "gs://$1" --member="serviceAccount:$2" --role="$3" >/dev/null
}

jalon3() {
  echo "==> Jalon 3 · Identités (S3, S4) : rôles au niveau des ressources"
  for sa in "$SA_API:API CloudTransfert (VM)" "$SA_EVT:Chaîne d'événements CloudTransfert"; do
    nom="${sa%%:*}"
    existe gcloud iam service-accounts describe "${nom}@${PROJECT_ID}.iam.gserviceaccount.com" ||
      gcloud iam service-accounts create "$nom" --display-name="${sa#*:}"
  done
  sleep 10   # propagation des nouveaux comptes avant les liaisons IAM

  # Sujet créé dès maintenant pour lui attacher le rôle de publication.
  existe gcloud pubsub topics describe "$SUJET" || gcloud pubsub topics create "$SUJET"

  # Compte de l'API : signe des URL d'envoi (création) et de lecture, écrit et relit les JSON.
  lier_bucket "$BUCKET_FICHIERS" "$SA_API_EMAIL" roles/storage.objectCreator
  lier_bucket "$BUCKET_FICHIERS" "$SA_API_EMAIL" roles/storage.objectViewer
  lier_bucket "$BUCKET_META"     "$SA_API_EMAIL" roles/storage.objectCreator
  lier_bucket "$BUCKET_META"     "$SA_API_EMAIL" roles/storage.objectViewer
  # Signature sans clé : l'API demande à IAM de signer (signBlob) avec sa propre identité.
  gcloud iam service-accounts add-iam-policy-binding "$SA_API_EMAIL" \
    --member="serviceAccount:${SA_API_EMAIL}" --role=roles/iam.serviceAccountTokenCreator >/dev/null

  # Compte de la chaîne d'événements.
  lier_bucket "$BUCKET_FICHIERS" "$SA_EVT_EMAIL" roles/storage.objectUser   # supprimer un fichier trop gros
  lier_bucket "$BUCKET_META"     "$SA_EVT_EMAIL" roles/storage.objectUser   # lire et réécrire le JSON
  gcloud pubsub topics add-iam-policy-binding "$SUJET" \
    --member="serviceAccount:${SA_EVT_EMAIL}" --role=roles/pubsub.publisher >/dev/null
  # Recevoir des événements Eventarc : ce rôle n'existe qu'au niveau du projet.
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA_EVT_EMAIL}" --role=roles/eventarc.eventReceiver --condition=None >/dev/null
  # (roles/run.invoker sur chaque fonction : accordé au jalon 6, une fois les fonctions créées.)

  # Cloud Storage publie ses événements dans Pub/Sub via son agent de service (niveau projet).
  local agent_gcs
  agent_gcs="$(gcloud storage service-agent --project="$PROJECT_ID")"
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${agent_gcs}" --role=roles/pubsub.publisher --condition=None >/dev/null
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

  if ! existe gcloud compute instances describe "$VM" --zone="$ZONE"; then
    gcloud compute instances create "$VM" \
      --zone="$ZONE" \
      --machine-type=e2-small \
      --subnet="$SOUS_RESEAU" \
      --no-address \
      --service-account="$SA_API_EMAIL" \
      --scopes=cloud-platform \
      --image-family=debian-12 --image-project=debian-cloud \
      --boot-disk-size=20GB \
      --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
      --metadata=enable-oslogin=TRUE \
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

  if existe gcloud functions describe notifier --region="$REGION"; then
    echo "==> notifier : nouvelle adresse dans le courriel simulé"
    gcloud run services update notifier --region="$REGION" --update-env-vars="ADRESSE_PUBLIQUE=${adresse}" --quiet
  fi
}

jalon5() {
  echo "==> Jalon 5 · Conteneurs sur la VM et tunnel Cloudflare (R3, R4, X1, X2)"
  local tmp
  tmp="$(mktemp -d)"
  tar -C "$RACINE" --exclude='__pycache__' -czf "${tmp}/app.tgz" api frontend docker-compose.yml
  cat > "${tmp}/env" <<EOF
BUCKET_FICHIERS=${BUCKET_FICHIERS}
BUCKET_META=${BUCKET_META}
TAILLE_MAX_OCTETS=${TAILLE_MAX_OCTETS}
DUREE_JOURS=7
LIMITE_A_L_ENVOI=${LIMITE_A_L_ENVOI}
EOF
  gcloud compute scp "${tmp}/app.tgz" "${tmp}/env" "${VM}:/tmp/" --zone="$ZONE" --tunnel-through-iap --quiet
  rm -rf "$tmp"

  ssh_vm "set -e
    sudo mkdir -p ${DOSSIER_VM}
    sudo tar -xzf /tmp/app.tgz -C ${DOSSIER_VM}
    sudo mv /tmp/env ${DOSSIER_VM}/.env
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
  echo "==> Jalon 6 · Chaîne d'événements : Eventarc -> on-upload -> Pub/Sub -> notifier"
  [ -s "${ETAT}/adresse" ] || { echo "Lance d'abord le jalon 5 (adresse publique inconnue)" >&2; return 1; }
  local adresse
  adresse="$(cat "${ETAT}/adresse")"
  existe gcloud pubsub topics describe "$SUJET" || gcloud pubsub topics create "$SUJET"

  gcloud functions deploy on-upload \
    --gen2 --runtime=python312 --region="$REGION" \
    --source="${RACINE}/functions/on_upload" --entry-point=on_upload \
    --trigger-event-filters="type=google.cloud.storage.object.v1.finalized" \
    --trigger-event-filters="bucket=${BUCKET_FICHIERS}" \
    --trigger-location="$REGION" \
    --service-account="$SA_EVT_EMAIL" --trigger-service-account="$SA_EVT_EMAIL" \
    --no-allow-unauthenticated --ingress-settings=internal-only \
    --memory=256Mi --max-instances=5 \
    --set-env-vars="BUCKET_META=${BUCKET_META},SUJET=projects/${PROJECT_ID}/topics/${SUJET},TAILLE_MAX_OCTETS=${TAILLE_MAX_OCTETS}"

  gcloud functions deploy notifier \
    --gen2 --runtime=python312 --region="$REGION" \
    --source="${RACINE}/functions/notifier" --entry-point=notifier \
    --trigger-topic="$SUJET" \
    --service-account="$SA_EVT_EMAIL" --trigger-service-account="$SA_EVT_EMAIL" \
    --no-allow-unauthenticated --ingress-settings=internal-only \
    --memory=256Mi --max-instances=5 \
    --set-env-vars="ADRESSE_PUBLIQUE=${adresse}"

  # Eventarc appelle chaque fonction avec le compte des événements : invoker sur ces deux services seulement.
  for f in on-upload notifier; do
    gcloud functions add-invoker-policy-binding "$f" --region="$REGION" \
      --member="serviceAccount:${SA_EVT_EMAIL}" >/dev/null
  done
}

# ---------------------------------------------------------------------------
verifier() {
  echo "==> Jalon 1 : API activées";        gcloud services list --enabled --format='value(config.name)' | sort
  for b in "$BUCKET_FICHIERS" "$BUCKET_META"; do
    echo "==> Jalon 2 : gs://${b}"
    gcloud storage buckets describe "gs://${b}" \
      --format='yaml(location,uniform_bucket_level_access,public_access_prevention,lifecycle_config,cors_config)'
    echo "==> Jalon 3 : IAM de gs://${b}"
    gcloud storage buckets get-iam-policy "gs://${b}" --format='yaml(bindings)'
  done
  echo "==> Jalon 3 : IAM du sujet";        gcloud pubsub topics get-iam-policy "$SUJET" --format='yaml(bindings)'
  echo "==> Jalon 3 : IAM de ${SA_API}";     gcloud iam service-accounts get-iam-policy "$SA_API_EMAIL" --format='yaml(bindings)'
  echo "==> Jalon 3 : rôles projet des comptes CloudTransfert"
  gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members~(${SA_API}|${SA_EVT})@" --format='table(bindings.role,bindings.members)'
  echo "==> Jalon 4 : VM (aucune IP externe attendue)"
  gcloud compute instances describe "$VM" --zone="$ZONE" \
    --format='table(name,status,networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs[0].natIP:label=IP_EXTERNE)'
  echo "==> Jalon 4 : règles de pare-feu du VPC"
  gcloud compute firewall-rules list --filter="network~/${VPC}\$" \
    --format='table(name,direction,sourceRanges.list(),allowed[].map().firewall_rule().list())'
  echo "==> Jalon 5 : conteneurs (aucun port publié attendu)"
  ssh_vm "sudo docker compose -f ${DOSSIER_VM}/docker-compose.yml ps"
  [ -s "${ETAT}/adresse" ] && { printf '    %s/api/sante -> ' "$(cat "${ETAT}/adresse")"; curl -fsS "$(cat "${ETAT}/adresse")/api/sante"; echo; }
  echo "==> Jalon 6 : fonctions";          gcloud functions list --regions="$REGION" --format='table(name,state,eventTrigger.eventType)'
  echo "==> Jalon 6 : derniers courriels simulés"
  gcloud logging read 'resource.type="cloud_run_revision" AND resource.labels.service_name="notifier" AND jsonPayload.message:"COURRIEL SIMULÉ"' \
    --limit=5 --freshness=1d --format='value(timestamp,jsonPayload.message)'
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
