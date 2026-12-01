# Build y deploy local (sin GitHub Actions)

Flujo activo actualmente: compilar en tu máquina, subir a Docker Hub y
desplegar por SSH desde tu máquina. Los workflows de GitHub Actions
([CI.md](CI.md)) siguen commiteados en los repos pero **no se usan** — no
hace falta borrarlos, simplemente no se les hace push a las ramas que los
disparan (`main`/`compile` para front y admin, `main` para backend).

## 0. Requisitos previos

- Docker con Buildx (`docker buildx version`; ya viene con Docker moderno).
- `docker login` con la cuenta que tenga push sobre el namespace de Docker
  Hub (por defecto `willian95`).
- Submódulos actualizados con el código que quieres publicar:
  ```bash
  cd beango-front && git checkout <rama-o-commit> && git pull && cd ..
  # igual para beango-admin y beango-backend
  ```
- `.env` en la raíz con `VITE_API_URL` apuntando a la URL pública real de
  la API (se incrusta en el JS de front/admin al compilar, igual que antes).

## 1. Compilar y subir imágenes

```bash
./infra/build-and-push.sh              # backend + front + admin
./infra/build-and-push.sh backend      # solo uno
```

Compila con los mismos `infra/*.Dockerfile` que usaba GitHub Actions
(mismo build context compartido `infra/`) y sube `willian95/beango-<app>:latest`
y `:<sha-corto-del-commit>` a Docker Hub.

## 2. Desplegar en producción (Contabo)

```bash
./infra/deploy.sh                # backend + front + admin + landing
./infra/deploy.sh backend front  # solo esas
```

Sube `docker-compose.prod.yml` a `/opt/beango` en `root@77.216.129.174`,
fija en su `.env` la etiqueta `:<sha-corto>` de cada submódulo, hace
`pull` + `up -d --no-deps` de esas apps, reinicia `queue` y avisa de
migraciones pendientes (`DEPLOY_MIGRATE=1` las aplica). Detalle completo
en [DEPLOY-PASOS.md](DEPLOY-PASOS.md).

## Notas

- No hace falta `INFRA_DISPATCH_TOKEN` ni los secrets de GitHub Actions
  para este flujo — todo corre con tus credenciales locales (Docker Hub y
  tu acceso SSH al servidor).
- Si más adelante quieres retomar el pipeline automático, la lógica sigue
  intacta en [CI.md](CI.md) y en los `.github/workflows/*.yml` de cada
  repo — solo faltaría configurar los secrets pendientes.
