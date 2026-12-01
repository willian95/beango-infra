#!/usr/bin/env bash
set -euo pipefail

# Compila localmente las imágenes de beango-front, beango-admin,
# beango-backend y la landing (landing-beango) (usando los Dockerfiles de infra/) y las sube a Docker Hub.
# Reemplaza el job build-and-push que antes corría en GitHub Actions.
#
# Requisitos:
#   - docker login ya hecho con la cuenta que tenga permiso de push sobre
#     el namespace de Docker Hub (por defecto: willian95).
#   - Los submódulos beango-front/beango-admin/beango-backend/landing-beango
#     actualizados
#     con el código que quieres publicar (git submodule update --remote, o
#     entra a cada uno y haz checkout/pull de lo que quieras compilar).
#   - VITE_API_URL definido en .env (raíz del repo) o como variable de
#     entorno, para front y admin.
#
# Uso:
#   ./infra/build-and-push.sh                # compila y sube los 4
#   ./infra/build-and-push.sh backend front  # solo los que le pases

cd "$(dirname "$0")/.."

NAMESPACE="${DOCKERHUB_NAMESPACE:-willian95}"

# Una variable ya presente en el entorno (p.ej. VITE_API_URL=... pasada por
# línea de comandos) tiene prioridad sobre el .env: sin esto, el .env local
# (pensado para docker-compose local) pisaba en silencio cualquier valor de
# prod que se pasara al invocar el script.
_vite_api_url_override="${VITE_API_URL:-}"

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

if [ -n "$_vite_api_url_override" ]; then
  VITE_API_URL="$_vite_api_url_override"
fi

if [ "$#" -gt 0 ]; then
  services=("$@")
else
  services=(backend front admin landing)
fi

for service in "${services[@]}"; do
  repo_dir="beango-${service}"
  # El repo de la landing se llama landing-beango (la imagen sí es
  # beango-landing, como las demás).
  if [ "$service" = "landing" ]; then
    repo_dir="landing-beango"
  fi
  dockerfile="infra/${service}.Dockerfile"
  image="${NAMESPACE}/beango-${service}"

  if [ ! -d "$repo_dir" ]; then
    echo "No existe ${repo_dir}/ (¿nombre de servicio inválido?)" >&2
    exit 1
  fi

  sha="$(git -C "$repo_dir" rev-parse --short HEAD)"
  echo "==> Compilando ${image} desde ${repo_dir} (commit ${sha})"

  build_args=()
  if [ "$service" = "front" ] || [ "$service" = "admin" ]; then
    if [ -z "${VITE_API_URL:-}" ]; then
      echo "Falta VITE_API_URL (defínelo en .env o expórtalo antes de correr este script)" >&2
      exit 1
    fi
    build_args=(--build-arg "VITE_API_URL=${VITE_API_URL}")
  fi

  docker build \
    -f "$dockerfile" \
    --build-context "infra=infra" \
    "${build_args[@]}" \
    -t "${image}:latest" \
    -t "${image}:${sha}" \
    "$repo_dir"

  echo "==> Subiendo ${image}:latest y ${image}:${sha}"
  docker push "${image}:latest"
  docker push "${image}:${sha}"
done

echo
echo "Listo. Para desplegarlas en producción: ./infra/deploy.sh [apps]"
