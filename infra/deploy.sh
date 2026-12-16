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
# Sujets visés par les notifications d'un bucket (gcloud les range sous « Notification Configuration »).
sujets_notifies() {
  gcloud storage buckets notifications list "gs://$1" --format=json 2>/dev/null | python3 -c '
import json, sys
for n in json.load(sys.stdin):
    c = n.get("Notification Configuration", n)
    print(c.get("topic", ""), ",".join(c.get("event_types", [])), c.get("object_name_prefix", ""))'
}

# Crée un bucket par l'API REST avec TOUTE sa configuration d'un coup : la création ne demande que
# storage.buckets.create, alors que modifier un bucket existant demande storage.buckets.update.
creer_bucket_complet() {
  local bucket="$1" cycle="$2" origine="${3:-}"
  python3 - "$bucket" "$REGION" "${RACINE}/infra/${cycle}" "$origine" > "${ETAT}/bucket.json" <<'PY'
import json, sys
nom, region, cycle, origine = sys.argv[1:5]
corps = {"name": nom, "location": region, "storageClass": "STANDARD",
         "iamConfiguration": {"uniformBucketLevelAccess": {"enabled": True}, "publicAccessPrevention": "enforced"},
         "lifecycle": json.load(open(cycle))}
if origine:
    corps["cors"] = [{"origin": [origine], "method": ["PUT"],
                      "responseHeader": ["Content-Type", "x-goog-content-length-range"], "maxAgeSeconds": 3600}]
print(json.dumps(corps))
PY
  local code
  code="$(curl -s -o "${ETAT}/reponse.json" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" -H 'Content-Type: application/json' \
    "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" --data @"${ETAT}/bucket.json")"
  if [ "$code" = "200" ]; then echo "    créé    gs://${bucket}${origine:+ (CORS : ${origine})}"; else
    echo "    échec de création de gs://${bucket} (HTTP ${code}) : $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("error",{}).get("message",""))' "${ETAT}/reponse.json")" >&2
    return 1
  fi
}

