#!/usr/bin/env bash
# Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
# Licensed under Apache-2.0 with Runtime Library Exception.

# Check that foreign declarations match the C integer widths of 32-bit targets, then use the
# affected key functions on the host.
# Run with CANGJIE_HOME pointing to a Linux x86-64 Cangjie SDK; needs OpenSSL 3 and its headers.
set -euo pipefail
tests=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$tests/../../src/stdx" && pwd)
sdk=${CANGJIE_HOME:?Set CANGJIE_HOME to the SDK root}
target=linux_x86_64_cjnative
python3 "$tests/check_ffi_widths.py"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export TMPDIR=$work
export LD_LIBRARY_PATH="$sdk/runtime/lib/$target:$sdk/lib/$target:$sdk/tools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cjc=("$sdk/bin/cjc" --experimental --enable-local-mode --cfg local_mode_api=on)

libraries=()
for package in encoding.base64 encoding.hex crypto.common crypto.digest crypto.keys crypto.crypto; do
    "${cjc[@]}" --no-sub-pkg -p "$src/${package//.//}" --import-path . --output-type=staticlib -o "libstdx.$package.a"
    libraries=("-lstdx.$package" "${libraries[@]}")
done
for file in "$src"/dynamicLoader/opensslSymbols.c "$src"/crypto/{keys,x509}/native/*.c; do
    clang -c -fPIC -O1 -I"$src/dynamicLoader" -I"$src" "$file" -o "$(basename "$file" .c).o"
done
ar rcs libffi.a ./*.o
x509=()
for file in "$src"/crypto/x509/*.cj; do
    [[ $file == *_test.cj ]] || x509+=("$file")
done
"${cjc[@]}" "${x509[@]}" "$tests/keys.cj" --import-path . -L . "${libraries[@]}" -lffi -ldl -o keys
./keys
