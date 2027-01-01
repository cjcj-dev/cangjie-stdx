# Cangjie stdx

[中文](README_zh.md) · [API reference](doc/summary_cjnative_EN.md) · [Package list](doc/libs_stdx_en/libs_overview.md#package-list)

`stdx` extends Cangjie with packages for HTTP, TLS, compression, encoding, cryptography, logging, concurrency and testing.

![Architecture of the stdx packages](figures/stdx_Architecture_Diagram_en.png)

## Repository layout

- `src/` contains the stdx packages and WASI implementations.
- `build/` and `third_party/` contain build scripts, toolchain settings and dependency build rules.
- `schema/` contains the FlatBuffers schema for syntax trees. The SDK supplies the CHIR schema.
- `src/stdx/` packages keep their unit tests in `*_test.cj`. `tests/` contains build, schema, native ABI and WASI checks.
- `doc/` and `figures/` contain reference documentation and architecture diagrams.

## Build from source

Use a matching Cangjie SDK with the FlatBuffers tools and CHIR schema. API and ABI compatibility can vary across versions.

### Linux x86_64

Install Clang and the OpenSSL 3 development files. Then run `cjpm build` from the repository root:

```bash
source /path/to/cangjie/envsetup.sh
cjpm build
```

[build.cj](build.cj) compiles the native code and, after the Cangjie packages are built, writes the SDK layout to `target/linux_x86_64_cjnative/`: `static/stdx`, `static-static-link-extern/stdx` and `dynamic/stdx`. These environment variables change its inputs:

| Variable | Purpose |
| --- | --- |
| `OPENSSL_INCLUDE_DIR`, `OPENSSL_ROOT_DIR` | OpenSSL 3 headers. Without them, pkg-config and the standard paths are searched |
| `STDX_ZLIB_SOURCE_DIR` | zlib source tree. Without it, `third_party/zlib` is used, or the pinned revision is fetched with git |
| `STDX_CC`, `STDX_CXX`, `STDX_AR` | Native toolchain. Without them, `CC`, `CXX` and `AR` are used, then clang |
| `STDX_SYSROOT` | Sysroot for cross builds |
| `STDX_TARGET`, `STDX_TARGET_DIR` | Target triple and output directory, if they can't be read from the cjpm command line (always on Windows) |

### Cross builds

`build.cj` selects sources and flags for Linux, macOS, Windows, OpenHarmony and WASI triples, for example `cjpm build --target wasm32-wasi`. See the [WASI 0.2](tests/wasip2/README.md) and [WASI 0.3](tests/wasip3/README.md) HTTP checks for host requirements.

### Tests

Run `cjpm test` from the repository root. The hook stages package sources in `build/packages`; edit the originals in `src/stdx`. Run `node scripts/check-public-api.mjs` to compare public declarations with the registry.

The contract token helpers and the two compiler plugins are outside the package tree discovered by cjpm. On Linux, after `cjpm build`, run their tests separately:

```bash
cjc --test --no-sub-pkg -p src/stdx/contract/macros/tokens -o target/tokens_test
target/tokens_test
lib="$PWD/target/linux_x86_64_cjnative/dynamic/stdx"
for plugin in collect_aspects weave_aspects; do
    cjc --test --no-sub-pkg -p "src/stdx/aspect_cj/plugins/$plugin" --import-path "$lib" \
        -L "$lib" -lstdx.aspect_cj -lstdx.chir -lstdx.plugin.manager -o "target/${plugin}_test"
    LD_LIBRARY_PATH="$lib:$LD_LIBRARY_PATH" "target/${plugin}_test"
done
```

### Using cjpm

When building stdx with cjpm, only `stdx.encoding.json` enables local mode because it uses local-mode syntax. Since the compiler rejects local mode with mock enabled, cjpm compiles this package with `--mock=off` even during `cjpm build --mock` or `cjpm test`. You can mock classes in other packages, but not in `stdx.encoding.json`.

## Instructions for use

### Import stdx

Run `cjc --version` to find your target. In your application's `cjpm.toml`, specify the target and the path to either the dynamic or static libraries. This example uses the Windows x86_64 dynamic libraries.

```toml
[target.x86_64-w64-mingw32.bin-dependencies]
  path-option = ["D:\\cangjiestdx\\windows_x86_64_cjnative\\dynamic\\stdx"]
```

> **Platform notes**
>
> - `cjpm.toml` is the configuration file of the Cangjie package management tool CJPM. For details, please refer to the Cangjie Programming Language Tool User Guide.
> - The configuration method is the same for Windows, Linux, and macOS.
> - On macOS, using stdx may trigger a popup warning about unknown source or inability to detect malware. After extracting stdx, you can run `xattr -dr com.apple.quarantine <stdx extraction path> &> /dev/null || true` in the terminal to remove the quarantine attribute. For example: `xattr -dr com.apple.quarantine ~/Downloads/darwin_x86_64_cjnative/ &> /dev/null || true`
> - If you import the static library of `stdx` and use the crypto and net packages, you need to add `-lcrypt32` to `compile-option` on `Windows`.
> - When using dynamic `stdx` binaries (`.so`/`.dll`), OpenSSL is resolved at runtime via `dlopen/dlsym` (Unix-like) or `LoadLibrary/GetProcAddress` (Windows); linking OpenSSL statically (`.a`/`.lib`) into the application will not be used by this runtime resolver.
> - On `Linux`, the default static `stdx` libraries use an OpenSSL resolver in `auto` mode: they prefer directly linked OpenSSL symbols, and fall back to `dlopen/dlsym` only when needed. If the fallback may be used, add `-ldl`.
> - When linking OpenSSL statically for the default `auto` static libraries, `--whole-archive` is only needed if you want to force `libssl.a` and `libcrypto.a` into the final executable; otherwise the fallback path may still try to load system `libssl/libcrypto`.
> - For `static-static-link-extern/stdx`, do not use `--whole-archive` or `-force_load` as the default. Place the OpenSSL archive inputs (`libssl.a` and `libcrypto.a`) after `stdx` libraries that reference them so the linker pulls only the required objects.
> - In cross-compilation scenarios, if there is a need to develop custom macro packages and their business logic must rely on stdx for implementation, the stdx path for the local development platform must also be configured in addition to that for the target runtime platform.

**Default `static/stdx` auto resolver example**: after configuring the `stdx` static library path through `cjpm.toml` or your existing build command, set `STATIC_OPENSSL_DIR` to the directory that stores OpenSSL static libraries. The following command shows only the OpenSSL archive link options and forces the OpenSSL archives into the final executable.

```bash
export STATIC_OPENSSL_DIR=/path/to/openssl/lib

# GNU ld
cjc main.cj \
    --link-option "-Bstatic" \
    --link-option "--whole-archive" \
    --link-option "${STATIC_OPENSSL_DIR}/libssl.a" \
    --link-option "${STATIC_OPENSSL_DIR}/libcrypto.a" \
    --link-option "--no-whole-archive" \
    --link-option "-Bdynamic"

# Apple ld64
cjc main.cj \
    --link-option "-force_load" \
    --link-option "${STATIC_OPENSSL_DIR}/libssl.a" \
    --link-option "-force_load" \
    --link-option "${STATIC_OPENSSL_DIR}/libcrypto.a"
```

For `static-static-link-extern/stdx`, after configuring the `stdx` static library path through `cjpm.toml` or your existing build command, provide the OpenSSL archives normally. The following command shows only the OpenSSL archive link options:

```bash
export STATIC_OPENSSL_DIR=/path/to/openssl/lib

cjc main.cj \
    --link-option "${STATIC_OPENSSL_DIR}/libssl.a" \
    --link-option "${STATIC_OPENSSL_DIR}/libcrypto.a"
```

### Installed Binary Layout

The following uses the installed `stdx` on Linux/cjnative as an example to illustrate its binary layout.

- `dynamic/stdx`: dynamic libraries and related runtime artifacts
- `static/stdx`: default static libraries and FFI archives
- `static-static-link-extern/stdx`: static libraries exposed for external static linking

The installed package should be documented against these output directories instead of intermediate files under `build_temp`.

### OpenSSL Static Linking Layout

For Linux/cjnative, the installed static package layout distinguishes two OpenSSL-linking behaviors by directory:

- `static/stdx`: the default static-library directory
- `static-static-link-extern/stdx`: the directory for external static linking

Key differences:

- Libraries from `static/stdx` may fall back to runtime OpenSSL loading when necessary.
- Libraries from `static-static-link-extern/stdx` do not use `dlopen/dlsym` fallback and do not depend on system OpenSSL discovery at runtime.
- When using `static-static-link-extern/stdx`, the final application link step must provide the required `libssl.a` and `libcrypto.a`.
- If the linked OpenSSL archive is missing required symbols, the build fails at final link time instead of falling back at runtime.

Version reminder:

- `stdx` expects an OpenSSL 3.x dependency set. If the OpenSSL version is too low, required symbols may be missing and the build or runtime may fail.
- Do not mix different OpenSSL major versions across compile, link, and runtime stages. For example, compiling against OpenSSL 3 headers but linking or loading OpenSSL 1.1 can lead to missing symbols, ABI mismatch, or undefined behavior.
- When using `static-static-link-extern/stdx`, make sure `libssl.a` and `libcrypto.a` come from the same OpenSSL build and version.
- When using `dynamic/stdx` or libraries from `static/stdx`, make sure the runtime-loaded `libssl` and `libcrypto` files are from the same OpenSSL version family.

Suggested handling:

- If the OpenSSL version is too low, upgrade to a complete OpenSSL 3.x release first, then rebuild or relink the application.
- If compile-time headers, link-time archives, and runtime dynamic libraries are not from the same version family, replace them with artifacts from one consistent OpenSSL installation.
- If you use `static-static-link-extern/stdx`, clean the old link inputs and relink with one matching pair of `libssl.a` and `libcrypto.a`.
- When using `static-static-link-extern/stdx`, the final link step must provide the OpenSSL symbols required by the `stdx` static libraries that participate in linking.
- If you use a trimmed OpenSSL archive with `static-static-link-extern/stdx` and the final link reports missing OpenSSL symbols, it means the current `stdx` link set still requires those symbols. Add back the corresponding real implementations in `libssl.a` or `libcrypto.a`.
- Do not decide trimming only from the application's direct OpenSSL usage. Also check whether the linked `stdx` static libraries still reference additional OpenSSL symbols.
- Do not use hand-written empty implementations to bypass these link errors. An empty implementation may satisfy the linker, but it does not provide correct runtime behavior and may cause leaks, state corruption, functional errors, or security problems.
- If you use `dynamic/stdx` or `static/stdx`, remove conflicting old `libssl` and `libcrypto` files from the runtime search path and keep only the intended OpenSSL 3.x library set visible to the loader.
- If you encounter missing-symbol errors, first verify the exact library files that are being linked or loaded, then check whether they all come from the same OpenSSL version and architecture.

Typical OpenSSL-related libraries affected by this distinction include:

- `libstdx.crypto.digest.a`
- `libstdx.crypto.keys.a`
- `libstdx.crypto.crypto.a`
- `libstdx.crypto.x509.a`
- `libstdx.net.tls.a`

Use `static-static-link-extern/stdx` when you want an explicit static-link contract with OpenSSL and do not want runtime fallback behavior. In this mode, OpenSSL archive location is controlled by the application's existing link flags such as `-L` and `link-option`.

### Static linking on Linux

Add the static library directory to your application's `cjpm.toml`, adjusting the path for your installation. For the default OpenSSL runtime fallback, add `-ldl` to `compile-option` in the existing `[package]` section.

```toml
[target.x86_64-unknown-linux-gnu.bin-dependencies]
  path-option = ["/path/to/cangjie-stdx/target/linux_x86_64_cjnative/static/stdx"]
```

This example imports `ServerBuilder` from `stdx.net.http` and serves a response at `http://127.0.0.1:8080/index`.

```cangjie
package test

import stdx.net.http.ServerBuilder

main() {
    let server = ServerBuilder().addr("127.0.0.1").port(8080).build()
    server.distributor.register("/index", {ctx =>
        ctx.responseBuilder.body("Hello 仓颉!")
    })
    server.serve()
}
```

### Configure stdx source dependencies

See the [source integration guide](doc/libs_stdx_en/source_code_dependency.md).

## License

See the [project license](LICENSE).

## Contribution Guidelines

Developers are welcome to make contributions in any form, including but not limited to code, documentation, and issues.
