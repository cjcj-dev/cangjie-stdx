# 仓颉编程语言 stdx

[English](README.md) · [API 参考](doc/summary_cjnative.md) · [包列表](doc/libs_stdx/libs_overview.md#包列表)

`stdx` 是仓颉的扩展库，提供 HTTP、TLS、压缩、编解码、密码学、日志、并发和测试等功能。

![stdx 架构图](figures/stdx_Architecture_Diagram_zh.png)

## 目录结构

- `src/` 包含 stdx 源码及 WASI 平台实现。
- `build/` 和 `third_party/` 包含构建脚本、工具链配置和第三方依赖的构建规则。
- `schema/` 包含语法树的 FlatBuffers 定义。CHIR 定义由 SDK 提供。
- `tests/` 包含构建、回归和平台测试。
- `doc/` 和 `figures/` 包含参考文档和架构图。

## 编译构建

请使用与本仓库匹配的仓颉 SDK，确保其中包含 FlatBuffers 工具和 CHIR 定义。不同版本间的 API 和 ABI 可能不兼容。

### Linux x86_64

安装 Python 3、CMake、Ninja、Clang 和 OpenSSL 3 开发包后，在仓库根目录运行以下命令。请根据实际安装位置调整 SDK 和 OpenSSL 路径。

```bash
source /path/to/cangjie/envsetup.sh
cjc --version
python3 build.py clean
python3 build.py build -t release --include="$CANGJIE_HOME/include" \
    --target-lib=/usr/lib/x86_64-linux-gnu \
    --build-args=--experimental --build-args=--enable-local-mode \
    --build-args=--cfg --build-args=local_mode_api=on --jobs 6
python3 build.py install
```

默认安装目录为 `target/linux_x86_64_cjnative/`。运行 `python3 build.py build --help` 查看其他选项。

### 从 Linux 交叉编译到 Apple 平台

在 Linux 上构建 macOS 版本时，需要将 macOS SDK 和目标平台的 OpenSSL 3 复制到 Linux 主机。`CANGJIE_HOME` 和 `STDX_HOST_CANGJIE_HOME` 指向同时包含目标平台标准库的 Linux SDK。还需要 LLVM 的 `clang`、`ld64.lld` 和二进制工具：

```shell
python3 build.py build -t release --target darwin-aarch64 --target-toolchain=<LLVM bin 目录> --target-sysroot=<MacOSX.sdk 路径> --target-lib=<macOS 版 openssl lib 目录>
```

Intel Mac 使用 `--target darwin-x86_64`。未指定 `--target-toolchain` 时，由 `CC` 和 `CXX` 选择编译器。环境变量 `CMAKE_AR`、`CMAKE_RANLIB`、`CMAKE_STRIP`、`CMAKE_INSTALL_NAME_TOOL` 和 `CMAKE_LINKER` 可分别覆盖对应工具。`OPENSSL_ROOT_DIR` 可代替 `--target-lib`。`ios-*` 目标以同样方式接受 iOS SDK。

### 使用 cjpm

请使用 [build.py](build.py) 构建发布包。当前在仓库根目录执行 `cjpm build` 会因 `stdx.unittest.concurrent` 缺少类型定义而失败。使用 CJPM 的应用可以按下文示例导入已安装的库。

从源码构建时，CJPM 通过 [build.cj](build.cj) 调用 [cjpm_build.py](cjpm_build.py)。所需工具见[构建依赖](doc/libs_stdx/source_code_dependency.md#依赖)。

使用 cjpm 构建 stdx 时，只有 `stdx.encoding.json` 包使用了 local mode 语法并开启该模式。由于编译器不允许同时开启 local mode 和 mock，即使执行 `cjpm build --mock` 或 `cjpm test`，cjpm 也会使用 `--mock=off` 编译该包。因此，其他包中的类仍可被 mock，`stdx.encoding.json` 中的类无法被 mock。

## 使用指导

### 导入 stdx

运行 `cjc --version` 查看目标平台。在应用的 `cjpm.toml` 中填写对应的目标平台和动态库或静态库目录。以下示例使用 Windows x86_64 动态库。

```toml
[target.x86_64-w64-mingw32.bin-dependencies]
  path-option = ["D:\\cangjiestdx\\windows_x86_64_cjnative\\dynamic\\stdx"]
```

> **说明：**
>
> - `cjpm.toml` 是仓颉包管理工具 CJPM 的配置文件，详情请参见《仓颉编程语言工具使用指南》。
> - Windows、Linux、macOS 的配置方式相同。
> - macOS 使用 stdx 可能弹出未知来源或者无法检测是否包含恶意软件等弹框，可以在解压 stdx 后，终端执行 `xattr -dr com.apple.quarantine <stdx 解压路径> &> /dev/null || true` 来移除隔离属性。例如：`xattr -dr com.apple.quarantine ~/Downloads/darwin_x86_64_cjnative/ &> /dev/null || true`
> - 如果导入 `stdx` 的静态库并使用 crypto、net 包：`Windows` 需要在 `compile-option` 里额外添加 `-lcrypt32`。
> - 使用 `stdx` 动态二进制（`.so`/`.dll`）时，OpenSSL 会通过运行时加载方式解析：类 Unix 使用 `dlopen/dlsym`，Windows 使用 `LoadLibrary/GetProcAddress`；此时即使应用侧以静态方式链接 OpenSSL（`.a`/`.lib`），也不会被该运行时解析路径直接使用。
> - `Linux` 下默认静态 `stdx` 使用 OpenSSL 解析 `auto` 模式：优先直连 OpenSSL 符号，必要时才回退到 `dlopen/dlsym`；如果可能走回退路径，需要额外添加 `-ldl`。
> - 对默认 `auto` 静态库以静态方式链接 OpenSSL（`.a`）时，只有在需要强制把 `libssl.a` 和 `libcrypto.a` 拉入最终可执行文件时才需要使用 `--whole-archive`；否则回退路径仍可能尝试加载系统的 `libssl/libcrypto`。
> - 对 `static-static-link-extern/stdx`，不应默认使用 `--whole-archive` 或 `-force_load`。请将 OpenSSL 静态归档输入（`libssl.a` 和 `libcrypto.a`）放在引用它们的 `stdx` 静态库之后，由链接器按需拉入对象。
> - 在交叉编译的场景下，如果有自行开发宏包的需求，且需要依赖 stdx 实现宏包中的业务逻辑，那么除了目标运行平台以外，还需要配置本地开发平台的 stdx 路径。

**默认 `static/stdx` auto 解析示例**: 通过 `cjpm.toml` 或实际构建命令配置好 `stdx` 静态库路径后，将 `STATIC_OPENSSL_DIR` 设置为 OpenSSL 静态库所在目录。以下命令只展示 OpenSSL 静态归档链接参数，并会强制将 OpenSSL 静态归档拉入最终可执行文件。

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

对 `static-static-link-extern/stdx`，通过 `cjpm.toml` 或实际构建命令配置好 `stdx` 静态库路径后，正常提供 OpenSSL 静态归档即可。以下命令只展示 OpenSSL 静态归档链接参数：

```bash
export STATIC_OPENSSL_DIR=/path/to/openssl/lib

cjc main.cj \
    --link-option "${STATIC_OPENSSL_DIR}/libssl.a" \
    --link-option "${STATIC_OPENSSL_DIR}/libcrypto.a"
```

### 已安装二进制目录

以下以 Linux/cjnative 平台下已安装的 `stdx` 为例，说明其产物目录结构。

- `dynamic/stdx`：动态库及相关运行时产物
- `static/stdx`：默认静态库和 FFI 归档
- `static-static-link-extern/stdx`：对外静态链接使用的静态库目录

### OpenSSL 静态链接目录

已安装静态产物通过目录来区分两种 OpenSSL 链接方式：

- `static/stdx`：默认静态库目录
- `static-static-link-extern/stdx`：对外静态链接使用的静态库目录

主要差异如下：

- `static/stdx` 中的库在必要时可能回退到运行时 OpenSSL 加载。
- `static-static-link-extern/stdx` 中的库不走 `dlopen/dlsym` 回退，也不依赖运行时的系统 OpenSSL 发现逻辑。
- 使用 `static-static-link-extern/stdx` 时，最终应用链接阶段必须显式提供所需的 `libssl.a` 和 `libcrypto.a`。
- 如果提供的 OpenSSL 静态归档缺少 `stdx` 所需符号，会在最终链接阶段直接失败，而不是在运行时回退。

版本提醒：

- `stdx` 依赖 `OpenSSL 3.x`。如果 OpenSSL 版本过低，可能缺少所需符号，导致构建失败或运行时报错。
- 不要在编译、链接和运行阶段混用不同大版本的 OpenSSL。例如，使用 OpenSSL 3 头文件编译，但在链接或运行时接入 OpenSSL 1.1，可能导致符号缺失、ABI 不匹配或未定义行为。
- 使用 `static-static-link-extern/stdx` 时，请确保 `libssl.a` 和 `libcrypto.a` 来自同一次 OpenSSL 构建和同一个版本。
- 使用 `dynamic/stdx` 或 `static/stdx` 中的库时，请确保运行时加载的 `libssl` 和 `libcrypto` 来自同一 OpenSSL 版本系列。

处理策略：

- 如果 OpenSSL 版本过低，先升级到完整的 OpenSSL 3.x 版本，再重新构建或重新链接应用。
- 如果编译期头文件、链接期静态库、运行期动态库不属于同一版本系列，请统一替换为同一套 OpenSSL 安装产物。
- 如果使用 `static-static-link-extern/stdx`，请清理旧的链接输入，并使用同一版本、同一次构建产出的 `libssl.a` 和 `libcrypto.a` 重新链接。
- 使用 `static-static-link-extern/stdx` 时，最终链接阶段需要由用户提供当前参与链接的 `stdx` 静态库所依赖的 OpenSSL 符号。
- 如果在 `static-static-link-extern/stdx` 场景下使用了裁剪版 OpenSSL 静态库，并且最终链接报缺少 OpenSSL 符号，说明当前参与链接的这部分 `stdx` 仍然需要这些符号。
- 不要只根据应用代码直接使用的 OpenSSL 符号来决定裁剪范围；还应检查当前参与链接的 `stdx` 静态库是否仍然引用了其他 OpenSSL 符号。
- 不建议通过手工编写空实现来绕过这类链接错误。空实现只能让链接通过，不能保证运行时语义正确，可能导致资源泄漏、状态损坏、功能错误或安全问题，请开发者慎重考虑此行为。
- 如果使用 `dynamic/stdx` 或 `static/stdx`，请从运行时搜索路径中移除冲突的旧版 `libssl` 和 `libcrypto`，只保留目标 OpenSSL 3.x 动态库可见。
- 如果遇到缺符号错误，先确认实际参与链接或实际被加载的库文件，再检查这些文件的版本和架构是否一致。

受该区分影响的典型 OpenSSL 相关静态库包括：

- `libstdx.crypto.digest.a`
- `libstdx.crypto.keys.a`
- `libstdx.crypto.crypto.a`
- `libstdx.crypto.x509.a`
- `libstdx.net.tls.a`

当你希望 OpenSSL 依赖边界固定、且不接受运行时回退行为时，应使用 `static-static-link-extern/stdx` 这一套静态库。在这种模式下，OpenSSL 静态库目录由应用侧现有链接参数控制，例如 `-L`、`link-option`。

### Linux 静态链接示例

在应用的 `cjpm.toml` 中配置静态库目录，将示例路径替换为本机安装路径。使用默认的 OpenSSL 动态加载回退机制时，请在现有的 `[package]` 配置中为 `compile-option` 添加 `-ldl`。

```toml
[target.x86_64-unknown-linux-gnu.bin-dependencies]
  path-option = ["/path/to/cangjie-stdx/target/linux_x86_64_cjnative/static/stdx"]
```

以下示例从 `stdx.net.http` 导入 `ServerBuilder`，在本机的 `http://127.0.0.1:8080/index` 提供服务。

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

### 配置 stdx 源码依赖

除了集成 stdx 二进制外，stdx 目前支持源码依赖，详细使用见 [源码集成指导](./doc/libs_stdx/source_code_dependency.md)

## License 许可

请参阅[项目许可证](LICENSE)和[第三方软件声明](Open_Source_Software_Notice.docx)。

## 参与贡献

欢迎开发者们提供任何形式的贡献，包括但不限于代码、文档、issue 等。
