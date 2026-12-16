#!/usr/bin/env bash
# Sends synthetic Cowork and Claude Code events through the real collector config
# and checks what reaches each pipeline. Nothing is sent to Honeycomb.
#
# In the fixture, every value that must not reach the redacted pipeline contains
# the word "example". Values that should survive never do.
#
# Usage: scripts/test-redaction.sh
#   CONFIG=<file>  test another collector config
#   IMAGE=<tag>    test an image that is already built, instead of building one
#   OUT_DIR=<dir>  keep the exported events in this directory
#   PORT=<port>    local port to publish (default 4318)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="${CONFIG:-$root/honeycomb-sidebyside-collector.yaml}"
fixture="$root/test/fixtures/claude-events.json"
expected="$root/test/expected-redacted-fields.txt"
port="${PORT:-4318}"
url="http://localhost:$port/v1/logs"
name="cowork-otel-test-$$"

# Throwaway values for this run only.
token="test-token-not-a-secret"
hmac_key="test-hmac-key-not-a-secret-0123456789abcdef"

for tool in docker curl jq openssl; do
  command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 2; }
done

# Docker creates an empty directory in place of a missing bind mount.
for file in "$config" "$fixture" "$expected" "$root/test/override.yaml"; do
  [[ -f "$file" ]] || { echo "Missing file: $file" >&2; exit 2; }
done

if [[ -n "${OUT_DIR:-}" ]]; then
  mkdir -p "$OUT_DIR"
  out="$(cd "$OUT_DIR" && pwd)"
  rm -f "$out/raw.jsonl" "$out/redacted.jsonl"
else
  out="$(mktemp -d)"
fi

cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  [[ -n "${OUT_DIR:-}" ]] || rm -rf "$out"
}
trap cleanup EXIT

failures=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got $2)"; fi; }

image="${IMAGE:-}"
if [[ -z "$image" ]]; then
  image="cowork-otel-test"
  docker build -q -t "$image" "$root" >/dev/null
fi

run_args=(
  -e "OTEL_INGEST_TOKEN=$token"
  -e "REDACTION_HMAC_KEY=$hmac_key"
  -e "HONEYCOMB_API_KEY=unused"
  -v "$config:/etc/otelcol/config.yaml:ro"
  -v "$root/test/override.yaml:/etc/otelcol/override.yaml:ro"
)

if docker run --rm "${run_args[@]}" "$image" validate --config=/etc/otelcol/config.yaml; then
  pass "config validates"
else
  fail "config validates"
fi

docker run -d --name "$name" --user "$(id -u):$(id -g)" -p "127.0.0.1:$port:8080" \
  -v "$out:/out" "${run_args[@]}" "$image" \
  --config=/etc/otelcol/config.yaml --config=/etc/otelcol/override.yaml >/dev/null

post() {
  curl -s -o /dev/null -w '%{http_code}' -X POST "$url" \
    -H 'Content-Type: application/json' "$@" --data-binary "@$fixture" || true
}

# An unauthenticated request answers 401 as soon as the receiver is listening.
status=000
for _ in $(seq 1 30); do
  status="$(post)"
  [[ "$status" == 000 ]] || break
  sleep 1
done
if [[ "$status" == 000 ]]; then
  echo "Collector did not start:" >&2
  docker logs "$name" >&2
  exit 1
fi

check "missing token gets 401" "$status" 401
check "wrong token gets 401" "$(post -H 'Authorization: Bearer wrong')" 401
check "valid token gets 200" "$(post -H "Authorization: Bearer $token")" 200

# A clean stop flushes both pipelines to disk.
docker stop -t 20 "$name" >/dev/null
for file in raw redacted; do
  if [[ ! -s "$out/$file.jsonl" ]]; then
    echo "No $file output:" >&2
    docker logs "$name" >&2
    exit 1
  fi
done

records='[.[].resourceLogs[].scopeLogs[].logRecords[]]'
sent="$(jq -s "$records | length" "$fixture")"
for file in raw redacted; do
  check "$file received all $sent events" "$(jq -s "$records | length" "$out/$file.jsonl")" "$sent"
done

# Raw must match the fixture exactly, apart from the two tags the pipeline sets.
normalize='[.[].resourceLogs[]
  | (.resource.attributes | map(select(.key != "service.name")) | sort_by(.key)) as $resource
  | .scopeLogs[].logRecords[]
  | {resource: $resource, body, attributes: (.attributes | map(select(.key != "redaction.state")) | sort_by(.key))}]
  | sort_by(.attributes | map(select(.key == "event.sequence"))[0].value.intValue | tonumber)'
if diff <(jq -Ss "$normalize" "$fixture") <(jq -Ss "$normalize" "$out/raw.jsonl") >/dev/null; then
  pass "raw is unchanged"
else
  fail "raw is unchanged"
fi

leaks="$(jq -rs 'def sensitive: tostring | test("example"; "i");
  .[].resourceLogs[]
  | (.resource.attributes[] | select(.value | sensitive) | "resource:" + .key),
    (.scopeLogs[].logRecords[]
      | (select(.body | sensitive) | "log body"),
        (.attributes[] | select(.value | sensitive) | .key))' \
  "$out/redacted.jsonl" | LC_ALL=C sort -u)"
if [[ -z "$leaks" ]]; then
  pass "no sensitive value reaches redacted"
else
  fail "sensitive values reach redacted in $(wc -l <<<"$leaks" | tr -d ' ') fields:"
  sed 's/^/        /' <<<"$leaks"
fi

actual="$(jq -rs '.[].resourceLogs[]
  | (.resource.attributes[] | "resource:" + .key), .scopeLogs[].logRecords[].attributes[].key' \
  "$out/redacted.jsonl" | LC_ALL=C sort -u)"
missing="$(LC_ALL=C comm -13 <(echo "$actual") "$expected")"
extra="$(LC_ALL=C comm -23 <(echo "$actual") "$expected")"
if [[ -z "$missing" ]]; then
  pass "every analytics field survives"
else
  fail "missing from redacted: $(tr '\n' ' ' <<<"$missing")"
fi
if [[ -z "$extra" ]]; then
  pass "no unexpected field in redacted"
else
  fail "$(wc -l <<<"$extra" | tr -d ' ') unexpected fields in redacted"
fi

values() {
  jq -rs --arg key "$2" "$records | .[].attributes[] | select(.key == \$key) | .value.stringValue" \
    "$out/$1.jsonl" | sort -u
}
want="$(printf '%s' 'user@example.com' | openssl dgst -sha256 -hmac "$hmac_key" | awk '{print $NF}')"
check "user.email is a keyed hash" "$(values redacted user.email)" "$want"
check "prompt.id matches in both" "$(values redacted prompt.id)" "$(values raw prompt.id)"

echo
if ((failures)); then
  echo "$failures check(s) failed"
  exit 1
fi
echo "All checks passed"
