#!/usr/bin/env bash
# Deploy a release tag on a host that runs this stack from a git checkout.
# Run from anywhere in the checkout, as the account that owns it (nrig-service in production).
#
#   scripts/deploy.sh vX.Y.Z
#
# Every release also pulls the newest nginx:1 -- docker compose never re-pulls a floating
# tag by itself, so without this step nginx stayed on whatever was cached when the
# container was first created. The new image's config test must pass before anything
# restarts, and the image it replaces is kept as nginx:previous for rollback:
#
#   docker tag nginx:previous nginx:1 && docker compose up -d nginx
#
# Optional environment:
#   BACKUP_DIR        where the pre-deploy dump goes (default: ~/backups)
#   DEPLOY_CHECK_URL  public base URL to smoke-check afterwards, e.g. https://example.org
#   DEPLOY_CHECK_INSECURE=1  skip TLS verification for those checks (self-signed staging hosts)
#
# Every docker call that does not need stdin gets </dev/null: `docker compose run` and
# `exec` read stdin even with -T, and would swallow the rest of a script fed on stdin.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG=${1:?usage: scripts/deploy.sh vX.Y.Z}
BACKUP_DIR=${BACKUP_DIR:-$HOME/backups}
NGINX_CONTAINER=pubtrkr-nginx
step() { printf '\n== %s\n' "$*"; }
die() { echo "deploy: $*" >&2; exit 1; }
check_curl() { curl -s ${DEPLOY_CHECK_INSECURE:+-k} "$@"; }

step "preflight"
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "tracked files are modified; refusing to deploy over them"
git fetch -q --tags </dev/null || echo "warning: git fetch failed; using the tags already here"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || die "no such tag: $TAG"
PREVIOUS=$(git describe --tags --always)
echo "current: $PREVIOUS  ->  target: $TAG"

step "database dump"
mkdir -p "$BACKUP_DIR"
DUMP="$BACKUP_DIR/pre-$TAG-$(date -u +%Y%m%d-%H%M%S).sql.gz"
docker compose exec -T database sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' </dev/null | gzip >"$DUMP"
gzip -t "$DUMP"
echo "$DUMP ($(du -k "$DUMP" | cut -f1) KB, $(gunzip -c "$DUMP" | grep -c '^CREATE TABLE') tables)"

step "checkout $TAG"
git checkout -q "$TAG"
echo "$(git describe --tags) $(git rev-parse --short HEAD)"

step "nginx: pull and config-test the newest image"
NGINX_IMAGE=$(docker inspect "$NGINX_CONTAINER" --format '{{.Config.Image}}' </dev/null 2>/dev/null || echo nginx:1)
NGINX_BEFORE=$(docker exec "$NGINX_CONTAINER" nginx -v </dev/null 2>&1 || echo "not running")
OLD_ID=$(docker image inspect "$NGINX_IMAGE" --format '{{.Id}}' </dev/null 2>/dev/null || true)
docker compose pull -q nginx </dev/null
NEW_ID=$(docker image inspect "$NGINX_IMAGE" --format '{{.Id}}' </dev/null)
if [ -n "$OLD_ID" ] && [ "$OLD_ID" != "$NEW_ID" ]; then
    docker tag "$OLD_ID" nginx:previous
    echo "new image; the one it replaces is tagged nginx:previous"
else
    echo "image unchanged"
fi
NGINX_TEST=$(docker compose run --rm --no-deps -T --entrypoint nginx nginx -t </dev/null 2>&1 || true)
echo "$NGINX_TEST" | tail -2
if ! grep -q 'test is successful' <<<"$NGINX_TEST"; then
    die "nginx -t failed with $(docker run --rm --entrypoint nginx "$NGINX_IMAGE" -v </dev/null 2>&1); nothing restarted. Code is checked out at $TAG: 'git checkout $PREVIOUS' to undo."
fi

step "build and restart"
docker compose build -q django </dev/null
docker compose up -d --force-recreate django cron </dev/null
docker compose up -d </dev/null   # recreates nginx only if its image changed

step "checks"
if [ -n "${DEPLOY_CHECK_URL:-}" ]; then
    for _ in $(seq 60); do
        [ "$(check_curl -o /dev/null -w '%{http_code}' "$DEPLOY_CHECK_URL/publications/")" = 200 ] && break
        sleep 2
    done
fi
docker compose ps --format '{{.Name}}\t{{.Status}}' </dev/null
echo "nginx:      $NGINX_BEFORE  ->  $(docker exec "$NGINX_CONTAINER" nginx -v </dev/null 2>&1)"
echo "nginx -t:   $(docker exec "$NGINX_CONTAINER" nginx -t </dev/null 2>&1 | tail -1)"
echo "django uid: $(docker compose exec -T django id -u </dev/null)"
echo "unapplied migrations: $(docker compose exec -T django sh -c '. /code/.env && python manage.py showmigrations --plan' </dev/null | grep -c '\[ \]' || true)"
echo "django tracebacks since restart: $(docker compose logs --since 5m django </dev/null 2>&1 | grep -ci traceback || true)"
if [ -n "${DEPLOY_CHECK_URL:-}" ]; then
    for u in /publications/ /publications/authors/ /api/publications /api/authors /api/schema/; do
        printf '  %-24s %s\n' "$u" "$(check_curl -o /dev/null -w '%{http_code}' "$DEPLOY_CHECK_URL$u")"
    done
    printf '  %-24s %s\n' "anonymous POST" "$(check_curl -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' -d '{}' "$DEPLOY_CHECK_URL/api/publications")"
    echo "  footer: $(check_curl "$DEPLOY_CHECK_URL/publications/" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sort -u | tr '\n' ' ')"
fi
echo
echo "rollback: git checkout $PREVIOUS && docker compose build django && docker compose up -d --force-recreate django cron"
echo "          (nginx, if it changed: docker tag nginx:previous nginx:1 && docker compose up -d nginx)"
echo "          a migration in $TAG may also need the dump: $DUMP"
