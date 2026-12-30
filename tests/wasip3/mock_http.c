// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

// Host mock test for src/wasip3/net/http/http.c: verifies handle lifetimes,
// local deadlock release-end pairing, early 413 response interrupting a
// backpressured upload, stalled-upload writeTimeout cancellation,
// trailers-future body error propagation, zero-length cabi_realloc sentinel
// safety, and fail-closed cleanup under AddressSanitizer/UBSan.

#include <assert.h>
#include <setjmp.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __wasm32__
typedef uint32_t CjwAbiPtr;
#else
typedef uintptr_t CjwAbiPtr;
#endif
typedef uint32_t (*CjwP3Cancel)(uint32_t handle);
typedef void (*CjwCall)(void *);
typedef void (*CjwCleanup)(void *, bool);

#define CJW_WASIP3_HTTP_MOCK_RUNTIME 1

uint32_t cjw_p3_import_ws_new(void);
uint32_t cjw_p3_import_ws_wait(uint32_t ws, CjwAbiPtr payload);
uint32_t cjw_p3_import_ws_poll(uint32_t ws, CjwAbiPtr payload);
void cjw_p3_import_ws_drop(uint32_t ws);
void cjw_p3_import_waitable_join(uint32_t waitable, uint32_t ws);
void cjw_p3_import_subtask_drop(uint32_t subtask);
uint32_t cjw_p3_import_monotonic_wait_for(uint64_t ns);
uint32_t cjw_p3_import_stream_u8_write(uint32_t tx, CjwAbiPtr ptr, uint32_t len);
uint32_t cjw_p3_import_stream_u8_cancel_write(uint32_t tx);

void cjw_call_with_cleanup(CjwCall call, void *data, CjwCleanup cleanup);
int32_t cjw_wasip3_await_subtask(uint32_t status);
uint32_t cjw_wasip3_await_operation(uint32_t handle, uint32_t event, CjwP3Cancel cancel);
uint32_t cjw_wasip3_subtask_cancel(uint32_t subtask);
void cjw_wasip3_stream_u8_new(uint32_t *outRx, uint32_t *outTx);
int64_t cjw_wasip3_stream_u8_read(uint32_t rx, uint8_t *dst, uint32_t len, uint32_t *outState);
void cjw_wasip3_stream_u8_close_readable(uint32_t rx);
void cjw_wasip3_stream_u8_close_writable(uint32_t tx);
void cjw_wasip3_release_end(uint32_t handle);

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

#include "../../src/wasip3/net/http/http.c"

enum {
    MODE_OK_FULL_UPLOAD = 0,
    MODE_OK_EARLY_413_BACKPRESSURED,
    MODE_UPLOAD_WRITE_TIMEOUT,
    MODE_UNWIRED,
    MODE_BAD_HEADER,
    MODE_BAD_OPTIONS,
    MODE_BAD_AUTHORITY,
    MODE_SEND_TIMEOUT,
    MODE_TRAILERS_TRUNCATED,
    MODE_TRAILERS_READ_TIMEOUT,
    MODE_WITH_TRAILERS_FIELDS,
    MODE_UNWIND_MID_UPLOAD,
    MODE_UPLOAD_TIMEOUT_SEND_RETURNED_OK,
    MODE_UPLOAD_TIMEOUT_SEND_RETURNED_ERR,
    MODE_UNWIND_SEND_RETURNED_OK
};

static jmp_buf outerUnwindEnv;
static jmp_buf innerUnwindEnv;

static int mode;
static int liveFields, liveRequests, liveOptions, liveResponses;
static int liveStreamRx, liveStreamTx, releasedEnds, inFlightWrites;
static int liveTrailersRx, liveTrailersTx, writtenTrailersTx;
static int liveIoRx, liveIoTx, writtenIoTx;
static int liveSendSubtasks, liveTimerSubtasks, liveWaitSets, joinedCount;
static SendResult *pendingSendSlot;
static TrailersResult *pendingTrailersSlot;

static void ResetCounters(void)
{
    liveFields = liveRequests = liveOptions = liveResponses = 0;
    liveStreamRx = liveStreamTx = releasedEnds = inFlightWrites = 0;
    liveTrailersRx = liveTrailersTx = writtenTrailersTx = 0;
    liveIoRx = liveIoTx = writtenIoTx = 0;
    liveSendSubtasks = liveTimerSubtasks = liveWaitSets = joinedCount = 0;
    pendingSendSlot = NULL;
    pendingTrailersSlot = NULL;
}

