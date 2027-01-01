/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * pre-build   compiles the C/C++ glue listed in nativeUnits() into
 *             build-script-cache/native/<platform>/ and prints the cjpm:: directives.
 * post-build  stages <target-dir>/<platform>/{static,static-static-link-extern,dynamic}/stdx.
 *
 * Environment:
 *   STDX_TARGET, STDX_TARGET_DIR      override the values taken from the cjpm command line
 *   STDX_CC, STDX_CXX, STDX_AR        native tools (then CC, CXX, CJPM_AR or AR, then clang)
 *   STDX_SYSROOT                      sysroot for cross compilation
 *   STDX_DARWIN_LD, STDX_DARWIN_RT    Mach-O linker and compiler-rt archive (link only)
 *   STDX_NATIVE_ONLY=1                stop after the C/C++ glue
 *   OPENSSL_INCLUDE_DIR, OPENSSL_ROOT_DIR, STDX_ZLIB_SOURCE_DIR
 *   NUM_JOBS                          number of parallel compiler processes
 */

import std.collection.*
import std.convert.*
import std.env.*
import std.fs.*
import std.io.*
import std.process.*
import std.sort.*

@When[os == "Windows"]
let HOST_EXE = ".exe"

@When[os != "Windows"]
let HOST_EXE = ""

@When[os == "Linux"]
let hostOs = "unknown-linux-gnu"

@When[os == "macOS"]
let hostOs = "apple-darwin"

@When[os == "Windows"]
let hostOs = "w64-mingw32"

@When[arch == "x86_64"]
let hostArch = "x86_64"

@When[arch == "aarch64"]
let hostArch = "aarch64"

@When[os != "Windows"]
foreign func getppid(): Int32

@When[os != "Windows"]
func parentPid(): Int64 {
    Int64(unsafe { getppid() })
}

@When[os == "Windows"]
func parentPid(): Int64 {
    0
}

let NATIVE_ROOT = "build-script-cache/native"
let PACKAGE_ROOT = "build/packages"
let HOST_TRIPLE = "${hostArch}-${hostOs}"
let OPENSSL_FFI = "cangjie-dynamicLoader-opensslFFI"
let ZLIB_REPOSITORY = "https://gitcode.com/openharmony/third_party_zlib.git"
let ZLIB_REVISION = "0a0c45d7e478826b59e67cc613be3e4b6957432c"

class BuildError <: Exception {
    init(message: String) {
        super(message)
    }
}

func env(names: Array<String>): ?String {
    for (name in names) {
        let value = getVariable(name) ?? ""
        if (!value.isEmpty()) {
            return value.replace("\\", "/")
        }
    }
    return None
}

func sdkHome(): String {
    env(["CJPM_SDK_ROOT", "CANGJIE_HOME"]) ?? throw BuildError("CANGJIE_HOME is not set")
}

func compilerPath(): String {
    env(["CJPM_CJC"]) ?? (sdkHome() + "/bin/cjc" + HOST_EXE)
}

func flatbuffersDir(triple: String): String {
    "build-script-cache/flatbuffers-private/${triple}/flatbuffers"
}

func darwinLinkOptions(arguments: ArrayList<String>): Unit {
    if (let Some(ld) <- env(["STDX_DARWIN_LD"])) {
        arguments.add("--ld-path=" + ld)
    }
    if (let Some(rt) <- env(["STDX_DARWIN_RT"])) {
        arguments.add(rt)
    }
}

func runChecked(command: String, arguments: Array<String>): Unit {
    let (code, out, err) = executeWithOutput(command, arguments)
    if (code != 0) {
        throw BuildError("${command} ${String.join(arguments, delimiter: " ")}\nexit ${code}\n" +
            String.fromUtf8(out) + String.fromUtf8(err))
    }
}

func capture(command: String, arguments: Array<String>): ?String {
    try {
        let (code, out, _) = executeWithOutput(command, arguments)
        if (code == 0) {
            return String.fromUtf8(out).trimAscii()
        }
    } catch (_: ProcessException) {
        // Optional tool not available; let the caller try the next candidate.
        return None
    }
    return None
}

func ensureDirectory(path: String): Unit {
    if (!exists(path)) {
        Directory.create(path, recursive: true)
    }
}

func resetDirectory(path: String): Unit {
    if (exists(path)) {
        remove(path, recursive: true)
    }
    Directory.create(path, recursive: true)
}

func listFiles(path: String): ArrayList<String> {
    let names = ArrayList<String>()
    for (info in Directory.readFrom(path)) {
        if (info.isRegular()) {
            names.add(info.name)
        }
    }
    sort(names)
    return names
}

/* ---------- the cjpm invocation that started this script ---------- */

struct Invocation {
    Invocation(let target: String, let targetDir: String, let profile: String, let cross: Bool) {}
}

// The hook interface passes only the stage name, so read --target, --target-dir and -g from cjpm itself.
func cjpmArguments(): Array<String> {
    var pid = parentPid()
    var depth = 0
    while (pid > 1 && depth < 6) {
        depth++
        let proc = "/proc/${pid}"
        var arguments: Array<String>
        var parent: String
        if (exists(proc + "/cmdline")) {
            arguments = String.fromUtf8(File.readFrom(proc + "/cmdline")).split("\0")
            let stat = String.fromUtf8(File.readFrom(proc + "/stat"))
            parent = stat[(stat.lastIndexOf(")") ?? 0) + 2..].split(" ")[1]
        } else {
            arguments = (capture("ps", ["-o", "args=", "-p", "${pid}"]) ?? "").split(" ")
            parent = capture("ps", ["-o", "ppid=", "-p", "${pid}"]) ?? "0"
        }
        if (arguments.size > 0 && (arguments[0] == "cjpm" || arguments[0].endsWith("/cjpm"))) {
            return arguments
        }
        pid = Int64.tryParse(parent) ?? 0
    }
    return []
}

func isTestCommand(): Bool {
    let arguments = cjpmArguments()
    return arguments.size > 1 && arguments[1] == "test"
}

func optionValue(arguments: Array<String>, name: String): ?String {
    for (i in 0..arguments.size) {
        if (arguments[i] == name && i + 1 < arguments.size) {
            return arguments[i + 1]
        }
        if (arguments[i].startsWith(name + "=")) {
            return arguments[i][name.size + 1..]
        }
    }
    return None
}

