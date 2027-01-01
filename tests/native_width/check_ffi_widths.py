#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
# Licensed under Apache-2.0 with Runtime Library Exception.
"""Compare integer widths in Cangjie foreign declarations with their C definitions.

Int64 matches long and size_t on 64-bit Linux only. On a 32-bit target it moves every later
argument, so such parameters must be IntNative or UIntNative. Widths here are those of a
32-bit target. Usage: check_ffi_widths.py [source directory]
"""
import re
import sys
from pathlib import Path

CANGJIE = {'Int8': 1, 'UInt8': 1, 'Byte': 1, 'Bool': 1, 'Int16': 2, 'UInt16': 2, 'Int32': 4, 'UInt32': 4,
           'IntNative': 4, 'UIntNative': 4, 'Int64': 8, 'UInt64': 8}
C = {'char': 1, 'bool': 1, '_Bool': 1, 'int8_t': 1, 'uint8_t': 1, 'short': 2, 'int16_t': 2, 'uint16_t': 2,
     'int': 4, 'int32_t': 4, 'uint32_t': 4, 'long': 4, 'size_t': 4, 'ssize_t': 4, 'intptr_t': 4,
     'uintptr_t': 4, 'long long': 8, 'int64_t': 8, 'uint64_t': 8}


def split(text):
    parts, depth, start = [], 0, 0
    for i, char in enumerate(text):
        if char in '(<':
            depth += 1
        elif char in ')>' and text[i - 1:i + 1] != '->':
            depth -= 1
        elif char == ',' and depth == 0:
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return [' '.join(part.split()) for part in parts if part.strip()]


def cangjie_type(param):
    kind = param.split(':', 1)[1].strip()
    pointee = re.fullmatch(r'CPointer<(\w+)>', kind)
    # Opaque OpenSSL objects are declared CPointer<UInt64>; c_type() ignores their C types.
    return ('*', CANGJIE.get(pointee[1])) if pointee else ('', CANGJIE.get(kind))


def c_type(param):
    if '(' in param or '[' in param:
        return ('', None)
    stars = param.count('*')
    words = [w for w in re.findall(r'\w+', param) if w not in ('const', 'unsigned', 'signed', 'struct')]
    if not words:
        return ('*' if stars else '', C['int'] if 'unsigned' in param and not stars else None)
    name = 'long long' if words[:2] == ['long', 'long'] else words[0]
    if 'unsigned' in param and name not in C:
        name = 'int'
    return ('*' if stars == 1 else '**' if stars else '', C.get(name))


def c_functions(root):
    found = {}
    for path in sorted(root.rglob('*.c')):
        text = re.sub(r'/\*.*?\*/|//[^\n]*', '', path.read_text(errors='replace'), flags=re.S)
        for match in re.finditer(r'\b(\w+)\s*\(((?:[^(){};]|\([^(){};]*\))*)\)\s*\{', text):
            found.setdefault(match[1], []).append(split(match[2]))
    macros = (root / 'dynamicLoader/declareFunction.inc').read_text()
    for match in re.finditer(r'^DECLAREFUNCTION\d*\(((?:[^()]|\([^()]*\))*)\)', macros, re.M):
        name, _, *params = split(match[1])
        found.setdefault('DYN_' + name, []).append(params + ['DynMsg*'])
    return found


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / 'src/stdx'
    functions = c_functions(root)
    checked, errors = 0, []
    for path in sorted(root.rglob('*.cj')):
        if path.name.endswith('_test.cj'):
            continue
        text = re.sub(r'/\*.*?\*/|//[^\n]*', '', path.read_text(errors='replace'), flags=re.S)
        for match in re.finditer(r'\bfunc\s+(\w+)\s*\(([^{}()]*)\)\s*:\s*[\w<>]+(?!\s*\{)', text):
            params = split(match[2])
            candidates = [c for c in functions.get(match[1], []) if len(c) == len(params)]
            if not candidates:
                continue
            checked += 1
            wrong = []
            for candidate in candidates:
                bad = [f'{ours} / C {theirs}' for ours, theirs in zip(params, candidate)
                       if (a := cangjie_type(ours))[0] == (b := c_type(theirs))[0]
                       and a[1] and b[1] and a[1] != b[1]]
                wrong.append(bad)
            if all(wrong):
                errors += [f'{path.relative_to(root)}: {match[1]}: {item}' for item in wrong[0]]
    print('\n'.join(errors + [f'{checked} foreign functions checked, {len(errors)} width mismatches']))
    return bool(errors) or checked < 100


if __name__ == '__main__':
    sys.exit(main())
