#!/usr/bin/env bash
# Run Unish on Symfony 5.4 or 4.4, not the Symfony 2.7 that composer.json pins
# for development. Needs Docker; changes nothing in the checkout.
#
# Usage: tests/unish-docker.sh <5.4|4.4> [phpunit options]
#   e.g. tests/unish-docker.sh 5.4 --filter coreCase
#
# UNISH_PHP_IMAGE and UNISH_MYSQL_IMAGE override the images. The default PHP
# image is built locally, with `make build` in careplanner.
# Dependencies are cached between runs; UNISH_NO_CACHE=1 fetches them again.
set -euo pipefail

symfony=${1:-}
case "$symfony" in
  5.4) annotated='^4'; formatters='^4' ;;
  4.4) annotated='^2.12'; formatters='^3' ;;
  *) echo "Usage: $0 <5.4|4.4> [phpunit options]" >&2; exit 2 ;;
esac
shift

php_image=${UNISH_PHP_IMAGE:-careplanner/php:latest}
mysql_image=${UNISH_MYSQL_IMAGE:-mysql:8.0.39}
cd "$(dirname "$0")/.."
build=$(mktemp -d)
db=unish-db-$$
image=drush-unish:$symfony-$$
cleanup() {
  docker stop "$db" >/dev/null 2>&1 || true
  docker rmi "$image" >/dev/null 2>&1 || true
  rm -rf "$build"
}
trap cleanup EXIT

mkdir "$build/drush"
# Leave out untracked credentials, and tracked files deleted from the checkout.
git ls-files -co --exclude-standard -x '.env*' -x auth.json | while IFS= read -r file; do
  if [ -e "$file" ] || [ -L "$file" ]; then printf '%s\n' "$file"; fi
done | tar -cf - -T - | tar -xf - -C "$build/drush"
# Only the root lock: tests/makefiles/composer.lock is a fixture.
rm -f "$build/drush/composer.lock"

cat > "$build/manifest.php" <<'PHP'
<?php
list(, $symfony, $annotated, $formatters) = $argv;
$json = json_decode(file_get_contents('composer.json'), TRUE);
foreach (array('yaml', 'console', 'event-dispatcher', 'finder', 'process') as $name) {
  $json['require']["symfony/$name"] = "~$symfony.0";
}
$json['require']['consolidation/annotated-command'] = $annotated;
$json['require']['consolidation/output-formatters'] = $formatters;
$json['require-dev'] = array('phpunit/phpunit' => '^9', 'yoast/phpunit-polyfills' => '^1');
unset($json['config']['platform']);
// An empty array would be written as [], which Composer rejects.
$json['config'] = (object) $json['config'];
// Symfony 4.4 has open advisories. This manifest only exists in the test image.
if ($symfony === '4.4') {
  // Composer 2.10 and later.
  $json['config']->policy = array('advisories' => array('block' => FALSE));
  // Composer 2.9.
  $json['config']->audit = array('block-insecure' => FALSE);
}
file_put_contents('composer.json', json_encode($json, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES));
PHP

# sendmail is stubbed because site-install fails when it cannot send mail.
cat > "$build/Dockerfile" <<DOCKER
FROM $php_image
USER root
ENV XDEBUG_MODE=off
RUN apt-get update && apt-get install -y --no-install-recommends bzip2 curl git patch rsync unzip \
  && ln -sf /bin/true /usr/sbin/sendmail && useradd -m unish && mkdir /drush && chown unish /drush
USER unish
WORKDIR /drush
COPY --chown=unish drush /drush
COPY manifest.php /manifest.php
RUN php /manifest.php $symfony '$annotated' '$formatters' && composer update -n --no-progress
ENTRYPOINT []
DOCKER
docker build -q ${UNISH_NO_CACHE:+--no-cache} -t "$image" "$build" >/dev/null

docker run -d --rm --name "$db" -e MYSQL_ALLOW_EMPTY_PASSWORD=yes --tmpfs /var/lib/mysql "$mysql_image" \
  --default-authentication-plugin=mysql_native_password --performance-schema=0 --skip-log-bin >/dev/null
tries=0
until docker exec "$db" mysql -h127.0.0.1 -uroot -e 'SELECT 1' >/dev/null 2>&1; do
  tries=$((tries + 1))
  if [ "$tries" -gt 90 ]; then echo "MySQL did not start" >&2; exit 1; fi
  sleep 1
done

docker run --rm "$image" composer show 'symfony/*'
# --init: siteSetUnitTest needs a parent process.
docker run --rm --init --network "container:$db" -e UNISH_DRUPAL_MAJOR_VERSION=7 \
  -e UNISH_DB_URL=mysql://root:@127.0.0.1 "$image" \
  vendor/bin/phpunit --configuration tests/phpunit.xml.dist "$@"
