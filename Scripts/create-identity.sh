#!/bin/bash
set -euo pipefail
umask 077
out=${1:-mac-remote.p12}
if [[ -e "$out" || -L "$out" ]]; then echo "File exists. Choose a new filename." >&2; exit 1; fi
dir=$(mktemp -d)
trap 'rm -f "$dir/key" "$dir/cert" "$dir/identity"; rmdir "$dir"' EXIT
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 365 -subj "/CN=Mac Remote/" \
    -keyout "$dir/key" -out "$dir/cert"
echo "Choose a nonempty export password for the host identity."
/usr/bin/openssl pkcs12 -export -inkey "$dir/key" -in "$dir/cert" -out "$dir/identity"
cp -n "$dir/identity" "$out"
/usr/bin/openssl x509 -in "$dir/cert" -noout -fingerprint -sha256
