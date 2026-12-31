#!/usr/bin/env bash
# Chapter 19: Telemetry -- one-shot runner mirroring README.md's numbered
# steps. Run from inside 19-telemetry/ after bringing up the stack:
#   podman-compose -f ../podman-compose.yml -f podman-compose.telemetry.yml up -d
set -euo pipefail

BASE="http://localhost:8080"
JAEGER="http://localhost:16686"
REALM="kc-features-demo"

echo "== 1. successful login (bob) -- produces a trace =="
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=bob -d password=bob-password \
  -o /dev/null -w 'HTTP %{http_code}\n'

echo
echo "== 2. failed login (wrong password) -- also produces a trace =="
curl -s -X POST "$BASE/realms/$REALM/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=kc-basics-client -d username=bob -d password=wrong-password \
  -o /dev/null -w 'HTTP %{http_code}\n'

sleep 2

echo
echo "== 3. confirm Jaeger registered the keycloak service =="
curl -s "$JAEGER/api/services" | jq

echo
echo "== 4. find the two token-request traces and their outcomes =="
curl -s "$JAEGER/api/traces?service=keycloak&limit=20" | jq '
  .data[]
  | select(.spans[] | .operationName == "POST /realms/{realm}/protocol/{protocol}/token")
  | {
      traceID,
      spanCount: (.spans | length),
      status: (.spans[] | select(.operationName == "POST /realms/{realm}/protocol/{protocol}/token") | .tags[] | select(.key == "http.response.status_code") | .value)
    }
'
