#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Check stdx CHIR Attribute against the compiler SDK.

The compiler installs schema/chir-attributes.txt into CANGJIE_HOME. It lists one
attribute name per line in bit order, starting at bit 0. Blank lines and # comments
are ignored. SDKs without that file are checked against the Attribute enum in
include/cangjie/CHIR/IR/AttributeInfo.h. The stdx side is the attribute.cj next to
this test.
Enum names are compared after folding both spellings to lowercase without
underscores, so STATIC and Static both become static. ATTR_TO_STRING is not used.
"""

import os
import re
import sys
from pathlib import Path

STDX_ATTRIBUTE = Path(__file__).resolve().parent.parent / "attribute.cj"


def fail(message):
    print("check_chir_attributes: " + message, file=sys.stderr)
    return 1


def schema_attributes(text):
    names = []
    for number, line in enumerate(text.splitlines(), 1):
        name = line.split("#", 1)[0].strip()
        if not name:
            continue
        if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", name):
            raise SystemExit(fail("chir-attributes.txt line %d is not an attribute name: %r" % (number, name)))
        names.append(name)
    if not names:
        raise SystemExit(fail("chir-attributes.txt lists no attributes"))
    return names


def read_compiler_attributes():
    home = os.environ.get("CANGJIE_HOME", "")
    if not home:
        raise SystemExit(fail("CANGJIE_HOME is not set; cannot read the compiler SDK attributes."))
    schema = Path(home) / "schema" / "chir-attributes.txt"
    if schema.exists():
        return schema_attributes(schema.read_text(encoding="utf-8"))
    header = Path(home) / "include" / "cangjie" / "CHIR" / "IR" / "AttributeInfo.h"
    if not header.is_file():
        raise SystemExit(fail(
            "compiler SDK attributes not found: neither %s nor %s exists. "
            "Install the compiler SDK that matches this stdx." % (schema, header)))
    return header_attributes(header.read_text(encoding="utf-8"))


def normalize(name):
    return name.replace("_", "").lower()


def header_attributes(header_text):
    body = header_text.split("enum class Attribute {", 1)[1].split("ATTR_END", 1)[0]
    names = []
    for line in body.splitlines():
        line = line.split("//", 1)[0].split("/*", 1)[0]
        match = re.match(r"\s*([A-Z][A-Z0-9_]*)\s*,", line)
        if match:
            names.append(match.group(1))
    return names


def stdx_attributes(text):
    enum_body = text.split("enum Attribute", 1)[1].split("func toString", 1)[0]
    order = []
    for line in enum_body.splitlines():
        code = line.split("//", 1)[0]
        match = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*\|", code)
        if match:
            order.append(match.group(1))
        elif re.match(r"\s*AttrEnd\b", code):
            order.append("AttrEnd")
    order = [name for name in order if name not in ("AttrBegin", "AttrEnd")]

    bit_body = text.split("func toUInt64", 1)[1].split("struct AttributeInfo", 1)[0]
    bits = {}
    for line in bit_body.splitlines():
        match = re.search(r"case\s+([A-Za-z0-9_]+)\s*=>\s*(-?\d+)", line)
        if match and match.group(1) not in ("AttrBegin", "AttrEnd"):
            bits[match.group(1)] = int(match.group(2))

    next_body = text.split("func getNextAttribute", 1)[1].split("func toUInt64", 1)[0]
    nxt = {}
    for line in next_body.splitlines():
        match = re.search(r"case\s+([A-Za-z0-9_]+)\s*=>\s*([A-Za-z0-9_]+)", line)
        if match and match.group(1) not in ("AttrBegin", "AttrEnd"):
            nxt[match.group(1)] = match.group(2)
    return order, bits, nxt


def main():
    if not STDX_ATTRIBUTE.is_file():
        return fail("stdx attribute source missing next to this script: %s" % STDX_ATTRIBUTE)
    compiler = read_compiler_attributes()
    order, bits, nxt = stdx_attributes(STDX_ATTRIBUTE.read_text(encoding="utf-8"))
    limit = min(len(order), len(compiler))
    for index in range(limit):
        stdx_name = order[index]
        compiler_name = compiler[index]
        if normalize(stdx_name) != normalize(compiler_name):
            return fail(
                "attribute %d compiler %s (%r) != stdx %s (%r)"
                % (index, compiler_name, normalize(compiler_name), stdx_name, normalize(stdx_name)))
        if bits.get(stdx_name) != index:
            return fail("attribute %s bit is %s, compiler SDK ordinal is %d" % (stdx_name, bits.get(stdx_name), index))
        expected_next = order[index + 1] if index + 1 < len(order) else "AttrEnd"
        if nxt.get(stdx_name) != expected_next:
            return fail("attribute %s next is %s, expected %s" % (stdx_name, nxt.get(stdx_name), expected_next))
    if len(order) != len(compiler):
        return fail("attribute count differs: stdx %d, compiler SDK %d" % (len(order), len(compiler)))
    print("check_chir_attributes: %d attributes match the compiler SDK" % len(compiler))
    return 0


if __name__ == "__main__":
    sys.exit(main())
