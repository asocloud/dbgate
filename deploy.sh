#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"

fail() { printf '%s\n' "$*" >&2; exit 1; }
compose() { docker compose --env-file .env -f compose.yaml "$@"; }
probe() {
  curl -q --noproxy '*' --silent --show-error --connect-timeout 3 --max-time 5 \
    --retry 5 --retry-connrefused --retry-delay 1 --output /dev/null "$@"
}

[ "$#" -eq 0 ] || fail 'Usage: sudo ./deploy.sh'
for tool in docker flock nginx systemctl curl python3; do
  command -v "$tool" >/dev/null || fail "Install $tool on the deployment host."
done
[ -r .env ] && [ -r users_database.yml ] || fail 'Prepare .env and users_database.yml as described in the DbGate runbook.'
exec 9>"${DBGATE_DEPLOY_LOCK_FILE:-/run/lock/aso-dbgate-deploy.lock}"
flock -n 9 || fail 'A DbGate deployment is already running.'

printf '%s\n' 'Checking the host Nginx site'
site=${DBGATE_NGINX_SITE:-/etc/nginx/conf.d/aso-dbgate.conf}
cmp -s nginx.conf.example "$site" || fail "Install the reviewed DbGate Nginx site at $site first."
systemctl is-active --quiet nginx || fail 'Start host Nginx before deploying DbGate.'
compose config --quiet

auth_snippet=${DBGATE_NGINX_AUTH_SNIPPET:-/etc/nginx/snippets/aso-dbgate-upstream-auth.conf}
auth_tmp=$(mktemp "$auth_snippet.XXXXXX")
nginx_config=
trap 'rm -f "$auth_tmp" ${nginx_config:+"$nginx_config"}' EXIT
trap 'exit 1' HUP INT TERM

compose config --format json | python3 -c '
import base64
import json
import sys

settings = json.load(sys.stdin)["services"]["dbgate"]["environment"]
login, password = settings["LOGIN"], settings["PASSWORD"]
if ":" in login:
    sys.exit("The DbGate LOGIN cannot contain a colon in Basic Auth mode.")
encoded = base64.b64encode(f"{login}:{password}".encode()).decode()
print("proxy_set_header Authorization " + json.dumps("Basic " + encoded) + ";")
' > "$auth_tmp"
mv -f "$auth_tmp" "$auth_snippet"

nginx_config=$(mktemp)
nginx -T > "$nginx_config"
grep -Fxq "# configuration file $site:" "$nginx_config" || fail "Host Nginx does not include $site."

printf '%s\n' 'Validating the pinned Authelia configuration'
compose pull
compose run --rm --no-deps --pull never -T authelia authelia config validate --config /config/configuration.yml

printf '%s\n' 'Starting DbGate and Authelia'
compose up -d --pull never --wait --wait-timeout 60
direct_status=$(probe --write-out '%{http_code}' http://127.0.0.1:3600/) ||
  fail 'DbGate did not respond on loopback port 3600.'
[ "$direct_status" = 401 ] || fail 'DbGate did not require credentials on port 3600.'
probe --fail http://127.0.0.1:9091/api/health || fail 'Authelia did not pass its loopback health check.'

nginx -t
systemctl reload nginx
redirect=$(probe --retry-all-errors --resolve dbgate.aso.africa:443:127.0.0.1 --write-out '%{http_code} %{redirect_url}' \
  https://dbgate.aso.africa/) || fail 'DbGate HTTPS check failed on host Nginx.'
case "$redirect" in
  '302 https://dbgate.aso.africa/authelia/'*) ;;
  *) fail 'DbGate HTTPS did not redirect an unauthenticated request to Authelia.' ;;
esac

printf '%s\n' 'DbGate is available at https://dbgate.aso.africa.'