func invocation(): Invocation {
    let arguments = cjpmArguments()
    let host = HOST_TRIPLE
    let requested = env(["STDX_TARGET", "TARGET"]) ?? optionValue(arguments, "--target") ?? ""
    // cjpm canonicalizes WASI triples, but the SDK directories and source sets use short names.
    let target = if (isWasm(requested)) {
        requested.replace("wasm32-unknown-", "wasm32-").replace("wasm32-wasip1", "wasm32-wasi")
    } else { requested }
    var targetDir = env(["STDX_TARGET_DIR", "CJPM_TARGET_DIR"]) ?? optionValue(arguments, "--target-dir") ?? "target"
    if (arguments.contains("--mock") && !targetDir.endsWith("/mock")) {
        targetDir += "/mock"
    }
    let debug = (getVariable("PROFILE") ?? "") == "debug" || arguments.contains("-g")
    return Invocation(if (target.isEmpty()) { host } else { target }, targetDir,
        if (debug) { "debug" } else { "release" }, !target.isEmpty() && target != host)
}

/* ---------- platform and toolchain ---------- */

func isWasm(target: String): Bool {
    target.startsWith("wasm32")
}

func isApple(target: String): Bool {
    target.contains("apple")
}

func isWindows(target: String): Bool {
    target.contains("mingw") || target.contains("windows")
}

func platformDirectory(target: String): String {
    if (isWasm(target)) {
        return target.replace("-", "_") + "_cjnative"
    }
    let arch = match (target.split("-")[0]) {
        case "arm64" => "aarch64"
        case "armv7a" => "arm"
        case other => other
    }
    let os = if (target.contains("ohos")) {
        "linux_ohos"
    } else if (target.contains("android")) {
        "linux_android"
    } else if (target.contains("ios")) {
        if (target.contains("simulator")) { "ios_simulator" } else { "ios" }
    } else if (isApple(target)) {
        "darwin"
    } else if (isWindows(target)) {
        "windows"
    } else {
        "linux"
    }
    return "${os}_${arch}_cjnative"
}

func sharedSuffix(target: String): String {
    if (isApple(target)) {
        ".dylib"
    } else if (isWindows(target)) {
        ".dll"
    } else {
        ".so"
    }
}

func findTool(names: Array<String>): String {
    for (name in names) {
        if (capture(name, ["--version"]).isSome()) {
            return name
        }
    }
    throw BuildError("none of these tools was found: ${String.join(names, delimiter: ", ")}")
}

func sysrootFor(target: String): String {
    if (let Some(path) <- env(["STDX_SYSROOT"])) {
        return path
    }
    if (target.contains("ohos")) {
        if (let Some(home) <- env(["DEVECO_OH_NATIVE_HOME"])) {
            return home + "/sysroot"
        }
        return env(["OHOS_SYSROOT_PATH"]) ?? ""
    }
    if (isWasm(target)) {
        return env(["CJCJ_WASI_SYSROOT"]) ?? (sdkHome() + "/third_party/wasi-sysroot")
    }
    return ""
}

class Toolchain {
    let cc: String
    let cxx: String
    let ar: String
    let clang: Bool
    let targetFlags = ArrayList<String>()

    init(call: Invocation) {
        let target = call.target
        var prefix = ""
        if (target.contains("ohos")) {
            if (let Some(home) <- env(["DEVECO_OH_NATIVE_HOME"])) {
                prefix = home + "/llvm/bin/"
            } else if (let Some(path) <- env(["OHOS_TOOLCHAIN_PATH"])) {
                prefix = path + "/"
            }
        }
        if (call.cross && isWindows(target)) {
            cc = env(["STDX_CC"]) ?? "x86_64-w64-mingw32-gcc"
            cxx = env(["STDX_CXX"]) ?? "x86_64-w64-mingw32-g++"
        } else {
            cc = env(["STDX_CC", "CC"]) ?? findTool([prefix + "clang", "gcc", "cc"])
            cxx = env(["STDX_CXX", "CXX"]) ?? findTool([prefix + "clang++", "g++", "c++"])
        }
        ar = env(["STDX_AR", "CJPM_AR", "AR"]) ?? findTool([prefix + "llvm-ar", "ar"])
        clang = (capture(cc, ["--version"]) ?? "").contains("clang")
        let sysroot = sysrootFor(target)
        if (clang && call.cross) {
            // wasi-sdk 25 supplies P2 libc for P3. Only clang's libc target changes;
            // the Cangjie packages, HTTP bindings and staged tuple stay P3.
            let clangTarget = if (target == "wasm32-wasi" || target == "wasm32-js") {
                "wasm32-wasip1"
            } else if (target == "wasm32-wasip3" && !exists(sysroot + "/lib/wasm32-wasip3/libc.a")) {
                "wasm32-wasip2"
            } else { target }
            targetFlags.add("--target=" + clangTarget)
        }
        if (!sysroot.isEmpty()) {
            targetFlags.add("--sysroot=" + sysroot)
        }
    }
}

// Ask the target preprocessor for active definitions, ignoring comments and disabled branches.
func hasOpenSSL3(tools: Toolchain, directory: String): Bool {
    let header = directory + "/openssl/opensslv.h"
    if (!exists(header)) {
        return false
    }
    let args = ArrayList<String>(tools.targetFlags)
    args.add(all: ["-E", "-dM", "-x", "c", "-I" + directory, header])
    let macros = capture(tools.cc, args.toArray()) ?? ""
    for (line in macros.split("\n")) {
        let tokens = line.trimAscii().replace("\t", " ").split(" ", removeEmpty: true)
        if (tokens.size == 3 && tokens[0] == "#define" && tokens[1] == "OPENSSL_VERSION_MAJOR") {
            return tokens[2] == "3"
        }
    }
    return false
}

