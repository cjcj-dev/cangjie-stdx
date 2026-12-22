# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

# Included last by the macOS and iOS toolchain files, after they set TRIPLE.
# APPLE_CROSS_ARCH and APPLE_CROSS_TRIPLE name the Mach-O architecture and the
# Clang target. A macOS host keeps using the Apple toolchain. Any other host
# needs Clang, LLD, the LLVM binary tools and a copied SDK.
if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin")
    return()
endif()

set(CANGJIE_APPLE_CROSS ON)

# try_compile() evaluates the toolchain file again in a separate project.
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES
    CANGJIE_TARGET_SYSROOT CANGJIE_TARGET_TOOLCHAIN CANGJIE_ENABLE_WERROR)
list(REMOVE_DUPLICATES CMAKE_TRY_COMPILE_PLATFORM_VARIABLES)

# The nested zlib project receives the SDK as CMAKE_SYSROOT.
if(CANGJIE_TARGET_SYSROOT)
    set(CMAKE_SYSROOT "${CANGJIE_TARGET_SYSROOT}")
endif()
if(CMAKE_SYSROOT)
    set(CMAKE_OSX_SYSROOT "${CMAKE_SYSROOT}" CACHE PATH "Apple SDK" FORCE)
    set(CMAKE_OSX_SYSROOT "${CMAKE_SYSROOT}")
endif()

# CMake selects linker flags by the Darwin kernel version. macOS 12 is Darwin 21.
set(CMAKE_SYSTEM_VERSION 21.0.0)
set(CMAKE_USER_MAKE_RULES_OVERRIDE "${CMAKE_CURRENT_LIST_DIR}/apple_cross_rules.cmake")

if(IOS)
    # The macOS spelling "ios" finds Platform/iOS.cmake only on a case-insensitive file system.
    set(CMAKE_SYSTEM_NAME iOS)
    if(CMAKE_SYSROOT)
        set(CMAKE_IOS_SDK_ROOT "${CMAKE_SYSROOT}")
    endif()
else()
    set(CMAKE_OSX_DEPLOYMENT_TARGET 12.0 CACHE STRING "Minimum macOS version" FORCE)
endif()

set(CMAKE_OSX_ARCHITECTURES "${APPLE_CROSS_ARCH}" CACHE STRING "" FORCE)
foreach(lang C CXX ASM OBJC OBJCXX)
    set(CMAKE_${lang}_COMPILER_TARGET "${APPLE_CROSS_TRIPLE}")
endforeach()

# Link with the final install names and run paths. llvm-install-name-tool does not renew the
# ad-hoc signature written by LLD, so editing an arm64 image at install time would break it.
set(CMAKE_MACOSX_RPATH ON)
set(CMAKE_INSTALL_NAME_DIR "@rpath")
set(CMAKE_BUILD_WITH_INSTALL_NAME_DIR ON)
set(CMAKE_BUILD_WITH_INSTALL_RPATH ON)
set(CMAKE_FIND_FRAMEWORK FIRST)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
# Platform/iOS.cmake would otherwise limit these to the SDK and hide the target OpenSSL.
foreach(kind LIBRARY INCLUDE PACKAGE)
    set(CMAKE_FIND_ROOT_PATH_MODE_${kind} BOTH)
endforeach()

# Prefer tools from --target-toolchain, then from the installation of the compiler.
set(apple_cross_tool_dirs)
if(CANGJIE_TARGET_TOOLCHAIN)
    list(APPEND apple_cross_tool_dirs "${CANGJIE_TARGET_TOOLCHAIN}")
endif()
foreach(compiler "${CMAKE_C_COMPILER}" "$ENV{CC}")
    if(IS_ABSOLUTE "${compiler}")
        get_filename_component(compiler "${compiler}" REALPATH)
        get_filename_component(compiler "${compiler}" DIRECTORY)
        list(APPEND apple_cross_tool_dirs "${compiler}")
    endif()
endforeach()

# An environment variable of the same name selects a tool explicitly.
macro(apple_cross_tool variable name)
    if(NOT "$ENV{${variable}}" STREQUAL "")
        set(${variable} "$ENV{${variable}}" CACHE FILEPATH "" FORCE)
    else()
        set(names ${name})
        foreach(version 23 22 21 20 19 18 17 16 15)
            list(APPEND names ${name}-${version})
        endforeach()
        find_program(${variable} NAMES ${names} HINTS ${apple_cross_tool_dirs} ${ARGN})
    endif()
    if(NOT ${variable})
        message(FATAL_ERROR "${name} is required to build for ${TRIPLE} on ${CMAKE_HOST_SYSTEM_NAME}. "
            "Pass its directory as --target-toolchain or set ${variable} in the environment")
    endif()
endmacro()
apple_cross_tool(CMAKE_AR llvm-ar)
apple_cross_tool(CMAKE_RANLIB llvm-ranlib)
apple_cross_tool(CMAKE_STRIP llvm-strip)
apple_cross_tool(CMAKE_INSTALL_NAME_TOOL llvm-install-name-tool)
# The host SDK links the Cangjie libraries with its own ld64.lld.
apple_cross_tool(CMAKE_LINKER ld64.lld "$ENV{CANGJIE_HOME}/third_party/llvm/bin")

# CMake runs xcrun to find this tool unless it is set. It only creates text stubs, which stdx does not use.
if(NOT CMAKE_TAPI)
    set(CMAKE_TAPI tapi CACHE FILEPATH "" FORCE)
endif()

# Name the linker as well: Clang only looks for an unversioned ld64.lld in its own search path.
# These flags also replace the obsolete ld64 option -s set for release executables.
set(CMAKE_EXE_LINKER_FLAGS "${LINK_FLAGS} -fuse-ld=lld --ld-path=${CMAKE_LINKER}")
foreach(kind SHARED MODULE)
    # The nested zlib project already receives the flags of this project. LDFLAGS, which CMake caches,
    # may contain only one of them.
    if(NOT CMAKE_${kind}_LINKER_FLAGS MATCHES "-fuse-ld=lld")
        string(APPEND CMAKE_${kind}_LINKER_FLAGS " -fuse-ld=lld")
    endif()
    if(CMAKE_LINKER AND NOT CMAKE_${kind}_LINKER_FLAGS MATCHES "--ld-path=")
        string(APPEND CMAKE_${kind}_LINKER_FLAGS " --ld-path=${CMAKE_LINKER}")
    endif()
endforeach()
