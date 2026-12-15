# CloudTransfert — TP INFAL105

Partage de gros fichiers pour les cliniques de Kalia Santé (cas fictif). Les pages et l'API passent
par un tunnel Cloudflare jusqu'à une VM sans IP publique. Les fichiers vont **directement** du navigateur
à Cloud Storage grâce à des URL signées. Les pages et l'API tournent en conteneurs sur cette VM ;
la chaîne d'événements tourne en Cloud Run functions déclenchées par Eventarc.

## Choix validés avec l'intervenant

- **Projet** : `labs-infal105-2026`.
- **VM** : `bitseater` (existante), cible `CIBLE=bitseater` ; tous les noms portent le suffixe `-lucas-h`.
- **Un seul compte de service** (`kalia-access-key`), créé par l'intervenant, utilisé par les conteneurs de la VM.
- **Clé JSON** de ce compte, injectée dans les conteneurs par `GOOGLE_APPLICATION_CREDENTIALS`.
  C'est un écart assumé avec l'exigence S3 (pas de fichier de clé). La clé reste hors du dépôt
  (`secrets/`, dans `.gitignore`) et hors des images ; sur la VM, elle n'est lisible que par
  l'utilisateur des conteneurs, en lecture seule.
- **on-upload et notifier en Cloud Run functions** (`MODE_EVENEMENTS=fonctions`) : déployées par
  `gcloud run deploy --function` (la création de Cloud Functions nous est refusée), avec le compte Compute
  par défaut, sans clé. Eventarc les déclenche depuis les sujets Pub/Sub ; la notification du bucket
  publie sur le sujet des objets. Leur sortie standard part dans Cloud Logging : le courriel simulé y est
  écrit sans le rôle `logging.logWriter`.
- **Repli possible en conteneurs** (`MODE_EVENEMENTS=conteneurs`) : on-upload et notifier tournent sur la VM,
  abonnés à Pub/Sub (profil Compose `evenements-conteneurs`).

## Arborescence

```
api/                      API Flask (Python 3.12) : signe les URL, écrit les métadonnées
frontend/                 nginx : pages statiques + relais /api/ vers l'API
  index.html  envoi.js            page d'envoi (éléments 1 à 6)
  t.html  telechargement.js       page de téléchargement (éléments 7 à 11)
evenements/               logique de la chaîne d'événements (image des conteneurs de repli)
  on_upload.py            notification d'objet -> statut pret/refuse -> « fichier prêt »
  notifier.py             « fichier prêt » -> courriel simulé
fonctions/main.py         points d'entrée Cloud Run functions (on_upload_fn, notifier_fn)
docker-compose.yml        api, frontend, cloudflared (+ on-upload, notifier en repli) ; aucun port publié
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
4. Cloud Storage publie une notification sur le sujet des objets ; Eventarc déclenche on-upload, qui
   passe le transfert à `pret`, ou supprime le fichier et passe à `refuse` au-delà de 5 Go.
5. on-upload publie un message sur le sujet « fichier prêt ».
6. Eventarc déclenche notifier, qui écrit `[COURRIEL SIMULÉ] À … : … vous attend sur …/t.html?id=…` dans Cloud Logging.
7. Le destinataire ouvre `t.html?id=…` ; l'API signe une URL `GET` (15 min) et le téléchargement part de Cloud Storage.

## Identités et rôles

| Identité | Rôle | Ressource | Pourquoi |
|---|---|---|---|
| `kalia-access-key` (clé, API sur la VM) | `storage.objectUser` | bucket fichiers | Signer les URL d'envoi et de lecture |
| `kalia-access-key` | `storage.objectUser` | bucket méta | Écrire et relire les JSON |
| Compte Compute par défaut (fonctions) | accès aux deux buckets, `pubsub.publisher` sur « fichier prêt » | buckets, sujet | on-upload lit et met à jour les JSON, supprime un fichier trop gros, publie |
| Compte Compute par défaut (déclencheurs) | `run.invoker` | les deux fonctions | Eventarc appelle les fonctions (accordé par l'intervenant) |
| Agent de service Cloud Storage | `pubsub.publisher` | sujet des objets | Publier les notifications d'objets finalisés (accordé par l'intervenant) |

Aucune clé pour les fonctions : Cloud Run leur fournit l'identité du compte Compute par défaut.
Les droits de ce compte sur les buckets et Pub/Sub viennent du projet (nous ne pouvons pas les lire).
La VM ne porte aucun compte de service. En mode conteneurs, `kalia-access-key` lit aussi les deux
abonnements (`pubsub.subscriber`) et publie « fichier prêt ».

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
./infra/deploy.sh 6     # notification du bucket vers le sujet des objets
./infra/deploy.sh fonctions           # Cloud Run functions + déclencheurs Eventarc
./infra/deploy.sh arreter-conteneurs  # une fois les fonctions vérifiées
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