# Garantit la configuration d'un bucket : modification si on en a le droit, sinon recréation s'il est vide.
assurer_bucket() {
  local bucket="$1" cycle="$2" origine="${3:-}"
  if ! existe gcloud storage buckets describe "gs://${bucket}"; then
    creer_bucket_complet "$bucket" "$cycle" "$origine"
    return
  fi
  local options=(--lifecycle-file="${RACINE}/infra/${cycle}")
  if [ -n "$origine" ]; then
    printf '[{"origin":["%s"],"method":["PUT"],"responseHeader":["Content-Type","x-goog-content-length-range"],"maxAgeSeconds":3600}]' \
      "$origine" > "${ETAT}/cors.json"
    options+=(--cors-file="${ETAT}/cors.json")
  fi
  if gcloud storage buckets update "gs://${bucket}" "${options[@]}" >/dev/null 2>&1; then
    echo "    à jour  gs://${bucket}${origine:+ (CORS : ${origine})}"
  elif [ -n "$(sujets_notifies "$bucket")" ]; then
    # Recréer le bucket supprimerait sa notification, que nous ne pouvons pas recréer nous-mêmes.
    echo "    ATTENTION : gs://${bucket} porte une notification Pub/Sub : pas de recréation." >&2
    echo "    Demandez à l'intervenant de lancer :" >&2
    echo "      gcloud storage buckets update gs://${bucket} --cors-file=cors.json" >&2
    [ -s "${ETAT}/cors.json" ] && echo "    avec cors.json = $(cat "${ETAT}/cors.json")" >&2
    return 1
  elif [ -z "$(gcloud storage ls "gs://${bucket}/**" 2>/dev/null | head -1)" ]; then
    echo "    pas le droit de modifier gs://${bucket} ; il est vide : recréation avec la bonne configuration"
    gcloud storage buckets delete "gs://${bucket}" --quiet >/dev/null
    creer_bucket_complet "$bucket" "$cycle" "$origine"
  else
    echo "    ATTENTION : gs://${bucket} contient des fichiers et ne peut pas être modifié." >&2
    echo "    Videz-le (ou demandez storage.buckets.update à l'intervenant), puis relancez." >&2
    return 1
  fi
}

jalon2() {
  echo "==> Jalon 2 · Buckets privés (S1) avec cycle de vie (F4)"
  # Le bucket des fichiers reçoit sa règle CORS au jalon 5, quand l'adresse du tunnel est connue.
  local origine=""; [ -s "${ETAT}/adresse" ] && origine="$(cat "${ETAT}/adresse")"
  if [ "$BUCKET_UNIQUE" = 1 ]; then
    assurer_bucket "$BUCKET_FICHIERS" cycle-bucket-unique.json "$origine"
  else
    assurer_bucket "$BUCKET_FICHIERS" cycle-fichiers.json "$origine"   # fichiers : 7 jours
    assurer_bucket "$BUCKET_META" cycle-meta.json                       # métadonnées : 8 jours
  fi
}

# ---------------------------------------------------------------------------
jalon3() {
  exiger_cle
  echo "==> Jalon 3 · Sujets, abonnements et rôles du compte ${SA_EMAIL}"
  existe gcloud pubsub topics describe "$SUJET_OBJETS" || gcloud pubsub topics create "$SUJET_OBJETS"
  existe gcloud pubsub topics describe "$SUJET_PRET"   || gcloud pubsub topics create "$SUJET_PRET"
  # Abonnements « pull » : seulement pour les conteneurs on-upload et notifier. En mode fonctions,
  # Eventarc crée ses propres abonnements « push » (deploy.sh fonctions).
  if [ "$MODE_EVENEMENTS" = conteneurs ]; then
    existe gcloud pubsub subscriptions describe "$ABO_OBJETS" ||
      gcloud pubsub subscriptions create "$ABO_OBJETS" --topic="$SUJET_OBJETS" --ack-deadline=60
    existe gcloud pubsub subscriptions describe "$ABO_PRET" ||
      gcloud pubsub subscriptions create "$ABO_PRET" --topic="$SUJET_PRET" --ack-deadline=30
  fi

  local m="serviceAccount:${SA_EMAIL}"
  # Signer les URL d'envoi et de lecture, supprimer un fichier trop gros.
  essayer "objectUser sur gs://${BUCKET_FICHIERS}" \
    gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_FICHIERS}" --member="$m" --role=roles/storage.objectUser
  # Écrire, relire et mettre à jour les JSON de métadonnées.
  essayer "objectUser sur gs://${BUCKET_META}" \
    gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_META}" --member="$m" --role=roles/storage.objectUser
  # on-upload lit les notifications d'objets ; notifier lit les messages « fichier prêt ».
  if [ "$MODE_EVENEMENTS" = conteneurs ]; then
    essayer "subscriber sur ${ABO_OBJETS}" \
      gcloud pubsub subscriptions add-iam-policy-binding "$ABO_OBJETS" --member="$m" --role=roles/pubsub.subscriber
    essayer "subscriber sur ${ABO_PRET}" \
      gcloud pubsub subscriptions add-iam-policy-binding "$ABO_PRET" --member="$m" --role=roles/pubsub.subscriber
  fi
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
  agent_gcs="$(gcloud storage service-agent --project="$PROJECT_ID" | tr -d "[:space:]")"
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
  if [ "$VM_EXISTANTE" = 1 ]; then
    echo "==> Jalon 4 · VM existante ${VM} (${ZONE}) : vérification de Docker, Docker Compose et git"
    if ! ssh_vm "docker --version && docker compose version && git --version" 2>/dev/null; then
      echo "    manquants : installation avec infra/vm-startup.sh (quelques minutes)"
      gcloud compute ssh "$VM" --zone="$ZONE" --tunnel-through-iap --quiet --command="sudo bash -s" \
        < "${RACINE}/infra/vm-startup.sh"
      ssh_vm "docker --version && docker compose version && git --version"
    fi
    return
  fi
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
  if gcloud storage buckets describe "gs://${BUCKET_FICHIERS}" --format='value(cors_config)' 2>/dev/null | grep -qF "$adresse"; then
    echo "    déjà en place"
  else
    local cycle=cycle-fichiers.json; [ "$BUCKET_UNIQUE" = 1 ] && cycle=cycle-bucket-unique.json
    assurer_bucket "$BUCKET_FICHIERS" "$cycle" "$adresse" || true
  fi

  echo "==> notifier : nouvelle adresse dans le courriel simulé"
  ssh_vm "set -e
    sudo sed -i 's|^ADRESSE_PUBLIQUE=.*|ADRESSE_PUBLIQUE=${adresse}|' ${DOSSIER_VM}/.env
    cd ${DOSSIER_VM}
    if [ ${MODE_EVENEMENTS} = conteneurs ]; then
      sudo docker compose --profile evenements-conteneurs up -d --force-recreate notifier
    fi" >/dev/null
  if [ "$MODE_EVENEMENTS" = fonctions ] && existe gcloud run services describe "$FN_NOTIFIER" --region="$REGION"; then
    gcloud run services update "$FN_NOTIFIER" --region="$REGION" --update-env-vars="ADRESSE_PUBLIQUE=${adresse}" --quiet >/dev/null
    echo "    fonction ${FN_NOTIFIER} mise à jour"
  fi
}

