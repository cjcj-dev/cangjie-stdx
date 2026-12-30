// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

// WASI 0.3 HTTP client over wasi:http/{types,client}@0.3.0 bridged through
// CjWasmWasip3's waitable-set and multi-stack fiber scheduler.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// ---- CjWasmWasip3 runtime contract (wt_008_wasip3_rt/runtime/src/wasm/CjWasmWasip3.h) ----
enum { CJW_P3_SUBTASK_STARTING = 0, CJW_P3_SUBTASK_STARTED = 1, CJW_P3_SUBTASK_RETURNED = 2 };
#define CJW_P3_BLOCKED 0xffffffffu
enum { CJW_P3_COMPLETED = 0, CJW_P3_DROPPED = 1, CJW_P3_CANCELLED = 2 };
enum {
    CJW_P3_EVENT_NONE = 0,
    CJW_P3_EVENT_SUBTASK = 1,
    CJW_P3_EVENT_STREAM_READ = 2,
    CJW_P3_EVENT_STREAM_WRITE = 3,
    CJW_P3_EVENT_FUTURE_READ = 4,
    CJW_P3_EVENT_FUTURE_WRITE = 5
};
typedef uint32_t (*CjwP3Cancel)(uint32_t handle);
typedef void (*CjwCall)(void *);
typedef void (*CjwCleanup)(void *, bool);

#ifdef __wasm32__
typedef uint32_t CjwAbiPtr;
#else
typedef uintptr_t CjwAbiPtr;
#endif

#ifndef CJW_WASIP3_HTTP_MOCK_RUNTIME
#define CJW_P3_IMPORT(name) __attribute__((import_module("cjcj:wasip3/async"), import_name(name))) extern

CJW_P3_IMPORT("waitable-set-new") uint32_t cjw_p3_import_ws_new(void);
CJW_P3_IMPORT("waitable-set-wait") uint32_t cjw_p3_import_ws_wait(uint32_t ws, CjwAbiPtr payload);
CJW_P3_IMPORT("waitable-set-poll") uint32_t cjw_p3_import_ws_poll(uint32_t ws, CjwAbiPtr payload);
CJW_P3_IMPORT("waitable-set-drop") void cjw_p3_import_ws_drop(uint32_t ws);
CJW_P3_IMPORT("waitable-join") void cjw_p3_import_waitable_join(uint32_t waitable, uint32_t ws);
CJW_P3_IMPORT("subtask-drop") void cjw_p3_import_subtask_drop(uint32_t subtask);
CJW_P3_IMPORT("monotonic-wait-for") uint32_t cjw_p3_import_monotonic_wait_for(uint64_t ns);
CJW_P3_IMPORT("stream-u8-write") uint32_t cjw_p3_import_stream_u8_write(uint32_t tx, CjwAbiPtr ptr, uint32_t len);
CJW_P3_IMPORT("stream-u8-cancel-write") uint32_t cjw_p3_import_stream_u8_cancel_write(uint32_t tx);

void cjw_call_with_cleanup(CjwCall call, void *data, CjwCleanup cleanup);
int32_t cjw_wasip3_await_subtask(uint32_t status);
uint32_t cjw_wasip3_await_operation(uint32_t handle, uint32_t event, CjwP3Cancel cancel);
uint32_t cjw_wasip3_subtask_cancel(uint32_t subtask);
void cjw_wasip3_stream_u8_new(uint32_t *outRx, uint32_t *outTx);
int64_t cjw_wasip3_stream_u8_read(uint32_t rx, uint8_t *dst, uint32_t len, uint32_t *outState);
void cjw_wasip3_stream_u8_close_readable(uint32_t rx);
void cjw_wasip3_stream_u8_close_writable(uint32_t tx);
void cjw_wasip3_release_end(uint32_t handle);

// ---- Trampolines in http_trampolines.s (slots 0..32 of cjw_wasip3_http_table) ----
int32_t cjw_http_is_wired(void);
void cjw_http_fields_drop(uint32_t handle);
void cjw_http_request_drop(uint32_t handle);
void cjw_http_request_options_drop(uint32_t handle);
void cjw_http_response_drop(uint32_t handle);
void cjw_http_fields_from_list(CjwAbiPtr ptr, uint32_t len, CjwAbiPtr retptr);
void cjw_http_fields_copy_all(uint32_t handle, CjwAbiPtr retptr);
void cjw_http_request_new(uint32_t headers, int32_t hasBody, uint32_t bodyRx, uint32_t trailersRx,
    int32_t hasOpts, uint32_t opts, CjwAbiPtr retptr);
