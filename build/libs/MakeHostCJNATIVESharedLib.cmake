# Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
#
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

# Host-arch shared libraries for macros loaded by host cjc while producing target packages.
# The host SDK is explicit because a native target can still use a different runtime ABI.

set(STDX_HOST_CLOSURE_ENABLED FALSE)
set(STDX_HOST_STDX_LIB_DIR "")
set(STDX_HOST_RUNTIME_LIB_DIR "")
# STDX_HOST_SHLIB_SUFFIX / STDX_HOST_LIB_PATH_ENV / STDX_HOST_PATH_SEP are set in
# AddCangjieSource.cmake (always host platform).

if(DEFINED ENV{STDX_HOST_CANGJIE_HOME} AND NOT "$ENV{STDX_HOST_CANGJIE_HOME}" STREQUAL "")
    set(STDX_HOST_CLOSURE_ENABLED TRUE)
    get_filename_component(STDX_HOST_CANGJIE_HOME "$ENV{STDX_HOST_CANGJIE_HOME}" ABSOLUTE)
elseif(CMAKE_CROSSCOMPILING)
    message(FATAL_ERROR "STDX_HOST_CANGJIE_HOME must name the host SDK when cross-compiling")
endif()

if(STDX_HOST_CLOSURE_ENABLED)
    include("${CMAKE_CURRENT_LIST_DIR}/StdXLinker.cmake")
    set(_stdx_host_proc "${CMAKE_HOST_SYSTEM_PROCESSOR}")
    if(_stdx_host_proc STREQUAL "AMD64")
        set(_stdx_host_proc "x86_64")
    elseif(_stdx_host_proc STREQUAL "arm64")
        set(_stdx_host_proc "aarch64")
    endif()
    string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}_${_stdx_host_proc}" _stdx_host_triple_dir)
    set(STDX_HOST_CJ_LIB_DIR "${_stdx_host_triple_dir}_cjnative")
    set(STDX_HOST_CLOSURE_ROOT "${CMAKE_BINARY_DIR}/host-closure")
    set(STDX_HOST_STDX_LIB_DIR "${STDX_HOST_CLOSURE_ROOT}/lib/${STDX_HOST_CJ_LIB_DIR}")
    set(STDX_HOST_CANGJIE_PATH "${STDX_HOST_CLOSURE_ROOT}/modules/${STDX_HOST_CJ_LIB_DIR}")
    set(STDX_HOST_STDX_MOD_DIR "${STDX_HOST_CANGJIE_PATH}/stdx")
    # Target compilation imports target CJOs. Only executable macro images are
    # published here, so host CHIR/manager metadata cannot shadow target modules.
    set(STDX_HOST_MACRO_PATH "${STDX_HOST_CLOSURE_ROOT}/macros/${STDX_HOST_CJ_LIB_DIR}")
    # Host macros dlopen host libcangjie-*.so; always point at host runtime, not target.
    set(STDX_HOST_RUNTIME_LIB_DIR "${STDX_HOST_CANGJIE_HOME}/runtime/lib/${STDX_HOST_CJ_LIB_DIR}")
    set(STDX_HOST_CJ_LIB_PATH "${STDX_HOST_CANGJIE_HOME}/lib/${STDX_HOST_CJ_LIB_DIR}")
    set(STDX_HOST_RUNTIME_LIB_PATH "${STDX_HOST_CANGJIE_HOME}/runtime/lib/${STDX_HOST_CJ_LIB_DIR}")

    if(CMAKE_HOST_WIN32 AND NOT CMAKE_CROSSCOMPILING AND CMAKE_C_COMPILER)
        set(STDX_HOST_C_COMPILER "${CMAKE_C_COMPILER}")
    elseif(CMAKE_HOST_WIN32)
        find_program(STDX_HOST_C_COMPILER NAMES x86_64-w64-mingw32-gcc clang gcc cc REQUIRED)
    else()
        find_program(STDX_HOST_C_COMPILER NAMES clang gcc cc REQUIRED)
    endif()
    set(_host_exe_suffix "")
    if(CMAKE_HOST_WIN32)
        set(_host_exe_suffix ".exe")
    endif()
    set(STDX_HOST_CJC "${STDX_HOST_CANGJIE_HOME}/bin/cjc${_host_exe_suffix}")
    if(NOT EXISTS "${STDX_HOST_CJC}")
        message(FATAL_ERROR "host cjc not found: ${STDX_HOST_CJC}")
    endif()
    # Macros execute inside the compiler selected for target production. Merely
    # using the same machine architecture does not pair two compiler runtimes.
    unset(_stdx_public_cjc CACHE)
    find_program(_stdx_public_cjc NAMES "cjc${_host_exe_suffix}" NO_CMAKE_FIND_ROOT_PATH REQUIRED)
    get_filename_component(_stdx_public_cjc_real "${_stdx_public_cjc}" REALPATH)
    get_filename_component(_stdx_host_cjc_real "${STDX_HOST_CJC}" REALPATH)
    if(NOT _stdx_public_cjc_real STREQUAL _stdx_host_cjc_real)
        message(FATAL_ERROR
            "STDX_HOST_CANGJIE_HOME must provide the public cjc selected on PATH; "
            "macro producer ${STDX_HOST_CJC} does not match target compiler ${_stdx_public_cjc}")
    endif()
    # Host archive tool (must match the host that produces .a via host cjc), not CMAKE_AR
    # which may point at the cross-target llvm-ar.
    if(CMAKE_HOST_WIN32 AND NOT CMAKE_CROSSCOMPILING AND CMAKE_AR)
        set(STDX_HOST_AR "${CMAKE_AR}")
    elseif(CMAKE_HOST_WIN32)
        find_program(STDX_HOST_AR NAMES llvm-ar ar REQUIRED)
    else()
        find_program(STDX_HOST_AR NAMES ar llvm-ar REQUIRED)
    endif()

    set(STDX_HOST_EXTRACT_OBJECT_SCRIPT "${CMAKE_CURRENT_LIST_DIR}/HostExtractObject.cmake")

    # Both host macro and host package producers must use this same closure.
    # An explicit cjc path alone does not override target CANGJIE_HOME/modules.
    # Do not inherit target loader/module/library paths from the SDK invocation.
    function(stdx_host_compile_environment out_var)
        set(_env
            "CANGJIE_HOME=${STDX_HOST_CANGJIE_HOME}"
            "CANGJIE_PATH=${STDX_HOST_CANGJIE_PATH}")
        set(_libraries "${STDX_HOST_STDX_LIB_DIR}${STDX_HOST_PATH_SEP}${STDX_HOST_CJ_LIB_PATH}${STDX_HOST_PATH_SEP}${STDX_HOST_RUNTIME_LIB_PATH}")
        set(_loader "${STDX_HOST_STDX_LIB_DIR}${STDX_HOST_PATH_SEP}${STDX_HOST_RUNTIME_LIB_DIR}${STDX_HOST_PATH_SEP}${STDX_HOST_CJ_LIB_PATH}")
        if(CMAKE_HOST_WIN32)
            # PATH also locates system executables on Windows. Host entries win;
            # target module and LIBRARY_PATH inputs are still excluded entirely.
            string(APPEND _loader "${STDX_HOST_PATH_SEP}${STDX_HOST_CANGJIE_HOME}/bin${STDX_HOST_PATH_SEP}$ENV{PATH}")
        endif()
        string(REPLACE ";" "\\;" _libraries "${_libraries}")
        string(REPLACE ";" "\\;" _loader "${_loader}")
        list(APPEND _env "LIBRARY_PATH=${_libraries}" "${STDX_HOST_LIB_PATH_ENV}=${_loader}")
        set(${out_var} "${_env}" PARENT_SCOPE)
    endfunction()

    # Host link recipe mirrors MakeCJNATIVEStdSharedLib.cmake, but keyed off CMAKE_HOST_*
    # (not DARWIN/MINGW target flags).
    set(STDX_HOST_BASE_LINK_FLAGS)
    if(CMAKE_HOST_WIN32)
        # -static passes -Bstatic, so Windows DLL imports without .a/.dll.a must use -l:lib<name>.dll.
        set(STDX_HOST_BASE_LINK_LIBS -l:libcangjie-runtime.dll)
    else()
        set(STDX_HOST_BASE_LINK_LIBS -lcangjie-runtime)
    endif()
    # The public GCC toolchain input describes a native build. Never leak a
    # cross-target GCC installation into the separately selected host driver.
    # Host custom commands also bypass directory add_link_options.
    set(_stdx_host_driver_id "")
    if((BUILD_GCC_TOOLCHAIN AND NOT CMAKE_CROSSCOMPILING AND NOT CMAKE_HOST_APPLE) OR
       (CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux" AND EXISTS "${STDX_HOST_CANGJIE_HOME}/third_party/llvm/bin/ld.lld"))
        execute_process(COMMAND "${STDX_HOST_C_COMPILER}" --version
            RESULT_VARIABLE _stdx_host_cc_version_rc
            OUTPUT_VARIABLE _stdx_host_cc_version
            ERROR_VARIABLE _stdx_host_cc_version_error)
        if(NOT _stdx_host_cc_version_rc EQUAL 0)
            if(BUILD_GCC_TOOLCHAIN AND NOT CMAKE_CROSSCOMPILING AND NOT CMAKE_HOST_APPLE)
                message(FATAL_ERROR "Cannot identify host C driver ${STDX_HOST_C_COMPILER}: ${_stdx_host_cc_version_error}")
            endif()
        elseif(_stdx_host_cc_version MATCHES "clang version")
            set(_stdx_host_driver_id Clang)
        elseif(_stdx_host_cc_version MATCHES "Free Software Foundation")
            # The gcc driver may also be installed as cc.
            set(_stdx_host_driver_id GNU)
        endif()
    endif()
    if(BUILD_GCC_TOOLCHAIN AND NOT CMAKE_CROSSCOMPILING AND NOT CMAKE_HOST_APPLE AND _stdx_host_driver_id STREQUAL "Clang")
        list(APPEND STDX_HOST_BASE_LINK_FLAGS "--gcc-toolchain=${BUILD_GCC_TOOLCHAIN}")
    endif()
    set(_stdx_host_link_command "${STDX_HOST_C_COMPILER}")
    set(STDX_HOST_STARTUP_DEPENDS)
    if(CMAKE_HOST_WIN32)
        list(APPEND STDX_HOST_BASE_LINK_FLAGS
            -shared
            -static
            -Wl,--no-insert-timestamp
            -Wl,--export-all-symbols)
        if(EXISTS "${STDX_HOST_CJ_LIB_PATH}/section.o")
            list(APPEND STDX_HOST_BASE_LINK_FLAGS "${STDX_HOST_CJ_LIB_PATH}/section.o")
            list(APPEND STDX_HOST_STARTUP_DEPENDS "${STDX_HOST_CJ_LIB_PATH}/section.o")
        endif()
        list(APPEND STDX_HOST_BASE_LINK_FLAGS
            "${STDX_HOST_CJ_LIB_PATH}/cjstart.o"
            "${STDX_HOST_CJ_LIB_PATH}/cjstartdllentry.o"
            "-Wl,-e,__CJ_DllMainCRTStartupV1")
        list(APPEND STDX_HOST_STARTUP_DEPENDS
            "${STDX_HOST_CJ_LIB_PATH}/cjstart.o"
            "${STDX_HOST_CJ_LIB_PATH}/cjstartdllentry.o")
        list(APPEND STDX_HOST_BASE_LINK_LIBS -lm -lclang_rt-builtins -lpthread)
    elseif(CMAKE_HOST_APPLE)
        list(APPEND STDX_HOST_BASE_LINK_FLAGS
            -dynamiclib
            -rpath @loader_path)
        if(EXISTS "${STDX_HOST_CJ_LIB_PATH}/section.o")
            list(APPEND STDX_HOST_BASE_LINK_FLAGS "${STDX_HOST_CJ_LIB_PATH}/section.o")
            list(APPEND STDX_HOST_STARTUP_DEPENDS "${STDX_HOST_CJ_LIB_PATH}/section.o")
        endif()
        list(APPEND STDX_HOST_BASE_LINK_FLAGS "${STDX_HOST_CJ_LIB_PATH}/cjstart.o")
        list(APPEND STDX_HOST_STARTUP_DEPENDS "${STDX_HOST_CJ_LIB_PATH}/cjstart.o")
    else()
        list(APPEND STDX_HOST_BASE_LINK_FLAGS
            -shared
            -Wl,-z,relro,-z,now,-z,noexecstack)
        if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux")
            stdx_linux_lld_flags(_host_lld_flags "${STDX_HOST_CANGJIE_HOME}" "${_stdx_host_driver_id}")
            if(_host_lld_flags)
                list(APPEND STDX_HOST_BASE_LINK_FLAGS ${_host_lld_flags})
                list(PREPEND _stdx_host_link_command "${CMAKE_COMMAND}" -E env
                    "LD_LIBRARY_PATH=${STDX_HOST_CANGJIE_HOME}/third_party/llvm/lib:$ENV{LD_LIBRARY_PATH}")
            endif()
        endif()
        if(EXISTS "${STDX_HOST_CJ_LIB_PATH}/cjld.shared.lds")
            list(APPEND STDX_HOST_BASE_LINK_FLAGS "-Wl,-T,${STDX_HOST_CJ_LIB_PATH}/cjld.shared.lds")
            list(APPEND STDX_HOST_STARTUP_DEPENDS "${STDX_HOST_CJ_LIB_PATH}/cjld.shared.lds")
        endif()
        list(APPEND STDX_HOST_BASE_LINK_FLAGS
            "${STDX_HOST_CJ_LIB_PATH}/cjstart.o"
            -Wl,--hash-style=both
            -Wl,--no-undefined
            -Wl,--disable-new-dtags
            "-Wl,-rpath=$ORIGIN")
        list(APPEND STDX_HOST_STARTUP_DEPENDS
            "${STDX_HOST_CJ_LIB_PATH}/cjstart.o")
        list(APPEND STDX_HOST_BASE_LINK_LIBS -lm)
    endif()

    # Compile a stdx package for the host (no --target) and link a host shared library.
    # make_host_cangjie_shared_lib(<name> SOURCE_DIR <dir>
    #     [STDX_DEP ...] [STD_LINK ...] [FORCE_LINK_ARCHIVES ...] [FLAGS ...] DEPENDS ...)
    # FORCE_LINK_ARCHIVES: absolute paths (or CMake targets) whole-archived into the host DSO.
    # FLAGS: extra host linker flags (e.g. --exclude-libs after whole-archive).
    function(make_host_cangjie_shared_lib lib_name)
        set(one_value_args SOURCE_DIR)
        set(multi_value_args SOURCES DEPENDS STDX_DEP STD_LINK FORCE_LINK_ARCHIVES FLAGS)
        cmake_parse_arguments(HOSTLIB "" "${one_value_args}" "${multi_value_args}" ${ARGN})

        set(_host_a "${STDX_HOST_STDX_MOD_DIR}/stdx.${lib_name}.a")
        set(_host_cjo "${STDX_HOST_STDX_MOD_DIR}/stdx.${lib_name}.cjo")
        set(_host_o "${STDX_HOST_STDX_MOD_DIR}/${lib_name}.o")
        set(_host_so "${STDX_HOST_STDX_LIB_DIR}/libstdx.${lib_name}${STDX_HOST_SHLIB_SUFFIX}")
        set(_host_target "host_stdx_${lib_name}")
        string(REPLACE "." "_" _host_target "${_host_target}")
        set(_host_extract_dir "${STDX_HOST_STDX_MOD_DIR}/.extract_${_host_target}")

        if(CMAKE_BUILD_TYPE MATCHES "^(Debug|RelWithDebInfo)$")
            set(_host_cjc_opt_flags -g)
            set(_host_debug_or_strip_flags)
            if(NOT CMAKE_HOST_APPLE)
                set(_host_debug_or_strip_flags -g)
            endif()
        else()
            set(_host_cjc_opt_flags -O2)
            set(_host_debug_or_strip_flags)
            if(NOT CMAKE_HOST_APPLE)
                set(_host_debug_or_strip_flags -s)
            endif()
        endif()

        set(_host_link_flags ${STDX_HOST_BASE_LINK_FLAGS})
        if(CMAKE_HOST_APPLE)
            list(APPEND _host_link_flags
                -install_name "@rpath/libstdx.${lib_name}${STDX_HOST_SHLIB_SUFFIX}")
        endif()
        list(APPEND _host_link_flags ${_host_debug_or_strip_flags})

        set(_host_force_link)
        foreach(_archive IN LISTS HOSTLIB_FORCE_LINK_ARCHIVES)
            set(_archive_path "${_archive}")
            if(TARGET ${_archive})
                set(_archive_path "$<TARGET_FILE:${_archive}>")
            endif()
            if(CMAKE_HOST_APPLE)
                list(APPEND _host_force_link -force_load "${_archive_path}")
            else()
                list(APPEND _host_force_link
                    -Wl,--whole-archive "${_archive_path}" -Wl,--no-whole-archive)
            endif()
        endforeach()
        list(APPEND _host_force_link ${HOSTLIB_FLAGS})

        set(_host_link_libs)
        set(_host_depends ${HOSTLIB_DEPENDS})
        foreach(_dep IN LISTS HOSTLIB_STDX_DEP)
            if(CMAKE_HOST_WIN32)
                list(APPEND _host_link_libs "-l:libstdx.${_dep}.dll")
            else()
                list(APPEND _host_link_libs "-lstdx.${_dep}")
            endif()
            string(REPLACE "." "_" _dep_target "host_stdx_${_dep}")
            list(APPEND _host_depends ${_dep_target})
        endforeach()
        foreach(_std IN LISTS HOSTLIB_STD_LINK)
            if(CMAKE_HOST_WIN32)
                list(APPEND _host_link_libs "-l:libcangjie-${_std}.dll")
            else()
                list(APPEND _host_link_libs "-lcangjie-${_std}")
            endif()
        endforeach()
        list(APPEND _host_link_libs ${STDX_HOST_BASE_LINK_LIBS})

        set(_host_sources)
        foreach(_source IN LISTS HOSTLIB_SOURCES)
            if(IS_ABSOLUTE "${_source}")
                list(APPEND _host_sources "${_source}")
            else()
                list(APPEND _host_sources "${HOSTLIB_SOURCE_DIR}/${_source}")
            endif()
        endforeach()
        if(NOT _host_sources)
            file(GLOB _host_sources CONFIGURE_DEPENDS "${HOSTLIB_SOURCE_DIR}/*.cj")
        endif()
        cj_resolve_depends(_host_depends_files ${_host_depends})
        stdx_host_compile_environment(_host_compile_env)

        # With VERBATIM, write "-L${path}" (quotes are CMake delimiters). Do not use
        # -L"${path}" — that embeds literal quotes into the linker argument.
        add_custom_command(
            OUTPUT ${_host_so}
            BYPRODUCTS ${_host_a} ${_host_cjo} ${_host_o}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${STDX_HOST_STDX_MOD_DIR}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${STDX_HOST_STDX_LIB_DIR}
            # 1) host cjc -> static archive (.a)
            COMMAND ${CMAKE_COMMAND} -E env
                ${_host_compile_env}
                ${CMAKE_CANGJIE_COMPILER_LAUNCHER} "${STDX_HOST_CJC}"
                --no-sub-pkg
                --trimpath ${CMAKE_SOURCE_DIR}/src/
                --output-type=staticlib
                --apc=1
                -Woff=all
                ${_host_cjc_opt_flags}
                ${_host_sources}
                --output ${_host_a}
            # 2) host ar -> object (.o)
            COMMAND ${CMAKE_COMMAND}
                -DHOST_AR=${STDX_HOST_AR}
                -DARCHIVE=${_host_a}
                -DOUTPUT_O=${_host_o}
                -DEXTRACT_DIR=${_host_extract_dir}
                -P ${STDX_HOST_EXTRACT_OBJECT_SCRIPT}
            # 3) host C compiler -> shared library (.so / .dylib / .dll)
            COMMAND ${_stdx_host_link_command}
                ${_host_link_flags}
                -o ${_host_so}
                ${_host_o}
                ${_host_force_link}
                -L${STDX_HOST_STDX_LIB_DIR}
                -L${STDX_HOST_RUNTIME_LIB_PATH}
                -L${STDX_HOST_CJ_LIB_PATH}
                ${_host_link_libs}
            DEPENDS ${_host_depends_files} ${_host_sources} ${HOSTLIB_SOURCE_DIR}
                ${STDX_HOST_STARTUP_DEPENDS}
                ${STDX_HOST_EXTRACT_OBJECT_SCRIPT} ${STDX_HOST_CJC}
            COMMENT "Generating host libstdx.${lib_name}${STDX_HOST_SHLIB_SUFFIX}"
            VERBATIM)

        add_custom_target(${_host_target} ALL DEPENDS ${_host_so})
        set_target_properties(${_host_target} PROPERTIES CJ_LIB_OUTPUT_FILE ${_host_so})
    endfunction()

    # Host-arch static archive of the private flatbuffers package (for FORCE_LINK into host DSOs).
    # Target-arch libcangjie-flatbuffers.a cannot be linked into a host .so/.dylib/.dll.
    function(make_host_cangjie_flatbuffers_archive)
        set(_fb_src "${STDX_HOST_CANGJIE_HOME}/third_party/flatbuffers/cangjie")
        if(NOT EXISTS "${_fb_src}")
            message(FATAL_ERROR "Host flatbuffers sources not found: ${_fb_src}")
        endif()
        set(_host_fb_a "${STDX_HOST_CANGJIE_PATH}/flatbuffers.a")
        set(_host_fb_cjo "${STDX_HOST_CANGJIE_PATH}/flatbuffers.cjo")
        set(_host_fb_lib "${STDX_HOST_STDX_LIB_DIR}/libcangjie-flatbuffers.a")
        set(_host_fb_extract "${STDX_HOST_STDX_MOD_DIR}/.extract_host_flatbuffers")
        set(_host_fb_o "${STDX_HOST_STDX_MOD_DIR}/flatbuffers.o")

        if(CMAKE_BUILD_TYPE MATCHES "^(Debug|RelWithDebInfo)$")
            set(_host_fb_opt -g)
        else()
            set(_host_fb_opt -O2)
        endif()

        file(GLOB _host_fb_sources CONFIGURE_DEPENDS "${_fb_src}/*.cj")
        stdx_host_compile_environment(_host_fb_env)

        add_custom_command(
            OUTPUT ${_host_fb_lib}
            BYPRODUCTS ${_host_fb_a} ${_host_fb_cjo} ${_host_fb_o}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${STDX_HOST_STDX_MOD_DIR}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${STDX_HOST_STDX_LIB_DIR}
            COMMAND ${CMAKE_COMMAND} -E env
                ${_host_fb_env}
                ${CMAKE_CANGJIE_COMPILER_LAUNCHER} "${STDX_HOST_CJC}"
                --no-sub-pkg
                --trimpath ${_fb_src}/
                --output-type=staticlib
                --apc=1
                -Woff=all
                ${_host_fb_opt}
                -p ${_fb_src}
                --output ${_host_fb_a}
            COMMAND ${CMAKE_COMMAND}
                -DHOST_AR=${STDX_HOST_AR}
                -DARCHIVE=${_host_fb_a}
                -DOUTPUT_O=${_host_fb_o}
                -DEXTRACT_DIR=${_host_fb_extract}
                -P ${STDX_HOST_EXTRACT_OBJECT_SCRIPT}
            COMMAND ${STDX_HOST_AR} rcs ${_host_fb_lib} ${_host_fb_o}
            DEPENDS ${_host_fb_sources} ${_fb_src}
                ${STDX_HOST_EXTRACT_OBJECT_SCRIPT} ${STDX_HOST_CJC}
            COMMENT "Generating host libcangjie-flatbuffers.a"
            VERBATIM)

        add_custom_target(host_cangjie_flatbuffers ALL DEPENDS ${_host_fb_lib})
        set_target_properties(host_cangjie_flatbuffers PROPERTIES CJ_LIB_OUTPUT_FILE ${_host_fb_lib})
        set(STDX_HOST_FLATBUFFERS_ARCHIVE "${_host_fb_lib}" PARENT_SCOPE)
    endfunction()
endif()