static void AssertNoLeaks(void)
{
    assert(liveFields == 0);
    assert(liveRequests == 0);
    assert(liveOptions == 0);
    assert(liveResponses == 0);
    assert(liveStreamRx == 0);
    assert(liveStreamTx == 0);
    assert(inFlightWrites == 0);
    assert(liveTrailersRx == 0);
    assert(liveTrailersTx == 0);
    assert(liveIoRx == 0);
    assert(liveIoTx == 0);
    assert(liveSendSubtasks == 0);
    assert(liveTimerSubtasks == 0);
    assert(liveWaitSets == 0);
    assert(joinedCount == 0);
}

static uint8_t *DupStr(const char *s, uint32_t *outLen)
{
    size_t n = strlen(s);
    *outLen = (uint32_t)n;
    if (n == 0) {
        return (uint8_t *)(uintptr_t)1;
    }
    uint8_t *p = malloc(n);
    assert(p != NULL);
    memcpy(p, s, n);
    return p;
}

void cjw_call_with_cleanup(CjwCall call, void *data, CjwCleanup cleanup)
{
    if (mode == MODE_UNWIND_MID_UPLOAD) {
        if (setjmp(innerUnwindEnv) != 0) {
            cleanup(data, true);
            longjmp(outerUnwindEnv, 1);
        }
        call(data);
        abort();
    }
    call(data);
    cleanup(data, false);
}

uint32_t cjw_p3_import_ws_new(void)
{
    ++liveWaitSets;
    return 200;
}

void cjw_p3_import_ws_drop(uint32_t ws)
{
    assert(ws == 200 && liveWaitSets == 1 && joinedCount == 0);
    --liveWaitSets;
}

void cjw_p3_import_waitable_join(uint32_t waitable, uint32_t ws)
{
    (void)waitable;
    if (ws == 200) {
        ++joinedCount;
    } else {
        assert(ws == 0 && joinedCount > 0);
        --joinedCount;
    }
}

uint32_t cjw_p3_import_ws_poll(uint32_t ws, CjwAbiPtr payload)
{
    assert(ws == 200);
    (void)payload;
    return CJW_P3_EVENT_NONE;
}

uint32_t cjw_p3_import_ws_wait(uint32_t ws, CjwAbiPtr payload)
{
    assert(ws == 200 && inFlightWrites == 1);
    uint32_t *ev = (uint32_t *)(uintptr_t)payload;
    if (mode == MODE_OK_EARLY_413_BACKPRESSURED) {
        // Early 413 response completes sendSubtask while bodyTx write is blocked!
        assert(liveSendSubtasks == 1 && pendingSendSlot != NULL);
        pendingSendSlot->is_err = false;
        pendingSendSlot->val.ok = 40;
        ++liveResponses;
        ev[0] = 77;
        ev[1] = CJW_P3_SUBTASK_RETURNED;
        return CJW_P3_EVENT_SUBTASK;
    }
    if (mode == MODE_UPLOAD_WRITE_TIMEOUT || mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_OK ||
        mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_ERR) {
        assert(liveTimerSubtasks == 1);
        ev[0] = 88;
        ev[1] = CJW_P3_SUBTASK_RETURNED;
        return CJW_P3_EVENT_SUBTASK;
    }
    if (mode == MODE_UNWIND_MID_UPLOAD || mode == MODE_UNWIND_SEND_RETURNED_OK) {
        longjmp(innerUnwindEnv, 1);
    }
    abort();
}

uint32_t cjw_p3_import_monotonic_wait_for(uint64_t ns)
{
    assert(ns > 0);
    ++liveTimerSubtasks;
    return CJW_P3_SUBTASK_STARTED | (88u << 4);
}

void cjw_p3_import_subtask_drop(uint32_t subtask)
{
    if (subtask == 77) {
        assert(liveSendSubtasks == 1);
        --liveSendSubtasks;
    } else if (subtask == 88) {
        assert(liveTimerSubtasks == 1);
        --liveTimerSubtasks;
    } else {
        abort();
    }
}

