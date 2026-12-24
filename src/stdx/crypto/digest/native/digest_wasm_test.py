#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Compares digest_wasm.c with hashlib, hmac and the openssl command.

Usage: digest_wasm_test.py COMMAND...
COMMAND runs digest_wasm_test, for example "./digest_wasm_test" or
"wasmtime digest_wasm_test.wasm".
"""

import hashlib
import hmac
import subprocess
import sys


def pattern(size, seed):
    return bytes((i * 167 + (i >> 8) + seed) & 0xFF for i in range(size))


def openssl(algorithm, key, message):
    command = ["openssl", "dgst", "-" + algorithm]
    if key is not None:
        command += ["-mac", "HMAC", "-macopt", "hexkey:" + key.hex()]
    output = subprocess.run(command, input=message, stdout=subprocess.PIPE, check=True).stdout
    return output.decode().split()[-1]


def main():
    result = subprocess.run(sys.argv[1:] + ["matrix"], stdout=subprocess.PIPE, check=True)
    all_messages = pattern(1048577, 13)
    all_keys = pattern(200, 91)
    from_openssl = {}
    compared = {}
    for line in result.stdout.decode().splitlines():
        kind, name, key_size, size, actual = line.split()
        algorithm = name.lower()
        message = all_messages[:int(size)]
        key = None if kind == "digest" else all_keys[:int(key_size)]
        if key is None:
            expected = hashlib.new(algorithm, message).hexdigest()
        else:
            expected = hmac.new(key, message, algorithm).hexdigest()
        if actual != expected:
            sys.exit(f"FAIL {line}\nhashlib: {expected}")
        # The openssl command does not accept an empty key.
        if key != b"":
            case = (algorithm, key, len(message))
            if case not in from_openssl:
                from_openssl[case] = openssl(algorithm, key, message)
            if actual != from_openssl[case]:
                sys.exit(f"FAIL {line}\nopenssl: {from_openssl[case]}")
        compared[kind, name] = compared.get((kind, name), 0) + 1
    if len(compared) != 14:
        sys.exit(f"FAIL only compared {sorted(compared)}")
    print(f"{sum(compared.values())} digests match hashlib, {len(from_openssl)} distinct ones checked with openssl")


if __name__ == "__main__":
    main()
