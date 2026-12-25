#!/bin/bash
set -euo pipefail
umask 077
name='Recalld Dev Signer'
keychain=$( (security login-keychain 2>/dev/null || security default-keychain -d user 2>/dev/null) | head -n 1 | tr -d '"' | sed 's/^[[:space:]]*//' )
if [[ -z "$keychain" ]]; then
    echo "Could not resolve login keychain." >&2
    exit 1
fi
valid() {
    security find-identity -v -p codesigning "$keychain" | grep -F "\"$name\"" >/dev/null
}
if valid; then
    echo "$name is ready"
    exit 0
fi
if security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
    echo "Existing $name certificate lacks a usable trusted private key. Check Keychain Access." >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -f "$work"/{request.cnf,key.pem,cert.pem,identity.p12}; rmdir "$work"' EXIT
cat >"$work/request.cnf" <<EOF
[req]
prompt = no
distinguished_name = dn
x509_extensions = extensions
[dn]
CN = $name
[extensions]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
/usr/bin/openssl req -new -newkey rsa:3072 -nodes -x509 -sha256 -days 3650 \
    -config "$work/request.cnf" -keyout "$work/key.pem" -out "$work/cert.pem"
password=$(/usr/bin/openssl rand -hex 32)
/usr/bin/openssl pkcs12 -export -name "$name" -inkey "$work/key.pem" -in "$work/cert.pem" \
    -out "$work/identity.p12" -passout stdin <<<"$password"
security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$work/cert.pem"
valid || { echo 'Code signing identity verification failed' >&2; exit 1; }
echo "$name is ready"
