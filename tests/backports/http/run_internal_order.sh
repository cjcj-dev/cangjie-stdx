#!/usr/bin/env bash
# Build a private white-box copy; the installed public package is untouched.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd)
dyn=${1:?path to installed dynamic stdx packages}
out=${2:?path to write the internal consumer ELF}
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
for source in "$repo"/src/stdx/net/http/*.cj "$repo"/tests/backports/http/internal_order.cj; do
    # Expose the handshake mutex and registrations only in this private test copy.
    sed -e 's/^    private let connectLock =/    let connectLock =/' -e 's/^    private let inFlightConnects =/    let inFlightConnects =/' -e 's/^package stdx\.net\.http$/package http_order_test/' "$source" > "$temp/${source##*/}"
done
cjc -p "$temp" --import-path "$dyn" -L "$dyn" \
    -lstdx.net.tls -lstdx.net.tls.common -lstdx.crypto.x509 -lstdx.crypto.keys \
    -lstdx.crypto.common -lstdx.crypto.kit -lstdx.encoding.url -lstdx.encoding.base64 \
    -lstdx.log -lstdx.logger -lcangjie-dynamicLoader-opensslFFI "--link-options=-rpath=$dyn" -o "$out"
