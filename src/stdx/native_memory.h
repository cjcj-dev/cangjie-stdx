/*
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#ifndef CJ_STDX_NATIVE_MEMORY_H
#define CJ_STDX_NATIVE_MEMORY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Keep the copy size limit and clear a valid destination on copy failure. */
static inline bool StdXCopyBytes(void* dest, size_t capacity, const void* src, size_t count)
{
    if (dest == NULL || capacity == 0 || capacity > INT32_MAX) {
        return false;
    }
    if (src == NULL || count > capacity) {
        memset(dest, 0, capacity);
        return false;
    }
    if (count == 0 || dest == src) {
        return true;
    }

    /* Compare addresses without ordering unrelated pointers or adding the length. */
    uintptr_t destAddress = (uintptr_t)dest;
    uintptr_t srcAddress = (uintptr_t)src;
    uintptr_t distance = destAddress > srcAddress ? destAddress - srcAddress : srcAddress - destAddress;
    if (distance < count) {
        memset(dest, 0, capacity);
        return false;
    }

    memcpy(dest, src, count);
    return true;
}

/* Volatile stores keep the wipe even when the caller immediately frees the buffer. */
static inline void StdXClearSecret(void* dest, size_t count)
{
    if (dest == NULL || count > INT32_MAX) {
        return;
    }
    volatile unsigned char* bytes = dest;
    for (size_t i = 0; i < count; ++i) {
        bytes[i] = 0;
    }
}

#endif