uint32_t cjw_wasip3_subtask_cancel(uint32_t subtask)
{
    cjw_p3_import_subtask_drop(subtask);
    if (subtask == 77 && pendingSendSlot != NULL) {
        if (mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_OK || mode == MODE_UNWIND_SEND_RETURNED_OK) {
            pendingSendSlot->is_err = false;
            pendingSendSlot->val.ok = 40;
            ++liveResponses;
            return CJW_P3_SUBTASK_RETURNED;
        }
        if (mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_ERR) {
            pendingSendSlot->is_err = true;
            pendingSendSlot->val.err.tag = ERR_INTERNAL_ERROR;
            pendingSendSlot->val.err.val.internal_error.is_some = true;
            pendingSendSlot->val.err.val.internal_error.val.ptr =
                DupStr("race-error", &pendingSendSlot->val.err.val.internal_error.val.len);
            return CJW_P3_SUBTASK_RETURNED;
        }
    }
    // Component Model subtask cancel returns START_CANCELLED (3) / RETURN_CANCELLED (4),
    // distinct from CJW_P3_SUBTASK_RETURNED (2).
    return 4u;
}

uint32_t cjw_p3_import_stream_u8_write(uint32_t tx, CjwAbiPtr ptr, uint32_t len)
{
    (void)ptr;
    assert(tx == 52 && liveStreamTx == 1 && releasedEnds == 1);
    if (mode == MODE_OK_EARLY_413_BACKPRESSURED || mode == MODE_UPLOAD_WRITE_TIMEOUT ||
        mode == MODE_UNWIND_MID_UPLOAD || mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_OK ||
        mode == MODE_UPLOAD_TIMEOUT_SEND_RETURNED_ERR || mode == MODE_UNWIND_SEND_RETURNED_OK) {
        ++inFlightWrites;
        return CJW_P3_BLOCKED;
    }
    return CJW_P3_COMPLETED | (len << 4);
}

uint32_t cjw_p3_import_stream_u8_cancel_write(uint32_t tx)
{
    assert(tx == 52 && inFlightWrites == 1);
    --inFlightWrites;
    return CJW_P3_CANCELLED;
}

int32_t cjw_http_is_wired(void) { return mode == MODE_UNWIRED ? 0 : 1; }

void cjw_http_fields_drop(uint32_t h) { assert(h > 0 && liveFields > 0); --liveFields; }
void cjw_http_request_drop(uint32_t h) { assert(h == 20 && liveRequests > 0); --liveRequests; }
void cjw_http_request_options_drop(uint32_t h) { assert(h == 30 && liveOptions > 0); --liveOptions; }
void cjw_http_response_drop(uint32_t h) { assert(h == 40 && liveResponses > 0); --liveResponses; }

void cjw_wasip3_stream_u8_new(uint32_t *outRx, uint32_t *outTx)
{
    ++liveStreamRx;
    ++liveStreamTx;
    *outRx = 51;
    *outTx = 52;
}

void cjw_wasip3_release_end(uint32_t handle)
{
    assert(handle == 51 && liveStreamRx == 1);
    ++releasedEnds;
}

void cjw_wasip3_stream_u8_close_writable(uint32_t tx)
{
    assert(tx == 52 && liveStreamTx > 0 && inFlightWrites == 0);
    --liveStreamTx;
}

void cjw_wasip3_stream_u8_close_readable(uint32_t rx)
{
    assert(rx == 61 && liveStreamRx > 0);
    --liveStreamRx;
}

int64_t cjw_wasip3_stream_u8_read(uint32_t rx, uint8_t *dst, uint32_t len, uint32_t *outState)
{
    assert(rx == 61 && liveStreamRx == 1 && len >= 9);
    const char *msg = "too large";
    memcpy(dst, msg, 9);
    *outState = CJW_P3_DROPPED;
    return 9;
}

void cjw_http_fields_from_list(CjwAbiPtr ptr, uint32_t len, CjwAbiPtr retptr)
{
    (void)ptr;
    (void)len;
    FieldsFromListResult *out = (FieldsFromListResult *)(uintptr_t)retptr;
    if (mode == MODE_BAD_HEADER) {
        out->is_err = true;
        out->val.err.tag = 4;
        out->val.err.val.other.is_some = true;
        out->val.err.val.other.val.ptr = DupStr("bad-header", &out->val.err.val.other.val.len);
        return;
    }
    out->is_err = false;
    out->val.ok = 10;
    ++liveFields;
}

uint32_t cjw_http_request_options_new(void)
{
    ++liveOptions;
    return 30;
}