int32_t cjw_http_request_set_method(uint32_t req, int32_t tag, CjwAbiPtr ptr, uint32_t len);
int32_t cjw_http_request_set_path_with_query(uint32_t req, int32_t isSome, CjwAbiPtr ptr, uint32_t len);
int32_t cjw_http_request_set_scheme(uint32_t req, int32_t isSome, int32_t tag, CjwAbiPtr ptr, uint32_t len);
int32_t cjw_http_request_set_authority(uint32_t req, int32_t isSome, CjwAbiPtr ptr, uint32_t len);
uint32_t cjw_http_request_options_new(void);
void cjw_http_request_options_set_connect_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr);
void cjw_http_request_options_set_first_byte_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr);
void cjw_http_request_options_set_between_bytes_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr);
uint32_t cjw_http_response_get_status_code(uint32_t resp);
uint32_t cjw_http_response_get_headers(uint32_t resp);
void cjw_http_response_consume_body(uint32_t resp, uint32_t ioRx, CjwAbiPtr retptr);
uint32_t cjw_http_client_send(uint32_t req, CjwAbiPtr retptr);
uint64_t cjw_http_trailers_future_new(void);
uint32_t cjw_http_trailers_future_read(uint32_t rx, CjwAbiPtr dst);
uint32_t cjw_http_trailers_future_write(uint32_t tx, CjwAbiPtr src);
uint32_t cjw_http_trailers_future_cancel_read(uint32_t rx);
uint32_t cjw_http_trailers_future_cancel_write(uint32_t tx);
void cjw_http_trailers_future_drop_readable(uint32_t rx);
void cjw_http_trailers_future_drop_writable(uint32_t tx);
uint64_t cjw_http_io_future_new(void);
uint32_t cjw_http_io_future_read(uint32_t rx, CjwAbiPtr dst);
uint32_t cjw_http_io_future_write(uint32_t tx, CjwAbiPtr src);
uint32_t cjw_http_io_future_cancel_read(uint32_t rx);
uint32_t cjw_http_io_future_cancel_write(uint32_t tx);
void cjw_http_io_future_drop_readable(uint32_t rx);
void cjw_http_io_future_drop_writable(uint32_t tx);
#endif

// ---- Guest-side @C interface records shared with src/wasip3/net/http/client.cj ----
typedef struct {
    uint8_t *ptr;
    uint32_t len;
} WasiBytes;

typedef struct {
    WasiBytes key;
    WasiBytes value;
} WasiField;

typedef struct {
    WasiField *ptr;
    uint32_t len;
} Fields;

typedef struct {
    WasiBytes method;
    WasiBytes authority;
    WasiBytes path;
    WasiBytes body;
    Fields headers;
} Request;

typedef struct {
    Fields headers;
    WasiBytes body;
} Response;

// ---- Canonical ABI memory layouts for wasi:http/types@0.3.0 ----
typedef struct {
    bool is_some;
    WasiBytes val;
} OptionString;

typedef struct {
    bool is_some;
    uint8_t val;
} OptionU8;

typedef struct {
    bool is_some;
    uint16_t val;
} OptionU16;

typedef struct {
    bool is_some;
    uint32_t val;
} OptionU32;

typedef struct {
    bool is_some;
    uint64_t val;
} OptionU64;

typedef struct {
    OptionString rcode;
    OptionU16 info_code;
} DnsErrorPayload;

typedef struct {
    OptionU8 alert_id;
    OptionString alert_message;
} TlsAlertPayload;

typedef struct {
    OptionString field_name;
    OptionU32 field_size;
} FieldSizePayload;

typedef struct {
    bool is_some;
    FieldSizePayload val;
} OptionFieldSizePayload;

typedef struct {
    uint8_t tag;
    union {
        DnsErrorPayload dns_error;
        TlsAlertPayload tls_alert_received;
        OptionU64 http_request_body_size;
        OptionU32 http_request_header_section_size;
        OptionFieldSizePayload http_request_header_size;
        OptionU32 http_request_trailer_section_size;
        FieldSizePayload http_request_trailer_size;
        OptionU32 http_response_header_section_size;
        FieldSizePayload http_response_header_size;
        OptionU64 http_response_body_size;
        OptionU32 http_response_trailer_section_size;
        FieldSizePayload http_response_trailer_size;
        OptionString http_response_transfer_coding;
        OptionString http_response_content_coding;
        OptionString internal_error;
    } val;
} ErrorCode;

