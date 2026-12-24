# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

if(CANGJIE_WASM)
    add_subdirectory(crypto)
    add_subdirectory(digest)
    return()
endif()

add_subdirectory(crypto)
add_subdirectory(digest)
add_subdirectory(x509)
add_subdirectory(keys)