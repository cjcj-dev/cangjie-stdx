# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

message(STATUS "Configuring zlib library...")

set(ZLIB_BUILD_DIR ${CMAKE_BINARY_DIR}/third_party/zlib-build)
set(ZLIB_INSTALL_DIR ${CMAKE_BINARY_DIR}/third_party/zlib)
file(MAKE_DIRECTORY ${ZLIB_BUILD_DIR})

set(BUILD_TYPE ${CMAKE_BUILD_TYPE})

if (BUILD_TYPE STREQUAL "Debug")
    unset(BUILD_TYPE)
endif()

# This is a separate CMake project, so directory compile/link options do not
# propagate. Use Clang's normal CMake toolchain input for both compilation and
# linking, and clear a cached selection when the public input is removed.
set(_zlib_external_toolchain "")
if(BUILD_GCC_TOOLCHAIN AND CMAKE_C_COMPILER_ID STREQUAL "Clang")
    set(_zlib_external_toolchain "${BUILD_GCC_TOOLCHAIN}")
endif()

set(_zlib_toolchain_file "${CMAKE_TOOLCHAIN_FILE}")
if(_zlib_toolchain_file AND NOT IS_ABSOLUTE "${_zlib_toolchain_file}"
   AND EXISTS "${CMAKE_BINARY_DIR}/${_zlib_toolchain_file}")
    get_filename_component(_zlib_toolchain_file "${CMAKE_BINARY_DIR}/${_zlib_toolchain_file}" REALPATH)
endif()

set(_zlib_wasm_args)
set(_zlib_build_shared ON)
if(CANGJIE_WASM)
    set(_zlib_build_shared OFF)
    list(APPEND _zlib_wasm_args
        "-DTRIPLE=${TRIPLE}"
        "-DCANGJIE_TARGET_SYSROOT=${CANGJIE_TARGET_SYSROOT}")
endif()

if(IOS)
    execute_process(
        COMMAND
            ${CMAKE_COMMAND}
            -G Ninja
            -DCANGJIE_TARGET_TOOLCHAIN=${CANGJIE_TARGET_TOOLCHAIN}
            -DCMAKE_TOOLCHAIN_FILE=${_zlib_toolchain_file}
            -DCANGJIE_ENABLE_WERROR=${CANGJIE_ENABLE_WERROR}
            -DCMAKE_SYSROOT=${CANGJIE_TARGET_SYSROOT}
            -DCMAKE_ANDROID_NDK=${CMAKE_ANDROID_NDK}
            -DCMAKE_ANDROID_API=${CMAKE_ANDROID_API}
            -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
            -DCMAKE_INSTALL_LIBDIR=lib
            -DCMAKE_INSTALL_BINDIR=bin
            -DCMAKE_INSTALL_INCLUDEDIR=include
            -DCMAKE_INSTALL_MANDIR=share/man
            -DCMAKE_INSTALL_DOCDIR=share/doc
            -DCMAKE_BUILD_TYPE=${BUILD_TYPE}
            -DCMAKE_SHARED_LINKER_FLAGS=${CMAKE_SHARED_LINKER_FLAGS}
            "-DCMAKE_C_FLAGS=${CMAKE_C_FLAGS}"
            "-DCMAKE_C_COMPILER_EXTERNAL_TOOLCHAIN=${_zlib_external_toolchain}"
            -DBUILD_SHARED_LIBS=ON
            -DZLIB_BUILD_SHARED=ON
            -DZLIB_BUILD_STATIC=ON
            -DZLIB_BUILD_TESTING=OFF
            -DZLIB_BUILD_EXAMPLES=OFF
            -DZLIB_INSTALL=ON
            -DCMAKE_INSTALL_PREFIX=${ZLIB_INSTALL_DIR}
            ${CANGJIE_ZLIB_SOURCE_DIR}
        WORKING_DIRECTORY ${ZLIB_BUILD_DIR}
        RESULT_VARIABLE config_result
        OUTPUT_VARIABLE config_stdout
        ERROR_VARIABLE config_stderr)