enum {
    ERR_DNS_TIMEOUT = 0,
    ERR_DNS_ERROR = 1,
    ERR_CONNECTION_TIMEOUT = 8,
    ERR_CONNECTION_READ_TIMEOUT = 9,
    ERR_CONNECTION_WRITE_TIMEOUT = 10,
    ERR_TLS_ALERT_RECEIVED = 14,
    ERR_HTTP_REQUEST_HEADER_SIZE = 22,
    ERR_HTTP_REQUEST_TRAILER_SIZE = 24,
    ERR_HTTP_RESPONSE_HEADER_SIZE = 27,
    ERR_HTTP_RESPONSE_TRAILER_SIZE = 30,
    ERR_HTTP_RESPONSE_TRANSFER_CODING = 31,
    ERR_HTTP_RESPONSE_CONTENT_CODING = 32,
    ERR_HTTP_RESPONSE_TIMEOUT = 33,
    ERR_INTERNAL_ERROR = 38
};

enum {
    METHOD_GET = 0,
    METHOD_HEAD = 1,
    METHOD_POST = 2,
    METHOD_PUT = 3,
    METHOD_DELETE = 4,
    METHOD_CONNECT = 5,
    METHOD_OPTIONS = 6,
    METHOD_TRACE = 7,
    METHOD_PATCH = 8,
    METHOD_OTHER = 9
};

enum {
    SCHEME_HTTP = 0,
    SCHEME_HTTPS = 1
};

typedef struct {
    uint8_t tag;
    union {
        OptionString other;
    } val;
} HeaderError;

typedef struct {
    bool is_err;
    union {
        uint32_t ok;
        HeaderError err;
    } val;
} FieldsFromListResult;

typedef struct {
    uint8_t tag;
    union {
        OptionString other;
    } val;
} RequestOptionsError;

typedef struct {
    bool is_err;
    union {
        RequestOptionsError err;
    } val;
} RequestOptionsResult;

typedef struct {
    uint32_t request;
    uint32_t io_future_rx;
} RequestNewResult;

typedef struct {
    bool is_err;
    union {
        uint32_t ok;
        ErrorCode err;
    } val;
} SendResult;

typedef struct {
    uint32_t body_stream_rx;
    uint32_t trailers_future_rx;
} ConsumeBodyResult;

typedef struct {
    bool is_some;
    uint32_t val;
} OptionFields;

typedef struct {
    bool is_err;
    union {
        OptionFields ok;
        ErrorCode err;
    } val;
} TrailersResult;

typedef struct {
    bool is_err;
    union {
        ErrorCode err;
    } val;
} IoResult;

#ifdef __wasm32__
_Static_assert(sizeof(WasiBytes) == 8 && _Alignof(WasiBytes) == 4, "WasiBytes ABI");
_Static_assert(sizeof(WasiField) == 16 && _Alignof(WasiField) == 4, "WasiField ABI");
_Static_assert(sizeof(OptionString) == 12 && _Alignof(OptionString) == 4, "OptionString ABI");
_Static_assert(sizeof(ErrorCode) == 32 && _Alignof(ErrorCode) == 8, "ErrorCode ABI");
_Static_assert(sizeof(FieldsFromListResult) == 20 && _Alignof(FieldsFromListResult) == 4, "FieldsFromListResult ABI");
_Static_assert(sizeof(RequestOptionsResult) == 20 && _Alignof(RequestOptionsResult) == 4, "RequestOptionsResult ABI");
_Static_assert(sizeof(RequestNewResult) == 8 && _Alignof(RequestNewResult) == 4, "RequestNewResult ABI");
_Static_assert(sizeof(SendResult) == 40 && _Alignof(SendResult) == 8, "SendResult ABI");
_Static_assert(sizeof(ConsumeBodyResult) == 8 && _Alignof(ConsumeBodyResult) == 4, "ConsumeBodyResult ABI");
_Static_assert(sizeof(TrailersResult) == 40 && _Alignof(TrailersResult) == 8, "TrailersResult ABI");
_Static_assert(sizeof(IoResult) == 40 && _Alignof(IoResult) == 8, "IoResult ABI");
#endif

enum { OK = 0, TIMEOUT = -1, INVALID = -2, IO_ERROR = -3, TOO_LARGE = -4, UNWIRED = -5 };
enum { MAX_BODY = 64 * 1024 * 1024, CHUNK = 16384 };

static CjwAbiPtr AbiPtr(const void *p)
{
    return (CjwAbiPtr)(uintptr_t)p;
}

// cabi_realloc returns `(void*)align` for zero-length allocations, so only non-empty buffers own heap blocks.
static void FreeBytes(WasiBytes *bytes)
{
    if (bytes->len > 0 && bytes->ptr) {
        free(bytes->ptr);
    }
    bytes->ptr = NULL;
    bytes->len = 0;
}

