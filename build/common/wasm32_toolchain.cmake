# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

set(CMAKE_SYSTEM_NAME Generic)
set(CMAKE_SYSTEM_PROCESSOR wasm32)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES TRIPLE CANGJIE_TARGET_TOOLCHAIN CANGJIE_TARGET_SYSROOT)

if(NOT TRIPLE MATCHES "^wasm32-(wasi|wasip2|wasip3|js)$")
    message(FATAL_ERROR "Set TRIPLE to wasm32-wasi, wasm32-wasip2, wasm32-wasip3 or wasm32-js")
endif()

if(NOT CANGJIE_TARGET_SYSROOT)
    set(CANGJIE_TARGET_SYSROOT "$ENV{CJCJ_WASI_SYSROOT}")
endif()
if(NOT CANGJIE_TARGET_SYSROOT)
    set(CANGJIE_TARGET_SYSROOT "$ENV{CANGJIE_HOME}/third_party/wasi-sysroot")
endif()
if(TRIPLE STREQUAL "wasm32-wasip2")
    foreach(header IN ITEMS wasi/api.h cjcj_network.h)
        if(NOT EXISTS "${CANGJIE_TARGET_SYSROOT}/include/wasm32-wasip2/${header}")
            message(FATAL_ERROR "Missing wasm32-wasip2/${header} in CANGJIE_TARGET_SYSROOT")
        endif()
    endforeach()
    set(CMAKE_C_COMPILER_TARGET wasm32-wasip2)
elseif(TRIPLE STREQUAL "wasm32-wasip3")
    set(_wasip3_target wasm32-wasip3)
    # wasi-sdk 25 has no wasm32-wasip3 libc; fall back to wasm32-wasip2 unless a P3 libc is present.
    if(NOT EXISTS "${CANGJIE_TARGET_SYSROOT}/lib/wasm32-wasip3/libc.a")
        set(_wasip3_target wasm32-wasip2)
    endif()
    if(NOT EXISTS "${CANGJIE_TARGET_SYSROOT}/include/${_wasip3_target}/wasi/api.h")
        message(FATAL_ERROR "Missing ${_wasip3_target}/wasi/api.h in CANGJIE_TARGET_SYSROOT")
    endif()
    set(CMAKE_C_COMPILER_TARGET ${_wasip3_target})
elseif(NOT EXISTS "${CANGJIE_TARGET_SYSROOT}/include/wasi/api.h")
    message(FATAL_ERROR "Set CANGJIE_TARGET_SYSROOT to the pinned WASI sysroot")
else()
    # Both Preview 1 and JS use the Preview 1 libc.
    set(CMAKE_C_COMPILER_TARGET wasm32-wasi)
endif()
set(CMAKE_SYSROOT "${CANGJIE_TARGET_SYSROOT}")

# Host tools live outside CMAKE_SYSROOT; never restrict program search to the WASI sysroot.
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)

if(CANGJIE_TARGET_TOOLCHAIN)
    find_program(CMAKE_C_COMPILER NAMES clang PATHS "${CANGJIE_TARGET_TOOLCHAIN}" NO_DEFAULT_PATH)
    find_program(CMAKE_CXX_COMPILER NAMES clang++ PATHS "${CANGJIE_TARGET_TOOLCHAIN}" NO_DEFAULT_PATH)
    find_program(CMAKE_AR NAMES llvm-ar PATHS "${CANGJIE_TARGET_TOOLCHAIN}" NO_DEFAULT_PATH)
    find_program(CMAKE_RANLIB NAMES llvm-ranlib PATHS "${CANGJIE_TARGET_TOOLCHAIN}" NO_DEFAULT_PATH)
else()
    find_program(CMAKE_C_COMPILER NAMES clang HINTS "$ENV{CANGJIE_HOME}/third_party/llvm/bin")
    find_program(CMAKE_CXX_COMPILER NAMES clang++ HINTS "$ENV{CANGJIE_HOME}/third_party/llvm/bin")
    find_program(CMAKE_AR NAMES llvm-ar HINTS "$ENV{CANGJIE_HOME}/third_party/llvm/bin")
    find_program(CMAKE_RANLIB NAMES llvm-ranlib HINTS "$ENV{CANGJIE_HOME}/third_party/llvm/bin")
endif()

foreach(_tool_var IN ITEMS CMAKE_C_COMPILER CMAKE_CXX_COMPILER CMAKE_AR CMAKE_RANLIB)
    if(NOT ${_tool_var})
        message(FATAL_ERROR "Required Wasm toolchain tool ${_tool_var} not found (CANGJIE_TARGET_TOOLCHAIN='${CANGJIE_TARGET_TOOLCHAIN}')")
    endif()
endforeach()

set(CMAKE_CXX_COMPILER_TARGET "${CMAKE_C_COMPILER_TARGET}")
