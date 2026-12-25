#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Append WASI 0.3 HTTP (`wasi:http/{types,client}@0.3.0`) bindings to a wasm32-wasip3 component.

`cjc --target=wasm32-wasip3` builds components via `wasm-tools 1.217` + `WasmP3Component.cj`,
which wires `cjcj:wasip3/async`, `wasi:clocks/monotonic-clock@0.3.0` and `wasi:cli/run@0.3.0`.
When a guest links `libstdx.net.http.a`, `http_trampolines.s` exports `cjw_wasip3_http_table`
(`33 funcref`) from the main core module. This tool appends the `wasi:http/types@0.3.0` and
`wasi:http/client@0.3.0` imports, lowers their functions and futures against the main module's
`memory` and `cabi_realloc`, and instantiates a fixup module filling `cjw_wasip3_http_table`.
"""

from __future__ import annotations
import argparse
import os
from pathlib import Path
import tempfile

CORE_HEADER = b"\x00asm\x01\x00\x00\x00"
COMPONENT_HEADER = b"\x00asm\x0d\x00\x01\x00"
HTTP_TABLE_EXPORT = "cjw_wasip3_http_table"
HTTP_TYPES_INTERFACE = "wasi:http/types@0.3.0"
HTTP_CLIENT_INTERFACE = "wasi:http/client@0.3.0"

# Component index spaces (matching WasmP3Component.cj).
CORE_FUNC = 0
CORE_TABLE = 1
CORE_MEMORY = 2
CORE_GLOBAL = 3
CORE_TYPE = 4
CORE_MODULE = 5
CORE_INSTANCE = 6
COMP_FUNC = 7
COMP_VALUE = 8
COMP_TYPE = 9
COMP_COMPONENT = 10
COMP_INSTANCE = 11

# Primitive component valtypes (single-byte s33 codes).
PRIM_BOOL = 0x7F
PRIM_U8 = 0x7D
PRIM_U16 = 0x7B
PRIM_U32 = 0x79
PRIM_U64 = 0x77
PRIM_STRING = 0x73

# Core signatures of slots 0..32 in cjw_wasip3_http_table ('i' = i32, 'l' = i64).
HTTP_SLOT_SIGNATURES: tuple[tuple[str, str], ...] = (
    ("i", ""),        # 0:  [resource-drop]fields
    ("i", ""),        # 1:  [resource-drop]request
    ("i", ""),        # 2:  [resource-drop]request-options
    ("i", ""),        # 3:  [resource-drop]response
    ("iii", ""),      # 4:  [static]fields.from-list
    ("ii", ""),       # 5:  [method]fields.copy-all
    ("iiiiiii", ""),  # 6:  [static]request.new
    ("iiii", "i"),    # 7:  [method]request.set-method
    ("iiii", "i"),    # 8:  [method]request.set-path-with-query
    ("iiiii", "i"),   # 9:  [method]request.set-scheme
    ("iiii", "i"),    # 10: [method]request.set-authority
    ("", "i"),        # 11: [constructor]request-options
    ("iili", ""),     # 12: [method]request-options.set-connect-timeout
    ("iili", ""),     # 13: [method]request-options.set-first-byte-timeout
    ("iili", ""),     # 14: [method]request-options.set-between-bytes-timeout
    ("i", "i"),       # 15: [method]response.get-status-code
    ("i", "i"),       # 16: [method]response.get-headers
    ("iii", ""),      # 17: [static]response.consume-body
    ("ii", "i"),      # 18: wasi:http/client@0.3.0#send (async)
    ("", "l"),        # 19: future<trailers>.new
    ("ii", "i"),      # 20: future<trailers>.read (async)
    ("ii", "i"),      # 21: future<trailers>.write (async)
    ("i", "i"),       # 22: future<trailers>.cancel-read
    ("i", "i"),       # 23: future<trailers>.cancel-write
    ("i", ""),        # 24: future<trailers>.drop-readable
    ("i", ""),        # 25: future<trailers>.drop-writable
    ("", "l"),        # 26: future<io-result>.new
    ("ii", "i"),      # 27: future<io-result>.read (async)
    ("ii", "i"),      # 28: future<io-result>.write (async)
    ("i", "i"),       # 29: future<io-result>.cancel-read
    ("i", "i"),       # 30: future<io-result>.cancel-write
    ("i", ""),        # 31: future<io-result>.drop-readable
    ("i", ""),        # 32: future<io-result>.drop-writable
)


class WasmComponentError(ValueError):
    """Raised when the input binary is malformed or incompatible."""


def uleb(value: int) -> bytes:
    if value < 0:
        raise WasmComponentError(f"negative unsigned LEB128: {value}")
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def sleb33(type_idx: int) -> bytes:
    """Non-negative s33 component type index (keeps bit 6 clear on final byte)."""
    if type_idx < 0:
        raise WasmComponentError(f"negative type index: {type_idx}")
    out = bytearray()
    while type_idx >= 0x40:
        out.append((type_idx & 0x7F) | 0x80)
        type_idx >>= 7
    out.append(type_idx)
    return bytes(out)


def valtype(spec: tuple[str, int]) -> bytes:
    kind, code = spec
    if kind == "prim":
        return bytes([code])
    return sleb33(code)


def prim(code: int) -> tuple[str, int]:
    return ("prim", code)


def idx(type_idx: int) -> tuple[str, int]:
    return ("idx", type_idx)


def encode_name(text: str) -> bytes:
    raw = text.encode("utf-8")
    return uleb(len(raw)) + raw


def encode_extern_name(text: str) -> bytes:
    return b"\x00" + encode_name(text)


def encode_section(section_id: int, payload: bytes) -> bytes:
    return bytes([section_id]) + uleb(len(payload)) + payload


def encode_vec(items: list[bytes]) -> bytes:
    return uleb(len(items)) + b"".join(items)


class Reader:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.pos = 0

    def at_end(self) -> bool:
        return self.pos >= len(self.data)

    def byte(self) -> int:
        if self.pos >= len(self.data):
            raise WasmComponentError("truncated WebAssembly binary")
        b = self.data[self.pos]
        self.pos += 1
        return b

    def u32(self) -> int:
        result = 0
        for shift in range(0, 35, 7):
            b = self.byte()
            if shift == 28 and b > 0x0F:
                break
            result |= (b & 0x7F) << shift
            if b < 0x80:
                return result
        raise WasmComponentError("invalid LEB128 integer")

    def take(self, size: int) -> bytes:
        if size > len(self.data) - self.pos:
            raise WasmComponentError("truncated WebAssembly binary")
        chunk = self.data[self.pos : self.pos + size]
        self.pos += size
        return chunk

    def name(self) -> str:
        return self.take(self.u32()).decode("utf-8")


def parse_core_exports(module_bytes: bytes) -> dict[str, tuple[int, int]]:
    if len(module_bytes) < 8 or module_bytes[:8] != CORE_HEADER:
        raise WasmComponentError("not a core WebAssembly module")
    r = Reader(module_bytes)
    r.pos = 8
    exports: dict[str, tuple[int, int]] = {}
    while not r.at_end():
        sec_id = r.byte()
        body = Reader(r.take(r.u32()))
        if sec_id == 7:
            for _ in range(body.u32()):
                name = body.name()
                kind = body.byte()
                index = body.u32()
                exports[name] = (kind, index)
    return exports


def core_valtype_code(ch: str) -> int:
    if ch == "i":
        return 0x7F
    if ch == "l":
        return 0x7E
    raise WasmComponentError(f"unsupported core valtype '{ch}'")


def build_http_fixup_module() -> bytes:
    """Core module importing cjw_wasip3_http_table + f0..f32 and filling slots 0..32."""
    count = len(HTTP_SLOT_SIGNATURES)
    types: list[bytes] = []
    imports: list[bytes] = [
        encode_name("") + encode_name(HTTP_TABLE_EXPORT) + bytes([0x01, 0x70, 0x00]) + uleb(count)
    ]
    elements: list[bytes] = []
    for slot, (params, results) in enumerate(HTTP_SLOT_SIGNATURES):
        ft = bytearray([0x60])
        ft += uleb(len(params)) + bytes(core_valtype_code(c) for c in params)
        ft += uleb(len(results)) + bytes(core_valtype_code(c) for c in results)
        types.append(bytes(ft))
        imports.append(encode_name("") + encode_name(f"f{slot}") + b"\x00" + uleb(slot))
        # Active element segment on table 0 at offset i32.const <slot> with 1 function index <slot>.
        elements.append(b"\x00\x41" + sleb33(slot) + b"\x0b" + uleb(1) + uleb(slot))
    return (
        CORE_HEADER
        + encode_section(1, encode_vec(types))
        + encode_section(2, encode_vec(imports))
        + encode_section(9, encode_vec(elements))
    )


class InstanceTypeBuilder:
    """Builds a Component Model instance type (0x42) tracking its local type space."""

    def __init__(self) -> None:
        self.decls: list[bytes] = []
        self.type_count = 0

    def _new_type(self) -> int:
        t = self.type_count
        self.type_count += 1
        return t

    def def_type(self, body: bytes) -> int:
        self.decls.append(b"\x01" + body)
        return self._new_type()

    def alias_outer_type(self, outer_idx: int) -> int:
        self.decls.append(b"\x02\x03\x02" + uleb(1) + uleb(outer_idx))
        return self._new_type()

    def export_resource(self, name: str) -> int:
        self.decls.append(b"\x04" + encode_extern_name(name) + b"\x03\x01")
        return self._new_type()

    def export_type_eq(self, name: str, target_idx: int) -> int:
        self.decls.append(b"\x04" + encode_extern_name(name) + b"\x03\x00" + uleb(target_idx))
        return self._new_type()

    def export_func(self, name: str, func_type_idx: int) -> None:
        self.decls.append(b"\x04" + encode_extern_name(name) + b"\x01" + uleb(func_type_idx))

    def finish(self) -> bytes:
        return b"\x42" + encode_vec(self.decls)


def t_own(res_idx: int) -> bytes:
    return b"\x69" + uleb(res_idx)


def t_borrow(res_idx: int) -> bytes:
    return b"\x68" + uleb(res_idx)


def t_option(vt: tuple[str, int]) -> bytes:
    return b"\x6b" + valtype(vt)


def t_list(vt: tuple[str, int]) -> bytes:
    return b"\x70" + valtype(vt)


def t_tuple(vts: list[tuple[str, int]]) -> bytes:
    return b"\x6f" + encode_vec([valtype(v) for v in vts])


def t_record(fields: list[tuple[str, tuple[str, int]]]) -> bytes:
    return b"\x72" + encode_vec([encode_name(k) + valtype(v) for k, v in fields])


def t_variant(cases: list[tuple[str, tuple[str, int] | None]]) -> bytes:
    encoded: list[bytes] = []
    for label, payload in cases:
        if payload is None:
            encoded.append(encode_name(label) + b"\x00\x00")
        else:
            encoded.append(encode_name(label) + b"\x01" + valtype(payload) + b"\x00")
    return b"\x71" + encode_vec(encoded)


def t_result(ok: tuple[str, int] | None, err: tuple[str, int] | None) -> bytes:
    out = bytearray([0x6A])
    out += b"\x00" if ok is None else (b"\x01" + valtype(ok))
    out += b"\x00" if err is None else (b"\x01" + valtype(err))
    return bytes(out)


def t_stream(vt: tuple[str, int]) -> bytes:
    return b"\x66\x01" + valtype(vt)


def t_future(vt: tuple[str, int]) -> bytes:
    return b"\x65\x01" + valtype(vt)


def t_func(
    params: list[tuple[str, tuple[str, int]]],
    result: tuple[str, int] | None,
    *,
    is_async: bool = False,
) -> bytes:
    out = bytearray([0x43 if is_async else 0x40])
    out += encode_vec([encode_name(label) + valtype(vt) for label, vt in params])
    if result is None:
        out += b"\x01\x00"
    else:
        out += b"\x00" + valtype(result)
    return bytes(out)


def build_wasi_http_types_instance_type() -> bytes:
    b = InstanceTypeBuilder()
    fields_res = b.export_resource("fields")
    request_res = b.export_resource("request")
    ro_res = b.export_resource("request-options")
    response_res = b.export_resource("response")

    method_v = b.def_type(
        t_variant(
            [
                ("get", None),
                ("head", None),
                ("post", None),
                ("put", None),
                ("delete", None),
                ("connect", None),
                ("options", None),
                ("trace", None),
                ("patch", None),
                ("other", prim(PRIM_STRING)),
            ]
        )
    )
    method_t = b.export_type_eq("method", method_v)

    scheme_v = b.def_type(
        t_variant([("HTTP", None), ("HTTPS", None), ("other", prim(PRIM_STRING))])
    )
    scheme_t = b.export_type_eq("scheme", scheme_v)

    opt_str = b.def_type(t_option(prim(PRIM_STRING)))
    opt_u8 = b.def_type(t_option(prim(PRIM_U8)))
    opt_u16 = b.def_type(t_option(prim(PRIM_U16)))
    opt_u32 = b.def_type(t_option(prim(PRIM_U32)))
    opt_u64 = b.def_type(t_option(prim(PRIM_U64)))

    dns_v = b.def_type(t_record([("rcode", idx(opt_str)), ("info-code", idx(opt_u16))]))
    dns_t = b.export_type_eq("DNS-error-payload", dns_v)

    tls_v = b.def_type(t_record([("alert-id", idx(opt_u8)), ("alert-message", idx(opt_str))]))
    tls_t = b.export_type_eq("TLS-alert-received-payload", tls_v)

    fs_v = b.def_type(t_record([("field-name", idx(opt_str)), ("field-size", idx(opt_u32))]))
    fs_t = b.export_type_eq("field-size-payload", fs_v)
    opt_fs = b.def_type(t_option(idx(fs_t)))

    err_v = b.def_type(
        t_variant(
            [
                ("DNS-timeout", None),
                ("DNS-error", idx(dns_t)),
                ("destination-not-found", None),
                ("destination-unavailable", None),
                ("destination-IP-prohibited", None),
                ("destination-IP-unroutable", None),
                ("connection-refused", None),
                ("connection-terminated", None),
                ("connection-timeout", None),
                ("connection-read-timeout", None),
                ("connection-write-timeout", None),
                ("connection-limit-reached", None),
                ("TLS-protocol-error", None),
                ("TLS-certificate-error", None),
                ("TLS-alert-received", idx(tls_t)),
                ("HTTP-request-denied", None),
                ("HTTP-request-length-required", None),
                ("HTTP-request-body-size", idx(opt_u64)),
                ("HTTP-request-method-invalid", None),
                ("HTTP-request-URI-invalid", None),
                ("HTTP-request-URI-too-long", None),
                ("HTTP-request-header-section-size", idx(opt_u32)),
                ("HTTP-request-header-size", idx(opt_fs)),
                ("HTTP-request-trailer-section-size", idx(opt_u32)),
                ("HTTP-request-trailer-size", idx(fs_t)),
                ("HTTP-response-incomplete", None),
                ("HTTP-response-header-section-size", idx(opt_u32)),
                ("HTTP-response-header-size", idx(fs_t)),
                ("HTTP-response-body-size", idx(opt_u64)),
                ("HTTP-response-trailer-section-size", idx(opt_u32)),
                ("HTTP-response-trailer-size", idx(fs_t)),
                ("HTTP-response-transfer-coding", idx(opt_str)),
                ("HTTP-response-content-coding", idx(opt_str)),
                ("HTTP-response-timeout", None),
                ("HTTP-upgrade-failed", None),
                ("HTTP-protocol-error", None),
                ("loop-detected", None),
                ("configuration-error", None),
                ("internal-error", idx(opt_str)),
            ]
        )
    )
    err_t = b.export_type_eq("error-code", err_v)

    hdr_err_v = b.def_type(
        t_variant(
            [
                ("invalid-syntax", None),
                ("forbidden", None),
                ("immutable", None),
                ("size-exceeded", None),
                ("other", idx(opt_str)),
            ]
        )
    )
    hdr_err_t = b.export_type_eq("header-error", hdr_err_v)

    ro_err_v = b.def_type(
        t_variant([("not-supported", None), ("immutable", None), ("other", idx(opt_str))])
    )
    ro_err_t = b.export_type_eq("request-options-error", ro_err_v)

    own_fields = b.def_type(t_own(fields_res))
    borrow_fields = b.def_type(t_borrow(fields_res))
    own_req = b.def_type(t_own(request_res))
    borrow_req = b.def_type(t_borrow(request_res))
    own_ro = b.def_type(t_own(ro_res))
    borrow_ro = b.def_type(t_borrow(ro_res))
    own_resp = b.def_type(t_own(response_res))
    borrow_resp = b.def_type(t_borrow(response_res))

    list_u8 = b.def_type(t_list(prim(PRIM_U8)))
    field_pair = b.def_type(t_tuple([prim(PRIM_STRING), idx(list_u8)]))
    field_list = b.def_type(t_list(idx(field_pair)))

    body_stream = b.def_type(t_stream(prim(PRIM_U8)))
    opt_body_stream = b.def_type(t_option(idx(body_stream)))
    opt_own_fields = b.def_type(t_option(idx(own_fields)))
    trailers_res = b.def_type(t_result(idx(opt_own_fields), idx(err_t)))
    trailers_fut = b.def_type(t_future(idx(trailers_res)))
    io_res = b.def_type(t_result(None, idx(err_t)))
    io_fut = b.def_type(t_future(idx(io_res)))
    opt_own_ro = b.def_type(t_option(idx(own_ro)))

    res_fields_hdr_err = b.def_type(t_result(idx(own_fields), idx(hdr_err_t)))
    req_new_tuple = b.def_type(t_tuple([idx(own_req), idx(io_fut)]))
    unit_res = b.def_type(t_result(None, None))
    opt_scheme = b.def_type(t_option(idx(scheme_t)))
    ro_set_res = b.def_type(t_result(None, idx(ro_err_t)))
    consume_tuple = b.def_type(t_tuple([idx(body_stream), idx(trailers_fut)]))

    b.export_func(
        "[static]fields.from-list",
        b.def_type(t_func([("entries", idx(field_list))], idx(res_fields_hdr_err))),
    )
    b.export_func(
        "[method]fields.copy-all",
        b.def_type(t_func([("self", idx(borrow_fields))], idx(field_list))),
    )
    b.export_func(
        "[static]request.new",
        b.def_type(
            t_func(
                [
                    ("headers", idx(own_fields)),
                    ("contents", idx(opt_body_stream)),
                    ("trailers", idx(trailers_fut)),
                    ("options", idx(opt_own_ro)),
                ],
                idx(req_new_tuple),
            )
        ),
    )
    b.export_func(
        "[method]request.set-method",
        b.def_type(t_func([("self", idx(borrow_req)), ("method", idx(method_t))], idx(unit_res))),
    )
    b.export_func(
        "[method]request.set-path-with-query",
        b.def_type(
            t_func([("self", idx(borrow_req)), ("path-with-query", idx(opt_str))], idx(unit_res))
        ),
    )
    b.export_func(
        "[method]request.set-scheme",
        b.def_type(t_func([("self", idx(borrow_req)), ("scheme", idx(opt_scheme))], idx(unit_res))),
    )
    b.export_func(
        "[method]request.set-authority",
        b.def_type(t_func([("self", idx(borrow_req)), ("authority", idx(opt_str))], idx(unit_res))),
    )
    b.export_func("[constructor]request-options", b.def_type(t_func([], idx(own_ro))))
    for method_name in (
        "[method]request-options.set-connect-timeout",
        "[method]request-options.set-first-byte-timeout",
        "[method]request-options.set-between-bytes-timeout",
    ):
        b.export_func(
            method_name,
            b.def_type(t_func([("self", idx(borrow_ro)), ("duration", idx(opt_u64))], idx(ro_set_res))),
        )
    b.export_func(
        "[method]response.get-status-code",
        b.def_type(t_func([("self", idx(borrow_resp))], prim(PRIM_U16))),
    )
    b.export_func(
        "[method]response.get-headers",
        b.def_type(t_func([("self", idx(borrow_resp))], idx(own_fields))),
    )
    b.export_func(
        "[static]response.consume-body",
        b.def_type(t_func([("this", idx(own_resp)), ("res", idx(io_fut))], idx(consume_tuple))),
    )
    return b.finish()


def build_wasi_http_client_instance_type(
    outer_req_type: int, outer_resp_type: int, outer_err_type: int
) -> bytes:
    b = InstanceTypeBuilder()
    r1 = b.alias_outer_type(outer_req_type)
    r2 = b.alias_outer_type(outer_resp_type)
    e1 = b.alias_outer_type(outer_err_type)
    req_t = b.export_type_eq("request", r1)
    resp_t = b.export_type_eq("response", r2)
    err_t = b.export_type_eq("error-code", e1)
    own_req = b.def_type(t_own(req_t))
    own_resp = b.def_type(t_own(resp_t))
    send_res = b.def_type(t_result(idx(own_resp), idx(err_t)))
    send_fn = b.def_type(t_func([("request", idx(own_req))], idx(send_res), is_async=True))
    b.export_func("send", send_fn)
    return b.finish()


class ComponentHttpWirer:
    """Scans an existing WASI 0.3 component and appends wasi:http/{types,client}@0.3.0."""

    def __init__(self, base: bytes) -> None:
        if len(base) < 8 or base[:8] != COMPONENT_HEADER:
            raise WasmComponentError("not a WebAssembly component")
        self.out = bytearray(base)
        self.counts = [0] * 12
        self.main_exports: dict[str, tuple[int, int]] = {}
        self.main_instance = -1
        self.imports: set[str] = set()
        self._scan(base)

    def _added(self, space: int, count: int = 1) -> int:
        first = self.counts[space]
        self.counts[space] = first + count
        return first

    def _load_index(self, r: Reader, space: int) -> int:
        i = r.u32()
        if i >= self.counts[space]:
            raise WasmComponentError(f"index {i} out of bounds for space {space}")
        return i

    def _load_sort(self, r: Reader) -> int:
        sort = r.byte()
        if sort != 0:
            if sort > 5:
                raise WasmComponentError(f"unsupported component sort {sort}")
            return COMP_FUNC + sort - 1
        core_sort = r.byte()
        mapping = {
            0x00: CORE_FUNC,
            0x01: CORE_TABLE,
            0x02: CORE_MEMORY,
            0x03: CORE_GLOBAL,
            0x10: CORE_TYPE,
            0x11: CORE_MODULE,
            0x12: CORE_INSTANCE,
        }
        if core_sort not in mapping:
            raise WasmComponentError(f"unsupported core sort {core_sort}")
        return mapping[core_sort]

    def _load_options(self, r: Reader) -> None:
        for _ in range(r.u32()):
            opt = r.byte()
            if opt in (0, 1, 2, 6):
                pass
            elif opt in (3, 4, 5, 7):
                r.u32()
            else:
                raise WasmComponentError(f"unsupported canonical option {opt}")

    def _load_extern_name(self, r: Reader) -> str:
        if r.byte() > 1:
            raise WasmComponentError("unsupported component extern name kind")
        return r.name()

    def _load_extern_desc(self, r: Reader, *, define: bool) -> None:
        space = self._load_sort(r)
        if space == COMP_VALUE:
            raise WasmComponentError("unsupported component value extern")
        if space != COMP_TYPE or r.byte() == 0:
            r.u32()
        if define:
            self._added(space)

    def _scan(self, base: bytes) -> None:
        r = Reader(base)
        r.pos = 8
        while not r.at_end():
            sec_id = r.byte()
            body = r.take(r.u32())
            items = Reader(body)
            if sec_id == 0:
                pass
            elif sec_id == 1:
                mod_idx = self._added(CORE_MODULE)
                if mod_idx == 0:
                    self.main_exports = parse_core_exports(body)
            elif sec_id == 2:
                for _ in range(items.u32()):
                    inst_idx = self._added(CORE_INSTANCE)
                    inlined = items.byte() != 0
                    if not inlined:
                        mod_idx = self._load_index(items, CORE_MODULE)
                        if mod_idx == 0:
                            self.main_instance = inst_idx
                    for _ in range(items.u32()):
                        items.name()
                        items.byte()
                        items.u32()
            elif sec_id == 3:
                self._added(CORE_TYPE, items.u32())
            elif sec_id == 4:
                self._added(COMP_COMPONENT)
            elif sec_id == 5:
                self._added(COMP_INSTANCE, items.u32())
            elif sec_id == 6:
                for _ in range(items.u32()):
                    self._added(self._load_sort(items))
                    outer = items.byte() == 2
                    items.u32()
                    if outer:
                        items.u32()
                    else:
                        items.name()
            elif sec_id == 7:
                self._added(COMP_TYPE, items.u32())
            elif sec_id == 8:
                for _ in range(items.u32()):
                    code = items.byte()
                    if code == 0:
                        items.take(1)
                        self._load_index(items, CORE_FUNC)
                        self._load_options(items)
                        self._load_index(items, COMP_TYPE)
                        self._added(COMP_FUNC)
                        continue
                    if code == 1:
                        items.take(1)
                        items.u32()
                        self._load_options(items)
                    elif code in (2, 3, 4, 0x0E, 0x13, 0x14, 0x15, 0x1A, 0x1B):
                        items.u32()
                    elif code in (5, 0x0D, 0x1E, 0x1F, 0x22, 0x23, 0x24, 0x25):
                        pass
                    elif code in (6, 0x0C):
                        items.take(1)
                    elif code == 9:
                        items.take(1)
                        items.u32()
                        self._load_options(items)
                    elif code in (0x0A, 0x0B, 0x11, 0x12, 0x18, 0x19, 0x20, 0x21):
                        items.u32()
                        items.u32()
                    elif code in (0x0F, 0x10, 0x16, 0x17):
                        items.u32()
                        self._load_options(items)
                    elif code in (0x1C, 0x1D):
                        self._load_options(items)
                    else:
                        raise WasmComponentError(f"unsupported canonical opcode {code}")
                    self._added(CORE_FUNC)
            elif sec_id == 10:
                for _ in range(items.u32()):
                    self.imports.add(self._load_extern_name(items))
                    self._load_extern_desc(items, define=True)
            elif sec_id == 11:
                for _ in range(items.u32()):
                    self._load_extern_name(items)
                    space = self._load_sort(items)
                    self._load_index(items, space)
                    if items.byte() != 0:
                        self._load_extern_desc(items, define=False)
                    self._added(space)
            else:
                raise WasmComponentError(f"unsupported component section {sec_id}")
            if sec_id in (2, 6, 8, 10, 11) and not items.at_end():
                raise WasmComponentError(f"trailing bytes in component section {sec_id}")
        if self.main_instance < 0:
            raise WasmComponentError("component does not instantiate core module 0")

    def _one(self, section_id: int, item: bytes) -> None:
        self.out += encode_section(section_id, uleb(1) + item)

    def _alias_core(self, instance: int, name: str, core_space: int) -> int:
        self._one(6, bytes([0x00, core_space, 0x01]) + uleb(instance) + encode_name(name))
        return self._added(core_space)

    def _alias_comp_export(self, instance: int, name: str, comp_sort: int, space: int) -> int:
        self._one(6, bytes([comp_sort, 0x00]) + uleb(instance) + encode_name(name))
        return self._added(space)

    def _def_type(self, body: bytes) -> int:
        self._one(7, body)
        return self._added(COMP_TYPE)

    def _import_instance(self, name: str, type_idx: int) -> int:
        self._one(10, encode_extern_name(name) + b"\x05" + uleb(type_idx))
        return self._added(COMP_INSTANCE)

    def _canon(self, body: bytes) -> int:
        self._one(8, body)
        return self._added(CORE_FUNC)

    def _lower_func(
        self,
        func_idx: int,
        *,
        is_async: bool = False,
        mem: int | None = None,
        realloc: int | None = None,
    ) -> int:
        opts: list[bytes] = []
        if is_async:
            opts.append(b"\x06")
        if mem is not None:
            opts.append(b"\x03" + uleb(mem))
        if realloc is not None:
            opts.append(b"\x04" + uleb(realloc))
        return self._canon(b"\x01\x00" + uleb(func_idx) + encode_vec(opts))

    def wire(self) -> bytes:
        # Idempotent if the component does not link stdx.net.http or is already wired.
        if HTTP_TABLE_EXPORT not in self.main_exports or HTTP_CLIENT_INTERFACE in self.imports:
            return bytes(self.out)
        if self.main_exports.get(HTTP_TABLE_EXPORT, (-1, 0))[0] != 1:
            raise WasmComponentError(f"core export '{HTTP_TABLE_EXPORT}' is not a table")
        if self.main_exports.get("memory", (-1, 0))[0] != 2:
            raise WasmComponentError("core module 0 does not export 'memory'")
        if self.main_exports.get("cabi_realloc", (-1, 0))[0] != 0:
            raise WasmComponentError("core module 0 does not export 'cabi_realloc'")

        mem = self._alias_core(self.main_instance, "memory", CORE_MEMORY)
        realloc = self._alias_core(self.main_instance, "cabi_realloc", CORE_FUNC)
        table = self._alias_core(self.main_instance, HTTP_TABLE_EXPORT, CORE_TABLE)

        types_inst_type = self._def_type(build_wasi_http_types_instance_type())
        types_inst = self._import_instance(HTTP_TYPES_INTERFACE, types_inst_type)

        fields_type = self._alias_comp_export(types_inst, "fields", 0x03, COMP_TYPE)
        req_type = self._alias_comp_export(types_inst, "request", 0x03, COMP_TYPE)
        ro_type = self._alias_comp_export(types_inst, "request-options", 0x03, COMP_TYPE)
        resp_type = self._alias_comp_export(types_inst, "response", 0x03, COMP_TYPE)
        err_type = self._alias_comp_export(types_inst, "error-code", 0x03, COMP_TYPE)

        fn_fields_from_list = self._alias_comp_export(types_inst, "[static]fields.from-list", 0x01, COMP_FUNC)
        fn_fields_copy_all = self._alias_comp_export(types_inst, "[method]fields.copy-all", 0x01, COMP_FUNC)
        fn_req_new = self._alias_comp_export(types_inst, "[static]request.new", 0x01, COMP_FUNC)
        fn_req_set_method = self._alias_comp_export(types_inst, "[method]request.set-method", 0x01, COMP_FUNC)
        fn_req_set_path = self._alias_comp_export(types_inst, "[method]request.set-path-with-query", 0x01, COMP_FUNC)
        fn_req_set_scheme = self._alias_comp_export(types_inst, "[method]request.set-scheme", 0x01, COMP_FUNC)
        fn_req_set_auth = self._alias_comp_export(types_inst, "[method]request.set-authority", 0x01, COMP_FUNC)
        fn_ro_new = self._alias_comp_export(types_inst, "[constructor]request-options", 0x01, COMP_FUNC)
        fn_ro_connect = self._alias_comp_export(
            types_inst, "[method]request-options.set-connect-timeout", 0x01, COMP_FUNC
        )
        fn_ro_first = self._alias_comp_export(
            types_inst, "[method]request-options.set-first-byte-timeout", 0x01, COMP_FUNC
        )
        fn_ro_between = self._alias_comp_export(
            types_inst, "[method]request-options.set-between-bytes-timeout", 0x01, COMP_FUNC
        )
        fn_resp_status = self._alias_comp_export(types_inst, "[method]response.get-status-code", 0x01, COMP_FUNC)
        fn_resp_headers = self._alias_comp_export(types_inst, "[method]response.get-headers", 0x01, COMP_FUNC)
        fn_resp_consume = self._alias_comp_export(types_inst, "[static]response.consume-body", 0x01, COMP_FUNC)

        client_inst_type = self._def_type(
            build_wasi_http_client_instance_type(req_type, resp_type, err_type)
        )
        client_inst = self._import_instance(HTTP_CLIENT_INTERFACE, client_inst_type)
        fn_client_send = self._alias_comp_export(client_inst, "send", 0x01, COMP_FUNC)

        own_fields_type = self._def_type(t_own(fields_type))
        opt_own_fields_type = self._def_type(t_option(idx(own_fields_type)))
        trailers_res_type = self._def_type(t_result(idx(opt_own_fields_type), idx(err_type)))
        trailers_fut_type = self._def_type(t_future(idx(trailers_res_type)))

        io_res_type = self._def_type(t_result(None, idx(err_type)))
        io_fut_type = self._def_type(t_future(idx(io_res_type)))

        slots: list[int] = [
            # 0..3: resource drops
            self._canon(b"\x03" + uleb(fields_type)),
            self._canon(b"\x03" + uleb(req_type)),
            self._canon(b"\x03" + uleb(ro_type)),
            self._canon(b"\x03" + uleb(resp_type)),
            # 4..18: lowered HTTP functions
            self._lower_func(fn_fields_from_list, mem=mem, realloc=realloc),
            self._lower_func(fn_fields_copy_all, mem=mem, realloc=realloc),
            self._lower_func(fn_req_new, mem=mem),
            self._lower_func(fn_req_set_method, mem=mem),
            self._lower_func(fn_req_set_path, mem=mem),
            self._lower_func(fn_req_set_scheme, mem=mem),
            self._lower_func(fn_req_set_auth, mem=mem),
            self._lower_func(fn_ro_new),
            self._lower_func(fn_ro_connect, mem=mem, realloc=realloc),
            self._lower_func(fn_ro_first, mem=mem, realloc=realloc),
            self._lower_func(fn_ro_between, mem=mem, realloc=realloc),
            self._lower_func(fn_resp_status),
            self._lower_func(fn_resp_headers),
            self._lower_func(fn_resp_consume, mem=mem),
            self._lower_func(fn_client_send, is_async=True, mem=mem, realloc=realloc),
            # 19..25: future<result<option<own<fields>>, error-code>>
            self._canon(b"\x15" + uleb(trailers_fut_type)),
            self._canon(b"\x16" + uleb(trailers_fut_type) + encode_vec([b"\x06", b"\x03" + uleb(mem), b"\x04" + uleb(realloc)])),
            self._canon(b"\x17" + uleb(trailers_fut_type) + encode_vec([b"\x06", b"\x03" + uleb(mem)])),
            self._canon(b"\x18" + uleb(trailers_fut_type) + b"\x00"),
            self._canon(b"\x19" + uleb(trailers_fut_type) + b"\x00"),
            self._canon(b"\x1a" + uleb(trailers_fut_type)),
            self._canon(b"\x1b" + uleb(trailers_fut_type)),
            # 26..32: future<result<_, error-code>>
            self._canon(b"\x15" + uleb(io_fut_type)),
            self._canon(b"\x16" + uleb(io_fut_type) + encode_vec([b"\x06", b"\x03" + uleb(mem), b"\x04" + uleb(realloc)])),
            self._canon(b"\x17" + uleb(io_fut_type) + encode_vec([b"\x06", b"\x03" + uleb(mem)])),
            self._canon(b"\x18" + uleb(io_fut_type) + b"\x00"),
            self._canon(b"\x19" + uleb(io_fut_type) + b"\x00"),
            self._canon(b"\x1a" + uleb(io_fut_type)),
            self._canon(b"\x1b" + uleb(io_fut_type)),
        ]
        assert len(slots) == len(HTTP_SLOT_SIGNATURES)

        fixup_mod_bytes = build_http_fixup_module()
        self.out += encode_section(1, fixup_mod_bytes)
        fixup_mod = self._added(CORE_MODULE)

        inlined_exports: list[bytes] = [encode_name(HTTP_TABLE_EXPORT) + bytes([CORE_TABLE]) + uleb(table)]
        for i, core_fn in enumerate(slots):
            inlined_exports.append(encode_name(f"f{i}") + bytes([CORE_FUNC]) + uleb(core_fn))
        self._one(2, b"\x01" + encode_vec(inlined_exports))
        arg_inst = self._added(CORE_INSTANCE)

        self._one(2, b"\x00" + uleb(fixup_mod) + uleb(1) + encode_name("") + b"\x12" + uleb(arg_inst))
        self._added(CORE_INSTANCE)
        return bytes(self.out)


def wire_component_bytes(data: bytes) -> bytes:
    return ComponentHttpWirer(data).wire()


def wire_component_file(input_path: Path, output_path: Path | None = None) -> None:
    target = output_path or input_path
    wired = wire_component_bytes(input_path.read_bytes())
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".wasip3-http-", suffix=".wasm", dir=str(target.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(wired)
        os.replace(tmp_name, target)
    except BaseException:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="Input wasm32-wasip3 component (.wasm)")
    parser.add_argument("-o", "--output", type=Path, help="Output component path (defaults to in-place)")
    args = parser.parse_args()
    wire_component_file(args.input, args.output)


if __name__ == "__main__":
    main()
