# Pasos para hacer deploy (flujo local actual)

Flujo vigente: **se construye en local, se sube a Docker Hub y el servidor solo hace `pull`**.
No se usa GitHub Actions (`infra/CI.md` es histórico). Checklist corto: `infra/SUBIR-CAMBIOS.md`.

- Servidor (desde el 30-nov-2026): VPS de **Contabo** `vmi3792057`, IP **`77.216.129.174`**, usuario `root` (`ssh root@77.216.129.174`; la entrada `contabo-erp` de `~/.ssh/config` no sirve). 96 GB de disco. El DNS de `playbeango.com` (Namecheap) apunta a esa IP.
- **Máquina compartida con el ERP de hoteles «tehospeda»** (`/opt/tehospeda`, proyecto compose `erp-hoteles`). Avisa antes de reiniciar el servidor o Docker.
- Beango vive en **`/opt/beango`**: solo `.env` y `docker-compose.prod.yml`, **sin repo git**. `deploy.sh` sube el compose del repo y fija en el `.env` las etiquetas de las imágenes (`BACKEND_TAG`, `FRONT_TAG`, `ADMIN_TAG`, `LANDING_TAG`).
- **Proxy:** Beango NO usa su propio Caddy en este servidor. El Caddy del ERP (`erp-hoteles-caddy-1`) es el dueño de 80/443 y sirve también `playbeango.com`, con bloques añadidos al final de `/opt/tehospeda/docker/Caddyfile` (apuntan a `beango-front-1`, `beango-admin-1`, etc.; con los nombres de servicio chocarían con `landing`/`web` del ERP). Ese Caddy está unido a la red `beango_default` desde `/opt/tehospeda/docker-compose.prod.yml`. El servicio `proxy` de nuestro compose está en el profile `proxy` y no arranca con `up -d`: **no lo levantes aquí**. `infra/proxy/Caddyfile` del repo no se usa en Contabo.
- Imágenes: `willian95/beango-<app>:latest` y `:<sha-corto>`.
- Dominios: `playbeango.com` → `www` (landing), `app` (front), `admin`, `api` (backend). Let's Encrypt lo gestiona el Caddy del ERP.
- Ejecutar todo desde la raíz del repo `beango-infra`.

Historial: EC2 `44.203.210.231` (`beangofront.pem`) → EC2 `landings-combinado` `54.235.19.185` (`encontretrabajolanding.pem`) → Contabo.

## 0. Antes de empezar

```bash
docker login            # cuenta willian95 (una sola vez)
ssh -o ConnectTimeout=10 root@77.216.129.174 'echo ok'
```

`deploy.sh` usa por defecto `root@77.216.129.174` y `/opt/beango`; se puede cambiar con `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_DIR` y `DEPLOY_SSH_KEY_PATH`.

## 1. Traer los cambios (pull) de todos los repos

```bash
git pull --ff-only
git submodule update --init --remote beango-backend beango-front beango-admin landing-beango
git submodule status
```

Anota los commits cortos de cada submódulo: se usan en el mensaje del commit final.

## 2. Revisar antes de subir

- **Variables de entorno nuevas**: busca `env(` / `config(` nuevos en el backend y, si hay, añádelas al `.env` del servidor y a `docker-compose.prod.yml` (bloque `&backend_environment`).
- **Migraciones nuevas**: `ls beango-backend/database/migrations | tail`. Léelas: comprueba que son seguras con datos de producción.
- **Tests del backend** (BD desechable, no usar los puertos 3307/8000/8080/8081, son de otro proyecto):

