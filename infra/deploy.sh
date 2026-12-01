#!/usr/bin/env bash
set -euo pipefail

# Despliega en producción (VPS de Contabo) las imágenes que
# ./infra/build-and-push.sh ya subió a Docker Hub.
#
# En el servidor, Beango vive en /opt/beango (solo .env y
# docker-compose.prod.yml, sin repo git). Comparte máquina con el ERP de
# hoteles (/opt/tehospeda), cuyo Caddy es el dueño de los puertos 80/443 y
# sirve también playbeango.com. Por eso aquí nunca se levanta el servicio
# `proxy` del compose (está en el profile "proxy").
#
# Qué hace:
#   1. Sube el docker-compose.prod.yml de este repo al servidor.
#   2. Fija en el .env del servidor la etiqueta de cada app
#      (BACKEND_TAG, FRONT_TAG...) con el commit corto actual de su
#      submódulo: la misma etiqueta que publica build-and-push.sh.
#   3. pull + up -d solo de esas apps (backend arrastra queue y scheduler).
#   4. Reinicia siempre `queue` para que el worker tome el código nuevo.
#   5. Avisa si hay migraciones pendientes (con DEPLOY_MIGRATE=1 las aplica
#      y vuelve a reiniciar `queue`).
#
# Uso:
#   ./infra/deploy.sh                    # backend, front, admin y landing
#   ./infra/deploy.sh backend front      # solo esas
#   DEPLOY_MIGRATE=1 ./infra/deploy.sh backend
#
# Variables opcionales:
#   DEPLOY_HOST          (default: 77.216.129.174)
#   DEPLOY_USER          (default: root)
#   DEPLOY_DIR           (default: /opt/beango)
#   DEPLOY_SSH_KEY_PATH  llave privada; si no se pasa, se usan las de ssh
#   DEPLOY_MIGRATE=1     aplica las migraciones pendientes

cd "$(dirname "$0")/.."

host="${DEPLOY_HOST:-77.216.129.174}"
user="${DEPLOY_USER:-root}"
dir="${DEPLOY_DIR:-/opt/beango}"
migrate="${DEPLOY_MIGRATE:-0}"
target="${user}@${host}"

ssh_opts=(-o ConnectTimeout=15)
if [ -n "${DEPLOY_SSH_KEY_PATH:-}" ]; then
  ssh_opts+=(-i "$DEPLOY_SSH_KEY_PATH" -o IdentitiesOnly=yes)
fi

if [ "$#" -gt 0 ]; then
  apps=("$@")
else
  apps=(backend front admin landing)
fi

tags=()
services=()
for app in "${apps[@]}"; do
  case "$app" in
    backend) repo_dir=beango-backend; services+=(backend queue scheduler) ;;
    front)   repo_dir=beango-front;   services+=(front) ;;
    admin)   repo_dir=beango-admin;   services+=(admin) ;;
    landing) repo_dir=landing-beango; services+=(landing) ;;
    *) echo "App desconocida: ${app} (usa backend, front, admin o landing)" >&2; exit 1 ;;
  esac
  sha="$(git -C "$repo_dir" rev-parse --short HEAD)"
  if [ -n "$(git -C "$repo_dir" status --porcelain)" ]; then
    echo "Aviso: ${repo_dir} tiene cambios sin commit; se despliega la imagen de ${sha}." >&2
  fi
  tags+=("$(echo "$app" | tr '[:lower:]' '[:upper:]')_TAG=${sha}")
done

echo "==> Servidor: ${target}:${dir}"
printf '    %s\n' "${tags[@]}"

echo "==> Subiendo docker-compose.prod.yml"
scp -q "${ssh_opts[@]}" docker-compose.prod.yml "${target}:${dir}/docker-compose.prod.yml.new"

# Las etiquetas son hashes hex y los servicios, nombres fijos: es seguro
# expandirlos aquí dentro del script remoto. Ojo: el script remoto llega por
# stdin, así que todo `exec` lleva </dev/null; si no, se come el resto.
ssh "${ssh_opts[@]}" "$target" "bash -s" <<EOF
set -euo pipefail
cd "${dir}"

[ -f docker-compose.prod.yml ] && cp docker-compose.prod.yml docker-compose.prod.yml.prev
mv docker-compose.prod.yml.new docker-compose.prod.yml

for kv in ${tags[*]}; do
  key="\${kv%%=*}"
  if grep -q "^\${key}=" .env; then
    sed -i "s|^\${key}=.*|\${kv}|" .env
  else
    echo "\${kv}" >> .env
  fi
done

dc() { docker compose -f docker-compose.prod.yml "\$@"; }

echo "==> pull"
dc pull -q ${services[*]}
echo "==> up -d ${services[*]}"
dc up -d --no-deps ${services[*]}
echo "==> restart queue"
dc restart queue

pending="\$(dc exec -T -u www-data -e HOME=/tmp backend php artisan migrate:status </dev/null 2>/dev/null | grep -ci pending || true)"
if [ "\${pending}" -gt 0 ]; then
  if [ "${migrate}" = "1" ]; then
    echo "==> Aplicando \${pending} migración(es)"
    dc exec -T -u www-data -e HOME=/tmp backend php artisan migrate --force </dev/null
    dc restart queue
  else
    echo "AVISO: hay \${pending} migración(es) pendientes. Revísalas y vuelve a lanzar con DEPLOY_MIGRATE=1."
  fi
fi

docker image prune -f >/dev/null
echo "==> Contenedores"
docker ps --filter "label=com.docker.compose.project=beango" --format "    {{.Names}}\t{{.Image}}\t{{.Status}}"
EOF

echo "==> Comprobando HTTPS"
domain="${BEANGO_DOMAIN:-playbeango.com}"
fail=0
for url in "https://www.${domain}" "https://app.${domain}" "https://admin.${domain}" "https://api.${domain}/api/v1/app-config"; do
  code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$url" || true)"
  echo "    ${url} -> ${code}"
  [ "$code" = "200" ] || fail=1
done
if [ "$fail" -ne 0 ]; then
  echo "Alguna URL no respondió 200: revisa los logs (docker compose -f docker-compose.prod.yml logs --tail=50 backend)." >&2
  exit 1
fi
echo "Listo."
