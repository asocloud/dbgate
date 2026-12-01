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
for tool in docker flock ip nginx systemctl curl; do
  command -v "$tool" >/dev/null || fail "Install $tool on the deployment host."
done
[ -r .env ] && [ -r users_database.yml ] || fail 'Prepare .env and users_database.yml as described in the DbGate runbook.'
exec 9>"${DBGATE_DEPLOY_LOCK_FILE:-/run/lock/aso-dbgate-deploy.lock}"
flock -n 9 || fail 'A DbGate deployment is already running.'

printf '%s\n' 'Checking the existing WireGuard interface and host Nginx site'
ip -4 -o address show dev wg0 up | grep -Fq ' inet 10.20.0.1/24 ' ||
  fail 'The existing WireGuard interface wg0 must have address 10.20.0.1/24.'
site=${DBGATE_NGINX_SITE:-/etc/nginx/conf.d/aso-dbgate.conf}
cmp -s nginx.conf.example "$site" || fail "Install the reviewed DbGate Nginx site at $site first."
nginx_config=$(mktemp)
trap 'rm -f "$nginx_config"' EXIT
trap 'exit 1' HUP INT TERM
nginx -T > "$nginx_config"
grep -Fxq "# configuration file $site:" "$nginx_config" || fail "Host Nginx does not include $site."
systemctl is-active --quiet nginx || fail 'Start host Nginx before deploying DbGate.'

printf '%s\n' 'Validating Compose and the pinned Authelia configuration'
compose config --quiet
compose pull
compose run --rm --no-deps --pull never -T authelia authelia config validate --config /config/configuration.yml

printf '%s\n' 'Starting DbGate and Authelia'
compose up -d --pull never --wait --wait-timeout 60
probe --fail http://127.0.0.1:3600/ || fail 'DbGate did not respond on loopback port 3600.'
probe --fail http://127.0.0.1:9091/api/health || fail 'Authelia did not pass its loopback health check.'

nginx -t
systemctl reload nginx
redirect=$(probe --retry-all-errors --resolve dbgate.aso.africa:443:10.20.0.1 --write-out '%{http_code} %{redirect_url}' \
  https://dbgate.aso.africa/) || fail 'DbGate HTTPS check failed on the WireGuard listener.'
case "$redirect" in
  '302 https://dbgate.aso.africa/authelia/'*) ;;
  *) fail 'DbGate HTTPS did not redirect an unauthenticated request to Authelia.' ;;
esac

printf '%s\n' 'DbGate is available over WireGuard at https://dbgate.aso.africa.'
