# CloudTransfert — TP INFAL105

Partage de gros fichiers pour les cliniques de Kalia Santé (cas fictif). Les pages et l'API passent
par un tunnel Cloudflare jusqu'à une VM sans IP publique. Les fichiers vont **directement** du navigateur
à Cloud Storage grâce à des URL signées. Toute l'application tourne en conteneurs sur cette VM,
y compris la chaîne d'événements.

## Choix validés avec l'intervenant

- **Projet** : `labs-infal105-2026`.
- **Un seul compte de service**, créé par l'intervenant, utilisé par tous les conteneurs.
- **Clé JSON** de ce compte, injectée dans les conteneurs par `GOOGLE_APPLICATION_CREDENTIALS`.
  C'est un écart assumé avec l'exigence S3 (pas de fichier de clé). La clé reste hors du dépôt
  (`secrets/`, dans `.gitignore`) et hors des images ; sur la VM, elle n'est lisible que par
  l'utilisateur des conteneurs, en lecture seule.
- **Pas de Cloud Functions ni d'Eventarc** : on-upload et notifier sont deux conteneurs abonnés à Pub/Sub.
- **Pas de `logging.logWriter`** : notifier écrit le courriel simulé dans les journaux de son
  conteneur (`docker compose logs notifier`) ; il l'écrit aussi dans Cloud Logging si le rôle est accordé.

## Arborescence

```
api/                      API Flask (Python 3.12) : signe les URL, écrit les métadonnées
frontend/                 nginx : pages statiques + relais /api/ vers l'API
  index.html  envoi.js            page d'envoi (éléments 1 à 6)
  t.html  telechargement.js       page de téléchargement (éléments 7 à 11)
evenements/               une image, deux conteneurs
  on_upload.py            notification d'objet -> statut pret/refuse -> « fichier prêt »
  notifier.py             « fichier prêt » -> courriel simulé
docker-compose.yml        api, frontend, cloudflared, on-upload, notifier ; aucun port publié
docker-compose.local.yml  test des pages sur ton poste (port 8080 local, sans clé ni tunnel)
.env.example              configuration (écrite en .env sur la VM par deploy.sh)
secrets/cle.json          clé du compte de service : JAMAIS versionnée
infra/
  config.sh               toutes les variables (noms, région, limites, chemin de la clé)
  deploy.sh               jalons 1 à 6, mise à jour de l'adresse, vérifications
  destroy.sh              jalon 8 : suppression complète + preuve du nettoyage
  vm-startup.sh           installation de Docker sur la VM
  cycle-fichiers.json     suppression à 7 jours
  cycle-meta.json         suppression à 8 jours
```

## Parcours d'un fichier

1. Le navigateur ouvre l'adresse `*.trycloudflare.com` ; cloudflared la relaie à nginx sur la VM.
2. `POST /api/transferts` : l'API écrit `<id>.json` (statut `en_attente`) et signe une URL `PUT` (30 min) avec la clé.
3. Le navigateur envoie le fichier directement dans le bucket des fichiers (barre de progression).
4. Cloud Storage publie une notification sur le sujet `ct-objets` ; le conteneur on-upload la lit,
   passe le transfert à `pret`, ou supprime le fichier et passe à `refuse` au-delà de 5 Go.
5. on-upload publie un message sur le sujet `ct-fichier-pret`.
6. Le conteneur notifier le lit et écrit `[COURRIEL SIMULÉ] À … : … vous attend sur …/t.html?id=…`.
7. Le destinataire ouvre `t.html?id=…` ; l'API signe une URL `GET` (15 min) et le téléchargement part de Cloud Storage.

## Rôles du compte de service

| Rôle | Ressource | Pourquoi |
|---|---|---|
| `storage.objectUser` | bucket fichiers | Signer les URL d'envoi et de lecture, supprimer un fichier trop gros |
| `storage.objectUser` | bucket méta | Écrire, relire et mettre à jour les JSON |
| `pubsub.subscriber` | abonnement `ct-on-upload` | on-upload lit les notifications d'objets |
| `pubsub.subscriber` | abonnement `ct-notifier` | notifier lit « fichier prêt » |
| `pubsub.publisher` | sujet `ct-fichier-pret` | on-upload publie « fichier prêt » |
| `logging.logWriter` (facultatif, refusé ici) | projet | Courriel simulé dans Cloud Logging |

Plus, pour l'agent de service de Cloud Storage : `pubsub.publisher` sur le sujet `ct-objets`.
Aucun rôle de base (Owner, Editor). La VM ne porte aucun compte de service.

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

Place la clé fournie par l'intervenant dans `secrets/cle.json` (ou `CLE_JSON=/chemin ./infra/deploy.sh …`).

```bash
gcloud config set project labs-infal105-2026
./infra/deploy.sh 1     # API nécessaires (n'active que celles qui manquent)
./infra/deploy.sh 2     # buckets
./infra/deploy.sh 3     # sujets, abonnements, rôles du compte (liste ce qui est refusé)
./infra/deploy.sh 4     # VPC, NAT, VM sans IP publique ni compte de service
./infra/deploy.sh 5     # clé + conteneurs + tunnel + CORS + test /api/sante
./infra/deploy.sh 6     # notification du bucket vers ct-objets
./infra/deploy.sh verifier
```

**Code sur la VM** : le jalon 5 clone ce dépôt GitHub public dans `/opt/cloudtransfert` (ou le met à jour),
puis construit les images sur place. Seuls `.env` et la clé sont copiés par SSH. Pousse tes commits avant
de déployer : la VM déploie `origin/main`.

**Cible `bitseater`** (choix de l'intervenant) : `CIBLE=bitseater ./infra/deploy.sh <jalon>` utilise la VM
existante `bitseater` (`europe-west9-a`) au lieu de créer `ct-vm`. Les buckets restent ceux du jalon 2.
Comme on n'a pas le droit de modifier un bucket (`storage.buckets.update`), le script le recrée, s'il est vide,
avec toute sa configuration (région, accès privé, cycle de vie, CORS) : la création ne demande que
`storage.buckets.create`.

**Après un redémarrage du tunnel** (l'adresse d'un tunnel rapide change) : `./infra/deploy.sh adresse`
met à jour la règle CORS et l'adresse du courriel simulé, puis relance notifier.

**Test F3 (jalon 7.3)** : sur la VM, mettre `TAILLE_MAX_OCTETS=10485760` dans `/opt/cloudtransfert/.env`,
puis `sudo docker compose up -d --force-recreate on-upload` ; remettre `5368709120` ensuite.

**Bonus « limite dès l'envoi »** : `LIMITE_A_L_ENVOI=1 ./infra/deploy.sh 5`.

**Nettoyer (jalon 8)** : `./infra/destroy.sh`. Le compte de service et sa clé appartiennent à l'intervenant :
supprime ensuite `secrets/cle.json` et demande-lui de révoquer la clé.
