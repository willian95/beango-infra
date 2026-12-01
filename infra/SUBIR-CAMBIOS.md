# Subir nuevos cambios a producción

Checklist para publicar una versión nueva de backend, front, admin y landing.
Ejecuta todo desde la raíz del repo (`Beango/`). Si un paso falla, **para**:
no sigas al siguiente.

Resumen: actualizar → revisar variables de entorno → tests → compilar
front/admin → construir y subir imágenes → desplegar → migrar → registrar
versión.

---

## 1. Actualizar los submódulos

```bash
git -C beango-backend pull --ff-only   # rama main
git -C beango-front   pull --ff-only   # rama compile
git -C beango-admin   pull --ff-only   # rama compile
git -C landing-beango pull --ff-only   # rama main
git submodule status
```

`git submodule status` marca con `+` los repos que traen commits nuevos
respecto a la última versión registrada (paso 8).

## 2. ⚠️ Revisar si hay variables de entorno nuevas

Compara cada repo contra el commit registrado en el repo principal (la
última versión desplegada):

```bash
for r in beango-backend beango-front beango-admin; do
  old=$(git ls-tree HEAD "$r" | awk '{print $3}')
  echo "===== $r (${old:0:7} → $(git -C "$r" rev-parse --short HEAD))"
  # Claves añadidas o quitadas en .env.example
  git -C "$r" diff "$old" HEAD -- .env.example | grep -E '^[+-][A-Z0-9_]+=' || true
  # Llamadas nuevas a env('...') (backend) o import.meta.env.* (front/admin)
  git -C "$r" diff "$old" HEAD -- app config routes bootstrap src \
    | grep -E "^\+.*(env\('|import\.meta\.env\.)" || true
done
```

Si no imprime nada debajo de cada `=====`, no hay variables nuevas. Si sale
alguna:

| Dónde aparece | Qué hay que hacer |
| --- | --- |
| Backend (`env('X')` o `.env.example`) | 1) Añadir `X: ${X:-}` al bloque `backend_environment` de [`docker-compose.prod.yml`](../docker-compose.prod.yml) y hacer commit de este repo (`deploy.sh` sube ese archivo al servidor). 2) Poner el valor en `/opt/beango/.env` del servidor. **Si solo haces el paso 2, el contenedor no la recibe**: el compose de prod solo pasa las variables que tiene en esa lista. |
| Front/admin (`import.meta.env.VITE_X`) | Se incrusta al compilar. Añadirla al `.env` local de la raíz, como `ARG`/`ENV` en `infra/front.Dockerfile` o `infra/admin.Dockerfile` y como `--build-arg` en `infra/build-and-push.sh`. |

Las credenciales de Binance, Firebase y Pusher **no** van en el `.env`: se
guardan cifradas desde el panel de administración.

Revisa también si hay migraciones nuevas (las aplicas en el paso 7):

```bash
old=$(git ls-tree HEAD beango-backend | awk '{print $3}')
git -C beango-backend diff --stat "$old" HEAD -- database/migrations
```

## 3. Ejecutar los tests

Solo el backend tiene tests. Se ejecutan dentro del entorno Docker local,
contra la base `bingoTest` de MariaDB (definida en `phpunit.xml`):

```bash
docker compose up -d --build backend db redis
docker compose exec db mariadb -uroot -p"${DB_ROOT_PASSWORD:-root}" \
  -e "CREATE DATABASE IF NOT EXISTS bingoTest; GRANT ALL ON bingoTest.* TO '${DB_USERNAME:-beango}'@'%';"
docker compose exec backend php artisan test
```

Todos tienen que pasar en verde. Si alguno falla, no se sube.

## 4. Compilar front y admin

Comprueba que las dos apps compilan antes de construir las imágenes:

```bash
(cd beango-front && pnpm install --frozen-lockfile && pnpm build)
(cd beango-admin && pnpm install --frozen-lockfile && pnpm build)
```

Revisa que `VITE_API_URL` en el `.env` de la raíz sea la URL **pública de
producción** de la API (`https://api.<dominio>/api/v1`, hoy
`https://api.playbeango.com/api/v1`), no la local: se incrusta en
el JS del paso 5.

## 5. Construir y subir las imágenes a Docker Hub

```bash
docker login                       # si no hay sesión abierta
./infra/build-and-push.sh          # backend + front + admin + landing
# o solo lo que cambió:
./infra/build-and-push.sh backend front
```

Publica `willian95/beango-<app>:latest` y `:<sha-corto>`.

## 6. Desplegar en producción

```bash
./infra/deploy.sh                    # backend + front + admin + landing
./infra/deploy.sh backend front      # o solo lo que cambió
```

Despliega en Contabo (`root@77.216.129.174`, `/opt/beango`) la imagen
`:<sha-corto>` del commit actual de cada submódulo, la misma que subió
el paso 5. También sube `docker-compose.prod.yml`, así que no hace falta
hacer push antes. Reinicia siempre `queue` al final, para que el worker
tome el código nuevo aunque su imagen no haya cambiado.

## 7. Ejecutar las migraciones (si hay)

`deploy.sh` avisa si hay migraciones pendientes, pero solo las aplica con
`DEPLOY_MIGRATE=1 ./infra/deploy.sh backend`. A mano: migra y vuelve a
reiniciar `queue` para que el worker arranque con el esquema nuevo:

```bash
ssh root@77.216.129.174 \
  'cd /opt/beango && docker compose -f docker-compose.prod.yml exec -T -u www-data backend php artisan migrate --force \
   && docker compose -f docker-compose.prod.yml restart queue'
```

Después, revisa que la app responde y mira los logs:

```bash
ssh root@77.216.129.174 \
  'cd /opt/beango && docker compose -f docker-compose.prod.yml ps && docker compose -f docker-compose.prod.yml logs --tail=50 backend'
```

Comprueba también que las imágenes subidas se sirven (debe dar `200`). El
enlace `public/storage` viene en la imagen del backend
(`infra/backend.Dockerfile`); si da `404`, falta ese enlace:

```bash
f=$(ssh root@77.216.129.174 \
  'cd /opt/beango && docker compose -f docker-compose.prod.yml exec -T backend sh -c "cd storage/app/public && find . -type f | head -1"')
curl -s -o /dev/null -w '%{http_code}\n' "https://api.playbeango.com/storage/${f#./}"
```

## 8. Registrar la versión desplegada

Haz commit de los punteros de los submódulos. Así el paso 2 de la próxima
subida compara contra lo que está en producción:

```bash
git add beango-backend beango-front beango-admin landing-beango
git commit -m "Desplegar: backend $(git -C beango-backend rev-parse --short HEAD), front $(git -C beango-front rev-parse --short HEAD), admin $(git -C beango-admin rev-parse --short HEAD), landing $(git -C landing-beango rev-parse --short HEAD)"
git push
```