```bash
docker network create beango-test-net
docker run -d --name beango-testdb --network beango-test-net \
  -e MARIADB_ROOT_PASSWORD=root -e MARIADB_DATABASE=bingoTest mariadb:11
# espera unos segundos a que arranque la BD
docker run --rm --network beango-test-net -v "$PWD/beango-backend:/app" -w /app \
  -e APP_ENV=testing -e APP_KEY=base64:$(openssl rand -base64 32) \
  -e DB_HOST=beango-testdb -e DB_DATABASE=bingoTest -e DB_USERNAME=root -e DB_PASSWORD=root \
  beango-backend:latest sh -c "php artisan passport:keys --force && php artisan test"
docker rm -f beango-testdb && docker network rm beango-test-net
```

  (Correr como root; la imagen se compila sin dev, si falta phpunit instálalo en el contenedor.)

## 3. Construir y subir las imágenes

`VITE_API_URL` va incrustado en front/admin al compilar; **siempre** pásalo explícito (el `.env` local apunta a localhost).
El Node local es v12: el build ocurre dentro de Docker.

```bash
VITE_API_URL=https://api.playbeango.com/api/v1 ./infra/build-and-push.sh backend front admin
```

**La imagen del backend hay que reconstruirla sí o sí, y no solo por el código:** `infra/backend.Dockerfile` ahora fija los límites de subida de PHP (`upload_max_filesize=6M`, `post_max_size=20M`, en `/usr/local/etc/php/conf.d/uploads.ini`). La imagen base `php:8.2-apache` no trae `php.ini`, así que sin este cambio rigen los valores por defecto de PHP (2M y 8M): una foto de más de 2 MB falla y tres fotos de varios MB (la verificación sube tres en una sola petición, con un tope de 5 MB cada una) superan los 8 MB y acaban en un error 500 en vez del mensaje de validación. Si se reutiliza una imagen antigua del backend, la verificación de identidad falla con fotos normales de móvil.

Tras el `up -d` (paso 4), comprueba en el servidor que la imagen nueva está en marcha:

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml exec -T backend php -r '"'"'echo ini_get("upload_max_filesize"), " ", ini_get("post_max_size"), PHP_EOL;'"'"'
'
# esperado: 6M 20M   (si sale 2M 8M, el contenedor sigue con la imagen vieja)
```

Se comprobó que nada por delante limita el cuerpo de la petición por debajo de 20M: el `Caddyfile` no define `request_body` y la configuración de Apache de la imagen no usa `LimitRequestBody` (por defecto sin límite), así que los límites efectivos son los de PHP.

Solo las apps que cambiaron. La landing: `./infra/build-and-push.sh landing`.

## 4. Desplegar en el servidor

```bash
./infra/deploy.sh                     # backend, front, admin y landing
./infra/deploy.sh backend front admin # solo las que reconstruiste
```

Despliega la imagen `:<sha-corto>` del commit **actual de cada submódulo**: tiene que ser la que acabas de subir en el paso 3 (si no existe en Docker Hub, el `pull` falla y no se toca nada).

El script hace: sube `docker-compose.prod.yml` (guarda el anterior como `.prev`) → fija las etiquetas en el `.env` → `pull` → `up -d --no-deps` solo de esas apps (backend arrastra `queue` y `scheduler`) → `restart queue` → avisa de migraciones pendientes → `docker image prune -f` → comprueba que www, app, admin y la API responden 200.

**No hagas nunca `up -d` a mano sin nombrar los servicios** si has vuelto a sacar `proxy` del profile: pelearía por 80/443 con el Caddy del ERP y tumbaría las dos webs.

## 5. Migraciones y reinicio de `queue`

Lo más simple: `DEPLOY_MIGRATE=1 ./infra/deploy.sh backend` aplica las pendientes y vuelve a reiniciar `queue`. A mano:

Siempre ejecutar artisan como `www-data` (si no, quedan archivos de `storage` propiedad de root y aparecen errores de permisos):

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml exec -T -u www-data -e HOME=/tmp backend php artisan migrate --force &&
  docker compose -f docker-compose.prod.yml restart queue
'
```

`queue` se reinicia siempre en cada deploy y otra vez tras migrar, porque el worker mantiene el código antiguo en memoria.

