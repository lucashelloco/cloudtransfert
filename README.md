# CloudTransfert — TP INFAL105

Partage de gros fichiers pour les cliniques de Kalia Santé (cas fictif). Les pages et l'API passent
par un tunnel Cloudflare jusqu'à une VM sans IP publique. Les fichiers vont **directement** du navigateur
à Cloud Storage grâce à des URL signées.

## Arborescence

```
api/                      API Flask (Python 3.12) : signe les URL, écrit les métadonnées
  app.py  Dockerfile  requirements.txt
frontend/                 nginx : pages statiques + relais /api/ vers l'API
  index.html  envoi.js            page d'envoi (éléments 1 à 6)
  t.html  telechargement.js       page de téléchargement (éléments 7 à 11)
  style.css  nginx.conf  Dockerfile
functions/
  on_upload/main.py       Eventarc (finalisation d'objet) -> statut pret/refuse -> Pub/Sub
  notifier/main.py        Pub/Sub -> courriel simulé dans Cloud Logging
docker-compose.yml        api + frontend + cloudflared, aucun port publié
.env.example              configuration de l'API (copiée en .env sur la VM)
infra/
  config.sh               toutes les variables (noms, région, limites)
  deploy.sh               jalons 1 à 6, mise à jour de l'adresse, vérifications
  destroy.sh              jalon 8 : suppression complète + preuve du nettoyage
  vm-startup.sh           installation de Docker sur la VM
  cycle-fichiers.json     suppression à 7 jours
  cycle-meta.json         suppression à 8 jours
```

## Parcours d'un fichier

1. Le navigateur ouvre l'adresse `*.trycloudflare.com` ; cloudflared la relaie à nginx sur la VM.
2. `POST /api/transferts` : l'API écrit `<id>.json` (statut `en_attente`) et signe une URL `PUT` (30 min).
3. Le navigateur envoie le fichier directement dans le bucket des fichiers (barre de progression).
4. La finalisation de l'objet déclenche `on-upload`, qui passe le transfert à `pret`, ou le supprime et passe à `refuse` au-delà de 5 Go.
5. `on-upload` publie un message sur le sujet `ct-fichier-pret`.
6. `notifier` écrit `[COURRIEL SIMULÉ] À … : … vous attend sur …/t.html?id=…` dans Cloud Logging.
7. Le destinataire ouvre `t.html?id=…` ; l'API signe une URL `GET` (15 min) et le téléchargement part de Cloud Storage.

## Lancer l'API en local (jalon 0)

```bash
cd api
python3.12 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
BUCKET_FICHIERS=test BUCKET_META=test gunicorn -b 127.0.0.1:8080 app:app
curl http://127.0.0.1:8080/sante      # ok
```

La signature d'URL sans clé ne fonctionne qu'une fois l'API sur la VM, avec son compte de service.

## Tester les pages dans le navigateur (Docker, en local)

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml up --build
```

Ouvre http://localhost:8080. `docker-compose.local.yml` publie le port sur `127.0.0.1` seulement,
utilise les valeurs de `.env.example` et ne lance pas le tunnel. Il ne doit pas servir sur la VM (R3).
Le clic sur « Envoyer » échoue en local (« Erreur 500 ») : il faut le compte de service pour signer l'URL.
Pour arrêter : `Ctrl+C`, puis `docker compose -f docker-compose.yml -f docker-compose.local.yml down`.

## Déployer (Cloud Shell)

```bash
gcloud config set project <projet>
./infra/deploy.sh 1     # API
./infra/deploy.sh 2     # buckets
./infra/deploy.sh 3     # comptes de service et rôles
./infra/deploy.sh 4     # VPC, NAT, VM (attend que Docker réponde)
./infra/deploy.sh 5     # conteneurs, tunnel, CORS, test /api/sante
./infra/deploy.sh 6     # sujet, on-upload, notifier
./infra/deploy.sh verifier
```

Ou `./infra/deploy.sh tout`. L'adresse publique est enregistrée dans `infra/.etat/adresse`.

**Après un redémarrage du tunnel** (l'adresse d'un tunnel rapide change) : `./infra/deploy.sh adresse`.
La commande lit la nouvelle adresse et met à jour la règle CORS et la variable `ADRESSE_PUBLIQUE` de `notifier`.

**Test F3 (jalon 7.3)** : abaisser la limite de `on-upload`, puis la rétablir :

```bash
gcloud run services update on-upload --region=europe-west9 --update-env-vars=TAILLE_MAX_OCTETS=10485760
gcloud run services update on-upload --region=europe-west9 --update-env-vars=TAILLE_MAX_OCTETS=5368709120
```

**Bonus « limite dès l'envoi »** : `LIMITE_A_L_ENVOI=1 ./infra/deploy.sh 5`. L'URL signée impose alors
`x-goog-content-length-range: 0,<taille annoncée>`, et Cloud Storage refuse un corps plus gros.

**Nettoyer (jalon 8)** : `./infra/destroy.sh` (demande confirmation, puis affiche les listes vides).

## Identités et rôles (jalon 3)

| Identité | Utilisée par | Rôle | Ressource | Justification |
|---|---|---|---|---|
| `ct-api` | API (compte de la VM) | `storage.objectCreator` | bucket fichiers | Les URL `PUT` signées agissent avec ses droits : créer l'objet |
| `ct-api` | API | `storage.objectViewer` | bucket fichiers | Les URL `GET` signées : lire l'objet |
| `ct-api` | API | `storage.objectCreator` | bucket méta | Écrire `<id>.json` à la création (jamais d'écrasement) |
| `ct-api` | API | `storage.objectViewer` | bucket méta | Relire le JSON pour `GET /transferts/<id>` |
| `ct-api` | API | `iam.serviceAccountTokenCreator` | le compte `ct-api` lui-même | Signer sans fichier de clé (`signBlob` de l'API IAM) |
| `ct-evenements` | on-upload | `storage.objectUser` | bucket fichiers | Supprimer un fichier trop gros |
| `ct-evenements` | on-upload | `storage.objectUser` | bucket méta | Lire puis réécrire le statut |
| `ct-evenements` | on-upload | `pubsub.publisher` | sujet `ct-fichier-pret` | Publier « fichier prêt » |
| `ct-evenements` | déclencheurs Eventarc | `eventarc.eventReceiver` | projet | Rôle qui n'existe qu'au niveau du projet |
| `ct-evenements` | déclencheurs Eventarc | `run.invoker` | services `on-upload` et `notifier` | Appeler les fonctions (non publiques, ingress interne) |
| Agent de service Cloud Storage | Cloud Storage | `pubsub.publisher` | projet | Émettre les événements de finalisation vers Eventarc |

Aucun rôle de base (Owner, Editor) et aucun fichier de clé.

## Droits nécessaires pour déployer

Le compte qui lance `deploy.sh` doit pouvoir :
- activer des API ;
- créer des comptes de service et modifier les politiques IAM (projet, buckets, sujet, comptes de service) ;
- utiliser les deux comptes de service (`iam.serviceAccounts.actAs`) ;
- créer des fonctions.

Sur `labs-infal105-2026`, ces droits manquent au 15/12/2026 : il faut les demander à l'intervenant.
