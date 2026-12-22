#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install.sh
expected=6EFFEB478A6559D75C7C4FE706C521790B9CFFDE
gpg() {
    printf 'pub:::::::::\nfpr:::::::::%s:\nsub:::::::::\nfpr:::::::::ignored-subkey:\n' "$expected"
    if [[ "${extra:-}" == yes ]]; then
        printf 'pub:::::::::\nfpr:::::::::OTHERKEY:\n'
    fi
}
verify_plex_key mock
extra=yes
if verify_plex_key mock; then echo "Accepted additional primary key"; exit 1; fi
extra=no
expected=WRONG
if verify_plex_key mock; then echo "Accepted wrong signing key"; exit 1; fi
echo "PASS: one exact primary signing key required"