jalon5() {
  exiger_cle
  echo "==> Jalon 5 · Conteneurs sur la VM et tunnel Cloudflare (R3, R4, X1, X2)"
  # La VM construit les images à partir de GitHub : ce qui n'est pas poussé n'est pas déployé.
  if [ -n "$(git -C "$RACINE" status --porcelain --untracked-files=no 2>/dev/null)" ] || \
     [ "$(git -C "$RACINE" rev-parse HEAD 2>/dev/null)" != "$(git -C "$RACINE" rev-parse "origin/${BRANCHE}" 2>/dev/null)" ]; then
    echo "    ATTENTION : des changements locaux ne sont pas sur GitHub ; la VM déploie origin/${BRANCHE}." >&2
  fi
  local tmp adresse_connue="https://adresse-pas-encore-connue"
  [ -s "${ETAT}/adresse" ] && adresse_connue="$(cat "${ETAT}/adresse")"
  tmp="$(mktemp -d)"
  {
    echo "BUCKET_FICHIERS=${BUCKET_FICHIERS}"
    echo "BUCKET_META=${BUCKET_META}"
    echo "PREFIXE_META=${PREFIXE_META}"
    echo "TAILLE_MAX_OCTETS=${TAILLE_MAX_OCTETS}"
    echo "DUREE_JOURS=7"
    echo "LIMITE_A_L_ENVOI=${LIMITE_A_L_ENVOI}"
    echo "ABONNEMENT_OBJETS=projects/${PROJECT_ID}/subscriptions/${ABO_OBJETS}"
    echo "SUJET_PRET=projects/${PROJECT_ID}/topics/${SUJET_PRET}"
    echo "ABONNEMENT_PRET=projects/${PROJECT_ID}/subscriptions/${ABO_PRET}"
    echo "ADRESSE_PUBLIQUE=${adresse_connue}"
  } > "${tmp}/env"
  # Seuls la configuration et la clé voyagent par SSH.
  gcloud compute scp "${tmp}/env" "${VM}:/tmp/ct-env" --zone="$ZONE" --tunnel-through-iap --quiet
  gcloud compute scp "$CLE_JSON" "${VM}:/tmp/ct-cle.json" --zone="$ZONE" --tunnel-through-iap --quiet
  rm -rf "$tmp"

  # Clone, ou mise à jour d'un dossier existant : .env et secrets/ sont ignorés par Git, donc conservés.
  ssh_vm "set -e
    command -v git >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq git; }
    sudo mkdir -p ${DOSSIER_VM}/secrets
    cd ${DOSSIER_VM}
    [ -d .git ] || sudo git init -q
    sudo git remote remove origin 2>/dev/null || true
    sudo git remote add origin ${DEPOT_GIT}
    sudo git fetch -q --depth 1 origin ${BRANCHE}
    sudo git reset -q --hard FETCH_HEAD
    sudo git log -1 --format='    code déployé : %h %s'
    sudo mv /tmp/ct-env ${DOSSIER_VM}/.env
    sudo mv /tmp/ct-cle.json ${DOSSIER_VM}/secrets/cle.json
    sudo chown -R ${UID_CONTENEURS}:${UID_CONTENEURS} ${DOSSIER_VM}/secrets
    sudo chmod 700 ${DOSSIER_VM}/secrets
    sudo chmod 400 ${DOSSIER_VM}/secrets/cle.json
    if [ ${MODE_EVENEMENTS} = conteneurs ]; then
      sudo docker compose --profile evenements-conteneurs up -d --build
    else
      sudo docker compose up -d --build
      sudo docker compose --profile evenements-conteneurs rm -sf on-upload notifier 2>/dev/null || true
    fi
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
  echo "==> Jalon 6 · Notification du bucket des fichiers vers ${SUJET_OBJETS} (objets uploads/ seulement)"
  if sujets_notifies "$BUCKET_FICHIERS" | grep -q "/topics/${SUJET_OBJETS} "; then
    echo "    déjà en place"
  elif ! gcloud storage buckets notifications create "gs://${BUCKET_FICHIERS}" --topic="$SUJET_OBJETS" \
      --event-types=OBJECT_FINALIZE --payload-format=json --object-prefix=uploads/ 2>"${ETAT}/notif.err"; then
    echo "    REFUSÉ : $(tail -1 "${ETAT}/notif.err")"
    echo "    À faire lancer par l'intervenant :"
    echo "      gcloud pubsub topics add-iam-policy-binding ${SUJET_OBJETS} --project=${PROJECT_ID} \\"
    echo "        --member=serviceAccount:$(gcloud storage service-agent --project="$PROJECT_ID" | tr -d "[:space:]") --role=roles/pubsub.publisher"
    echo "      gcloud storage buckets notifications create gs://${BUCKET_FICHIERS} --topic=projects/${PROJECT_ID}/topics/${SUJET_OBJETS} \\"
    echo "        --event-types=OBJECT_FINALIZE --payload-format=json --object-prefix=uploads/"
  fi
  echo "==> Conteneurs de la chaîne d'événements"
  ssh_vm "cd ${DOSSIER_VM} && sudo docker compose ps on-upload notifier && sudo docker compose logs --tail=5 on-upload notifier"
}