// OpenSSL is opened at run time, so only its headers are needed here.
func opensslIncludeFlags(call: Invocation, tools: Toolchain): Array<String> {
    let candidates = ArrayList<String>()
    if (let Some(directory) <- env(["OPENSSL_INCLUDE_DIR"])) {
        candidates.add(directory)
    }
    if (let Some(root) <- env(["OPENSSL_ROOT_DIR"])) {
        candidates.add(root + "/include")
    }
    if (!call.cross) {
        if (let Some(directory) <- capture("pkg-config", ["--variable=includedir", "openssl"])) {
            candidates.add(directory)
        }
        candidates.add(all: ["/opt/homebrew/opt/openssl@3/include", "/usr/local/opt/openssl@3/include",
            "/usr/local/include", "/usr/include"])
    }
    for (directory in candidates) {
        if (hasOpenSSL3(tools, directory)) {
            println("cjpm::rerun-if-changed=${directory}/openssl")
            println("stdx native: OpenSSL 3 headers in ${directory}")
            // /usr/include is searched by default; naming it would change the header order.
            return if (directory == "/usr/include" && !call.cross) { [] } else { ["-I" + directory] }
        }
    }
    throw BuildError("OpenSSL 3 headers were not found; set OPENSSL_INCLUDE_DIR or OPENSSL_ROOT_DIR")
}

func zlibSourceDirectory(): String {
    let directory = env(["STDX_ZLIB_SOURCE_DIR"]) ?? "third_party/zlib"
    if (!exists(directory + "/zlib.h")) {
        println("stdx native: fetching zlib ${ZLIB_REVISION} into ${directory}")
        runChecked("git", ["init", "-q", directory])
        runChecked("git", ["-C", directory, "fetch", "-q", "--depth=1", "--no-tags", ZLIB_REPOSITORY, ZLIB_REVISION])
        runChecked("git", ["-C", directory, "checkout", "-q", "--detach", ZLIB_REVISION])
    }
    return directory
}

/* ---------- native glue ---------- */

enum Platform {
    | Hosted | Unix | Windows | Wasm | Everywhere | Posix | Wasip2 | Wasip3 | TestOnly

    func matches(target: String): Bool {
        match (this) {
            case Hosted => !isWasm(target)
            case Unix => !isWasm(target) && !isWindows(target)
            case Windows => isWindows(target)
            case Wasm => isWasm(target)
            case Everywhere => true
            case Posix => !isWindows(target) && target != "wasm32-js"
            case Wasip2 => target == "wasm32-wasip2"
            case Wasip3 => target == "wasm32-wasip3"
            case TestOnly => false
        }
    }
}

struct NativeUnit {
    NativeUnit(let library: String, let platform: Platform, let directory: String, let sources: Array<String>,
        let openssl!: Bool = false) {}
}

// Every C/C++ file below src/ is listed here; checkSourceTable() rejects files that are not.
func nativeUnits(): Array<NativeUnit> {
    [
        NativeUnit(OPENSSL_FFI, Hosted, "src/stdx/dynamicLoader", ["opensslSymbols.c"], openssl: true),
        NativeUnit("stdx.compress.tarFFI", Posix, "src/stdx/compress/tar/native", ["tar_native_unix.c"]),
        NativeUnit("stdx.compress.tarFFI", Windows, "src/stdx/compress/tar/native", ["tar_native_win.c"]),
        NativeUnit("stdx.compress.zlibFFI", Everywhere, "src/stdx/compress/zlib/native", ["zlib.c"]),
        NativeUnit("stdx.encoding.jsonFFI", Everywhere, "src/stdx/encoding/json/native",
            ["json_tape.c", "json_string_escape.c"]),
        NativeUnit("stdx.encoding.json.streamFFI", Everywhere, "src/stdx/encoding/json/stream/native", ["utils.c"]),
        NativeUnit("stdx.fuzzFFI", Unix, "src/stdx/fuzz/native",
            ["cj_sancov_standard.c", "fake_stacktrace_printer.c", "utf8_fix.c"]),
        NativeUnit("stdx.crypto.keysFFI", Hosted, "src/stdx/crypto/keys/native",
            ["keys.c", "crypto_errors.c", "compat.c"], openssl: true),
        NativeUnit("stdx.crypto.x509FFI", Hosted, "src/stdx/crypto/x509/native",
            ["der_cert.c", "rootca.c", "x509_keys_certs.c"], openssl: true),
        NativeUnit("stdx.net.tlsFFI", Hosted, "src/stdx/net/tls/native",
            ["alpn.c", "ciphers.c", "dhparam.c", "errors.c", "hostname.c", "provider.c", "provider_asymcipher.c",
                "provider_helper.c", "provider_keymgt.c", "provider_signature.c", "sessions.c", "tls-impl.c",
                "tls_bio.c", "tls_keys_certs.c", "versions.c"], openssl: true),
        NativeUnit("stdx.syntaxFFI", Hosted, "src/stdx/syntax/native",
            ["AstApi.cpp", "ExprWriter.cpp", "NodeWriter.cpp", "ParserSyntax.cpp", "ParserSyntaxImpl.cpp"]),
        NativeUnit("stdx.crypto.digestFFI", Wasm, "src/stdx/crypto/digest/native", ["digest_wasm.c"]),
        NativeUnit("stdx.crypto.cryptoFFI", Wasm, "src/stdx/crypto/crypto/native", ["crypto_wasm.c"]),
        NativeUnit("stdx.net.httpFFI", Wasip2, "src/wasip2/net/http", ["http.c"]),
        NativeUnit("stdx.net.httpFFI", Wasip3, "src/wasip3/net/http", ["http.c", "http_trampolines.s"]),
        NativeUnit("", TestOnly, "src/stdx/crypto/digest/native", ["digest_wasm_test.c"]),
        NativeUnit("", TestOnly, "src/stdx/crypto/crypto/native",
            ["crypto_wasm_test.c", "crypto_wasm_openssl_test.c"])
    ]
}

func collectSources(directory: String, found: ArrayList<String>): Unit {
    for (info in Directory.readFrom(directory)) {
        let path = "${directory}/${info.name}"
        if (info.isDirectory()) {
            collectSources(path, found)
        } else if (path.endsWith(".c") || path.endsWith(".cpp")) {
            found.add(path)
        }
    }
}

func checkSourceTable(units: Array<NativeUnit>): Unit {
    let listed = HashSet<String>()
    for (unit in units) {
        for (source in unit.sources) {
            listed.add("${unit.directory}/${source}")
        }
    }
    let found = ArrayList<String>()
    collectSources("src", found)
    for (path in found) {
        if (!listed.contains(path)) {
            throw BuildError("${path} is not listed in nativeUnits() of build.cj")
        }
    }
}