void cjw_http_request_options_set_connect_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr)
{
    assert(opts == 30 && isSome == 1 && ns > 0);
    RequestOptionsResult *out = (RequestOptionsResult *)(uintptr_t)retptr;
    out->is_err = false;
}

void cjw_http_request_options_set_first_byte_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr)
{
    assert(opts == 30 && isSome == 1 && ns > 0);
    RequestOptionsResult *out = (RequestOptionsResult *)(uintptr_t)retptr;
    if (mode == MODE_BAD_OPTIONS) {
        out->is_err = true;
        out->val.err.tag = 2;
        out->val.err.val.other.is_some = true;
        out->val.err.val.other.val.ptr = DupStr("bad-option", &out->val.err.val.other.val.len);
        return;
    }
    out->is_err = false;
}

void cjw_http_request_options_set_between_bytes_timeout(uint32_t opts, int32_t isSome, uint64_t ns, CjwAbiPtr retptr)
{
    assert(opts == 30 && isSome == 1 && ns > 0);
    RequestOptionsResult *out = (RequestOptionsResult *)(uintptr_t)retptr;
    out->is_err = false;
}

uint64_t cjw_http_trailers_future_new(void)
{
    ++liveTrailersRx;
    ++liveTrailersTx;
    return ((uint64_t)72 << 32) | 71;
}

uint32_t cjw_http_trailers_future_write(uint32_t tx, CjwAbiPtr src)
{
    TrailersResult *val = (TrailersResult *)(uintptr_t)src;
    assert(tx == 72 && liveTrailersTx == 1 && !val->is_err && !val->val.ok.is_some);
    ++writtenTrailersTx;
    return CJW_P3_DROPPED;
}

uint32_t cjw_http_trailers_future_cancel_write(uint32_t tx) { (void)tx; abort(); }
void cjw_http_trailers_future_drop_writable(uint32_t tx)
{
    assert(tx == 72 && liveTrailersTx > 0 && writtenTrailersTx > 0);
    --liveTrailersTx;
}

uint32_t cjw_http_trailers_future_read(uint32_t rx, CjwAbiPtr dst)
{
    assert(rx == 81 && liveTrailersRx > 0);
    pendingTrailersSlot = (TrailersResult *)(uintptr_t)dst;
    return CJW_P3_BLOCKED;
}

uint32_t cjw_http_trailers_future_cancel_read(uint32_t rx) { (void)rx; abort(); }
void cjw_http_trailers_future_drop_readable(uint32_t rx)
{
    assert((rx == 71 || rx == 81) && liveTrailersRx > 0);
    --liveTrailersRx;
}

uint64_t cjw_http_io_future_new(void)
{
    ++liveIoRx;
    ++liveIoTx;
    return ((uint64_t)92 << 32) | 91;
}

uint32_t cjw_http_io_future_read(uint32_t rx, CjwAbiPtr dst) { (void)rx; (void)dst; abort(); }
uint32_t cjw_http_io_future_cancel_read(uint32_t rx) { (void)rx; abort(); }

uint32_t cjw_http_io_future_write(uint32_t tx, CjwAbiPtr src)
{
    IoResult *val = (IoResult *)(uintptr_t)src;
    assert(tx == 92 && liveIoTx == 1 && !val->is_err);
    ++writtenIoTx;
    return CJW_P3_COMPLETED;
}

uint32_t cjw_http_io_future_cancel_write(uint32_t tx) { (void)tx; abort(); }
void cjw_http_io_future_drop_readable(uint32_t rx)
{
    assert(rx == 99 && liveIoRx > 0);
    --liveIoRx;
}

void cjw_http_io_future_drop_writable(uint32_t tx)
{
    assert(tx == 92 && liveIoTx > 0 && writtenIoTx > 0);
    --liveIoTx;
}

void cjw_http_request_new(uint32_t headers, int32_t hasBody, uint32_t bodyRx, uint32_t trailersRx,
    int32_t hasOpts, uint32_t opts, CjwAbiPtr retptr)
{
    assert(headers == 10 && liveFields > 0);
    --liveFields;
    if (hasBody) {
        assert(bodyRx == 51 && releasedEnds == 1 && liveStreamRx > 0);
        --liveStreamRx;
    }
    assert(trailersRx == 71 && liveTrailersRx > 0);
    --liveTrailersRx;
    assert(hasOpts == 1 && opts == 30 && liveOptions > 0);
    --liveOptions;

    ++liveRequests;
    ++liveIoRx;
    RequestNewResult *out = (RequestNewResult *)(uintptr_t)retptr;
    out->request = 20;
    out->io_future_rx = 99;
}

