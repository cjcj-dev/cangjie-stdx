# Use the SDK linker for protected TypeInfo relocations. GCC accepts a linker
# name only, so put the SDK ahead of any later toolchain -B directories.
function(stdx_linux_lld_flags output sdk driver)
    set(flags)
    set(bin "${sdk}/third_party/llvm/bin")
    if(EXISTS "${bin}/ld.lld")
        if(driver STREQUAL "Clang")
            list(APPEND flags "-fuse-ld=${bin}/ld.lld")
        elseif(driver STREQUAL "GNU")
            list(APPEND flags "-B${bin}/" -fuse-ld=lld)
        endif()
    endif()
    set(${output} "${flags}" PARENT_SCOPE)
endfunction()