let WARNING_FLAGS = "-Wall -Wsign-compare -Wdate-time -Wextra -Wno-unused-parameter -Wformat=2 " +
    "-Wno-format-nonliteral -Wframe-larger-than=100000 -Wvla -Wunused -Wfloat-equal"
let CLANG_WARNING_FLAGS = "-Werror -Wconversion -Wno-shorten-64-to-32 -Wno-implicit-int-conversion " +
    "-Wno-sign-conversion -Wno-string-conversion"
let C_FLAGS = "-std=gnu11 -Wshadow -Wstrict-prototypes -Wno-implicit-function-declaration"
let CXX_FLAGS = "-std=c++17 -Wswitch-default -Wcast-qual -Wcast-align -Wnon-virtual-dtor " +
    "-Wdelete-non-virtual-dtor -Woverloaded-virtual -Weffc++"

class NativeBuild {
    private let call: Invocation
    private let tools: Toolchain
    private let output: String
    private let objects: String
    private let jobs = ArrayList<(String, Array<String>)>()

    init(call: Invocation, tools: Toolchain) {
        this.call = call
        this.tools = tools
        output = "${NATIVE_ROOT}/${platformDirectory(call.target)}"
        objects = output + "/obj"
    }

    private func baseFlags(cxx: Bool): ArrayList<String> {
        let target = call.target
        let flags = ArrayList<String>(tools.targetFlags)
        flags.add(all: ["-pipe", "-fno-common", "-fno-strict-aliasing", "-DCANGJIE_CODEGEN_CJNATIVE_BACKEND",
            "-I${sdkHome()}/include", "-Isrc/stdx", "-Isrc/stdx/dynamicLoader"])
        if (!cxx) {
            flags.add("-fsigned-char")
        }
        if (!isWasm(target)) {
            flags.add(all: ["-fstack-protector-all", "-fno-omit-frame-pointer"])
        }
        if (!isWindows(target)) {
            flags.add("-fPIC")
        }
        if (call.profile == "debug") {
            flags.add(all: ["-O0", "-g"])
        } else {
            flags.add(all: ["-O2", "-DNDEBUG", "-DRELEASE"])
            if (!isWindows(target) && !isWasm(target)) {
                flags.add("-D_FORTIFY_SOURCE=2")
            }
        }
        if (target.startsWith("aarch64") && target.contains("linux")) {
            flags.add(all: ["-D__aarch64_linux_gnu__", "-DOPENSSL_ARM64_PLATFORM"])
        }
        return flags
    }

    private func compile(source: String, object: String, extra: Collection<String>): Unit {
        let cxx = source.endsWith(".cpp")
        let arguments = baseFlags(cxx)
        arguments.add(all: WARNING_FLAGS.split(" "))
        arguments.add(all: (if (cxx) { CXX_FLAGS } else { C_FLAGS }).split(" "))
        if (tools.clang) {
            arguments.add(all: CLANG_WARNING_FLAGS.split(" "))
        }
        arguments.add(all: extra)
        if (source.endsWith(".s")) {
            arguments.add(all: ["-Wno-unused-command-line-argument", "-x", "assembler"])
        }
        arguments.add(all: ["-c", source, "-o", object])
        jobs.add((if (cxx) { tools.cxx } else { tools.cc }, arguments.toArray()))
    }

    private func runJobs(): Unit {
        let width = max(Int64.tryParse(getVariable("NUM_JOBS") ?? "8") ?? 8, 1)
        var next = 0
        while (next < jobs.size) {
            let end = min(next + width, jobs.size)
            let batch = ArrayList<Future<Unit>>()
            for (i in next..end) {
                let (command, arguments) = jobs[i]
                batch.add(spawn {=> runChecked(command, arguments)})
            }
            var failure: ?Exception = None
            for (job in batch) {
                try {
                    job.get()
                } catch (error: Exception) {
                    if (failure.isNone()) { failure = Some(error) }
                }
            }
            if (let Some(error) <- failure) { throw BuildError(error.message) }
            next = end
        }
    }

    private func archive(path: String, members: ArrayList<String>): Unit {
        let arguments = ArrayList<String>(["rcs", path])
        arguments.add(all: members)
        runChecked(tools.ar, arguments.toArray())
    }

    private func compileZlib(source: String): ArrayList<String> {
        let members = ArrayList<String>()
        ensureDirectory(objects + "/zlib")
        for (name in listFiles(source)) {
            if (name.endsWith(".c")) {
                let object = "${objects}/zlib/${name}.o"
                let arguments = baseFlags(false)
                arguments.add(all: ["-w", "-D_LARGEFILE64_SOURCE=1", "-I" + source, "-c", "${source}/${name}", "-o",
                    object])
                jobs.add((tools.cc, arguments.toArray()))
                members.add(object)
            }
        }
        return members
    }

    private func linkShared(library: String, members: ArrayList<String>): Unit {
        let target = call.target
        let directory = output + "/dynamic"
        let name = "lib${library}${sharedSuffix(target)}"
        let arguments = ArrayList<String>(tools.targetFlags)
        arguments.add(all: members)
        arguments.add(all: ["-shared", "-L" + directory])
        if (library != OPENSSL_FFI) {
            arguments.add("-l" + OPENSSL_FFI)
        }
        if (isApple(target)) {
            arguments.add("-Wl,-install_name,@rpath/" + name)
            darwinLinkOptions(arguments)
        } else if (isWindows(target)) {
            arguments.add(all: ["-lcrypt32", "-lws2_32", "-pthread", "-Wl,--export-all-symbols"])
        } else {
            arguments.add(all: ["-ldl", "-s", "-Wl,-z,relro,-z,now,-z,noexecstack", "-Wl,--build-id=none",
                "-Wl,-Bsymbolic"])
        }
        arguments.add(all: ["-o", "${directory}/${name}"])
        runChecked(tools.cc, arguments.toArray())
    }

