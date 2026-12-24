# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

set(CRYPTODIGEST_SRCS
    hmac.cj
    md5.cj
    native.cj
    sha1.cj
    sha224.cj
    sha256.cj
    sha384.cj
    sha512.cj
    sm3.cj
    CACHE INTERNAL "")

# WebAssembly cannot load OpenSSL, so the digests are compiled in.
if(CANGJIE_WASM OR "${TRIPLE}" MATCHES "^wasm32-")
    add_subdirectory(native)
endif()
