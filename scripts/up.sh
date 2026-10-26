#!/usr/bin/env bash

set -eou pipefail

if [ -f .env ]; then
  # Export variables so docker-compose and this script can see them
  # shellcheck disable=SC1091
  source .env
else
  echo "Error: .env file not found." >&2
  ./scripts/init.sh
  # shellcheck disable=SC1091
  source .env
fi

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/profile.sh"

HTTP_PORT=80
HTTPS_PORT=443

HOST_INSECURE_PORT=$(find_port $HTTP_PORT "HTTP")
HOST_SECURE_PORT=$(find_port $HTTPS_PORT "HTTPS")
export HOST_INSECURE_PORT HOST_SECURE_PORT

# if docker compose fails to come up the first time
# its likely drupal failed to start nginx before docker compose's health timeout
# given the drupal container depends on solr
# and the solr docker compose service depends on a healthy drupal
# get solr up and retry the command if it fails the first time
docker compose up --remove-orphans -d || {
    docker compose up solr -d
    docker compose up --remove-orphans -d
}

echo "Waiting for MariaDB..."

until docker compose exec -T mariadb mariadb-admin ping >/dev/null 2>&1; do
    sleep 2
done

echo "Applying MariaDB workaround..."

ROOTPW=$(docker compose exec -T mariadb cat /run/secrets/DB_ROOT_PASSWORD)

echo "Applying MariaDB workaround..."

ROOTPW=$(docker compose exec -T mariadb cat /run/secrets/DB_ROOT_PASSWORD)

if docker compose exec -T mariadb mariadb -uroot -e "SELECT 1" >/dev/null 2>&1; then
    echo "Connected as root with no password."

    docker compose exec -T mariadb mariadb -uroot <<'SQL'
ALTER USER 'root'@'localhost' IDENTIFIED BY '';
FLUSH PRIVILEGES;
SQL

elif docker compose exec -T mariadb mariadb -uroot -p"$ROOTPW" -e "SELECT 1" >/dev/null 2>&1; then
    echo "Connected as root with configured password."

    docker compose exec -T mariadb mariadb -uroot -p"$ROOTPW" <<'SQL'
ALTER USER 'root'@'localhost' IDENTIFIED BY '';
FLUSH PRIVILEGES;
SQL

else
    echo "ERROR: Unable to authenticate to MariaDB as root." >&2
    exit 1
fi

if [ "$URI_SCHEME" = "https" ]; then
    PROTOCOL="https"
    FINAL_PORT="$HOST_SECURE_PORT"
    DEFAULT_P=443
else
    PROTOCOL="http"
    FINAL_PORT="$HOST_INSECURE_PORT"
    DEFAULT_P=80
fi

URL="$PROTOCOL://$DOMAIN"
if [ "$FINAL_PORT" != "$DEFAULT_P" ]; then
    URL="$URL:$FINAL_PORT"
fi

export MAX_RETRIES=3
WAIT_FOR_INSTALL=$(./scripts/ping.sh || echo "yes")
if [ "$WAIT_FOR_INSTALL" = "yes" ]; then
    echo "Site install in progress..."
    docker compose logs -f --since 20s drupal 2>&1 | { \
        while read -r line; do \
            echo "$line"; \
            if echo "$line" | grep -q "Install Completed"; then \
                pkill -f "docker compose logs -f" || true; \
                exit 0; \
            fi; \
        done; \
    } || true;
fi

# The Drupal install log line can arrive slightly before Traefik can proxy a
# successful request to the backend, so do one final readiness check before
# announcing the URL or opening the browser.
./scripts/ping.sh > /dev/null 2>&1

echo "---------------------------------------------------"
echo "🚀 Site available at: $URL"
echo "---------------------------------------------------"

# if we extended the healthcheck during init
# set the values back
if ${extend_healthcheck:-false}; then
  update_env DRUPAL_HEALTHCHECK_RETRIES 3
  update_env DRUPAL_HEALTHCHECK_START_PERIOD 0s
fi

# don't open the URL if we're in GHA
if [ "${GITHUB_ACTIONS:-}" != "" ]; then
  exit 0
fi

# don't open the URL if we're in an SSH session
if [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_CLIENT:-}" ] || [ -n "${SSH_TTY:-}" ]; then
  exit 0
fi

# 6. Open in Browser (Cross-Platform)
case "$(uname -s)" in
    Darwin*)    open "$URL" ;;
    Linux*)     if grep -qi microsoft /proc/version; then
                    powershell.exe Start-Process "$URL" # WSL
                else
                    xdg-open "$URL" # Standard Linux
                fi ;;
    CYGWIN*|MINGW*|MSYS*) start "$URL" ;; # Windows Native
    *)          echo "You can open $URL in your browser." ;;
esac
