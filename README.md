# CloudTransfert — TP INFAL105

Partage de gros fichiers (jusqu'à 5 Go) pour les cliniques de Kalia Santé (cas fictif, données fictives).
Les pages et l'API tournent en conteneurs sur une VM, joignable seulement par un tunnel Cloudflare.
Les fichiers vont **directement** du navigateur à Cloud Storage grâce à des URL signées : ils ne passent
ni par le tunnel ni par la VM. La chaîne d'événements tourne en Cloud Run functions déclenchées par Eventarc.

## Déployer ta propre copie, pas à pas

Le dépôt est réglé pour le déploiement de Lucas (suffixe `-lucas-h`, VM `bitseater`). Ce guide part de zéro.
Compte environ 30 minutes, plus le temps que l'intervenant fasse ce que ton compte n'a pas le droit de faire.

### 0. Ce qu'il te faut

- **Cloud Shell** (bouton `>_` en haut de la console Google Cloud) : gcloud, git, python3 et bash y sont déjà.
  Rien à installer sur ton poste. Toutes les commandes ci-dessous se tapent dans Cloud Shell.
- **Le projet** Google Cloud du TP, et **une VM** dans ce projet (`europe-west9-a`) que tu peux joindre en SSH.
- **La clé JSON** du compte de service, donnée par l'intervenant (un fichier `.json`).

### 1. Récupérer le code et placer la clé

```bash
git clone https://github.com/lucashelloco/cloudtransfert.git && cd cloudtransfert
mkdir -p secrets
```

Dans Cloud Shell, menu `⋮` → **Importer** → choisis ta clé JSON, puis :

```bash
mv ~/<nom-de-ta-cle>.json secrets/cle.json && chmod 600 secrets/cle.json
```

`secrets/` est exclu de Git : ne commite jamais la clé, ne la partage avec personne.

### 2. Créer ta cible

Crée `infra/cible-<ton-prenom>.env` (copie de `infra/cible-bitseater.env`) et adapte-le :

```bash
VM=<nom de ta VM>
ZONE=europe-west9-a
VM_EXISTANTE=1
SUFFIXE=-<prenom>-<initiale>   # le projet est partagé : ce suffixe rend tous tes noms uniques
MODE_EVENEMENTS=fonctions
```

Puis, à chaque nouvelle session Cloud Shell :

```bash
gcloud config set project <id du projet>
export CIBLE=<ton-prenom>
```

### 3. Déployer, dans cet ordre

| Commande | Ce que tu dois voir |
|---|---|
| `./infra/deploy.sh 1` | « déjà activée » pour chaque API, ou leur activation |
| `./infra/deploy.sh 2` | « créé gs://…-ct-fichiers… » et « créé gs://…-ct-meta… » |
| `./infra/deploy.sh 3` | « Created topic » pour deux sujets ; des lignes « REFUSÉ » sont normales (voir étape 4) |
| `./infra/deploy.sh 4` | les versions de Docker, Docker Compose et git (installés s'ils manquent) |
| `./infra/deploy.sh 5` | l'adresse `https://….trycloudflare.com`, puis « ok » pour `/api/sante` |
| `./infra/deploy.sh 6` | « REFUSÉ » et deux commandes pour l'intervenant (étape 4) |
| `./infra/deploy.sh fonctions` | deux services Cloud Run déployés et deux déclencheurs Eventarc créés |

**Ne change pas l'ordre** : le bucket des fichiers reçoit sa règle CORS au jalon 5 (il faut l'adresse du tunnel),
et il ne peut plus être modifié une fois la notification posée au jalon 6.

### 4. Ce que l'intervenant doit faire pour toi

Montre-lui la sortie du jalon 6 et de `fonctions` ; les commandes y sont écrites avec tes noms. En résumé :

- la **notification** du bucket des fichiers vers ton sujet `ct-objets<suffixe>`, et le droit de publication de
  l'agent Cloud Storage sur ce sujet (commandes affichées par le jalon 6) ;
- le rôle **`run.invoker`** sur tes deux fonctions pour le compte Compute par défaut (commandes en bas de ce README).

### 5. Vérifier

```bash
./infra/deploy.sh verifier
```

Ouvre l'adresse du tunnel, envoie un fichier, ouvre le lien de partage en navigation privée. Le dernier bloc de
`verifier` doit montrer la ligne `[COURRIEL SIMULÉ]` de ton envoi.

### 6. Nettoyer à la fin du TP

```bash
./infra/destroy.sh      # tape « supprimer » pour confirmer ; ta VM est conservée
rm secrets/cle.json     # puis demande à l'intervenant de révoquer la clé
```

## Architecture

```
Navigateur ──HTTPS──> Cloudflare ══tunnel══> VM : cloudflared -> nginx -> API (signe les URL avec la clé)
    │                                                                   │ écrit <id>.json
    │ PUT / GET directs (URL signées)                                   v
    └──────────────────────────> Bucket fichiers          Bucket métadonnées
                                     │ notification OBJECT_FINALIZE (uploads/)    ^
                                     v                                           │ statut pret / refuse
                              sujet ct-objets ──Eventarc──> fonction on-upload ──┘
                                                                 │ publie
                              sujet ct-fichier-pret <────────────┘
                                     └──Eventarc──> fonction notifier -> courriel simulé dans Cloud Logging
```

### Parcours d'un fichier

1. Le navigateur ouvre l'adresse `*.trycloudflare.com` ; cloudflared la relaie à nginx sur la VM.
2. `POST /api/transferts` : l'API écrit `<id>.json` (statut `en_attente`) et signe une URL `PUT` (30 min).
3. Le navigateur envoie le fichier directement dans le bucket des fichiers (barre de progression).
4. Cloud Storage publie une notification sur le sujet des objets ; Eventarc déclenche on-upload, qui
   passe le transfert à `pret`, ou supprime le fichier et passe à `refuse` au-delà de 5 Go.
5. on-upload publie un message sur le sujet « fichier prêt ».
6. Eventarc déclenche notifier, qui écrit `[COURRIEL SIMULÉ] À … : … vous attend sur …/t.html?id=…` dans Cloud Logging.
7. Le destinataire ouvre `t.html?id=…` ; l'API signe une URL `GET` (15 min) et le téléchargement part de Cloud Storage.

## Arborescence

```
api/                      API Flask (Python 3.12) : signe les URL, écrit les métadonnées
frontend/                 nginx : pages statiques + relais /api/ vers l'API
  index.html  envoi.js            page d'envoi (éléments 1 à 6)
  t.html  telechargement.js       page de téléchargement (éléments 7 à 11)
evenements/               logique de la chaîne d'événements (aussi image des conteneurs de repli)
  on_upload.py            notification d'objet -> statut pret/refuse -> « fichier prêt »
  notifier.py             « fichier prêt » -> courriel simulé
fonctions/main.py         points d'entrée Cloud Run functions (on_upload_fn, notifier_fn)
docker-compose.yml        api, frontend, cloudflared (+ on-upload, notifier en repli) ; aucun port publié
docker-compose.local.yml  test des pages sur ton poste (port 8080 local, sans clé ni tunnel)
.env.example              configuration (écrite en .env sur la VM par deploy.sh)
secrets/cle.json          clé du compte de service : JAMAIS versionnée
infra/
  config.sh               toutes les variables (noms, région, limites, chemin de la clé)
  cible-bitseater.env     cible de Lucas : modèle pour ta propre cible
  deploy.sh               jalons 1 à 6, fonctions, mise à jour de l'adresse, vérifications
  destroy.sh              jalon 8 : suppression complète + preuve du nettoyage
  vm-startup.sh           installation de Docker et de git sur une VM créée par le script
  cycle-*.json            cycles de vie : fichiers 7 jours, métadonnées 8 jours
```

## Écarts avec l'énoncé, validés avec l'intervenant

| Exigence | Écart | Pourquoi |
|---|---|---|
| R1, R2 | VM existante avec IP publique, sur le réseau `default` partagé | VM imposée. Aucun port de l'application n'est publié : le seul accès reste le tunnel |
| S3 | Clé JSON pour l'API | Signature sans clé (`signBlob`) refusée (403). La clé reste hors du dépôt et des images, en lecture seule dans le conteneur ; les fonctions n'en ont pas |
| S4 | Pas de comptes dédiés créés par nous | Création de comptes de service refusée : compte de l'intervenant pour l'API, compte Compute par défaut pour les fonctions |
| Cloud Functions | Cloud Run functions (`gcloud run deploy --function`) | `cloudfunctions.functions.create` refusé ; même code, même déclenchement par Eventarc |

## Identités et rôles

| Identité | Rôle | Ressource | Pourquoi |
|---|---|---|---|
| Compte de la clé (API sur la VM) | `storage.objectUser` | bucket fichiers | Signer les URL d'envoi et de lecture |
| Compte de la clé | `storage.objectUser` | bucket méta | Écrire et relire les JSON |
| Compte Compute par défaut (fonctions) | `storage.objectUser`, `pubsub.publisher` | les deux buckets, sujet « fichier prêt » | Mettre à jour les JSON, supprimer un fichier trop gros, publier |
| Compte Compute par défaut (déclencheurs) | `run.invoker` | les deux fonctions | Eventarc appelle les fonctions |
| Agent de service Cloud Storage | `pubsub.publisher` | sujet des objets | Publier les notifications d'objets finalisés |

La VM ne porte aucun compte de service. Aucun rôle de base (Owner, Editor) n'est donné par le script.

## Droits demandés à l'intervenant

Sur le projet partagé, un compte étudiant ne peut pas tout faire. Ce que l'intervenant a fait pour Lucas,
à reprendre pour toi avec tes noms :

- **Créer le compte de service et sa clé JSON**, avec accès aux buckets et à Pub/Sub.
- **Activer les API** Cloud Functions, Eventarc, Cloud Run, Cloud Build et Artifact Registry.
- **Notification du bucket** (après `./infra/deploy.sh 2` et `3`) :
  ```bash
  gcloud pubsub topics add-iam-policy-binding ct-objets<suffixe> --project=<projet> \
    --member=serviceAccount:$(gcloud storage service-agent --project=<projet>) --role=roles/pubsub.publisher
  gcloud storage buckets notifications create gs://<projet>-ct-fichiers<suffixe> \
    --topic=projects/<projet>/topics/ct-objets<suffixe> \
    --event-types=OBJECT_FINALIZE --payload-format=json --object-prefix=uploads/
  ```
- **Droit d'appel des fonctions** (après `./infra/deploy.sh fonctions`), pour chacune des deux :
  ```bash
  gcloud run services add-iam-policy-binding ct-on-upload<suffixe> --region=europe-west9 --project=<projet> \
    --member=serviceAccount:<numéro du projet>-compute@developer.gserviceaccount.com --role=roles/run.invoker
  ```
  (même commande pour `ct-notifier<suffixe>`).

`./infra/deploy.sh 3` et `6` affichent les commandes exactes, avec tes noms, quand une étape est refusée.

## Lancer l'API en local (jalon 0)

```bash
cd api
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
BUCKET_FICHIERS=test BUCKET_META=test gunicorn -b 127.0.0.1:8080 app:app
curl http://127.0.0.1:8080/sante      # ok
```

## Tester les pages dans le navigateur (Docker, en local)

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml up --build
```

Ouvre http://localhost:8080. Seuls l'API et nginx démarrent, sans clé ni tunnel, port publié sur `127.0.0.1`
seulement. Le clic sur « Envoyer » échoue en local (« Erreur 500 ») : il faut la clé pour signer l'URL.
Pour arrêter : `Ctrl+C`, puis `docker compose -f docker-compose.yml -f docker-compose.local.yml down`.

## Déployer (Cloud Shell ou poste avec gcloud)

```bash
gcloud config set project <projet>
export CIBLE=<nom>                    # ta cible infra/cible-<nom>.env
./infra/deploy.sh 1          # API nécessaires (n'active que celles qui manquent)
./infra/deploy.sh 2          # buckets, créés avec région, accès privé, cycle de vie (et CORS si l'adresse est connue)
./infra/deploy.sh 3          # sujets Pub/Sub et rôles (liste ce qui est refusé)
./infra/deploy.sh 4          # VM : vérifie Docker (VM existante) ou crée VPC, NAT et VM sans IP publique
./infra/deploy.sh 5          # code (git clone sur la VM), clé, conteneurs, tunnel, CORS, test /api/sante
./infra/deploy.sh 6          # notification du bucket (ou commandes pour l'intervenant)
./infra/deploy.sh fonctions  # Cloud Run functions + déclencheurs Eventarc
./infra/deploy.sh verifier
```

**Code sur la VM** : le jalon 5 clone le dépôt `DEPOT_GIT` dans `/opt/cloudtransfert` (ou le met à jour),
puis construit les images sur place. Seuls `.env` et la clé sont copiés par SSH. Pousse tes commits avant
de déployer : la VM déploie la branche `main` du dépôt.

**Buckets** : on n'a pas le droit de modifier un bucket (`storage.buckets.update`). Le script crée donc chaque
bucket avec toute sa configuration d'un coup, par l'API REST : la création ne demande que `storage.buckets.create`.

**Après un redémarrage du tunnel**, l'adresse d'un tunnel rapide change : lance `./infra/deploy.sh adresse`.
Il met à jour l'adresse du courriel simulé, mais pas la règle CORS si le bucket porte déjà une notification :
il affiche alors la commande de mise à jour CORS à faire lancer par l'intervenant. Le plus simple : ne pas
redémarrer le tunnel avant la démonstration.

**Test F3 (jalon 7.3)** : abaisser la limite de la fonction on-upload, puis la remettre :
```bash
gcloud run services update ct-on-upload<suffixe> --region=europe-west9 --update-env-vars=TAILLE_MAX_OCTETS=10485760
gcloud run services update ct-on-upload<suffixe> --region=europe-west9 --update-env-vars=TAILLE_MAX_OCTETS=5368709120
```

**Repli en conteneurs** : avec `MODE_EVENEMENTS=conteneurs`, on-upload et notifier tournent sur la VM, abonnés
à Pub/Sub (profil Compose `evenements-conteneurs`) ; le courriel simulé va alors dans `docker compose logs notifier`.

**Bonus « limite dès l'envoi »** : `LIMITE_A_L_ENVOI=1 ./infra/deploy.sh 5`.

**Nettoyer (jalon 8)** : `./infra/destroy.sh`. Une VM existante est conservée : seuls nos conteneurs, le code
et la copie de la clé y sont supprimés. Supprime ensuite `secrets/cle.json` et demande à l'intervenant de
révoquer la clé.

## Dépannage

| Symptôme | Cause | Solution |
|---|---|---|
| Un transfert reste « Vérification » / `en_attente` | La notification du bucket n'existe pas, ou Eventarc n'a pas `run.invoker` | Étape 4 ; `./infra/deploy.sh verifier` montre la notification et les fonctions |
| `verifier` ne montre aucun courriel | Pas encore d'envoi, ou déclencheur pas encore actif | Un déclencheur Eventarc met jusqu'à 2 minutes à s'activer ; refais un envoi |
| Journaux des fonctions avec des erreurs 403 | Eventarc n'a pas le droit d'appeler les fonctions | `run.invoker` (étape 4) |
| La fonction ne démarre pas au déploiement | Erreur dans le code ou variable manquante | Lis l'erreur : `gcloud logging read 'resource.labels.service_name="ct-on-upload<suffixe>" AND severity>=ERROR' --limit=5` |
| Le navigateur bloque l'envoi (erreur CORS dans la console) | L'adresse du tunnel a changé | `./infra/deploy.sh adresse` ; si le bucket a déjà sa notification, l'intervenant doit lancer la commande CORS affichée |
| L'adresse du tunnel ne s'ouvre pas sur ton Mac | Cache DNS du Mac | `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`, ou essaie depuis ton téléphone |
| Ancien lien en erreur 530 | Le conteneur du tunnel a redémarré : nouvelle adresse | Récupère la nouvelle avec `./infra/deploy.sh adresse` |
| 502 sur `/api/…` | L'API redémarre | Attends quelques secondes ; nginx retrouve seul l'API recréée |
| SSH vers la VM refusé | Pas de règle pare-feu SSH depuis IAP sur le réseau de la VM | Il faut une règle entrante `tcp:22` depuis `35.235.240.0/20` (présente sur le réseau `default`) |
| « Clé du compte de service introuvable » | `secrets/cle.json` absent | Étape 1 |
