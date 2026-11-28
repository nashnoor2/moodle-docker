ARG PHP_VERSION=8.4
FROM php:${PHP_VERSION}-apache

# Dynamic PHP extension installer & Composer (automatically adapts across PHP/Debian releases)
COPY --from=mlocati/php-extension-installer /usr/bin/install-php-extensions /usr/local/bin/
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

# Minimal base CLI/build utilities; extension-specific -dev libs are managed automatically
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        unzip \
        mariadb-client \
    && a2enmod rewrite headers \
    && rm -rf /var/lib/apt/lists/*

# Baseline PHP tuning, Apache VirtualHost template, and build-time requirement resolver
COPY conf/moodle-php.ini /usr/local/etc/php/conf.d/80-moodle.ini
COPY conf/moodle-apache.conf /etc/apache2/sites-available/000-default.conf
COPY scripts/apply-moodle-reqs.php /usr/local/bin/apply-moodle-reqs.php
RUN rm -f /etc/apache2/conf-enabled/docker-php.conf \
    && chmod +x /usr/local/bin/apply-moodle-reqs.php

ARG MOODLE_VERSION=v5.3.1
ENV MOODLE_VERSION=${MOODLE_VERSION}

LABEL org.opencontainers.image.title="Custom Upgradable Moodle" \
      org.opencontainers.image.description="Multi-arch Moodle image that updates PHP extensions, INI minimums, and routing from Moodle metadata" \
      moodle.version="${MOODLE_VERSION}"

# Download target Moodle release, install any required/missing PHP extensions & INI minimums, then install Composer vendor deps
RUN mkdir -p /var/www/html /var/www/moodledata /var/www/config /opt/custom-plugins \
    && curl -fsSL "https://github.com/moodle/moodle/archive/refs/tags/${MOODLE_VERSION}.tar.gz" -o /tmp/moodle.tar.gz \
    && tar -xzf /tmp/moodle.tar.gz --strip-components=1 -C /var/www/html \
    && rm -f /tmp/moodle.tar.gz \
    && php /usr/local/bin/apply-moodle-reqs.php /var/www/html /tmp/moodle-missing-exts.txt \
    && if [ -s /tmp/moodle-missing-exts.txt ]; then \
         install-php-extensions $(cat /tmp/moodle-missing-exts.txt); \
       fi \
    && rm -f /tmp/moodle-missing-exts.txt \
    && cd /var/www/html \
    && if [ -f composer.json ]; then composer install --no-dev --optimize-autoloader --no-interaction; fi \
    && chown -R www-data:www-data /var/www/html /var/www/moodledata /var/www/config

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

WORKDIR /var/www/html
EXPOSE 80

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["apache2-foreground"]