## 6. Verificar

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml ps &&
  docker compose -f docker-compose.prod.yml logs --tail=30 backend queue &&
  df -h / && free -m
'
for u in https://www.playbeango.com https://app.playbeango.com https://admin.playbeango.com https://api.playbeango.com/api/v1/room https://app.tehospeda.com; do
  printf '%s -> ' $u; curl -s -o /dev/null -m 15 -w '%{http_code}\n' $u
done
# esperado: 200, 200, 200, 401 (la API sin token), 200 (el ERP sigue vivo)
```

Todos los contenedores deben estar `Up`; el disco por debajo de ~80 %.

## 7. Registrar la versión desplegada (solo si el deploy fue bien)

```bash
git add beango-backend beango-front beango-admin landing-beango
git commit -m "Desplegar: backend <sha>, front <sha>, admin <sha>, landing <sha>"
git push
```

El hook pre-commit lanza una revisión de código que puede tardar minutos (y revisar código ajeno al cambio). No usar `--no-verify` / `SKIP_REVIEW=1` sin permiso. El deploy no depende de este commit (la imagen ya está en Docker Hub), pero conviene hacerlo: `deploy.sh` toma las etiquetas de los submódulos de tu copia local.

## Despliegue del KYC

Verificación de identidad (ramas `feature/kyc` de backend, front y admin). Sigue los pasos 1-7 de arriba con estas particularidades. No hay variables de entorno nuevas.

### a) Imágenes a reconstruir

Las tres: **backend, front y admin** (la landing no cambia). Recuerda el `VITE_API_URL` explícito:

```bash
VITE_API_URL=https://api.playbeango.com/api/v1 ./infra/build-and-push.sh backend front admin
```

### b) Migración

`migrate --force` (paso 5) crea la tabla `identity_verifications` y la columna `users.kyc_verified_at`, y además aplica la migración pendiente de «suspender cuentas» (`2026_11_20_000001_add_suspension_to_users_table`, ver el apartado h). Como siempre, como `www-data` y con `-e HOME=/tmp`:

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml exec -T -u www-data -e HOME=/tmp backend php artisan migrate --force
'
```

### c) Sembrar el permiso `review kyc`

Sin esto, ningún admin ve ni abre la cola de verificaciones (las rutas exigen `review kyc`). El seeder se puede repetir sin problema (crea lo que falta y vuelve a dar permisos) y añade `review kyc` al rol `admin`:

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml exec -T -u www-data -e HOME=/tmp backend php artisan db:seed --class=RolesPermissionSeeder --force &&
  docker compose -f docker-compose.prod.yml exec -T -u www-data -e HOME=/tmp backend php artisan permission:show api compact | grep -E "admin|review kyc"
'
# esperado: la fila "review kyc" con ✔ en la columna admin (las columnas van por orden alfabético: admin, organizer, user)
```

Ojo: el seeder vuelve a conceder todos los permisos que lista a cada rol; si en producción se quitó a mano algún permiso de un rol desde el panel, volverá a aparecer.

### d) Reiniciar `queue`

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml restart queue
'
```

### e) IMPORTANTE: qué pasa con los usuarios existentes

- **Todos los usuarios de producción empiezan SIN verificar.** No hay backfill, y es intencionado.
- Desde el primer minuto del deploy, **los organizadores deben verificarse antes de publicar un bingo** y **los ganadores antes de reclamar, marcar como pagado o confirmar la recepción de un premio** (respuesta `403 kyc_required`).
- No es retroactivo: las salas ya publicadas y las partidas en curso siguen igual. Lo que sí queda bloqueado son los bingos en borrador (hasta que su organizador se verifique) y los premios pendientes (hasta que su ganador se verifique).
- Exentos: los **admins** y el **Welcome Bingo**.
- Recomendación: **avisar a los usuarios antes de desplegar** y tener **un admin listo para revisar** la cola desde el primer momento. Un revisor no puede revisar su propia solicitud (aprobar, rechazar o revocar): si un admin quiere verificarse, la tiene que revisar otro admin.

