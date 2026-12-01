#!/usr/bin/env bash
set -euo pipefail

# Conecta por SSH al EC2 y aplica las imágenes recién subidas a Docker Hub.
# Reemplaza el job SSH que antes corría .github/workflows/deploy.yml.
#
# Variables de entorno requeridas (o pásalas inline antes del comando):
#   DEPLOY_HOST          IP o dominio del EC2
#   DEPLOY_SSH_KEY_PATH  ruta local a la llave privada (p.ej. ./beangofront.pem)
# Opcional:
#   DEPLOY_USER          usuario SSH (default: ubuntu)
#
# Uso:
#   DEPLOY_HOST=44.203.210.231 DEPLOY_SSH_KEY_PATH=./beangofront.pem ./infra/deploy.sh

host="${DEPLOY_HOST:?Define DEPLOY_HOST}"
user="${DEPLOY_USER:-ubuntu}"
key="${DEPLOY_SSH_KEY_PATH:?Define DEPLOY_SSH_KEY_PATH (ruta al .pem)}"

ssh -i "$key" "${user}@${host}" 'set -e
  cd ~/beango-infra
  git pull --ff-only
  docker compose -f docker-compose.prod.yml pull
  docker compose -f docker-compose.prod.yml up -d
  # `up -d` solo recrea los servicios cuya imagen cambió; el worker de la
  # cola se reinicia siempre para que tome el código nuevo.
  docker compose -f docker-compose.prod.yml restart queue
  docker image prune -f
'
