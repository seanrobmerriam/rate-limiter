#!/usr/bin/env bash
# Walks through the rate limiter with curl: a policy, a burst and a denial,
# a refill, an idempotent retry, and a restart that keeps the limits.
#
# Start the service first:
#   docker compose up -d --build      (or see the README for rebar3)
#
# RESTART_CMD restarts the service for the last step. It defaults to
# `docker compose restart limiter`; set it to an empty string to skip.
#
# Needs curl and jq. Exits non-zero if anything does not behave as described.
set -euo pipefail

BASE=${LIMITER_URL:-http://localhost:8080}
RESTART_CMD=${RESTART_CMD-docker compose restart limiter}
RUN=$(date +%s)-$RANDOM   # keeps keys unique so the demo can run twice

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
fail() { printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }

# api METHOD PATH [curl args...] prints the response body. The status and
# headers go to files, since a $(...) subshell can't set variables.
STATUS_FILE=$(mktemp)
HEADERS_FILE=$(mktemp)
BODY_FILE=$(mktemp)
trap 'rm -f "$STATUS_FILE" "$HEADERS_FILE" "$BODY_FILE"' EXIT
api() {
  local method=$1 path=$2
  shift 2
  curl -sS --noproxy localhost,127.0.0.1 -X "$method" -H 'content-type: application/json' \
    -D "$HEADERS_FILE" -o "$BODY_FILE" -w '%{http_code}' "$@" "$BASE$path" >"$STATUS_FILE"
  cat "$BODY_FILE"
}
status() { cat "$STATUS_FILE"; }
header() { grep -i "^$1:" "$HEADERS_FILE" | head -1 | cut -d' ' -f2- | tr -d '\r'; }
expect() { [ "$(status)" = "$1" ] || fail "expected HTTP $1, got $(status): $2"; }

wait_up() {
  for _ in $(seq 1 60); do
    if curl -sf --noproxy localhost,127.0.0.1 "$BASE/healthz" >/dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
  fail "the service did not come up at $BASE"
}

wait_up

say "Create a policy: bursts of 5, then one request a second"
api PUT /v1/policies/demo-api -d '{"capacity": 5, "refill_tokens": 1, "refill_interval_ms": 1000}' | jq .
[ "$(status)" = 201 ] || [ "$(status)" = 200 ] || fail "could not create the policy"

KEY="user-$RUN"
say "Spend the burst for $KEY"
for i in 1 2 3 4 5; do
  remaining=$(api POST "/v1/policies/demo-api/buckets/$KEY/take" | jq .remaining)
  expect 200 "take $i"
  echo "take $i: allowed, $remaining left"
done

say "The sixth is denied, with Retry-After"
denied=$(api POST "/v1/policies/demo-api/buckets/$KEY/take")
expect 429 "sixth take"
echo "$denied" | jq .
echo "Retry-After: $(header retry-after)"

say "Wait for retry_after_ms, then it's allowed again"
wait_ms=$(echo "$denied" | jq .retry_after_ms)
sleep "$(awk "BEGIN { print $wait_ms / 1000 }")"
api POST "/v1/policies/demo-api/buckets/$KEY/take" | jq '{allowed, remaining}'
expect 200 "take after waiting"

say "Spend 3 tokens at once with an Idempotency-Key, then retry it"
IKEY="charge-$RUN"
first=$(api POST "/v1/policies/demo-api/buckets/batch-$RUN/take" -H "Idempotency-Key: $IKEY" -d '{"cost": 3}')
expect 200 "first idempotent take"
again=$(api POST "/v1/policies/demo-api/buckets/batch-$RUN/take" -H "Idempotency-Key: $IKEY" -d '{"cost": 3}')
expect 200 "retried idempotent take"
echo "$again" | jq '{allowed, cost, remaining}'
echo "Idempotent-Replayed: $(header idempotent-replayed)"
[ "$(header idempotent-replayed)" = true ] || fail "the retry was not replayed"
[ "$first" = "$again" ] || fail "the retry got a different decision"
left=$(api GET "/v1/policies/demo-api/buckets/batch-$RUN" | jq .remaining)
[ "$left" = 2 ] || fail "expected 2 tokens left after one spend of 3, got $left"
echo "Bucket holds $left: the retry spent nothing."

say "A slow policy, 3 a day, to show limits surviving a restart"
api PUT /v1/policies/demo-daily -d '{"capacity": 3, "refill_tokens": 3, "refill_interval_ms": 86400000}' >/dev/null
for _ in 1 2 3; do api POST "/v1/policies/demo-daily/buckets/$KEY/take" >/dev/null; expect 200 "daily take"; done
api POST "/v1/policies/demo-daily/buckets/$KEY/take" | jq '{allowed, remaining, retry_after_ms}'
expect 429 "fourth daily take"

if [ -n "$RESTART_CMD" ]; then
  say "Restart the service ($RESTART_CMD)"
  $RESTART_CMD
  wait_up
  api POST "/v1/policies/demo-daily/buckets/$KEY/take" | jq '{allowed, remaining, retry_after_ms}'
  expect 429 "daily take after the restart"
  echo "Still denied after the restart: the bucket came back spent."
else
  say "Skipping the restart (RESTART_CMD is empty)"
fi

say "Done"