### f) Almacenamiento y retención de las imágenes

- Las imágenes viven **cifradas** en `storage/app/kyc/{user_id}/*.enc`, dentro del volumen persistente `backend_storage` (montado en `/var/www/html/storage`; ya está en `docker-compose.prod.yml` para backend, queue y scheduler, así que no hay que añadir nada).
- **Un volcado de la BD NO respalda las imágenes.** Si se hacen copias, hay que incluir el volumen `backend_storage` (o al menos `storage/app/kyc`).
- Son **ilegibles si se pierde o se rota la `APP_KEY`**: guarda una copia segura de la `APP_KEY` del `.env` del servidor y no la cambies sin un plan para los documentos ya guardados.
- **No hay purga automática.** Cuánto tiempo hay que conservarlos está pendiente de consulta legal (ver el spec, «Pendiente de abogado»). `KycStorage::purgeFor($userId)` ya existe para borrar los ficheros y anular las rutas, pero **nada lo llama** todavía; cerrar una cuenta no borra la verificación.
- También pendiente de abogado: si hay que actualizar `Privacy.vue`/`Terms.vue` y subir `LegalTerms::VERSION` (eso obligaría a todos a aceptar de nuevo). No se ha tocado.

### g) Comprobación tras el deploy

1. Un admin entra en el panel y ve **«Verificaciones»** en el menú (si no, falta el paso c o hay que volver a iniciar sesión).
2. Un usuario de prueba (no admin) envía una verificación desde `/verificacion` en el front y **aparece en la cola** del panel como pendiente (con un segundo admin si el que envía también es admin).
3. El admin la **aprueba** y ese usuario ya puede **publicar un bingo** (antes recibía `kyc_required`).
4. `docker compose -f docker-compose.prod.yml logs --tail=30 backend queue` sin errores nuevos, y existe `storage/app/kyc/<id>/` con ficheros `.enc`.
5. Las fotos de verdad caben: `php -r 'echo ini_get("upload_max_filesize"), " ", ini_get("post_max_size");'` en el contenedor `backend` da `6M 20M` (apartado a), y la verificación del paso 2 se hizo con tres fotos de varios MB, no con imágenes mínimas.
6. Suspensión (apartado h): en el panel, la lista de usuarios ofrece el botón de suspender; se suspende y se levanta una cuenta de prueba (no un admin) y esa persona, suspendida, no puede entrar y ve el motivo.

### h) También se despliega «suspender cuentas» (trabajo que NO estaba desplegado)

Esta rama arrastra trabajo anterior que nunca llegó a producción y que sale junto con el KYC:

- Backend, commit `1a2961b` («suspender cuentas»), con la migración `2026_11_20_000001_add_suspension_to_users_table` (columnas `users.suspended_at`, `suspension_reason`, `suspended_by`).
- Admin, commit `2d8264f` («suspender y levantar cuentas desde el panel»).

Consecuencias: `migrate --force` ejecuta **las dos migraciones** (la del KYC y la de suspensión), así que en la salida del paso 5 deben aparecer ambas como `DONE`. La verificación posterior tiene que cubrir también la suspensión (punto 6 del apartado g). Una cuenta suspendida pierde sus tokens y, al intentar entrar con la contraseña correcta, ve el motivo.

### i) Pagos de cuota de publicación en vuelo (`publish_fee`)

**Antes de desplegar**, lista los reportes de cuota de publicación que siguen pendientes de verificar:

```bash
ssh root@77.216.129.174 '
  cd /opt/beango &&
  docker compose -f docker-compose.prod.yml exec -T db sh -c '"'"'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE" -e "
    SELECT pr.id, pr.user_id, u.email, pr.room_id, pr.amount, pr.reference, pr.created_at
    FROM payment_reports pr JOIN users u ON u.id = pr.user_id
    WHERE pr.purpose = \"publish_fee\" AND pr.status = \"pending\" ORDER BY pr.id"'"'"'
'
```