static void FreeOptionString(OptionString *opt)
{
    if (opt->is_some) {
        FreeBytes(&opt->val);
        opt->is_some = false;
    }
}

void CJ_WasiHttpFree(Response *response)
{
    if (response->headers.len > 0 && response->headers.ptr) {
        for (uint32_t i = 0; i < response->headers.len; i++) {
            FreeBytes(&response->headers.ptr[i].key);
            FreeBytes(&response->headers.ptr[i].value);
        }
        free(response->headers.ptr);
    }
    response->headers.ptr = NULL;
    response->headers.len = 0;
    free(response->body.ptr);
    response->body.ptr = NULL;
    response->body.len = 0;
}

static void FreeErrorCode(ErrorCode *error)
{
    switch (error->tag) {
        case ERR_DNS_ERROR:
            FreeOptionString(&error->val.dns_error.rcode);
            break;
        case ERR_TLS_ALERT_RECEIVED:
            FreeOptionString(&error->val.tls_alert_received.alert_message);
            break;
        case ERR_HTTP_REQUEST_HEADER_SIZE:
            if (error->val.http_request_header_size.is_some) {
                FreeOptionString(&error->val.http_request_header_size.val.field_name);
            }
            break;
        case ERR_HTTP_REQUEST_TRAILER_SIZE:
            FreeOptionString(&error->val.http_request_trailer_size.field_name);
            break;
        case ERR_HTTP_RESPONSE_HEADER_SIZE:
            FreeOptionString(&error->val.http_response_header_size.field_name);
            break;
        case ERR_HTTP_RESPONSE_TRAILER_SIZE:
            FreeOptionString(&error->val.http_response_trailer_size.field_name);
            break;
        case ERR_HTTP_RESPONSE_TRANSFER_CODING:
            FreeOptionString(&error->val.http_response_transfer_coding);
            break;
        case ERR_HTTP_RESPONSE_CONTENT_CODING:
            FreeOptionString(&error->val.http_response_content_coding);
            break;
        case ERR_INTERNAL_ERROR:
            FreeOptionString(&error->val.internal_error);
            break;
        default:
            break;
    }
}

static void ReleaseSendResult(SendResult *out)
{
    if (!out) {
        return;
    }
    if (out->is_err) {
        FreeErrorCode(&out->val.err);
    } else if (out->val.ok != 0) {
        cjw_http_response_drop(out->val.ok);
    }
}

static int HttpError(ErrorCode *error)
{
    uint8_t tag = error->tag;
    FreeErrorCode(error);
    switch (tag) {
        case ERR_DNS_TIMEOUT:
        case ERR_CONNECTION_TIMEOUT:
        case ERR_CONNECTION_READ_TIMEOUT:
        case ERR_CONNECTION_WRITE_TIMEOUT:
        case ERR_HTTP_RESPONSE_TIMEOUT:
            return TIMEOUT;
        default:
            return -100 - (int)tag;
    }
}

// Component Model futures trap if their writable end is dropped before a write completes or the reader drops.
static void FinishTrailersFutureWrite(uint32_t tx)
{
    TrailersResult *slot = calloc(1, sizeof(*slot));
    if (!slot) {
        return;
    }
    uint32_t state = cjw_http_trailers_future_write(tx, AbiPtr(slot));
    if (state == CJW_P3_BLOCKED) {
        state = cjw_wasip3_await_operation(tx, CJW_P3_EVENT_FUTURE_WRITE, cjw_http_trailers_future_cancel_write);
    }
    free(slot);
    if ((state & 0xf) != CJW_P3_CANCELLED) {
        cjw_http_trailers_future_drop_writable(tx);
    }
}

static void FinishIoFutureWrite(uint32_t tx)
{
    IoResult *slot = calloc(1, sizeof(*slot));
    if (!slot) {
        return;
    }
    uint32_t state = cjw_http_io_future_write(tx, AbiPtr(slot));
    if (state == CJW_P3_BLOCKED) {
        state = cjw_wasip3_await_operation(tx, CJW_P3_EVENT_FUTURE_WRITE, cjw_http_io_future_cancel_write);
    }
    free(slot);
    if ((state & 0xf) != CJW_P3_CANCELLED) {
        cjw_http_io_future_drop_writable(tx);
    }
}

