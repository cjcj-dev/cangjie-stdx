# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

include(AddAndCombineStaticLib)

# Guest stdx packages supported on Wasm targets.
# Host macro packages and packages requiring OpenSSL, sockets, processes, or std.ast are excluded.
set(CANGJIE_WASM_STDX_PACKAGES
    stdx
    encoding
    encoding.base64
    encoding.hex
    encoding.url
    encoding.json
    encoding.json.stream
    serialization
    serialization.serialization
    log
    logger
    string_intern
    crypto
    crypto.common
    crypto.digest
    crypto.crypto
    actors
    unittest
    compress.zlib
)
if(NOT CANGJIE_BUILD_WITHOUT_EFFECT_HANDLERS)
    list(APPEND CANGJIE_WASM_STDX_PACKAGES effect)
endif()
if(TRIPLE MATCHES "^wasm32-(wasi|wasip2|wasip3)$")
    list(APPEND CANGJIE_WASM_STDX_PACKAGES
        compress
        compress.tar
        unittest.data
    )
endif()

if(TRIPLE MATCHES "^wasm32-wasip[23]$")
    list(APPEND CANGJIE_WASM_STDX_PACKAGES net net.http)
endif()

function(add_wasm_stdx_archive cjc_target package archive)
    if(package STREQUAL "stdx")
        set(name stdx)
    else()
        set(name stdx.${package})
    endif()

    set(dependencies ${cjc_target} ${archive})
    set(inputs ${archive})
    if(package STREQUAL "net.http")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.net.httpFFI-objs>)
        list(APPEND dependencies stdx.net.httpFFI-objs $<TARGET_OBJECTS:stdx.net.httpFFI-objs>)
    elseif(package STREQUAL "encoding.json")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.encoding.jsonFFI-objs>)
        list(APPEND dependencies stdx.encoding.jsonFFI-objs $<TARGET_OBJECTS:stdx.encoding.jsonFFI-objs>)
    elseif(package STREQUAL "encoding.json.stream")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.encoding.json.streamFFI-objs>)
        list(APPEND dependencies stdx.encoding.json.streamFFI-objs $<TARGET_OBJECTS:stdx.encoding.json.streamFFI-objs>)
    elseif(package STREQUAL "compress.zlib")
        list(APPEND inputs $<TARGET_FILE:stdx.compress.zlibFFI>)
        list(APPEND dependencies stdx.compress.zlibFFI)
    elseif(package STREQUAL "compress.tar")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.compress.tarFFI-objs>)
        list(APPEND dependencies stdx.compress.tarFFI-objs $<TARGET_OBJECTS:stdx.compress.tarFFI-objs>)
    elseif(package STREQUAL "crypto.digest")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.crypto.digestFFI-objs>)
        list(APPEND dependencies stdx.crypto.digestFFI-objs $<TARGET_OBJECTS:stdx.crypto.digestFFI-objs>)
    elseif(package STREQUAL "crypto.crypto")
        list(APPEND inputs $<TARGET_OBJECTS:stdx.crypto.cryptoFFI-objs>)
        list(APPEND dependencies stdx.crypto.cryptoFFI-objs $<TARGET_OBJECTS:stdx.crypto.cryptoFFI-objs>)
    endif()

    set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib/${TARGET_TRIPLE_DIRECTORY_PREFIX}_cjnative")
    file(MAKE_DIRECTORY "${CMAKE_ARCHIVE_OUTPUT_DIRECTORY}")
    set(output "lib${name}.a")
    add_and_combine_static_lib(
        TARGET ${name}
        OUTPUT_NAME ${output}
        LIBRARIES ${inputs}
        DEPENDS ${dependencies})
    install(FILES "${CMAKE_ARCHIVE_OUTPUT_DIRECTORY}/${output}"
        DESTINATION "${TARGET_TRIPLE_DIRECTORY_PREFIX}_cjnative/static/stdx")
endfunction()