int32_t cjw_http_request_set_method(uint32_t req, int32_t tag, CjwAbiPtr ptr, uint32_t len)
{
    (void)ptr;
    (void)len;
    assert(req == 20 && tag == METHOD_POST);
    return 0;
}

int32_t cjw_http_request_set_scheme(uint32_t req, int32_t isSome, int32_t tag, CjwAbiPtr ptr, uint32_t len)
{
    (void)ptr;
    (void)len;
    assert(req == 20 && isSome == 1 && tag == SCHEME_HTTP);
    return 0;
}

int32_t cjw_http_request_set_authority(uint32_t req, int32_t isSome, CjwAbiPtr ptr, uint32_t len)
{
    (void)ptr;
    (void)len;
    assert(req == 20 && isSome == 1);
    return mode == MODE_BAD_AUTHORITY ? 1 : 0;
}

int32_t cjw_http_request_set_path_with_query(uint32_t req, int32_t isSome, CjwAbiPtr ptr, uint32_t len)
{
    (void)ptr;
    (void)len;
    assert(req == 20 && isSome == 1);
    return 0;
}

uint32_t cjw_http_client_send(uint32_t req, CjwAbiPtr retptr)
{
    assert(req == 20 && liveRequests > 0);
    --liveRequests;
    pendingSendSlot = (SendResult *)(uintptr_t)retptr;
    ++liveSendSubtasks;
    return CJW_P3_SUBTASK_STARTED | (77u << 4);
}

int32_t cjw_wasip3_await_subtask(uint32_t status)
{
    assert((status >> 4) == 77u && liveSendSubtasks == 1 && pendingSendSlot != NULL);
    --liveSendSubtasks;
    if (mode == MODE_SEND_TIMEOUT) {
        pendingSendSlot->is_err = true;
        pendingSendSlot->val.err.tag = ERR_HTTP_RESPONSE_TIMEOUT;
        return 0;
    }
    pendingSendSlot->is_err = false;
    pendingSendSlot->val.ok = 40;
    ++liveResponses;
    return 0;
}

uint32_t cjw_wasip3_await_operation(uint32_t handle, uint32_t event, CjwP3Cancel cancel)
{
    assert(handle == 81 && event == CJW_P3_EVENT_FUTURE_READ && cancel == cjw_http_trailers_future_cancel_read);
    assert(pendingTrailersSlot != NULL);
    if (mode == MODE_TRAILERS_TRUNCATED) {
        pendingTrailersSlot->is_err = true;
        pendingTrailersSlot->val.err.tag = 25;
    } else if (mode == MODE_TRAILERS_READ_TIMEOUT) {
        pendingTrailersSlot->is_err = true;
        pendingTrailersSlot->val.err.tag = ERR_CONNECTION_READ_TIMEOUT;
    } else if (mode == MODE_WITH_TRAILERS_FIELDS) {
        pendingTrailersSlot->is_err = false;
        pendingTrailersSlot->val.ok.is_some = true;
        pendingTrailersSlot->val.ok.val = 11;
        ++liveFields;
    } else {
        pendingTrailersSlot->is_err = false;
        pendingTrailersSlot->val.ok.is_some = false;
    }
    return CJW_P3_COMPLETED;
}

uint32_t cjw_http_response_get_status_code(uint32_t resp)
{
    assert(resp == 40 && liveResponses == 1);
    return 413;
}

uint32_t cjw_http_response_get_headers(uint32_t resp)
{
    assert(resp == 40 && liveResponses == 1);
    ++liveFields;
    return 12;
}

void cjw_http_fields_copy_all(uint32_t handle, CjwAbiPtr retptr)
{
    assert(handle == 12 && liveFields > 0);
    Fields *out = (Fields *)(uintptr_t)retptr;
    out->len = 2;
    out->ptr = calloc(2, sizeof(WasiField));
    assert(out->ptr != NULL);
    out->ptr[0].key.ptr = DupStr("x-empty", &out->ptr[0].key.len);
    out->ptr[0].value.ptr = DupStr("", &out->ptr[0].value.len);
    out->ptr[1].key.ptr = DupStr("x-status", &out->ptr[1].key.len);
    out->ptr[1].value.ptr = DupStr("early", &out->ptr[1].value.len);
}

