/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <windows.h>
#include <wchar.h>
#include <stdlib.h>
#include <stdint.h>

static wchar_t *ToWString(const char *str) {
    int len = MultiByteToWideChar(CP_UTF8, 0, str, -1, NULL, 0);
    wchar_t *wstr = (wchar_t *)malloc(len * sizeof(wchar_t));
    if (!wstr) {
        return NULL;
    }
    MultiByteToWideChar(CP_UTF8, 0, str, -1, wstr, len);
    return wstr;
}

static int ToFileTime(int64_t t, FILETIME *ft) {
    // Exclude zero FILETIME (leave unchanged) and keep the tick count within LONGLONG.
    if (t < -11644473599LL || t > 910692730085LL) {
        return -1;
    }
    LONGLONG ticks = ((LONGLONG)t + 11644473600LL) * 10000000LL;
    ft->dwLowDateTime = (DWORD)ticks;
    ft->dwHighDateTime = (DWORD)(ticks >> 32);
    return 0;
}

extern int CJ_TAR_SetModificationTime(const char *path, int64_t timestamp) {
    FILETIME ft;
    if (ToFileTime(timestamp, &ft) != 0) {
        return -1;
    }
    wchar_t *wpath = ToWString(path);
    if (wpath == NULL) {
        return -1;
    }
    HANDLE hFile = CreateFileW(wpath, FILE_WRITE_ATTRIBUTES, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) {
        return -1;
    }

    int ok = SetFileTime(hFile, NULL, NULL, &ft);
    CloseHandle(hFile);
    return ok ? 0 : -1;
}

extern int CJ_TAR_SetAccessTime(const char *path, int64_t timestamp) {
    FILETIME ft;
    if (ToFileTime(timestamp, &ft) != 0) {
        return -1;
    }
    wchar_t *wpath = ToWString(path);
    if (wpath == NULL) {
        return -1;
    }
    HANDLE hFile = CreateFileW(wpath, FILE_WRITE_ATTRIBUTES, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) {
        return -1;
    }

    int ok = SetFileTime(hFile, NULL, &ft, NULL);
    CloseHandle(hFile);
    return ok ? 0 : -1;
}

extern int CJ_TAR_SetChangeTime(const char *path, int64_t timestamp) {
    FILETIME ft;
    if (ToFileTime(timestamp, &ft) != 0) {
        return -1;
    }
    wchar_t *wpath = ToWString(path);
    if (wpath == NULL) {
        return -1;
    }
    HANDLE hFile = CreateFileW(wpath, FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) {
        return -1;
    }

    int ok = SetFileTime(hFile, &ft, NULL, NULL);
    CloseHandle(hFile);
    return ok ? 0 : -1;
}