# ---------------------------------------------------------------------------
# Chaîne d'événements en Cloud Run functions : même logique que les conteneurs, déclenchée par
# Eventarc depuis les sujets existants (la notification du bucket ne change pas).
deployer_fonctions() {
  echo "==> Cloud Run functions ${FN_ON_UPLOAD} et ${FN_NOTIFIER} (compte ${SA_FONCTIONS})"
  local src adresse="https://adresse-pas-encore-connue"
  [ -s "${ETAT}/adresse" ] && adresse="$(cat "${ETAT}/adresse")"
  src="$(mktemp -d)"
  cp "${RACINE}/fonctions/main.py" "${RACINE}/fonctions/requirements.txt" \
     "${RACINE}/evenements/on_upload.py" "${RACINE}/evenements/notifier.py" "$src/"
  local commun=(--source="$src" --base-image=python312 --region="$REGION" --service-account="$SA_FONCTIONS"
                --no-allow-unauthenticated --ingress=internal --max-instances=5 --memory=512Mi --quiet)
  # main.py charge les deux modules : chaque fonction reçoit donc toutes les variables.
  local vars="BUCKET_META=${BUCKET_META},PREFIXE_META=${PREFIXE_META},SUJET_PRET=projects/${PROJECT_ID}/topics/${SUJET_PRET},TAILLE_MAX_OCTETS=${TAILLE_MAX_OCTETS},ADRESSE_PUBLIQUE=${adresse}"
  gcloud run deploy "$FN_ON_UPLOAD" --function=on_upload_fn "${commun[@]}" --set-env-vars="$vars"
  gcloud run deploy "$FN_NOTIFIER" --function=notifier_fn "${commun[@]}" --set-env-vars="$vars"
  rm -rf "$src"

  echo "==> Déclencheurs Eventarc (Pub/Sub -> fonctions)"
  local paire fn sujet
  for paire in "${FN_ON_UPLOAD}:${SUJET_OBJETS}" "${FN_NOTIFIER}:${SUJET_PRET}"; do
    fn="${paire%%:*}"; sujet="${paire#*:}"
    if existe gcloud eventarc triggers describe "${fn}-declencheur" --location="$REGION"; then
      echo "    déjà en place : ${fn}-declencheur"
    else
      gcloud eventarc triggers create "${fn}-declencheur" --location="$REGION" \
        --destination-run-service="$fn" --destination-run-region="$REGION" \
        --event-filters="type=google.cloud.pubsub.topic.v1.messagePublished" \
        --transport-topic="projects/${PROJECT_ID}/topics/${sujet}" \
        --service-account="$SA_FONCTIONS"
    fi
  done
}

