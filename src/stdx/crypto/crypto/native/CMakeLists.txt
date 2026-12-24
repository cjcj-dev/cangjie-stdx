# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

set(libname stdx.crypto.cryptoFFI)

add_library(${libname}-objs OBJECT crypto_wasm.c)
if(TRIPLE STREQUAL "wasm32-js")
    # Import the random generator from the JavaScript host, without WASI libc.
    target_compile_options(${libname}-objs PRIVATE --target=wasm32-unknown-unknown -ffreestanding)
endif()

if(CANGJIE_CODEGEN_CJNATIVE_BACKEND)
    add_library(${libname} STATIC $<TARGET_OBJECTS:${libname}-objs>)
    install_cangjie_library_ffi(${libname})
endif()
