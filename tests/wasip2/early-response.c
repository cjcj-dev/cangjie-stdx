// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

// The mock closes the upload at 3 ms. From then on only poll advances
// virtual time, so a one-shot readiness check misses the 4 ms response.
#include <assert.h>
#include <stdio.h>
#include <cjcj_network.h>

enum { RESPONSE = 1, TIMER, TRAILERS, MS = 1000000 };
static uint64_t now, arrival, deadline;
static int streamDrops, bodyDrops, responseDrops, futureDrops;
static bool receiveError;

// Accept a POST and return an empty 413 with no trailers.
#define wasi_http_types_static_fields_from_list(...) true
#define wasi_http_types_constructor_outgoing_request(...) ((wasi_http_types_own_outgoing_request_t){0})
#define wasi_http_types_borrow_outgoing_request(...) ((wasi_http_types_borrow_outgoing_request_t){0})
#define wasi_http_types_constructor_request_options() ((wasi_http_types_own_request_options_t){0})
#define wasi_http_types_borrow_request_options(...) ((wasi_http_types_borrow_request_options_t){0})
#define wasi_http_types_method_outgoing_request_set_method(...) true
#define wasi_http_types_method_outgoing_request_set_scheme(...) true
#define wasi_http_types_method_outgoing_request_set_authority(...) true
#define wasi_http_types_method_outgoing_request_set_path_with_query(...) true
#define wasi_http_types_method_request_options_set_connect_timeout(...) true
#define wasi_http_types_method_request_options_set_first_byte_timeout(...) true
#define wasi_http_types_method_request_options_set_between_bytes_timeout(...) true
#define wasi_http_types_method_outgoing_request_body(req, out) ((out)->__handle = 1, true)
#define wasi_http_outgoing_handler_handle(req, opts, out, err) ((out)->__handle = 1, true)
#define wasi_http_types_borrow_future_incoming_response(...) ((wasi_http_types_borrow_future_incoming_response_t){1})
#define wasi_http_types_method_future_incoming_response_subscribe(...) ((wasi_io_poll_own_pollable_t){RESPONSE})
#define wasi_http_types_method_outgoing_body_write(body, out) ((out)->__handle = 1, true)
#define wasi_io_streams_borrow_output_stream(...) ((wasi_io_streams_borrow_output_stream_t){1})
#define wasi_io_streams_output_stream_drop_own(s) (++streamDrops)
#define wasi_http_types_outgoing_body_drop_own(b) (assert(streamDrops == 1), ++bodyDrops)
#define wasi_http_types_borrow_incoming_response(...) ((wasi_http_types_borrow_incoming_response_t){1})
#define wasi_http_types_method_incoming_response_headers(...) ((wasi_http_types_own_headers_t){0})
#define wasi_http_types_method_fields_entries(...) ((void)0)
#define wasi_http_types_fields_drop_own(...) ((void)0)
#define wasi_http_types_method_incoming_response_consume(r, out) ((out)->__handle = 1, true)
#define wasi_http_types_method_incoming_body_stream(b, out) ((out)->__handle = 1, true)
#define wasi_io_streams_borrow_input_stream(...) ((wasi_io_streams_borrow_input_stream_t){1})
#define wasi_io_streams_method_input_stream_read(s, n, out, err) ((err)->tag = WASI_IO_STREAMS_STREAM_ERROR_CLOSED, false)
#define wasi_io_streams_input_stream_drop_own(...) ((void)0)
#define wasi_http_types_static_incoming_body_finish(...) ((wasi_http_types_own_future_trailers_t){1})
#define wasi_http_types_borrow_future_trailers(...) ((wasi_http_types_borrow_future_trailers_t){1})
#define wasi_http_types_method_future_trailers_subscribe(...) ((wasi_io_poll_own_pollable_t){TRAILERS})
#define wasi_http_types_method_future_trailers_get(f, out) (memset(out, 0, sizeof(*(out))), true)
#define wasi_http_types_future_trailers_drop_own(...) ((void)0)
#define wasi_http_types_method_incoming_response_status(...) 413
#define wasi_http_types_incoming_response_drop_own(...) ((void)0)
#define wasi_http_types_error_code_free(...) ((void)0)
#define wasi_http_types_header_error_free(...) ((void)0)
#define wasi_io_poll_borrow_pollable(p) ((wasi_io_poll_borrow_pollable_t){(p).__handle})
#define cjcj_network_list_u32_free(...) ((void)0)
#define cjcj_network_list_tuple2_field_key_field_value_free(...) ((void)0)

