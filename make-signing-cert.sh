#!/bin/bash
# One-time: create a self-signed code-signing identity "InterviewCopilot Local" in your login keychain.
# With it, build.sh signs the app with a stable identity, so macOS keeps the Accessibility /
# Microphone / System Audio permissions across rebuilds (ad-hoc signatures change every build).
set -euo pipefail
NAME="InterviewCopilot Local"
for N in "$NAME" "ZoomCaptions Local"; do   # the second is the name used before the rename
  if security find-certificate -c "$N" >/dev/null 2>&1; then
    echo "\"$N\" already exists in your keychain."; exit 0
  fi
done
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/id.p12" -passout "pass:$PASS" 2>/dev/null
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
echo "Created \"$NAME\". Now run ./build.sh — if macOS asks whether codesign may use the key, click Always Allow."
echo "After the first signed build, grant Accessibility / Microphone once more; later rebuilds keep them."
