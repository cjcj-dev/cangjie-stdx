// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

#include <cjcj_network.h>
#include <stdlib.h>
#include <string.h>

// Mirrors the @C records in client.cj. Request slices are borrowed for the
// duration of Send. Response allocations belong to the caller until Free.
typedef cjcj_network_list_tuple2_field_key_field_value_t Fields;
typedef struct {
    cjcj_network_string_t method;
    cjcj_network_string_t authority;
    cjcj_network_string_t path;
    cjcj_network_list_u8_t body;
    Fields headers;
} Request;

typedef struct {
    Fields headers;
    cjcj_network_list_u8_t body;
} Response;

enum { OK = 0, TIMEOUT = -1, INVALID = -2, IO_ERROR = -3, TOO_LARGE = -4 };
enum { MAX_BODY = 64 * 1024 * 1024, CHUNK = 16384 };

void CJ_WasiHttpFree(Response *response)
{
    cjcj_network_list_tuple2_field_key_field_value_free(&response->headers);
    free(response->body.ptr);
}

static int HttpError(wasi_http_types_error_code_t *error)
{
    uint8_t tag = error->tag;
    wasi_http_types_error_code_free(error);
    switch (tag) {
        case WASI_HTTP_TYPES_ERROR_CODE_DNS_TIMEOUT:
        case WASI_HTTP_TYPES_ERROR_CODE_CONNECTION_TIMEOUT:
        case WASI_HTTP_TYPES_ERROR_CODE_CONNECTION_READ_TIMEOUT:
        case WASI_HTTP_TYPES_ERROR_CODE_CONNECTION_WRITE_TIMEOUT:
        case WASI_HTTP_TYPES_ERROR_CODE_HTTP_RESPONSE_TIMEOUT:
            return TIMEOUT;
        default:
            // Preserve the wasi:http error-code discriminant for diagnostics.
            return -100 - tag;
    }
}

static int StreamError(wasi_io_streams_stream_error_t error)
{
    if (error.tag == WASI_IO_STREAMS_STREAM_ERROR_CLOSED) {
        return IO_ERROR;
    }
    wasi_io_error_own_error_t cause = error.val.last_operation_failed;
    wasi_http_types_error_code_t code;
    bool found = wasi_http_types_http_error_code(wasi_io_error_borrow_error(cause), &code);
    wasi_io_error_error_drop_own(cause);
    return found ? HttpError(&code) : IO_ERROR;
}

static uint64_t Deadline(uint64_t timeout)
{
    uint64_t now = wasi_clocks_monotonic_clock_now();
    return timeout > UINT64_MAX - now ? UINT64_MAX : now + timeout;
}

// Consume the subscription, including on timeout. Never retain a pollable
// across a drop of its parent stream or future.
static int Wait(wasi_io_poll_own_pollable_t ready, uint64_t deadline)
{
    wasi_io_poll_own_pollable_t timer = wasi_clocks_monotonic_clock_subscribe_instant(deadline);
    wasi_io_poll_borrow_pollable_t items[] = {
        wasi_io_poll_borrow_pollable(ready), wasi_io_poll_borrow_pollable(timer)
    };
    wasi_io_poll_list_borrow_pollable_t list = {items, 2};
    cjcj_network_list_u32_t events;
    wasi_io_poll_poll(&list, &events);
    int result = TIMEOUT;
    for (size_t i = 0; i < events.len; i++) {
        if (events.ptr[i] == 0) {
            result = OK;
        }
    }
    cjcj_network_list_u32_free(&events);
    wasi_io_poll_pollable_drop_own(timer);
    wasi_io_poll_pollable_drop_own(ready);
    return result;
}

static int WriteStream(wasi_io_streams_borrow_output_stream_t stream, cjcj_network_list_u8_t bytes,
    uint64_t deadline)
{
    while (bytes.len != 0) {
        if (wasi_clocks_monotonic_clock_now() >= deadline) {
            return TIMEOUT;
        }
        uint64_t available;
        wasi_io_streams_stream_error_t error;
        if (!wasi_io_streams_method_output_stream_check_write(stream, &available, &error)) {
            return StreamError(error);
        }
        if (!available) {
            if (Wait(wasi_io_streams_method_output_stream_subscribe(stream), deadline) != OK) {
                return TIMEOUT;
            }
            continue;
        }
        cjcj_network_list_u8_t chunk = {bytes.ptr, available < bytes.len ? (size_t)available : bytes.len};
        if (!wasi_io_streams_method_output_stream_write(stream, &chunk, &error)) {
            return StreamError(error);
        }
        bytes.ptr += chunk.len;
        bytes.len -= chunk.len;
    }
    return OK;
}

