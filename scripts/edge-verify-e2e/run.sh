#!/usr/bin/env bash
# Regression test for INC-1.2.0-invalid-signature: runs the real _shared/apple.ts
# verifier inside the Supabase Edge Runtime image against an Apple-like test
# chain (Apple OIDs, P-384 root / P-256 leaf) generated on the fly. No cloud access.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; IMG="${EDGE_IMAGE:-public.ecr.aws/supabase/edge-runtime:v1.77.1}"
W="$(mktemp -d)"; trap 'docker rm -f pt-edge-e2e >/dev/null 2>&1 || true; rm -rf "$W"' EXIT
mkdir -p "$W/certs" "$W/functions/main"; cd "$W/certs"
openssl ecparam -name secp384r1 -genkey -noout -out root.key
openssl req -x509 -new -key root.key -sha384 -days 3650 -subj "/CN=Test Root CA - G3/O=Test" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out root.pem
openssl ecparam -name prime256v1 -genkey -noout -out int.key
openssl req -new -key int.key -subj "/CN=Test WWDR G6/O=Test" -out int.csr
printf "basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\n1.2.840.113635.100.6.2.1=ASN1:NULL\n" > int.ext
openssl x509 -req -in int.csr -CA root.pem -CAkey root.key -CAcreateserial -sha384 -days 1800 -extfile int.ext -out int.pem 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out leaf.key
openssl req -new -key leaf.key -subj "/CN=Test Leaf/O=Test" -out leaf.csr
printf "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n1.2.840.113635.100.6.11.1=ASN1:NULL\n" > leaf.ext
openssl x509 -req -in leaf.csr -CA int.pem -CAkey int.key -CAcreateserial -sha256 -days 700 -extfile leaf.ext -out leaf.pem 2>/dev/null
openssl ecparam -name secp384r1 -genkey -noout -out evil.key
openssl req -x509 -new -key evil.key -sha384 -days 3650 -subj "/CN=Test Root CA - G3/O=Test" -addext "basicConstraints=critical,CA:TRUE" -out evil.pem
for c in root int leaf evil; do openssl x509 -in $c.pem -outform der | base64 | tr -d '\n' > $c.b64; done
openssl pkcs8 -topk8 -nocrypt -in leaf.key -out leaf.p8
cp -R "$ROOT/supabase/functions/_shared" "$W/functions/_shared"
cp "$ROOT/scripts/edge-verify-e2e/main.ts" "$W/functions/main/index.ts"
cp "$ROOT/supabase/functions/verify-purchase/deno.json" "$W/functions/main/deno.json"
docker run -d --name pt-edge-e2e -p 59124:9000 -v "$W/functions:/work" -v "$W/certs:/certs:ro" \
  -e APPLE_ROOT_CAS_B64="$(cat root.b64)" -e APPLE_ENABLED_ENVIRONMENTS=Production,Sandbox -e APPLE_APP_APPLE_ID=6760975737 \
  "$IMG" start --main-service /work/main >/dev/null
for _ in $(seq 1 30); do sleep 3; out=$(curl -s -m 60 localhost:59124/ || true); [ -n "$out" ] && break; done
echo "$out"
# Positive cases must be OK; every "(expect FAIL)" case must FAIL (case 7: library checks bundleId, not appAppleId, on transactions).
echo "$out" | grep -q '"1_valid_sandbox": "OK' && echo "$out" | grep -q '"2_valid_production_appid": "OK' \
  && echo "$out" | grep -q '"8_notification_sandbox": "OK' && echo "$out" | grep -q '"9_notification_production": "OK' \
  && ! echo "$out" | grep -E '"(3|4|5|6|10)_[^"]*": "OK' && echo PASS || { echo FAIL; exit 1; }