static bool SetTimeoutOption(void (*setter)(uint32_t, int32_t, uint64_t, CjwAbiPtr), uint32_t opts, uint64_t ns)
{
    RequestOptionsResult res = {0};
    setter(opts, 1, ns, AbiPtr(&res));
    if (!res.is_err) {
        return true;
    }
    if (res.val.err.tag == 2) {
        FreeOptionString(&res.val.err.val.other);
    }
    return false;
}

static bool ConfigureRequest(uint32_t req, const Request *input, bool https)
{
    int32_t methodTag = METHOD_OTHER;
    static const struct {
        const char *name;
        int32_t tag;
    } methods[] = {
        {"GET", METHOD_GET}, {"HEAD", METHOD_HEAD},
        {"POST", METHOD_POST}, {"PUT", METHOD_PUT},
        {"DELETE", METHOD_DELETE}, {"OPTIONS", METHOD_OPTIONS},
        {"TRACE", METHOD_TRACE}, {"PATCH", METHOD_PATCH}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        if (input->method.len == strlen(methods[i].name) &&
            !memcmp(input->method.ptr, methods[i].name, input->method.len)) {
            methodTag = methods[i].tag;
            break;
        }
    }
    CjwAbiPtr otherPtr = methodTag == METHOD_OTHER ? AbiPtr(input->method.ptr) : 0;
    uint32_t otherLen = methodTag == METHOD_OTHER ? input->method.len : 0;
    if (cjw_http_request_set_method(req, methodTag, otherPtr, otherLen) != 0) {
        return false;
    }
    int32_t schemeTag = https ? SCHEME_HTTPS : SCHEME_HTTP;
    if (cjw_http_request_set_scheme(req, 1, schemeTag, 0, 0) != 0) {
        return false;
    }
    if (cjw_http_request_set_authority(req, 1, AbiPtr(input->authority.ptr), input->authority.len) != 0) {
        return false;
    }
    if (cjw_http_request_set_path_with_query(req, 1, AbiPtr(input->path.ptr), input->path.len) != 0) {
        return false;
    }
    return true;
}

// Multiplexes 16 KiB request body stream writes against `client.send` completion and the upload deadline
// (`writeNs`). If the server returns an early final response (e.g. 413) while `bodyTx` is backpressured,
// cancelling `bodyTx` immediately lets Hyper deliver the response instead of waiting for `writeNs`.
//
// `CjWasmWasip3` resumes suspended fibers in LIFO order on a single core Wasm stack (`CjWasmWasip3.c:4`),
// so we intentionally do not drain unstarted sibling fibers mid-upload before `bodyTx` closes; otherwise
// a multi-chunk upload could be buried incomplete beneath a sibling fiber waiting at a peer barrier.
typedef struct {
    const uint8_t *src;
    uint32_t len;
    uint32_t bodyTx;
    uint32_t sendSub;
    uint32_t timerSub;
    uint32_t ws;
    uint32_t writeResult;
    uint32_t trailersTx;
    uint32_t ioFutureRx;
    SendResult *sendOut;
    bool hasSendSub;
    bool hasTimerSub;
    bool writeJoined;
    bool writeInFlight;
    bool sendDone;
    bool timedOut;
} UploadRace;

static void HandleUploadEvent(UploadRace *race, uint32_t kind, const uint32_t ev[2])
{
    if (kind == CJW_P3_EVENT_STREAM_WRITE && ev[0] == race->bodyTx) {
        race->writeResult = ev[1];
        race->writeInFlight = false;
    } else if (kind == CJW_P3_EVENT_SUBTASK && race->hasSendSub && ev[0] == race->sendSub &&
               ev[1] == CJW_P3_SUBTASK_RETURNED) {
        race->sendDone = true;
    } else if (kind == CJW_P3_EVENT_SUBTASK && race->hasTimerSub && ev[0] == race->timerSub &&
               ev[1] == CJW_P3_SUBTASK_RETURNED) {
        race->timedOut = true;
    }
}

static bool PollUploadEvents(UploadRace *race)
{
    if (!race->ws) {
        return false;
    }
    bool any = false;
    for (;;) {
        uint32_t ev[2] = {0, 0};
        uint32_t kind = cjw_p3_import_ws_poll(race->ws, AbiPtr(ev));
        if (kind == CJW_P3_EVENT_NONE) {
            return any;
        }
        HandleUploadEvent(race, kind, ev);
        any = true;
    }
}

