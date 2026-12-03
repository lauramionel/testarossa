#!/bin/zsh
# Run once. Makes a self-signed code-signing identity, "Testarossa Local", in a keychain of its
# own, so every build of the app has the same signature and macOS keeps the Microphone and
# Accessibility permissions across rebuilds.
#
# The identity never leaves this Mac and is trusted for nothing: it only gives the app a stable
# name for the permission system. The keychain password below is not a secret; the keychain
# holds nothing but this one identity. To undo: delete the keychain file.
set -e
NAME="Testarossa Local"
KC="$HOME/Library/Keychains/testarossa-signing.keychain-db"
PW="testarossa-local"

if [[ -f "$KC" ]]; then
  echo "already set up: $KC"
  exit 0
fi

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
cat > "$T/cfg" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

# The system's own openssl (LibreSSL) writes a .p12 that `security import` can read.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/cfg" \
  -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" \
  -out "$T/id.p12" -passout "pass:$PW"

security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"          # no auto-lock
security import "$T/id.p12" -k "$KC" -P "$PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KC" >/dev/null
echo "made \"$NAME\" in $KC"
echo "now run ./build.sh"
