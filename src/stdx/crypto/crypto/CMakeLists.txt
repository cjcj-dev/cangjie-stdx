# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

set(CRYPTO_SRCS
    "*.cj"
    CACHE INTERNAL "")

# WebAssembly cannot load OpenSSL, so the random generator and SM4 are compiled in.
if(CANGJIE_WASM OR "${TRIPLE}" MATCHES "^wasm32-")
    add_subdirectory(native)
endif()