// Unreachable operations for a closed stream and a valid request.
#define wasi_http_types_request_options_drop_own(...) abort()
#define wasi_http_types_outgoing_request_drop_own(...) abort()
#define wasi_http_types_incoming_body_drop_own(...) abort()
#define wasi_http_types_static_outgoing_body_finish(...) (abort(), false)
#define wasi_io_streams_method_output_stream_subscribe(...) (abort(), (wasi_io_poll_own_pollable_t){0})
#define wasi_io_streams_method_input_stream_subscribe(...) (abort(), (wasi_io_poll_own_pollable_t){0})
#define wasi_io_streams_method_output_stream_write(...) (abort(), false)
#define wasi_http_types_http_error_code(...) (abort(), false)
#define wasi_io_error_error_drop_own(...) abort()
#define cjcj_network_list_u8_free(...) abort()

#include "../../src/wasip2/net/http/http.c"

bool wasi_io_streams_method_output_stream_check_write(wasi_io_streams_borrow_output_stream_t stream,
    uint64_t *available, wasi_io_streams_stream_error_t *error)
{
    assert(stream.__handle == 1);
    now = 3 * MS;
    error->tag = WASI_IO_STREAMS_STREAM_ERROR_CLOSED;
    return false;
}

uint64_t wasi_clocks_monotonic_clock_now(void)
{
    return now;
}

wasi_io_poll_own_pollable_t wasi_clocks_monotonic_clock_subscribe_instant(uint64_t instant)
{
    deadline = instant;
    return (wasi_io_poll_own_pollable_t){TIMER};
}

bool wasi_io_poll_method_pollable_ready(wasi_io_poll_borrow_pollable_t p)
{
    assert(p.__handle == RESPONSE);
    return now >= arrival;
}

void wasi_io_poll_poll(wasi_io_poll_list_borrow_pollable_t *items, cjcj_network_list_u32_t *events)
{
    static uint32_t event;
    assert(items->len == 2 && items->ptr[1].__handle == TIMER);
    event = 0;
    if (items->ptr[0].__handle == RESPONSE) {
        assert(bodyDrops == 1 && !responseDrops && !futureDrops);
        event = arrival > deadline;
        now = event ? deadline : arrival;
    }
    *events = (cjcj_network_list_u32_t){&event, 1};
}

void wasi_io_poll_pollable_drop_own(wasi_io_poll_own_pollable_t p)
{
    if (p.__handle == RESPONSE) {
        responseDrops++;
    }
}

bool wasi_http_types_method_future_incoming_response_get(wasi_http_types_borrow_future_incoming_response_t f,
    wasi_http_types_result_result_own_incoming_response_error_code_void_t *out)
{
    assert(f.__handle == 1 && !futureDrops);
    memset(out, 0, sizeof(*out));
    out->is_err = receiveError;
    return now >= arrival;
}

void wasi_http_types_future_incoming_response_drop_own(wasi_http_types_own_future_incoming_response_t f)
{
    assert(f.__handle == 1 && responseDrops == 1);
    futureDrops++;
}

static int Check(const char *label, uint64_t arrivalMs, uint64_t readMs, uint64_t writeMs,
    int expected, uint64_t elapsedMs)
{
    uint8_t byte = 1;
    Request req = {.method = {(uint8_t *)"POST", 4}, .body = {&byte, 1}};
    Response res;
    streamDrops = bodyDrops = responseDrops = futureDrops = 0;
    now = 0;
    arrival = arrivalMs * MS;
    int status = CJ_WasiHttpSend(&req, 0, readMs * MS, writeMs * MS, &res);
    printf("%s expected=%d actual=%d elapsed=%d ms\n", label, expected, status, (int)(now / MS));
    assert(streamDrops == 1 && bodyDrops == 1 && responseDrops == 1 && futureDrops == 1);
    return status != expected || now != elapsedMs * MS;
}

int main(void)
{
    int failed = Check("ready 413", 3, 50, 10, 413, 3);
    failed += Check("delayed 413", 4, 50, 10, 413, 4);
    failed += Check("remaining write budget", 12, 50, 10, TIMEOUT, 10);
    failed += Check("shorter read budget", 8, 2, 10, TIMEOUT, 5);
    failed += Check("expired write timeout", 4, 50, 0, TIMEOUT, 0);
    receiveError = true;
    failed += Check("receive error", 4, 50, 10, IO_ERROR, 4);
    return failed != 0;
}