    func run(units: Array<NativeUnit>): Unit {
        let target = call.target
        for (directory in [objects, output + "/static", output + "/static-strong", output + "/dynamic"]) {
            resetDirectory(directory)
        }
        var opensslFlags: Array<String> = []
        if (!isWasm(target)) {
            opensslFlags = opensslIncludeFlags(call, tools)
            // Static archives carry their own resolver; the strong variant binds to a linked libcrypto/libssl.
            for (mode in ["AUTO", "STRONG"]) {
                let flags = ArrayList<String>(opensslFlags)
                flags.add(all: ["-DCANGJIE_OPENSSL_RESOLVE_${mode}=1", "-Wno-deprecated-declarations"])
                compile("src/stdx/dynamicLoader/opensslSymbols.c", "${objects}/opensslSymbols-${mode}.o", flags)
            }
        }
        let built = ArrayList<(NativeUnit, ArrayList<String>)>()
        var count = 0
        for (unit in units) {
            if (!unit.platform.matches(target)) {
                continue
            }
            let directory = "${objects}/${unit.library}"
            ensureDirectory(directory)
            let extra = ArrayList<String>()
            let members = ArrayList<String>()
            if (unit.openssl) {
                extra.add(all: opensslFlags)
            }
            if (unit.library == "stdx.compress.zlibFFI") {
                let zlib = zlibSourceDirectory()
                extra.add("-I" + zlib)
                members.add(all: compileZlib(zlib))
            } else if (target == "wasm32-js" && unit.library.startsWith("stdx.crypto.")) {
                extra.add(all: ["--target=wasm32-unknown-unknown", "-ffreestanding"])
            } else if (unit.library == "stdx.syntaxFFI") {
                let generated = objects + "/include"
                ensureDirectory(generated + "/flatbuffers")
                let flatc = sdkHome() + "/third_party/flatbuffers/bin/flatc" + HOST_EXE
                runChecked(flatc, ["--no-warnings", "-c", "-o", generated + "/flatbuffers",
                    "schema/StdxSyntaxFormat.fbs"])
                extra.add(all: ["-I" + generated, "-I${sdkHome()}/third_party/flatbuffers/include"])
            }
            for (source in unit.sources) {
                let object = "${directory}/${source}.o"
                compile("${unit.directory}/${source}", object, extra)
                members.add(object)
                count++
            }
            built.add((unit, members))
        }
        runJobs()

        for ((unit, members) in built) {
            if (!unit.openssl) {
                archive("${output}/static/lib${unit.library}.a", members)
                continue
            }
            for ((directory, mode) in [("static", "AUTO"), ("static-strong", "STRONG")]) {
                let all = ArrayList<String>()
                if (unit.library != OPENSSL_FFI) {
                    all.add(all: members)
                }
                all.add("${objects}/opensslSymbols-${mode}.o")
                archive("${output}/${directory}/lib${unit.library}.a", all)
            }
            linkShared(unit.library, members)
        }
        println("stdx native: compiled ${count} C/C++ files for ${target} into ${output}")
    }
}

/* ---------- SDK staging ---------- */

class Staging {
    private let call: Invocation
    private let tools: Toolchain
    private let platform: String
    private let compiled: String
    private let root: String
    private let native: String

    init(call: Invocation, tools: Toolchain) {
        this.call = call
        this.tools = tools
        platform = platformDirectory(call.target)
        root = "${call.targetDir}/${platform}"
        native = "${NATIVE_ROOT}/${platform}"
        let triple = if (call.target.startsWith("wasm32-wasi")) {
            "/" + call.target.replace("wasm32-", "wasm32-unknown-")
        } else if (call.cross) { "/" + call.target } else { "" }
        compiled = "${call.targetDir}${triple}/${call.profile}/stdx"
    }

    private func copyInto(source: String, directory: String): Unit {
        copy(source, to: "${directory}/${Path(source).fileName}", overwrite: true)
    }

    // Applications link only the archives of the packages they import, so each package archive
    // carries the native objects it calls. stdx.chir and stdx.syntax also carry a private
    // flatbuffers build.
    private func nativeArchives(name: String): Array<String> {
        match (name) {
            case "libstdx.compress.tar.a" => ["libstdx.compress.tarFFI.a"]
            case "libstdx.compress.zlib.a" => ["libstdx.compress.zlibFFI.a"]
            case "libstdx.crypto.crypto.a" | "libstdx.crypto.digest.a" | "libstdx.net.http.a" =>
                if (isWasm(call.target)) { [name.removeSuffix(".a") + "FFI.a"] } else { ["lib${OPENSSL_FFI}.a"] }
            case "libstdx.crypto.keys.a" => ["libstdx.crypto.keysFFI.a"]
            case "libstdx.crypto.x509.a" => ["libstdx.crypto.x509FFI.a"]
            case "libstdx.net.tls.a" => ["libstdx.net.tlsFFI.a"]
            case "libstdx.encoding.json.a" => ["libstdx.encoding.jsonFFI.a"]
            case "libstdx.encoding.json.stream.a" => ["libstdx.encoding.jsonFFI.a", "libstdx.encoding.json.streamFFI.a"]
            case "libstdx.fuzz.a" => ["libstdx.fuzzFFI.a"]
            case "libstdx.syntax.a" => ["libstdx.syntaxFFI.a"]
            case _ => []
        }
    }

    private func stagePackageArchive(name: String, directory: String, inputs: HashMap<String, String>): Unit {
        copyInto("${compiled}/${name}", directory)
        let additions = ArrayList<String>()
        if (name == "libstdx.chir.a" || name == "libstdx.syntax.a") {
            additions.add(flatbuffersDir(call.target) + "/libflatbuffers.a")
        }
        for (archive in nativeArchives(name)) {
            additions.add(inputs[archive])
        }
        for (addition in additions) {
            let work = native + "/stage"
            resetDirectory(work)
            runChecked(tools.ar, ["x", "--output=" + work, addition])
            let arguments = ArrayList<String>(["rs", "${directory}/${name}"])
            for (member in listFiles(work)) {
                arguments.add("${work}/${member}")
            }
            runChecked(tools.ar, arguments.toArray())
        }
    }

