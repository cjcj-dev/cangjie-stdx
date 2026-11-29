#!/usr/bin/env bash
# Run against a configured Linux stdx native build: CC=clang bash "$0" BUILD_DIR
set -euo pipefail
src=$(cd "$(dirname "$0")/../.." && pwd)
lib=$(cd "${1:?expected a Linux stdx build directory}/lib" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export LD_LIBRARY_PATH="$lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
unset STDX_OPENSSL_CRYPTO_FILE STDX_OPENSSL_SSL_FILE

for mode in shared auto strong; do
    case $mode in
        shared) resolver=("$lib/libcangjie-dynamicLoader-opensslFFI.so");;
        auto) resolver=("$lib/libcangjie-dynamicLoader-opensslFFI.a");;
        strong) resolver=("$lib/libcangjie-dynamicLoader-opensslFFI-strong.a" -lssl -lcrypto);;
    esac
    "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -I"$src/src/stdx/dynamicLoader" \
        -I"$src/src/stdx/encoding/json/native" -I"$src/src/stdx/fuzz/native" \
        "$src/tests/backports/native_warnings.c" "$lib/libstdx.encoding.jsonFFI.a" \
        "$lib/libstdx.fuzzFFI.a" "${resolver[@]}" -L"$lib" -lboundscheck -ldl -pthread -o "$tmp/$mode"
    "$tmp/$mode"
    echo "$mode: resolved"
    if [[ $mode != strong ]]; then
        STDX_OPENSSL_CRYPTO_FILE="$tmp/no-crypto" STDX_OPENSSL_SSL_FILE="$tmp/no-ssl" "$tmp/$mode" missing
        echo "$mode: missing symbol reported"
    fi
done