static int WriteBody(wasi_http_types_own_outgoing_body_t body, cjcj_network_list_u8_t bytes, uint64_t deadline)
{
    wasi_io_streams_own_output_stream_t stream;
    if (!wasi_http_types_method_outgoing_body_write(wasi_http_types_borrow_outgoing_body(body), &stream)) {
        wasi_http_types_outgoing_body_drop_own(body);
        return IO_ERROR;
    }
    int result = WriteStream(wasi_io_streams_borrow_output_stream(stream), bytes, deadline);
    wasi_io_streams_output_stream_drop_own(stream);
    if (result != OK) {
        wasi_http_types_outgoing_body_drop_own(body);
        return result;
    }
    wasi_http_types_error_code_t error;
    return wasi_http_types_static_outgoing_body_finish(body, NULL, &error) ? OK : HttpError(&error);
}

static int ReadStream(wasi_io_streams_borrow_input_stream_t stream, cjcj_network_list_u8_t *bytes,
    uint64_t timeout)
{
    size_t capacity = 0;
    uint64_t deadline = Deadline(timeout);
    for (;;) {
        cjcj_network_list_u8_t chunk;
        wasi_io_streams_stream_error_t error;
        if (!wasi_io_streams_method_input_stream_read(stream, CHUNK, &chunk, &error)) {
            return error.tag == WASI_IO_STREAMS_STREAM_ERROR_CLOSED ? OK : StreamError(error);
        }
        if (!chunk.len) {
            cjcj_network_list_u8_free(&chunk);
            if (wasi_clocks_monotonic_clock_now() >= deadline ||
                Wait(wasi_io_streams_method_input_stream_subscribe(stream), deadline) != OK) {
                return TIMEOUT;
            }
            continue;
        }
        if (chunk.len > MAX_BODY - bytes->len) {
            cjcj_network_list_u8_free(&chunk);
            return TOO_LARGE;
        }
        if (capacity < bytes->len + chunk.len) {
            capacity = capacity ? capacity * 2 : CHUNK;
            uint8_t *buffer = realloc(bytes->ptr, capacity);
            if (!buffer) {
                cjcj_network_list_u8_free(&chunk);
                return TOO_LARGE;
            }
            bytes->ptr = buffer;
        }
        memcpy(bytes->ptr + bytes->len, chunk.ptr, chunk.len);
        bytes->len += chunk.len;
        cjcj_network_list_u8_free(&chunk);
        deadline = Deadline(timeout);
    }
}

static int ReadResponse(wasi_http_types_borrow_incoming_response_t incoming, Response *response, uint64_t timeout)
{
    wasi_http_types_own_headers_t headers = wasi_http_types_method_incoming_response_headers(incoming);
    wasi_http_types_method_fields_entries(wasi_http_types_borrow_fields(headers), &response->headers);
    wasi_http_types_fields_drop_own(headers);

    wasi_http_types_own_incoming_body_t body;
    if (!wasi_http_types_method_incoming_response_consume(incoming, &body)) {
        return IO_ERROR;
    }
    int result = IO_ERROR;
    wasi_io_streams_own_input_stream_t stream;
    if (wasi_http_types_method_incoming_body_stream(wasi_http_types_borrow_incoming_body(body), &stream)) {
        result = ReadStream(wasi_io_streams_borrow_input_stream(stream), &response->body, timeout);
        wasi_io_streams_input_stream_drop_own(stream);
    }
    wasi_http_types_incoming_body_drop_own(body);
    return result == OK ? wasi_http_types_method_incoming_response_status(incoming) : result;
}

static int Receive(wasi_http_types_borrow_future_incoming_response_t future, Response *response, uint64_t timeout)
{
    if (Wait(wasi_http_types_method_future_incoming_response_subscribe(future), Deadline(timeout)) != OK) {
        return TIMEOUT;
    }
    wasi_http_types_result_result_own_incoming_response_error_code_void_t result;
    if (!wasi_http_types_method_future_incoming_response_get(future, &result) || result.is_err) {
        return IO_ERROR;
    }
    if (result.val.ok.is_err) {
        return HttpError(&result.val.ok.val.err);
    }
    wasi_http_types_own_incoming_response_t incoming = result.val.ok.val.ok;
    int status = ReadResponse(wasi_http_types_borrow_incoming_response(incoming), response, timeout);
    wasi_http_types_incoming_response_drop_own(incoming);
    return status;
}

