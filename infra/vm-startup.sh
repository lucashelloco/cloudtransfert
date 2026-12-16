#!/usr/bin/env bash
# Script de démarrage de la VM : installe Docker et Docker Compose (dépôt officiel Docker).
# Il est rejoué à chaque démarrage : il ne fait rien si Docker est déjà là.
set -euo pipefail

if ! command -v git >/dev/null 2>&1; then
  apt-get update && apt-get install -y git
fi

if ! command -v docker >/dev/null 2>&1; then
  apt-get update
  apt-get install -y ca-certificates curl git
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# X2 : le démon Docker démarre avec la VM et relance les conteneurs « restart: unless-stopped ».
systemctl enable --now docker