static void CancelInFlightWrite(UploadRace *race)
{
    if (race->writeJoined) {
        cjw_p3_import_waitable_join(race->bodyTx, 0);
        race->writeJoined = false;
    }
    if (!race->writeInFlight) {
        return;
    }
    uint32_t cr = cjw_p3_import_stream_u8_cancel_write(race->bodyTx);
    if (cr == CJW_P3_BLOCKED && race->ws) {
        cjw_p3_import_waitable_join(race->bodyTx, race->ws);
        while (race->writeInFlight) {
            uint32_t ev[2] = {0, 0};
            uint32_t kind = cjw_p3_import_ws_wait(race->ws, AbiPtr(ev));
            HandleUploadEvent(race, kind, ev);
        }
        cjw_p3_import_waitable_join(race->bodyTx, 0);
    } else {
        race->writeInFlight = false;
    }
}

static void RunUploadRace(void *data)
{
    UploadRace *race = data;
    uint32_t done = 0;
    while (done < race->len && !race->sendDone && !race->timedOut) {
        PollUploadEvents(race);
        if (race->sendDone || race->timedOut) {
            break;
        }
        uint32_t chunk = race->len - done;
        if (chunk > CHUNK) {
            chunk = CHUNK;
        }
        uint32_t r = cjw_p3_import_stream_u8_write(race->bodyTx, AbiPtr(race->src + done), chunk);
        if (r == CJW_P3_BLOCKED) {
            race->writeInFlight = true;
            cjw_p3_import_waitable_join(race->bodyTx, race->ws);
            race->writeJoined = true;
            while (race->writeInFlight && !race->sendDone && !race->timedOut) {
                if (PollUploadEvents(race)) {
                    continue;
                }
                uint32_t ev[2] = {0, 0};
                uint32_t kind = cjw_p3_import_ws_wait(race->ws, AbiPtr(ev));
                HandleUploadEvent(race, kind, ev);
            }
            if (race->writeInFlight) {
                CancelInFlightWrite(race);
                break;
            }
            cjw_p3_import_waitable_join(race->bodyTx, 0);
            race->writeJoined = false;
            r = race->writeResult;
        }
        done += (r >> 4);
        if ((r & 0xf) != CJW_P3_COMPLETED) {
            break;
        }
    }
}

static void LeaveUploadRace(void *data, bool unwinding)
{
    UploadRace *race = data;
    CancelInFlightWrite(race);
    if (race->hasTimerSub) {
        cjw_p3_import_waitable_join(race->timerSub, 0);
        if (race->timedOut) {
            cjw_p3_import_subtask_drop(race->timerSub);
        } else {
            (void)cjw_wasip3_subtask_cancel(race->timerSub);
        }
        race->hasTimerSub = false;
    }
    if (race->hasSendSub && race->ws) {
        cjw_p3_import_waitable_join(race->sendSub, 0);
    }
    if (race->ws) {
        cjw_p3_import_ws_drop(race->ws);
        race->ws = 0;
    }
    cjw_wasip3_stream_u8_close_writable(race->bodyTx);
    if (unwinding) {
        FinishTrailersFutureWrite(race->trailersTx);
        bool hasResult = race->sendDone;
        if (race->hasSendSub) {
            if (race->sendDone) {
                cjw_p3_import_subtask_drop(race->sendSub);
            } else if (cjw_wasip3_subtask_cancel(race->sendSub) == CJW_P3_SUBTASK_RETURNED) {
                hasResult = true;
            }
            race->hasSendSub = false;
        }
        cjw_http_io_future_drop_readable(race->ioFutureRx);
        if (hasResult) {
            ReleaseSendResult(race->sendOut);
        }
        free(race->sendOut);
        race->sendOut = NULL;
    }
}

static int UploadRequestBody(const Request *input, uint32_t bodyTx, uint32_t sendStatus, uint64_t writeNs,
    uint32_t trailersTx, uint32_t ioFutureRx, SendResult *sendOut, bool *outSendDone)
{
    bool sendDone = (sendStatus & 0xf) == CJW_P3_SUBTASK_RETURNED;
    uint32_t timerStatus = cjw_p3_import_monotonic_wait_for(writeNs);
    bool timerDone = (timerStatus & 0xf) == CJW_P3_SUBTASK_RETURNED;
    UploadRace race = {
        .src = input->body.ptr,
        .len = input->body.len,
        .bodyTx = bodyTx,
        .sendSub = sendStatus >> 4,
        .timerSub = timerStatus >> 4,
        .trailersTx = trailersTx,
        .ioFutureRx = ioFutureRx,
        .sendOut = sendOut,
        .hasSendSub = !sendDone,
        .hasTimerSub = !timerDone,
        .sendDone = sendDone,
        .timedOut = timerDone && !sendDone,
    };
    if (!race.sendDone && !race.timedOut) {
        race.ws = cjw_p3_import_ws_new();
        if (race.hasSendSub) {
            cjw_p3_import_waitable_join(race.sendSub, race.ws);
        }
        if (race.hasTimerSub) {
            cjw_p3_import_waitable_join(race.timerSub, race.ws);
        }
    }
    cjw_call_with_cleanup(RunUploadRace, &race, LeaveUploadRace);

    if (race.timedOut && !race.sendDone) {
        bool completed = false;
        if (race.hasSendSub) {
            completed = cjw_wasip3_subtask_cancel(race.sendSub) == CJW_P3_SUBTASK_RETURNED;
        }
        *outSendDone = completed;
        return TIMEOUT;
    }
    if (race.sendDone && race.hasSendSub) {
        cjw_p3_import_subtask_drop(race.sendSub);
    }
    *outSendDone = race.sendDone;
    return OK;
}