static bool Configure(wasi_http_types_borrow_outgoing_request_t request, Request *input, bool https)
{
    wasi_http_types_scheme_t scheme = {.tag = https ? WASI_HTTP_TYPES_SCHEME_HTTPS : WASI_HTTP_TYPES_SCHEME_HTTP};
    wasi_http_types_method_t method = {.tag = WASI_HTTP_TYPES_METHOD_OTHER, .val.other = input->method};
    static const struct {
        const char *name;
        uint8_t tag;
    } methods[] = {
        {"GET", WASI_HTTP_TYPES_METHOD_GET}, {"HEAD", WASI_HTTP_TYPES_METHOD_HEAD},
        {"POST", WASI_HTTP_TYPES_METHOD_POST}, {"PUT", WASI_HTTP_TYPES_METHOD_PUT},
        {"DELETE", WASI_HTTP_TYPES_METHOD_DELETE}, {"OPTIONS", WASI_HTTP_TYPES_METHOD_OPTIONS},
        {"TRACE", WASI_HTTP_TYPES_METHOD_TRACE}, {"PATCH", WASI_HTTP_TYPES_METHOD_PATCH}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        if (input->method.len == strlen(methods[i].name) &&
            !memcmp(input->method.ptr, methods[i].name, input->method.len)) {
            method.tag = methods[i].tag;
            break;
        }
    }
    return wasi_http_types_method_outgoing_request_set_method(request, &method) &&
        wasi_http_types_method_outgoing_request_set_scheme(request, &scheme) &&
        wasi_http_types_method_outgoing_request_set_authority(request, &input->authority) &&
        wasi_http_types_method_outgoing_request_set_path_with_query(request, &input->path);
}

int32_t CJ_WasiHttpSend(Request *input, int32_t https, uint64_t readNs, uint64_t writeNs, Response *response)
{
    *response = (Response){0};
    wasi_http_types_own_fields_t fields;
    wasi_http_types_header_error_t fieldError;
    if (!wasi_http_types_static_fields_from_list(&input->headers, &fields, &fieldError)) {
        return INVALID;
    }
    wasi_http_types_own_outgoing_request_t request = wasi_http_types_constructor_outgoing_request(fields);
    wasi_http_types_borrow_outgoing_request_t req = wasi_http_types_borrow_outgoing_request(request);
    wasi_http_types_own_request_options_t options = wasi_http_types_constructor_request_options();
    wasi_http_types_borrow_request_options_t opts = wasi_http_types_borrow_request_options(options);
    wasi_http_types_own_outgoing_body_t body;
    bool hasBody = input->body.len != 0;
    if (!Configure(req, input, https) ||
        !wasi_http_types_method_request_options_set_connect_timeout(opts, &writeNs) ||
        !wasi_http_types_method_request_options_set_first_byte_timeout(opts, &readNs) ||
        !wasi_http_types_method_request_options_set_between_bytes_timeout(opts, &readNs) ||
        (hasBody && !wasi_http_types_method_outgoing_request_body(req, &body))) {
        wasi_http_types_request_options_drop_own(options);
        wasi_http_types_outgoing_request_drop_own(request);
        return INVALID;
    }

    // handle consumes both request and options, even on error. Start the
    // transfer before writing so the host can drain a backpressured upload.
    uint64_t deadline = Deadline(writeNs);
    wasi_http_types_own_future_incoming_response_t future;
    wasi_http_types_error_code_t error;
    if (!wasi_http_outgoing_handler_handle(request, &options, &future, &error)) {
        if (hasBody) {
            wasi_http_types_outgoing_body_drop_own(body);
        }
        return HttpError(&error);
    }
    int result = hasBody ? WriteBody(body, input->body, deadline) : OK;
    if (result == OK) {
        result = Receive(wasi_http_types_borrow_future_incoming_response(future), response, readNs);
    }
    wasi_http_types_future_incoming_response_drop_own(future);
    return result;
}