else()
    execute_process(
        COMMAND
            ${CMAKE_COMMAND}
            -G Ninja
            ${_zlib_wasm_args}
            -DCANGJIE_TARGET_TOOLCHAIN=${CANGJIE_TARGET_TOOLCHAIN}
            -DCMAKE_TOOLCHAIN_FILE=${_zlib_toolchain_file}
            -DCANGJIE_ENABLE_WERROR=${CANGJIE_ENABLE_WERROR}
            -DCMAKE_SYSROOT=${CANGJIE_TARGET_SYSROOT}
            -DCMAKE_ANDROID_NDK=${CMAKE_ANDROID_NDK}
            -DCMAKE_ANDROID_API=${CMAKE_ANDROID_API}
            -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
            -DCMAKE_INSTALL_LIBDIR=lib
            -DCMAKE_INSTALL_BINDIR=bin
            -DCMAKE_INSTALL_INCLUDEDIR=include
            -DCMAKE_INSTALL_MANDIR=share/man
            -DCMAKE_INSTALL_DOCDIR=share/doc
            -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0.0
            -DCMAKE_BUILD_TYPE=${BUILD_TYPE}
            -DCMAKE_SHARED_LINKER_FLAGS=${CMAKE_SHARED_LINKER_FLAGS}
            "-DCMAKE_C_FLAGS=${CMAKE_C_FLAGS}"
            "-DCMAKE_C_COMPILER_EXTERNAL_TOOLCHAIN=${_zlib_external_toolchain}"
            -DBUILD_SHARED_LIBS=${_zlib_build_shared}
            -DZLIB_BUILD_SHARED=${_zlib_build_shared}
            -DZLIB_BUILD_STATIC=ON
            -DZLIB_BUILD_TESTING=OFF
            -DZLIB_BUILD_EXAMPLES=OFF
            -DZLIB_INSTALL=ON
            -DCMAKE_INSTALL_PREFIX=${ZLIB_INSTALL_DIR}
            ${CANGJIE_ZLIB_SOURCE_DIR}
        WORKING_DIRECTORY ${ZLIB_BUILD_DIR}
        RESULT_VARIABLE config_result
        OUTPUT_VARIABLE config_stdout
        ERROR_VARIABLE config_stderr)
endif()

if(NOT ${config_result} STREQUAL "0")
    message(STATUS "${config_stdout}")
    message(STATUS "${config_stderr}")
    message(FATAL_ERROR "Configuring zlib Failed!")
endif()

message(STATUS "Building zlib libraries...")
execute_process(
    COMMAND ${CMAKE_COMMAND} --build .
    WORKING_DIRECTORY ${ZLIB_BUILD_DIR}
    RESULT_VARIABLE build_result
    OUTPUT_VARIABLE build_stdout
    ERROR_VARIABLE build_stderr)
if(NOT ${build_result} STREQUAL "0")
    message(STATUS "${config_stdout}")
    message(STATUS "${config_stderr}")
    message(STATUS "${build_stdout}")
    message(STATUS "${build_stderr}")
    message(FATAL_ERROR "Building zlib Failed!")
endif()

message(STATUS "Installing zlib headers and libraries to Cangjie library source...")
execute_process(
    COMMAND ${CMAKE_COMMAND} --install . --prefix "${ZLIB_INSTALL_DIR}"
    WORKING_DIRECTORY ${ZLIB_BUILD_DIR}
    RESULT_VARIABLE install_result
    OUTPUT_VARIABLE install_stdout
    ERROR_VARIABLE install_stderr)
if(NOT ${install_result} STREQUAL "0")
    message(STATUS "${config_stdout}")
    message(STATUS "${config_stderr}")
    message(STATUS "${build_stdout}")
    message(STATUS "${build_stderr}")
    message(STATUS "${install_stdout}")
    message(STATUS "${install_stderr}")
    message(FATAL_ERROR "Installing zlib Failed!")
endif()
