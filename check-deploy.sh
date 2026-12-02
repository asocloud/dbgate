#!/bin/sh
set -eu
cd "$(dirname "$0")"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/bin" "$fixture/project"
cp deploy.sh nginx.conf.example "$fixture/project/"
touch "$fixture/project/.env" "$fixture/project/users_database.yml"
export DBGATE_DEPLOY_LOCK_FILE="$fixture/deploy.lock"
export DBGATE_NGINX_SITE="$fixture/project/nginx.conf.example"
export DBGATE_NGINX_AUTH_SNIPPET="$fixture/upstream-auth.conf"
export ACTIONS="$fixture/actions"
cat > "$fixture/bin/fixture" <<'SH'
#!/bin/sh
set -eu
record() {
  printf '%s\n' "$1" >> "$ACTIONS"
  [ "$1" != "${FAIL_AT:-}" ]
}
case "${0##*/}" in
  flock) record lock ;;
  nginx)
    case "$1" in
      -T) record nginx-config; printf '# configuration file %s:\n' "$DBGATE_NGINX_SITE" ;;
      -t) record nginx-test ;;
      *) exit 9 ;;
    esac
    ;;
  systemctl) test "$#" -ge 2; record "nginx-$1" ;;
  docker)
    test "$1 $2 $3 $4 $5" = 'compose --env-file .env -f compose.yaml'
    shift 5
    if [ "$*" = 'config --format json' ]; then
      record compose-auth-config
      printf '%s' '{"services":{"dbgate":{"environment":{"LOGIN":"fixture","PASSWORD":"upstream:secret"}}}}'
      exit
    fi
    if [ "$1" = run ]; then
      test "$*" = 'run --rm --no-deps --pull never -T authelia authelia config validate --config /config/configuration.yml'
    fi
    record "compose-$1"
    ;;
  curl)
    for arg do url=$arg; done
    case "$url" in
      http://127.0.0.1:3600/) record dbgate-ready; printf '%s' "${DIRECT_STATUS:-401}" ;;
      http://127.0.0.1:9091/api/health) record authelia-ready ;;
      https://dbgate.aso.africa/)
        record https
        case "$*" in *'--retry-all-errors --resolve dbgate.aso.africa:443:127.0.0.1'*) ;; *) exit 9 ;; esac
        printf '%s' "${REDIRECT:-302 https://dbgate.aso.africa/authelia/?rd=fixture}"
        ;;
      *) exit 9 ;;
    esac
    ;;
  *) exit 9 ;;
esac
SH
chmod +x "$fixture/bin/fixture"
for tool in docker flock nginx systemctl curl; do ln -s fixture "$fixture/bin/$tool"; done
export PATH="$fixture/bin:$PATH"

run() { : > "$ACTIONS"; sh "$fixture/project/deploy.sh" > "$fixture/output" 2>&1; }
expect() { printf '%s\n' "$@" > "$fixture/expected"; diff -u "$fixture/expected" "$ACTIONS"; }

run
expect lock nginx-is-active compose-config compose-auth-config nginx-config compose-pull compose-run compose-up \
  dbgate-ready authelia-ready nginx-test nginx-reload https
if (FAIL_AT=compose-run run); then exit 1; fi
expect lock nginx-is-active compose-config compose-auth-config nginx-config compose-pull compose-run
test -n "$(find "$DBGATE_NGINX_AUTH_SNIPPET" -perm 600)"
grep -Fxq 'proxy_set_header Authorization "Basic Zml4dHVyZTp1cHN0cmVhbTpzZWNyZXQ=";' "$DBGATE_NGINX_AUTH_SNIPPET"
if (DIRECT_STATUS=200 run); then exit 1; fi
grep -Fq 'did not require credentials on port 3600' "$fixture/output"
test "$(tail -n 1 "$ACTIONS")" = dbgate-ready
if (FAIL_AT=authelia-ready run); then exit 1; fi
test "$(tail -n 1 "$ACTIONS")" = authelia-ready
if (REDIRECT=200 run); then exit 1; fi
grep -Fq 'did not redirect an unauthenticated request' "$fixture/output"
printf '%s\n' 'DbGate deploy ordering, preflight, and HTTPS authentication checks passed.'