arreter_conteneurs_evenements() {
  echo "==> Arrêt des conteneurs on-upload et notifier sur ${VM} (remplacés par les fonctions)"
  ssh_vm "cd ${DOSSIER_VM} && sudo docker compose --profile evenements-conteneurs rm -sf on-upload notifier && sudo docker compose ps"
  echo "==> Suppression des abonnements pull qu'ils lisaient (Eventarc a les siens)"
  for a in "$ABO_OBJETS" "$ABO_PRET"; do
    gcloud pubsub subscriptions delete "$a" --quiet >/dev/null 2>&1 && echo "    supprimé : $a" || echo "    absent : $a"
  done
}

# ---------------------------------------------------------------------------
verifier() {
  # Vérification seulement : une lecture refusée (droits IAM, par exemple) ne doit pas tout arrêter.
  set +e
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
  if [ "$MODE_EVENEMENTS" = conteneurs ]; then
    for a in "$ABO_OBJETS" "$ABO_PRET"; do
      echo "==> Jalon 3 : IAM de l'abonnement ${a}"; gcloud pubsub subscriptions get-iam-policy "$a" --format='yaml(bindings)'
    done
  fi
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
  sujets_notifies "$BUCKET_FICHIERS"
  echo "==> Jalon 6 : derniers courriels simulés"
  if [ "$MODE_EVENEMENTS" = fonctions ]; then
    gcloud run services list --region="$REGION" --format='table(metadata.name,status.url)' 2>/dev/null \
      | grep -E "NAME|${FN_ON_UPLOAD}|${FN_NOTIFIER}"
    gcloud logging read "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${FN_NOTIFIER}\" AND jsonPayload.message:\"COURRIEL\"" \
      --limit=5 --freshness=1d --format='value(timestamp,jsonPayload.message)'
  else
    ssh_vm "sudo docker compose -f ${DOSSIER_VM}/docker-compose.yml --profile evenements-conteneurs logs --no-log-prefix notifier 2>&1 | grep 'COURRIEL' | tail -5"
  fi
}

# ---------------------------------------------------------------------------
case "${1:-}" in
  1) jalon1 ;; 2) jalon2 ;; 3) jalon3 ;; 4) jalon4 ;; 5) jalon5 ;; 6) jalon6 ;;
  tout) jalon1; jalon2; jalon3; jalon4; jalon5; jalon6
        echo; echo "CloudTransfert : $(cat "${ETAT}/adresse")" ;;
  adresse) maj_adresse ;;
  fonctions) deployer_fonctions ;;
  arreter-conteneurs) arreter_conteneurs_evenements ;;
  verifier) verifier ;;
  *) echo "Usage : $0 {1|2|3|4|5|6|tout|adresse|fonctions|arreter-conteneurs|verifier}" >&2; exit 1 ;;
esac