Qué pasa con cada uno, según el código (`PaymentReportService::verify` y `RoomService::publish`):

- **Si se verifica antes del deploy**, el bingo se publica solo (el código actual no tiene la barrera). **Lo recomendable es resolver esa lista (verificar o rechazar desde Pagos del panel) antes de desplegar.**
- **Si se verifica después del deploy y el organizador aún no está verificado** (todos empiezan sin verificar, apartado e): el reporte queda `verified` y el pago registrado, pero **el bingo NO se publica** y se añade a las notas del reporte `[El pago se verificó pero el bingo no pudo publicarse: Verifica tu identidad para continuar.]`. No da error: la verificación del pago no se tumba. Hay una prueba de este caso (`tests/Feature/Kyc/PublishFeeRolloutTest.php`).
- **Lo que no existe:** ninguna ruta del admin publica con `$cobrar = false`. Los únicos sitios que llaman a `RoomService::publish` son `POST /v1/room/{id}/publish` (cobra siempre la cuota en beans al organizador, y la barrera mira al organizador, no a quien llama, aunque sea un admin) y la verificación de un pago `publish_fee` (el único camino con `$cobrar = false`). Y un reporte que ya está `verified` no se puede volver a verificar (responde `payment_already_processed`). Por eso no hay un botón de «publicar este bingo, ya pagó» para el admin.
- **Resolución práctica** si ocurre: el organizador verifica su identidad y después publica por la vía normal, que **le cobra la cuota en beans** (el pago en dinero no se le acreditó en beans). Para no cobrarle dos veces, el admin puede darle antes esos beans desde Usuarios (`POST /v1/admin/users/{id}/credits`, quedan como cortesía) por el importe de la cuota, y anotarlo en el reporte. Es una salida hecha con las piezas que ya existen, no un flujo automático: valora cada caso. Si hay varios casos, conviene pedir un cambio de código (una acción de admin que publique sin cobrar tras verificarse la identidad) antes que repetir este rodeo a mano.

## Si el SSH no responde

1. Comprobar el banner: `timeout 5 bash -c 'exec 3<>/dev/tcp/77.216.129.174/22; head -c 40 <&3'` (debe imprimir `SSH-2.0-OpenSSH...`).
2. Panel de Contabo (my.contabo.com) → VPS `vmi3792057` → consola VNC o **Restart**. Ojo: es una máquina **compartida con el ERP de hoteles**; avisa antes de reiniciar.
3. Tras el reinicio los contenedores arrancan solos (`restart: unless-stopped`); verifica con el paso 6.

## Problemas conocidos

- **Disco lleno** (96 GB, hoy ~10 % usado): truncar `storage/logs/laravel.log` (`truncate -s 0`), `apt clean`, `docker image prune -f`. No uses `docker image prune -af` ni `docker builder prune -af` sin mirar: borrarían también imágenes del ERP.
- **Cambiar el proxy** (dominios, cabeceras…): se edita `/opt/tehospeda/docker/Caddyfile` (haz copia antes) y se recarga sin cortar el servicio: `docker exec erp-hoteles-caddy-1 caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && docker exec -w /etc/caddy erp-hoteles-caddy-1 caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile`. Si el ERP se reinstala desde su repo, esos bloques de Beango se pierden.
- **Permisos en `storage`**: `docker compose ... exec backend chown -R www-data:www-data storage bootstrap/cache`.
- **CORS desde el front**: revisar `FRONTEND_URL` / URLs en el `.env` del servidor y recompilar front/admin con el `VITE_API_URL` correcto.
- **Backup**: falla porque la imagen del backend no incluye `mysqldump` (pendiente instalar `mariadb-client`).