static int ReadResponseStream(uint32_t bodyRx, WasiBytes *outBody)
{
    size_t capacity = 0;
    uint8_t *scratch = malloc(CHUNK);
    if (!scratch) {
        return TOO_LARGE;
    }
    int status = OK;
    for (;;) {
        uint32_t state = 0;
        int64_t n = cjw_wasip3_stream_u8_read(bodyRx, scratch, CHUNK, &state);
        if (n > 0) {
            if ((uint64_t)n > (uint64_t)(MAX_BODY - outBody->len)) {
                status = TOO_LARGE;
                break;
            }
            size_t needed = (size_t)outBody->len + (size_t)n;
            if (capacity < needed) {
                size_t nextCap = capacity ? capacity * 2 : CHUNK;
                while (nextCap < needed) {
                    nextCap *= 2;
                }
                if (nextCap > MAX_BODY) {
                    nextCap = MAX_BODY;
                }
                uint8_t *grown = realloc(outBody->ptr, nextCap);
                if (!grown) {
                    status = TOO_LARGE;
                    break;
                }
                outBody->ptr = grown;
                capacity = nextCap;
            }
            memcpy(outBody->ptr + outBody->len, scratch, (size_t)n);
            outBody->len += (uint32_t)n;
        }
        // CJW_P3_DROPPED may accompany the final bytes; reading again after it traps.
        if (state != CJW_P3_COMPLETED) {
            if (state == CJW_P3_CANCELLED) {
                status = IO_ERROR;
            }
            break;
        }
    }
    free(scratch);
    return status;
}

// Even after the body stream closes, truncated bodies and mid-stream read timeouts report via the trailers future.
static int ReadResponseTrailers(uint32_t trailersRx)
{
    TrailersResult *res = calloc(1, sizeof(*res));
    if (!res) {
        cjw_http_trailers_future_drop_readable(trailersRx);
        return TOO_LARGE;
    }
    uint32_t state = cjw_http_trailers_future_read(trailersRx, AbiPtr(res));
    if (state == CJW_P3_BLOCKED) {
        state = cjw_wasip3_await_operation(
            trailersRx, CJW_P3_EVENT_FUTURE_READ, cjw_http_trailers_future_cancel_read);
    }
    cjw_http_trailers_future_drop_readable(trailersRx);
    int status = IO_ERROR;
    if ((state & 0xf) == CJW_P3_COMPLETED) {
        if (res->is_err) {
            status = HttpError(&res->val.err);
        } else {
            if (res->val.ok.is_some) {
                cjw_http_fields_drop(res->val.ok.val);
            }
            status = OK;
        }
    }
    free(res);
    return status;
}

static int ConsumeResponse(uint32_t resp, Response *response)
{
    uint16_t statusCode = (uint16_t)cjw_http_response_get_status_code(resp);
    uint32_t headers = cjw_http_response_get_headers(resp);
    cjw_http_fields_copy_all(headers, AbiPtr(&response->headers));
    cjw_http_fields_drop(headers);

    uint64_t ioPair = cjw_http_io_future_new();
    uint32_t ioRx = (uint32_t)ioPair;
    uint32_t ioTx = (uint32_t)(ioPair >> 32);

    // consume-body takes ownership of `resp` and `ioRx`.
    ConsumeBodyResult bodyOut = {0};
    cjw_http_response_consume_body(resp, ioRx, AbiPtr(&bodyOut));

    int result = ReadResponseStream(bodyOut.body_stream_rx, &response->body);
    cjw_wasip3_stream_u8_close_readable(bodyOut.body_stream_rx);

    if (result != OK) {
        cjw_http_trailers_future_drop_readable(bodyOut.trailers_future_rx);
        FinishIoFutureWrite(ioTx);
        return result;
    }

    result = ReadResponseTrailers(bodyOut.trailers_future_rx);
    FinishIoFutureWrite(ioTx);
    return result == OK ? (int)statusCode : result;
}