    // A package links once every symbol it needs is defined by the packages already linked,
    // so repeated passes find the dependency order without a hand-written list.
    private func linkPackages(names: ArrayList<String>, directory: String): Unit {
        let linked = ArrayList<String>()
        var pending = names
        while (pending.size > 0) {
            let failed = ArrayList<String>()
            var message = ""
            for (name in pending) {
                let (code, error) = linkPackage(name, directory, linked)
                if (code == 0) {
                    linked.add(name)
                } else {
                    failed.add(name)
                    message = error
                }
            }
            if (failed.size == pending.size) {
                throw BuildError("cannot link ${String.join(failed.toArray(), delimiter: ", ")}:\n${message}")
            }
            pending = failed
        }
    }

    private func linkPackage(name: String, directory: String, linked: ArrayList<String>): (Int64, String) {
        let target = call.target
        let suffix = sharedSuffix(target)
        let sdk = sdkHome()
        let runtime = "${sdk}/runtime/lib/${platform}"
        let library = "${sdk}/lib/${platform}"
        let archive = "${root}/static/stdx/lib${name}.a"
        let arguments = ArrayList<String>(tools.targetFlags)
        arguments.add(all: ["-shared", "-o", "${directory}/lib${name}${suffix}"])
        if (isApple(target)) {
            arguments.add(all: ["-Wl,-force_load," + archive, "-Wl,-install_name,@rpath/lib${name}${suffix}",
                "-Wl,-rpath,@loader_path"])
            if (name == "stdx.fuzz") {
                arguments.add("-Wl,-undefined,dynamic_lookup")
            }
            darwinLinkOptions(arguments)
        } else {
            let linker = "${sdk}/third_party/llvm/bin/ld.lld" + HOST_EXE
            arguments.add(all: [if (tools.clang) { "--ld-path=" + linker } else { "-fuse-ld=lld" }, "${library}/cjstart.o",
                "-Wl,--whole-archive", archive, "-Wl,--no-whole-archive", "-Wl,--as-needed"])
            // The instrumented program that loads stdx.fuzz provides the __sanitizer_* symbols.
            if (name != "stdx.fuzz") {
                arguments.add("-Wl,--no-undefined")
            }
            if (!isWindows(target)) {
                arguments.add(all: ["-Wl,-z,relro,-z,now,-z,noexecstack", "-Wl,--hash-style=both", "-s",
                    "-Wl,--disable-new-dtags", "-Wl,-rpath,\$ORIGIN", "-Wl,-rpath-link," + runtime])
            }
        }
        arguments.add(all: ["-L" + directory, "-L" + runtime, "-L" + library, "-L" + native + "/static"])
        for (dependency in linked) {
            arguments.add("-l" + dependency)
        }
        for (ffi in ["stdx.net.tlsFFI", "stdx.crypto.x509FFI", "stdx.crypto.keysFFI", OPENSSL_FFI,
            "stdx.compress.tarFFI", "stdx.compress.zlibFFI", "stdx.encoding.jsonFFI", "stdx.encoding.json.streamFFI"]) {
            arguments.add("-l" + ffi)
        }
        if (name == "stdx.fuzz") {
            arguments.add("-lstdx.fuzzFFI")
        }
        for (entry in listFiles(runtime)) {
            if (entry.startsWith("libcangjie-") && entry.endsWith(suffix)) {
                arguments.add("-l" + entry[3..entry.size - suffix.size])
            }
        }
        // Some targets rely on the toolchain runtime instead of an SDK archive.
        for (file in ["libclang_rt-builtins.a", "libclang_rt.builtins.a"]) {
            let builtins = "${library}/${file}"
            if (exists(builtins)) {
                arguments.add(builtins)
                break
            }
        }
        arguments.add("-lm")
        if (isWindows(target)) {
            arguments.add(all: ["-lcrypt32", "-lws2_32"])
        } else {
            arguments.add("-ldl")
        }
        let driver = if (name == "stdx.syntax") { tools.cxx } else { tools.cc }
        let (code, _, error) = executeWithOutput(driver, arguments.toArray())
        return (code, String.fromUtf8(error))
    }

    // cjpm does not scan src/stdx/aspect_cj/plugins, because that directory has no source of its own.
    // The compiler loads these two as plugins, so they exist only as shared libraries.
    private func buildAspectPlugins(staticDir: String, strongDir: String, dynamicDir: String): Unit {
        let compiler = compilerPath()
        // As for the packages, use cjc's default optimization: forcing -O2 here can
        // leave weave_aspects referencing private std.fs symbols across the DSO boundary.
        for (name in ["collect_aspects", "weave_aspects"]) {
            let arguments = ArrayList<String>(["--package", "src/stdx/aspect_cj/plugins/" + name, "--output-type=dylib",
                "--import-path", dynamicDir, "-L", dynamicDir, "-lstdx.aspect_cj", "-lstdx.chir", "-lstdx.plugin.manager",
                "-o", "${dynamicDir}/libstdx.${name}${sharedSuffix(call.target)}"])
            if (call.target != "${hostArch}-${hostOs}") {
                arguments.add("--target=" + call.target)
            }
            runChecked(compiler, arguments.toArray())
            let cjo = "${dynamicDir}/stdx.aspect_cj.plugins.${name}.cjo"
            copyInto(cjo, staticDir)
            copyInto(cjo, strongDir)
        }
    }

