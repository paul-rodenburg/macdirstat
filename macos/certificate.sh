#!/bin/bash
# Creates the free certificate that signs the releases. Run this once.
# macOS remembers Full Disk Access for the certificate, so users keep it when they update.
set -euo pipefail
cd "$(dirname "$0")"

backup="${1:-}"
[[ $# -eq 1 && "$backup" == *.p12 ]] || { echo "Usage: $0 BACKUP.p12   (a new file outside the repository)"; exit 2; }
[[ ! -e "$backup" ]] || { echo "$backup already exists." >&2; exit 1; }
folder="$(cd "$(dirname "$backup")" && pwd -P)"
[[ "$folder/" != "$(cd .. && pwd -P)/"* ]] || { echo "Keep the backup outside the repository." >&2; exit 1; }
[[ ! -e certificate.sha1 ]] || { echo "There already is a certificate: $(cat certificate.sha1). With another one, every user has to give access again." >&2; exit 1; }

# The backup holds the private key, so it gets a password.
password="${CERTIFICATE_PASSWORD:-}"
if [[ -z "$password" ]]; then
    read -r -s -p "Choose a password for the backup: " password; echo
    read -r -s -p "Type it again: " again; echo
    [[ "$password" == "$again" ]] || { echo "The passwords are different." >&2; exit 1; }
fi
[[ ${#password} -ge 8 ]] || { echo "Use at least 8 characters." >&2; exit 1; }

umask 077
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/config" <<'CONFIG'
[req]
distinguished_name = name
x509_extensions = extensions
prompt = no
[name]
CN = MacDirStat Signing
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 10950 -config "$tmp/config" -keyout "$tmp/key" -out "$tmp/certificate" 2>/dev/null
PASSWORD="$password" /usr/bin/openssl pkcs12 -export -inkey "$tmp/key" -in "$tmp/certificate" -name "MacDirStat Signing" -out "$tmp/backup.p12" -passout env:PASSWORD
sha1="$(/usr/bin/openssl x509 -in "$tmp/certificate" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
[[ "$sha1" =~ ^[0-9A-F]{40}$ ]] || { echo "Could not create the certificate." >&2; exit 1; }

# Only codesign may use the key.
keychain=()
if [[ -n "${MACOS_SIGN_KEYCHAIN:-}" ]]; then keychain=(-k "$MACOS_SIGN_KEYCHAIN"); fi
security import "$tmp/key" ${keychain[@]+"${keychain[@]}"} -T /usr/bin/codesign >/dev/null
security import "$tmp/certificate" ${keychain[@]+"${keychain[@]}"} >/dev/null
mv -n "$tmp/backup.p12" "$backup"
printf '%s\n' "$sha1" > certificate.sha1
chmod 644 certificate.sha1
echo "Created the certificate $sha1."
echo "Keep $backup and its password safe, and commit macos/certificate.sha1. That file holds no secret."