int32_t CJ_WasiHttpSend(Request *input, int32_t https, uint64_t readNs, uint64_t writeNs, Response *response)
{
    *response = (Response){0};
    if (!cjw_http_is_wired()) {
        return UNWIRED;
    }
    if (readNs == 0 || writeNs == 0) {
        return TIMEOUT;
    }

    FieldsFromListResult fieldsOut = {0};
    cjw_http_fields_from_list(AbiPtr(input->headers.ptr), input->headers.len, AbiPtr(&fieldsOut));
    if (fieldsOut.is_err) {
        if (fieldsOut.val.err.tag == 4) {
            FreeOptionString(&fieldsOut.val.err.val.other);
        }
        return INVALID;
    }
    uint32_t fields = fieldsOut.val.ok;

    uint32_t options = cjw_http_request_options_new();
    if (!SetTimeoutOption(cjw_http_request_options_set_connect_timeout, options, writeNs) ||
        !SetTimeoutOption(cjw_http_request_options_set_first_byte_timeout, options, readNs) ||
        !SetTimeoutOption(cjw_http_request_options_set_between_bytes_timeout, options, readNs)) {
        cjw_http_request_options_drop(options);
        cjw_http_fields_drop(fields);
        return INVALID;
    }

    bool hasBody = input->body.len != 0;
    uint32_t bodyRx = 0;
    uint32_t bodyTx = 0;
    if (hasBody) {
        cjw_wasip3_stream_u8_new(&bodyRx, &bodyTx);
        // Release the readable end from local deadlock tracking before handing it to the host.
        cjw_wasip3_release_end(bodyRx);
    }

    uint64_t trailersPair = cjw_http_trailers_future_new();
    uint32_t trailersRx = (uint32_t)trailersPair;
    uint32_t trailersTx = (uint32_t)(trailersPair >> 32);

    // request.new consumes fields, bodyRx, trailersRx and options.
    RequestNewResult reqOut = {0};
    cjw_http_request_new(fields, hasBody ? 1 : 0, bodyRx, trailersRx, 1, options, AbiPtr(&reqOut));

    if (!ConfigureRequest(reqOut.request, input, https != 0)) {
        cjw_http_request_drop(reqOut.request);
        if (hasBody) {
            cjw_wasip3_stream_u8_close_writable(bodyTx);
        }
        FinishTrailersFutureWrite(trailersTx);
        cjw_http_io_future_drop_readable(reqOut.io_future_rx);
        return INVALID;
    }

    // Heap-allocate the async result buffer so an unwinding sibling fiber can never leave
    // an in-flight host subtask pointing at a popped stack frame.
    SendResult *sendOut = calloc(1, sizeof(*sendOut));
    if (!sendOut) {
        cjw_http_request_drop(reqOut.request);
        if (hasBody) {
            cjw_wasip3_stream_u8_close_writable(bodyTx);
        }
        FinishTrailersFutureWrite(trailersTx);
        cjw_http_io_future_drop_readable(reqOut.io_future_rx);
        return TOO_LARGE;
    }

    // Start client.send before writing the body stream so the host drains backpressured uploads.
    // client.send consumes reqOut.request.
    uint32_t sendStatus = cjw_http_client_send(reqOut.request, AbiPtr(sendOut));
    bool sendDone = (sendStatus & 0xf) == CJW_P3_SUBTASK_RETURNED;
    if (hasBody) {
        int uploadStatus = UploadRequestBody(
            input, bodyTx, sendStatus, writeNs, trailersTx, reqOut.io_future_rx, sendOut, &sendDone);
        if (uploadStatus != OK) {
            FinishTrailersFutureWrite(trailersTx);
            cjw_http_io_future_drop_readable(reqOut.io_future_rx);
            if (sendDone) {
                ReleaseSendResult(sendOut);
            }
            free(sendOut);
            return uploadStatus;
        }
    }
    FinishTrailersFutureWrite(trailersTx);

    int32_t cancelled = sendDone ? 0 : cjw_wasip3_await_subtask(sendStatus);
    cjw_http_io_future_drop_readable(reqOut.io_future_rx);

    if (cancelled != 0) {
        free(sendOut);
        return IO_ERROR;
    }
    if (sendOut->is_err) {
        int err = HttpError(&sendOut->val.err);
        free(sendOut);
        return err;
    }
    uint32_t resp = sendOut->val.ok;
    free(sendOut);
    return ConsumeResponse(resp, response);
}