    func run(): Unit {
        if (!exists(compiled)) {
            throw BuildError("missing compiled stdx: ${compiled}")
        }
        let staticDir = root + "/static/stdx"
        let strongDir = root + "/static-static-link-extern/stdx"
        let dynamicDir = root + "/dynamic/stdx"
        let packages = ArrayList<String>()
        let interfaces = ArrayList<String>()
        let regular = HashMap<String, String>()
        let strong = HashMap<String, String>()
        let shared = ArrayList<String>()
        for (unit in nativeUnits() where unit.platform.matches(call.target)) {
            let archive = "lib${unit.library}.a"
            regular[archive] = "${native}/static/${archive}"
            strong[archive] = if (unit.openssl) { "${native}/static-strong/${archive}" } else { regular[archive] }
            if (unit.openssl) {
                shared.add("${native}/dynamic/lib${unit.library}${sharedSuffix(call.target)}")
            }
        }
        for (name in listFiles(compiled)) {
            if (isWindows(call.target) && name.contains("stdx.fuzz")) {
                continue
            }
            // Exists only to make cjc export the private items of stdx.effect; never distributed.
            if (name.contains("stdx.effect.unused")) {
                continue
            }
            if (name.startsWith("libstdx") && name.endsWith(".a")) {
                for (archive in nativeArchives(name)) {
                    if (!regular.contains(archive)) {
                        throw BuildError("unexpected package ${name} for ${call.target}")
                    }
                }
                packages.add(name[3..name.size - 2])
            } else if (name.endsWith(".cjo") || name.startsWith("lib-macro_")) {
                interfaces.add(name)
            }
        }
        // Validate both resolver and strong inputs before replacing the last good install.
        if (!packages.isEmpty()) {
            let required = ArrayList<String>(shared)
            for ((archive, file) in regular) {
                required.add(file)
                required.add(strong[archive])
            }
            if (packages.contains("stdx.chir") || packages.contains("stdx.syntax")) {
                required.add(flatbuffersDir(call.target) + "/libflatbuffers.a")
            }
            for (file in required) {
                if (!exists(file)) {
                    throw BuildError("missing required FFI: ${file}")
                }
            }
        }
        for (directory in [staticDir, strongDir, dynamicDir]) {
            resetDirectory(directory)
            for (name in interfaces) {
                copyInto("${compiled}/${name}", directory)
            }
        }
        if (packages.isEmpty()) {
            return
        }
        for (name in packages) {
            stagePackageArchive("lib${name}.a", staticDir, regular)
            stagePackageArchive("lib${name}.a", strongDir, strong)
        }
        for ((archive, file) in regular) {
            copyInto(file, staticDir)
            copyInto(strong[archive], strongDir)
        }
        if (!isWasm(call.target)) {
            for (file in shared) {
                copyInto(file, dynamicDir)
            }
            copyInto(native + "/static/libstdx.syntaxFFI.a", dynamicDir)
            linkPackages(packages, dynamicDir)
            buildAspectPlugins(staticDir, strongDir, dynamicDir)
        }
        println("stdx stage: ${packages.size} packages in ${root}")
    }
}

/* ---------- hooks ---------- */

func cleanPackages(): Unit {
    for (entry in Directory.readFrom(PACKAGE_ROOT)) {
        if (entry.name != ".gitignore") {
            remove(entry.path, recursive: true)
        }
    }
}

// Match cjpm discovery: a directory without its own .cj files is not a package,
// and neither are its children (e.g. the separately built aspect plugins).
func copyPackage(pkg: String, target: String): Unit {
    if (isWindows(target) && pkg == "fuzz") {
        return
    }
    let source = "src/stdx/${pkg}"
    let dest = "${PACKAGE_ROOT}/${pkg}"
    var found = false
    for (file in listFiles(source)) {
        if (!file.endsWith(".cj") || (target == "wasm32-js" && file == "tar_gzip.cj")) {
            continue
        }
        if (!found) {
            ensureDirectory(dest)
            found = true
        }
        copy("${source}/${file}", to: "${dest}/${file}")
    }
    if (found && !isWasm(target)) {
        for (entry in Directory.readFrom(source)) {
            if (entry.isDirectory()) {
                copyPackage(if (pkg.isEmpty()) { entry.name } else { "${pkg}/${entry.name}" }, target)
            }
        }
    }
}

// cjpm scans every subpackage of src-dir; package.exclude only filters bundles.
// Guest builds use a subset of the native packages and a target-specific HTTP client.
func preparePackages(target: String): Unit {
    cleanPackages()
    if (!isWasm(target)) {
        copyPackage("", target)
        return
    }
    let packages = ArrayList<String>(["", "actors", "compress", "compress/zlib", "crypto", "crypto/common",
        "crypto/crypto", "crypto/digest", "effect", "encoding", "encoding/base64", "encoding/hex", "encoding/json",
        "encoding/json/stream", "encoding/url", "log", "logger", "serialization", "serialization/serialization",
        "string_intern", "unittest"])
    if (target != "wasm32-js") {
        packages.add(all: ["compress/tar", "unittest/data"])
    }
    if (target == "wasm32-wasip2" || target == "wasm32-wasip3") {
        packages.add("net")
        let http = PACKAGE_ROOT + "/net/http"
        ensureDirectory(http)
        for (file in ["constants", "exception", "http_body", "http_enum", "http_header", "http_request",
            "http_response", "http_status_code", "message_utils", "str"]) {
            copy("src/stdx/net/http/${file}.cj", to: "${http}/${file}.cj")
        }
        copy("src/${target.removePrefix("wasm32-")}/net/http/client.cj", to: "${http}/client.cj")
    }
    for (pkg in packages) {
        copyPackage(pkg, target)
    }
}

func printDirectives(call: Invocation, units: Array<NativeUnit>): Unit {
    println("cjpm::rerun-if-changed=build.cj")
    println("cjpm::rerun-if-changed=build/cfg")
    println("cjpm::rerun-if-changed=src")
    println("cjpm::rerun-if-changed=${PACKAGE_ROOT}")
    println("cjpm::rerun-if-changed=schema/StdxSyntaxFormat.fbs")
    for (name in ["STDX_TARGET", "STDX_CC", "STDX_CXX", "STDX_AR", "STDX_SYSROOT", "CC", "CXX", "OPENSSL_INCLUDE_DIR",
        "OPENSSL_ROOT_DIR", "STDX_ZLIB_SOURCE_DIR", "CANGJIE_HOME", "STDX_NATIVE_ONLY", "STDX_DARWIN_LD",
        "STDX_DARWIN_RT", "CJPM_SDK_ROOT", "CJPM_CJC", "CJPM_AR", "AR", "CJCJ_WASI_SYSROOT"]) {
        println("cjpm::rerun-if-env-changed=${name}")
    }
    for (name in ["STDX_DARWIN_LD", "STDX_DARWIN_RT"]) {
        if (let Some(file) <- env([name])) {
            println("cjpm::rerun-if-changed=${file}")
        }
    }
    println("cjpm::rerun-if-changed=${zlibSourceDirectory()}")
    if (!isWasm(call.target)) {
        let flat = sdkHome() + "/third_party/flatbuffers"
        let flatc = flat + "/bin/flatc" + HOST_EXE
        println("cjpm::rerun-if-changed=${flatc}")
        println("cjpm::rerun-if-changed=${flat}/include")
        println("cjpm::rerun-if-changed=${sdkHome()}/schema/StdxChirFormat.fbs")
    }
    let native = "${NATIVE_ROOT}/${platformDirectory(call.target)}"
    println("cjpm::link-search=native=${canonicalize(native + "/static")}")
    for (unit in units) {
        if (unit.platform.matches(call.target)) {
            println("cjpm::rerun-if-changed=${unit.directory}")
            println("cjpm::rerun-if-changed=${native}/static/lib${unit.library}.a")
            if (unit.openssl) {
                println("cjpm::rerun-if-changed=${native}/static-strong/lib${unit.library}.a")
                println("cjpm::rerun-if-changed=${native}/dynamic/lib${unit.library}${sharedSuffix(call.target)}")
            }
            if (unit.library != "stdx.fuzzFFI") {
                println("cjpm::link-lib=static=${unit.library}")
            }
        }
    }
    if (isWindows(call.target)) {
        println("cjpm::link-lib=dylib=crypt32")
        println("cjpm::link-lib=dylib=ws2_32")
    }
    // Unlike the SDK shared library, the syntax test links AstApi.cpp without the C++ driver.
    if (call.target.endsWith("linux-gnu") && isTestCommand()) {
        println("cjpm::link-lib=dylib=stdc++")
        println("cjpm::link-lib=dylib=gcc_s")
    }
}

