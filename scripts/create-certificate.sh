#!/bin/bash
# Makes a certificate for signing your own builds, and puts it in your login keychain.
#
# With it, macOS recognizes a new build as the same app and does not ask for the microphone
# again. It is worth nothing on other Macs, and no trust settings change. To remove it, delete
# "Audio Router Local Signing" in Keychain Access.
set -euo pipefail

name="Audio Router Local Signing"
if security find-certificate -c "$name" >/dev/null 2>&1; then
    echo "\"$name\" is already in your keychain."
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/config" <<END
[req]
distinguished_name = subject
x509_extensions = extensions
prompt = no
[subject]
CN = $name
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
END
# macOS's own openssl, because newer ones write files that the keychain cannot read.
ssl=/usr/bin/openssl
"$ssl" req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -config "$work/config" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
export P12_PASSWORD="$("$ssl" rand -hex 24)"
"$ssl" pkcs12 -export -inkey "$work/key.pem" -in "$work/certificate.pem" -name "$name" \
    -passout env:P12_PASSWORD -out "$work/identity.p12"
# Only codesign may use the key, and nobody can copy it out of the keychain.
security import "$work/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P "$P12_PASSWORD" -T /usr/bin/codesign -x
echo "Made \"$name\". macOS asks for your password the first time it signs: choose Always Allow."
