/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <sys/types.h>
#include <sys/stat.h>
#if defined(__linux__)
#include <sys/sysmacros.h>   // Only linux need this
#endif
#if !defined(__wasi__)
#include <pwd.h>
#include <grp.h>
#endif
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <utime.h>
#include <time.h>
#include <stdint.h>
#include <limits.h>
#if defined(__wasi__)
extern int32_t CJ_TAR_GetMode(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    int32_t mode = (int32_t)(st.st_mode & 07777);
    if (mode != 0) {
        return mode;
    }
    return S_ISDIR(st.st_mode) ? 0755 : 0644;
}

extern int32_t CJ_TAR_GetUid(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return 0;
}

extern int32_t CJ_TAR_GetGid(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return 0;
}

extern char *CJ_TAR_GetUserName(const char *path) {
    if (!path) {
        return NULL;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return NULL;
    }
    return strdup("");
}

extern char *CJ_TAR_GetGroupName(const char *path) {
    if (!path) {
        return NULL;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return NULL;
    }
    return strdup("");
}

extern int32_t CJ_TAR_GetDeviceMajor(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return 0;
}

extern int32_t CJ_TAR_GetDeviceMinor(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetMode(const char *path, int32_t mode) {
    (void)mode;
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetUid(const char *path, int32_t uid) {
    (void)uid;
    if (!path) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetGid(const char *path, int32_t gid) {
    (void)gid;
    if (!path) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetUserName(const char *path, const char *username) {
    if (!path || !username) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetGroupName(const char *path, const char *groupname) {
    if (!path || !groupname) {
        return -1;
    }
    return 0;
}
#else
extern int32_t CJ_TAR_GetMode(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    return (int32_t)(st.st_mode & 07777);
}

extern int32_t CJ_TAR_GetUid(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (st.st_uid > (uid_t)INT32_MAX) {
        return -1;
    }
    return (int32_t)st.st_uid;
}

extern int32_t CJ_TAR_GetGid(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (st.st_gid > (gid_t)INT32_MAX) {
        return -1;
    }
    return (int32_t)st.st_gid;
}

#define CJ_TAR_PWD_GRP_BUF_INIT 1024U
#define CJ_TAR_PWD_GRP_BUF_MAX (1024U * 1024U)

static char *LookupUserNameByUid(uid_t uid) {
    size_t bufSize = CJ_TAR_PWD_GRP_BUF_INIT;
    while (bufSize <= CJ_TAR_PWD_GRP_BUF_MAX) {
        char *buf = (char *)malloc(bufSize);
        if (!buf) {
            return NULL;
        }
        struct passwd pwd;
        struct passwd *result = NULL;
        int rc = getpwuid_r(uid, &pwd, buf, bufSize, &result);
        if (rc == 0) {
            char *copy = (result && result->pw_name) ? strdup(result->pw_name) : strdup("");
            free(buf);
            return copy;
        }
        free(buf);
        if (rc != ERANGE || bufSize > CJ_TAR_PWD_GRP_BUF_MAX / 2U) {
            return strdup("");
        }
        bufSize *= 2U;
    }
    return strdup("");
}

static char *LookupGroupNameByGid(gid_t gid) {
    size_t bufSize = CJ_TAR_PWD_GRP_BUF_INIT;
    while (bufSize <= CJ_TAR_PWD_GRP_BUF_MAX) {
        char *buf = (char *)malloc(bufSize);
        if (!buf) {
            return NULL;
        }
        struct group grp;
        struct group *result = NULL;
        int rc = getgrgid_r(gid, &grp, buf, bufSize, &result);
        if (rc == 0) {
            char *copy = (result && result->gr_name) ? strdup(result->gr_name) : strdup("");
            free(buf);
            return copy;
        }
        free(buf);
        if (rc != ERANGE || bufSize > CJ_TAR_PWD_GRP_BUF_MAX / 2U) {
            return strdup("");
        }
        bufSize *= 2U;
    }
    return strdup("");
}

static int LookupUidByUserName(const char *username, uid_t *outUid) {
    size_t bufSize = CJ_TAR_PWD_GRP_BUF_INIT;
    while (bufSize <= CJ_TAR_PWD_GRP_BUF_MAX) {
        char *buf = (char *)malloc(bufSize);
        if (!buf) {
            return -1;
        }
        struct passwd pwd;
        struct passwd *result = NULL;
        int rc = getpwnam_r(username, &pwd, buf, bufSize, &result);
        if (rc == 0) {
            int found = (result != NULL) ? 0 : -1;
            if (result != NULL) {
                *outUid = result->pw_uid;
            }
            free(buf);
            return found;
        }
        free(buf);
        if (rc != ERANGE || bufSize > CJ_TAR_PWD_GRP_BUF_MAX / 2U) {
            return -1;
        }
        bufSize *= 2U;
    }
    return -1;
}

static int LookupGidByGroupName(const char *groupname, gid_t *outGid) {
    size_t bufSize = CJ_TAR_PWD_GRP_BUF_INIT;
    while (bufSize <= CJ_TAR_PWD_GRP_BUF_MAX) {
        char *buf = (char *)malloc(bufSize);
        if (!buf) {
            return -1;
        }
        struct group grp;
        struct group *result = NULL;
        int rc = getgrnam_r(groupname, &grp, buf, bufSize, &result);
        if (rc == 0) {
            int found = (result != NULL) ? 0 : -1;
            if (result != NULL) {
                *outGid = result->gr_gid;
            }
            free(buf);
            return found;
        }
        free(buf);
        if (rc != ERANGE || bufSize > CJ_TAR_PWD_GRP_BUF_MAX / 2U) {
            return -1;
        }
        bufSize *= 2U;
    }
    return -1;
}

extern char *CJ_TAR_GetUserName(const char *path) {
    if (!path) {
        return NULL;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return NULL;
    }
    return LookupUserNameByUid(st.st_uid);
}

extern char *CJ_TAR_GetGroupName(const char *path) {
    if (!path) {
        return NULL;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return NULL;
    }
    return LookupGroupNameByGid(st.st_gid);
}

extern int32_t CJ_TAR_GetDeviceMajor(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    unsigned int maj = (unsigned int)major(st.st_rdev);
    if (maj > (unsigned int)INT32_MAX) {
        return -1;
    }
    return (int32_t)maj;
}

extern int32_t CJ_TAR_GetDeviceMinor(const char *path) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    unsigned int minVal = (unsigned int)minor(st.st_rdev);
    if (minVal > (unsigned int)INT32_MAX) {
        return -1;
    }
    return (int32_t)minVal;
}

extern int CJ_TAR_SetMode(const char *path, int32_t mode) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (S_ISLNK(st.st_mode)) {
        errno = EOPNOTSUPP;
        return -1;
    }
#if defined(O_NOFOLLOW)
    int flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK;
#if defined(O_CLOEXEC)
    flags |= O_CLOEXEC;
#endif
    int fd = open(path, flags);
    if (fd >= 0) {
        int rc = fchmod(fd, (mode_t)mode);
        int savedErrno = errno;
        close(fd);
        errno = savedErrno;
        return rc == 0 ? 0 : -1;
    }
    if (errno == ELOOP) {
        return -1;
    }
    if (lstat(path, &st) != 0 || S_ISLNK(st.st_mode)) {
        return -1;
    }
#endif
    if (chmod(path, (mode_t)mode) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetUid(const char *path, int32_t uid) {
    if (!path || uid < 0) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (lchown(path, (uid_t)uid, st.st_gid) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetGid(const char *path, int32_t gid) {
    if (!path || gid < 0) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (lchown(path, st.st_uid, (gid_t)gid) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetUserName(const char *path, const char *username) {
    if (!path || !username) {
        return -1;
    }
    uid_t uid = 0;
    if (LookupUidByUserName(username, &uid) != 0) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (lchown(path, uid, st.st_gid) != 0) {
        return -1;
    }
    return 0;
}

extern int CJ_TAR_SetGroupName(const char *path, const char *groupname) {
    if (!path || !groupname) {
        return -1;
    }
    gid_t gid = 0;
    if (LookupGidByGroupName(groupname, &gid) != 0) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (lchown(path, st.st_uid, gid) != 0) {
        return -1;
    }
    return 0;
}
#endif

extern int CJ_TAR_SetModificationTime(const char *path, int64_t timestamp) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (S_ISLNK(st.st_mode)) {
        errno = EOPNOTSUPP;
        return -1;
    }

    struct timespec times[2];
    times[0].tv_sec = 0;
    times[0].tv_nsec = UTIME_OMIT;
    times[1].tv_sec = (time_t)timestamp;
    times[1].tv_nsec = 0;
    return utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : -1;
}

extern int CJ_TAR_SetAccessTime(const char *path, int64_t timestamp) {
    if (!path) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }
    if (S_ISLNK(st.st_mode)) {
        errno = EOPNOTSUPP;
        return -1;
    }

    struct timespec times[2];
    times[0].tv_sec = (time_t)timestamp;
    times[0].tv_nsec = 0;
    times[1].tv_sec = 0;
    times[1].tv_nsec = UTIME_OMIT;
    return utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : -1;
}