func preBuild(): Int64 {
    let call = invocation()
    let units = nativeUnits()
    checkSourceTable(units)
    NativeBuild(call, Toolchain(call)).run(units)
    printDirectives(call, units)
    if ((getVariable("STDX_NATIVE_ONLY") ?? "") == "1") {
        return 0
    }
    // Even for cross builds cjpm verifies the host's bin-dependencies.
    buildPrivateFlatbuffers(call)
    preparePackages(call.target)
    if (!isWasm(call.target) && generateFlatbuffersCjSources() != 0) {
        return 1
    }
    return 0
}

func postBuild(): Int64 {
    // cjpm test builds archives with --export-for-test. Never install them as SDK libraries.
    if ((getVariable("STDX_NATIVE_ONLY") ?? "") == "1" || isTestCommand()) {
        return 0
    }
    let call = invocation()
    Staging(call, Toolchain(call)).run()
    return 0
}

func preClean(): Int64 {
    cleanPackages()
    for (path in [NATIVE_ROOT, "build-script-cache/flatbuffers-private", "src/stdx/syntax/StdxSyntaxFormat_generated.cj",
        "src/stdx/chir/StdxChirFormat_generated.cj"]) {
        if (exists(path)) {
            remove(path, recursive: true)
        }
    }
    return 0
}

main(): Int64 {
    let arguments = getCommandLine()
    // cjpm versions that read cjpm:: directives run the script once, without a stage name.
    let stage = if (arguments.size > 1) { arguments[1] } else { "pre-build" }
    try {
        return match (stage) {
            case "pre-build" => preBuild()
            // cjpm test validates bin-dependencies before invoking pre-build.
            case "pre-test" | "pre-update" | "pre-check" | "pre-tree" =>
                buildPrivateFlatbuffers(invocation())
                0
            case "post-build" => postBuild()
            case "pre-clean" => preClean()
            case _ => 0
        }
    } catch (error: BuildError) {
        eprintln("error: ${error.message}")
        return 1
    }
}

// Generate bindings only in the staged packages so they don't enter the public API scan.
func generateFlatbuffersCjSources(): Int64 {
    let home = sdkHome()
    let flatc = home + "/third_party/flatbuffers/bin/flatc" + HOST_EXE
    if (!exists(Path(flatc))) {
        println("Error: flatc not found: ${flatc}")
        return 1
    }

    let (_, helpOut, helpErr) = executeWithOutput(flatc, ["--help"])
    let hasPackageOpt = String.fromUtf8(helpOut).contains("--cangjie-package") ||
        String.fromUtf8(helpErr).contains("--cangjie-package")

    // Local schema for stdx.syntax; chir schema is shipped with the compiler SDK.
    // Pass --cangjie-package when flatc supports it; older patched flatc binaries
    // map CHIRFormat/SyntaxFormat namespaces to stdx.chir/stdx.syntax directly.
    let jobs: Array<(String, String, String)> = [
        ("schema/StdxSyntaxFormat.fbs", "${PACKAGE_ROOT}/syntax", "stdx.syntax"),
        (home + "/schema/StdxChirFormat.fbs", "${PACKAGE_ROOT}/chir", "stdx.chir")
    ]
    for ((schema, outDir, packageName) in jobs) {
        if (!exists(Path(schema))) {
            println("Error: flatbuffers schema not found: ${schema}")
            return 1
        }
        println("generating flatbuffers Cangjie sources from ${schema} ...")
        let code = if (hasPackageOpt) {
            execute(flatc, "--no-warnings", "--cangjie", "--cangjie-package", packageName, "-o", outDir, schema)
        } else {
            execute(flatc, "--no-warnings", "--cangjie", "-o", outDir, schema)
        }
        if (code != 0) {
            println("Error: flatc failed for ${schema} (exit ${code})")
            return code
        }
    }
    return 0
}

func buildPrivateFlatbuffers(call: Invocation): Unit {
    let srcDir = sdkHome() + "/third_party/flatbuffers/cangjie"
    let compiler = compilerPath()
    println("cjpm::rerun-if-changed=${srcDir}")
    println("cjpm::rerun-if-changed=${compiler}")
    let triples = ArrayList<String>([HOST_TRIPLE])
    if (call.cross && !isWasm(call.target)) {
        triples.add(call.target)
    }
    for (triple in triples) {
        let outDir = flatbuffersDir(triple)
        resetDirectory(outDir)
        let arguments = ArrayList<String>(["--no-sub-pkg", "--output-type=staticlib", "-p", srcDir,
            "--output", outDir + "/libflatbuffers.a", "-O2"])
        if (triple != HOST_TRIPLE) {
            arguments.add("--target=" + triple)
        }
        runChecked(compiler, arguments.toArray())
        for (file in ["libflatbuffers.a", "flatbuffers.cjo"]) {
            if (!exists("${outDir}/${file}")) {
                throw BuildError("missing private flatbuffers artifact: ${outDir}/${file}")
            }
            println("cjpm::rerun-if-changed=${outDir}/${file}")
        }
    }
}
