#!/bin/sh
# Create a self-signed code-signing certificate, so the Accessibility grant survives rebuilds.
# Run through `make cert`. Needed once per Mac.
#   IDENTITY  certificate name (default briarWM-dev)
#   KEYCHAIN  where to put it (default: your login keychain)
set -eu

IDENTITY=${IDENTITY:-briarWM-dev}
KEYCHAIN=${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}

if security find-identity -p codesigning "$KEYCHAIN" | grep -qF "\"$IDENTITY\""; then
    echo "$IDENTITY already exists, nothing to do"
    exit 0
fi

DIR=$(mktemp -d)
trap 'rm -rf "$DIR"' EXIT
cat > "$DIR/cert.conf" <<CONF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF

# The system LibreSSL writes the older PKCS#12 format that `security import` can read.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$DIR/cert.conf" \
    -keyout "$DIR/key.pem" -out "$DIR/cert.pem" 2>/dev/null
PASS=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -name "$IDENTITY" -inkey "$DIR/key.pem" -in "$DIR/cert.pem" \
    -out "$DIR/cert.p12" -passout "pass:$PASS"
security import "$DIR/cert.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign

echo "created $IDENTITY. If macOS asks whether codesign may use it, choose Always Allow."
