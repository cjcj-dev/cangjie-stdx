/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include "fake_stacktrace_printer.h"

#include <inttypes.h>
#include <stdio.h>

// reference: compiler-rt/lib/sanitizer_common/sanitizer_stacktrace_printer.h
void fake_info_formatter(const struct FakeInfo* info, const char* fmt, char* out_buf, uintptr_t out_buf_size)
{
    if (out_buf == NULL || out_buf_size == 0) {
        return;
    }
    out_buf[0] = '\0';
    if (info == NULL || fmt == NULL) {
        return;
    }

    size_t off = 0;
    for (const char* p = fmt; *p != '\0' && off < out_buf_size - 1; ++p) {
        if (*p != '%') {
            out_buf[off++] = *p;
            out_buf[off] = '\0';
            continue;
        }
        if (*++p == '\0') {
            return;
        }

        size_t remaining = out_buf_size - off;
        int ret;
        switch (*p) {
            case '%':
                ret = snprintf(out_buf + off, remaining, "%c", *p);
                break;
            case 'p':
                ret = snprintf(out_buf + off, remaining, "%p", info->PC);
                break;
            case 'f':
                ret = snprintf(out_buf + off, remaining, "%s", info->funcName ? info->funcName : "");
                break;
            case 's':
                ret = snprintf(out_buf + off, remaining, "%s", info->fileName ? info->fileName : "");
                break;
            case 'l':
                ret = snprintf(out_buf + off, remaining, "%" PRIu64, info->lineNumber);
                break;
            case 'F':
                ret = snprintf(out_buf + off, remaining, "in %s", info->funcName ? info->funcName : "");
                break;
            case 'L':
                ret = snprintf(out_buf + off, remaining, "%s", info->packageName ? info->packageName : "");
                break;
            default:
                printf("Unsupported specifier in stack frame format: %c (%p)!\n", *p, (void*)p);
                return;
        }
        if (ret < 0) {
            out_buf[off] = '\0';
            return;
        }
        if ((size_t)ret >= remaining) {
            return;
        }
        off += (size_t)ret;
    }
}
