FROM composer:2 AS vendor

WORKDIR /app
COPY composer.json composer.lock ./
RUN composer install --no-dev --prefer-dist --no-interaction --no-progress --optimize-autoloader --no-scripts

FROM php:8.2-apache

RUN apt-get update \
    && apt-get install -y --no-install-recommends libzip-dev \
    && docker-php-ext-install bcmath pdo_mysql zip \
    && a2enmod rewrite headers \
    && rm -rf /var/lib/apt/lists/*

# La imagen no trae php.ini y rigen los valores por defecto de PHP
# (upload_max_filesize=2M, post_max_size=8M). La verificación de identidad
# sube tres fotos de hasta 5 MB cada una en una sola petición: con los valores
# por defecto, una foto de más de 2 MB falla y un cuerpo de más de 8 MB acaba en
# un 500. 6M da margen sobre el tope de 5 MB por imagen (el límite real, con su
# mensaje, lo pone Laravel) y 20M cubre las tres fotos más los campos.
RUN printf "upload_max_filesize=6M\npost_max_size=20M\n" > /usr/local/etc/php/conf.d/uploads.ini

WORKDIR /var/www/html
COPY --from=vendor /app/vendor ./vendor
COPY . .
COPY --from=infra backend/docker/apache.conf /etc/apache2/sites-enabled/000-default.conf
# Equivale a `php artisan storage:link`, pero dentro de la imagen: si se
# hiciera con exec en el contenedor, se perdería en cada redeploy.
RUN ln -sfn /var/www/html/storage/app/public public/storage \
    && chown -R www-data:www-data storage bootstrap/cache

EXPOSE 80
