#!/usr/bin/env bash
# Self-check: the log pipeline is tracked per compose project and killed by --down.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
pidfile() { echo "${TMPDIR:-/tmp}/envector-log-pipeline-$(id -u)-$(printf '%s|%s' "$1" "$script_dir" | md5sum | cut -c1-16).pid"; }
cleanup() {
  for proj in testproj demoproj; do
    p=$(cat "$(pidfile $proj)" 2>/dev/null || true)
    [[ "$p" =~ ^[0-9]+$ ]] && kill -- "-$p" 2>/dev/null
    rm -f "$(pidfile $proj)"
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

cat > "$tmp/docker" <<'STUB'
#!/usr/bin/env bash
while (( $# )); do
  case "$1" in
    -p) project=$2; shift ;;
    config) echo "name: $project"; exit 0 ;;
    logs) exec sleep 600 ;;
  esac
  shift
done
STUB
chmod +x "$tmp/docker"
: > "$tmp/.env"

# Each run uses a different --log-file: cleanup must still find the previous pipeline.
run() {
  PATH="$tmp:$PATH" START_ENVECTOR_ENABLE_PREFLIGHTS=false START_ENVECTOR_REQUIRE_LICENSE=false \
  START_ENVECTOR_CHECK_DOCKERHUB=false START_ENVECTOR_PROMPT_VERSION=false \
    bash "$script_dir/start_envector.sh" --env-file "$tmp/.env" -p "$1" "${@:2}"
}
fail() { echo "FAIL: $1"; exit 1; }

PF=$(pidfile testproj)

run testproj --log-file "$tmp/one.log" >/dev/null
[[ -s "$PF" ]] || fail "no pid file"
first=$(cat "$PF"); kill -0 -- "-$first" 2>/dev/null || fail "pipeline not running"

run testproj --log-file "$tmp/two.log" >/dev/null
second=$(cat "$PF"); [[ "$second" != "$first" ]] || fail "pid file not refreshed"
sleep 0.5; kill -0 -- "-$first" 2>/dev/null && fail "old pipeline survived restart"

run testproj --down >/dev/null
sleep 0.5; kill -0 -- "-$second" 2>/dev/null && fail "--down left pipeline running"
[[ -e "$PF" ]] && fail "pid file not removed"

run testproj --no-log-file >/dev/null
[[ -e "$PF" ]] && fail "--no-log-file started a pipeline"

# A stale pid file whose PGID now belongs to something else must not be killed.
run testproj --log-file "$tmp/five.log" >/dev/null
sleep 120 & victim=$!
echo "$victim" > "$PF"
run testproj --down >/dev/null
kill -0 "$victim" 2>/dev/null || fail "stale pid file killed an unrelated process"
kill "$victim" 2>/dev/null || true

# Without --log-file the default path carries the compose project name.
out=$(cd "$tmp" && run demoproj)
case "$out" in *docker-logs-demoproj.log*) ;; *) fail "default log path lacks the project name" ;; esac

echo "PASS"
