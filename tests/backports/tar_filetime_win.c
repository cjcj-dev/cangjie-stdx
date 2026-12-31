/*
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile this file alone on Windows. Observe the ticks before filesystem rounding.
#include <windows.h>
#include <stdint.h>
#include <stdio.h>

static uint64_t ticks;

static BOOL WINAPI CaptureFileTime(HANDLE file, const FILETIME *creation, const FILETIME *access,
    const FILETIME *write)
{
    (void)file;
    const FILETIME *ft = creation ? creation : (access ? access : write);
    ticks = ((uint64_t)ft->dwHighDateTime << 32) | ft->dwLowDateTime;
    return TRUE;
}

#define SetFileTime CaptureFileTime
#include "../../src/stdx/compress/tar/native/tar_native_win.c"

int main(void)
{
    static const struct {
        int64_t seconds;
        int status;
        uint64_t expectedTicks;
    } cases[] = {
        {-11644473600LL, -1, UINT64_MAX},
        {-11644473599LL, 0, 10000000ULL},
        {910692730085LL, 0, 9223372036850000000ULL},
        {910692730086LL, -1, UINT64_MAX},
        {18013241238590515LL, -1, UINT64_MAX},
    };
    int (*setters[])(const char *, int64_t) = {
        CJ_TAR_SetModificationTime, CJ_TAR_SetAccessTime, CJ_TAR_SetChangeTime
    };
    int failures = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        for (size_t j = 0; j < sizeof(setters) / sizeof(setters[0]); ++j) {
            ticks = UINT64_MAX;
            int status = setters[j](".", cases[i].seconds);
            if (status != cases[i].status || ticks != cases[i].expectedTicks) {
                fprintf(stderr, "setter %zu, seconds %lld: status %d, ticks %llu\n",
                    j, (long long)cases[i].seconds, status, (unsigned long long)ticks);
                ++failures;
            }
        }
    }
    return failures != 0;
}