void cjw_http_response_consume_body(uint32_t resp, uint32_t ioRx, CjwAbiPtr retptr)
{
    assert(resp == 40 && liveResponses > 0);
    --liveResponses;
    assert(ioRx == 91 && liveIoRx > 0);
    --liveIoRx;

    ++liveStreamRx;
    ++liveTrailersRx;
    ConsumeBodyResult *out = (ConsumeBodyResult *)(uintptr_t)retptr;
    out->body_stream_rx = 61;
    out->trailers_future_rx = 81;
}

static void RunCase(int testMode, uint64_t readNs, uint64_t writeNs, int expectedStatus, const char *expectedBody)
{
    uint8_t payload[16] = {1, 2, 3, 4};
    Request req = {
        .method = {(uint8_t *)"POST", 4},
        .authority = {(uint8_t *)"127.0.0.1:8080", 14},
        .path = {(uint8_t *)"/reject", 7},
        .body = {payload, sizeof(payload)},
    };
    Response res = {0};
    ResetCounters();
    mode = testMode;
    int32_t status = CJ_WasiHttpSend(&req, 0, readNs, writeNs, &res);
    assert(status == expectedStatus);
    if (expectedBody) {
        assert(res.body.len == strlen(expectedBody));
        assert(memcmp(res.body.ptr, expectedBody, res.body.len) == 0);
        assert(res.headers.len == 2);
        assert(res.headers.ptr[0].value.len == 0);
    }
    CJ_WasiHttpFree(&res);
    AssertNoLeaks();
}

int main(void)
{
    RunCase(MODE_UNWIRED, 1000, 1000, UNWIRED, NULL);
    RunCase(MODE_OK_FULL_UPLOAD, 0, 1000, TIMEOUT, NULL);
    RunCase(MODE_OK_FULL_UPLOAD, 1000, 0, TIMEOUT, NULL);
    RunCase(MODE_BAD_HEADER, 1000, 1000, INVALID, NULL);
    RunCase(MODE_BAD_OPTIONS, 1000, 1000, INVALID, NULL);
    RunCase(MODE_BAD_AUTHORITY, 1000, 1000, INVALID, NULL);
    RunCase(MODE_SEND_TIMEOUT, 1000, 1000, TIMEOUT, NULL);
    RunCase(MODE_UPLOAD_WRITE_TIMEOUT, 1000, 1000, TIMEOUT, NULL);
    RunCase(MODE_UPLOAD_TIMEOUT_SEND_RETURNED_OK, 1000, 1000, TIMEOUT, NULL);
    RunCase(MODE_UPLOAD_TIMEOUT_SEND_RETURNED_ERR, 1000, 1000, TIMEOUT, NULL);
    RunCase(MODE_TRAILERS_TRUNCATED, 1000, 1000, -125, NULL);
    RunCase(MODE_TRAILERS_READ_TIMEOUT, 1000, 1000, TIMEOUT, NULL);
    RunCase(MODE_OK_FULL_UPLOAD, 1000, 1000, 413, "too large");
    RunCase(MODE_OK_EARLY_413_BACKPRESSURED, 1000, 1000, 413, "too large");
    RunCase(MODE_WITH_TRAILERS_FIELDS, 1000, 1000, 413, "too large");
    for (int unwindMode = 0; unwindMode < 2; ++unwindMode) {
        uint8_t payload[16] = {9, 8, 7, 6};
        Request req = {
            .method = {(uint8_t *)"POST", 4},
            .authority = {(uint8_t *)"127.0.0.1:8080", 14},
            .path = {(uint8_t *)"/reject", 7},
            .body = {payload, sizeof(payload)},
        };
        Response res = {0};
        ResetCounters();
        mode = unwindMode == 0 ? MODE_UNWIND_MID_UPLOAD : MODE_UNWIND_SEND_RETURNED_OK;
        if (setjmp(outerUnwindEnv) == 0) {
            (void)CJ_WasiHttpSend(&req, 0, 1000, 1000, &res);
            abort();
        }
        AssertNoLeaks();
    }
    printf("PASS wasip3 mock_http (17 cases)\n");
    return 0;
}
