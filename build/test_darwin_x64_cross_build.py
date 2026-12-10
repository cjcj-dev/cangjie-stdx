"""Configure-only checks: python3 -m unittest discover -s build -p 'test_darwin*.py'."""
import importlib.util
import logging
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tests/build/darwin-cross/CMakeLists.txt"
TOOLCHAIN = ROOT / "build/common/darwin_x86_64_toolchain.cmake"
TARGET = "darwin_x86_64_cjnative"
HOST = "darwin_aarch64_cjnative"
MACRO = "stdx.chir.to_string_macro"
IMAGE = f"lib-macro_{MACRO}.dylib"

spec = importlib.util.spec_from_file_location("stdx_build", ROOT / "build.py")
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)


def cmake(*args, **kwargs):
    result = subprocess.run(["cmake", *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, **kwargs)
    if result.returncode:
        raise AssertionError(result.stdout)
    return result.stdout


class DarwinCross(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.sdk = cls.root / "MacOSX.sdk"
        cls.sdk.mkdir()
        (cls.sdk / "SDKSettings.json").write_text('{"Version": "15.2"}')
        (cls.root / "CMakeLists.txt").write_text(FIXTURE.read_text().replace("/target/MacOSX.sdk", str(cls.sdk)))
        (cls.root / "stdx").symlink_to(ROOT / "src/stdx", target_is_directory=True)
        host = cls.root / "host-sdk"
        (host / "bin").mkdir(parents=True)
        (host / "bin/cjc").touch(mode=0o755)  # configure only checks identity on PATH
        (host / "bin/cjc.exe").touch(mode=0o755)
        xcrun = host / "bin/xcrun"
        xcrun.write_text("""#!/bin/sh
if [ "$#" != 3 ] || [ "$1" != --sdk ] || [ "$2" != macosx ]; then
    echo "unsupported xcrun arguments: $*" >&2; exit 2
fi
case "$3" in
    --show-sdk-path) echo "$FIXTURE_SDK"; exit "$FIXTURE_PATH_RC";;
    --show-sdk-version)
        if [ "$FIXTURE_VERSION_RC" != 0 ]; then echo "fixture-version-error" >&2; fi
        echo "$FIXTURE_VERSION"; exit "$FIXTURE_VERSION_RC";;
    *) echo "unsupported xcrun arguments: $*" >&2; exit 2;;
esac
""")
        xcrun.chmod(0o755)
        (host / "third_party/flatbuffers/cangjie").mkdir(parents=True)
        cls.env = dict(os.environ, FIXTURE_SDK=str(cls.sdk), FIXTURE_VERSION="14.0",
                       FIXTURE_PATH_RC="0", FIXTURE_VERSION_RC="0", CANGJIE_HOME=str(cls.root / "target-sdk"),
                       STDX_HOST_CANGJIE_HOME=str(host), PATH=str(host / "bin") + os.pathsep + os.environ["PATH"])
        cls.graphs = {}

    def configure(self, platform="macos", cpu="arm64", skip_plugin=False, without_syntax=True):
        out = self.root / f"{platform}-{cpu}-{skip_plugin}-{without_syntax}"
        if out not in self.graphs:
            cmake("-S", self.root, "-B", out, "-G", "Ninja", f"-DSTDX={ROOT}", f"-DHOST_CPU={cpu}",
                  f"-DPLATFORM={platform}", f"-DCANGJIE_BUILD_WITHOUT_PLUGIN={int(skip_plugin)}",
                  f"-DCANGJIE_BUILD_WITHOUT_SYNTAX={int(without_syntax)}",
                  "-DCMAKE_OSX_ARCHITECTURES=arm64",
                  env={**self.env, "FIXTURE_PATH_RC": "7", "FIXTURE_VERSION_RC": "7"})
            self.graphs[out] = ((out / "build.ninja").read_text(),
                                (out / "cmake_install.cmake").read_text().replace("/./", "/").replace("//", "/"))
        return out, *self.graphs[out]

    def rule(self, graph, output):
        rule = re.search(r"^build " + re.escape(output) + r" [^\n]*: CUSTOM_COMMAND [^\n]*\n  COMMAND = [^\n]+",
                         graph, re.M)
        self.assertIsNotNone(rule, f"missing production rule for {output}")
        return rule[0].replace("/./", "/")

    def test_build_and_install_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("clang", "clang++"):
                (root / name).touch(mode=0o755)
            launchers = {
                f"CMAKE_{lang}_COMPILER_LAUNCHER": "/path with spaces/launcher;--flag"
                for lang in ("C", "CXX", "CANGJIE")
            }
            with (patch.object(driver, "BUILD_DIR", tmp),
                  patch.object(driver, "LOG", logging.getLogger(__name__), create=True),
                  patch.object(driver, "IS_MACOS", True), patch.object(driver, "IS_WINDOWS", False),
                  patch.dict(os.environ, launchers), patch.object(driver.subprocess, "Popen") as popen,
                  patch.object(sys, "argv", ["build.py", "build", "-t", "release", "--target", "darwin-x86_64",
                               "--target-toolchain", tmp, "--target-sysroot", "/MacOSX.sdk", "--include", "/headers",
                               "--include", "/openssl/include", "--target-lib", "/openssl/lib"])):
                popen.return_value.stdout.readline.return_value = b""
                popen.return_value.returncode = 0
                driver.main()  # real parser, compiler selection and generate_cmake_defs()
                config, build = popen.call_args_list
                args = config.args[0]
                cwd = root / "build-libs-x86_64-apple-darwin"
                self.assertEqual(Path(config.kwargs["cwd"]), cwd)
                self.assertIn(f"-DCMAKE_TOOLCHAIN_FILE=../../build/common/{TOOLCHAIN.name}", args)
                for definition in (f"CANGJIE_TARGET_TOOLCHAIN={tmp}", "CANGJIE_TARGET_SYSROOT=/MacOSX.sdk",
                                   "CANGJIE_INCLUDE=/headers;/openssl/include", "CANGJIE_TARGET_LIB=/openssl/lib",
                                   f"CMAKE_INSTALL_PREFIX={ROOT}/target", "CANGJIE_BUILD_WITHOUT_CHIR=OFF",
                                   "CANGJIE_BUILD_WITHOUT_PLUGIN=OFF", "CANGJIE_BUILD_WITHOUT_SYNTAX=OFF"):
                    self.assertIn("-D" + definition, args)
                self.assertEqual(config.kwargs["env"]["CC"], str(root / "clang"))
                self.assertEqual(config.kwargs["env"]["CXX"], str(root / "clang++"))
                for key, value in launchers.items():
                    self.assertEqual(config.kwargs["env"][key], value)
                self.assertEqual(build.kwargs["cwd"], str(cwd))
                sys.argv = ["build.py", "install", "--prefix", str(root / "sdk/stdx")]
                driver.main()
                self.assertEqual(popen.call_args.args[0], ["cmake", "--install", ".", "--prefix", str(root / "sdk/stdx")])
                self.assertEqual(popen.call_args.kwargs["cwd"], str(cwd))

    def test_cangjie_compiler_launcher_and_host_identity(self):
        env_launcher = "CANGJIE_COMPILER_LAUNCHER"
        cmake_launcher = "CMAKE_CANGJIE_COMPILER_LAUNCHER"
        env = {k: v for k, v in self.env.items() if k not in (env_launcher, cmake_launcher)}
        with tempfile.TemporaryDirectory(dir=self.root) as tmp:
            root = Path(tmp)
            host = root / "host SDK"
            host.symlink_to(self.root / "host-sdk", target_is_directory=True)
            host_cjc = str(host / "bin/cjc")
            path_bin = root / "path-bin"
            path_bin.mkdir()
            path_cjc = path_bin / "cjc"
            path_cjc.symlink_to(host_cjc)
            env.update(STDX_HOST_CANGJIE_HOME=str(host), PATH=str(path_bin) + os.pathsep + env["PATH"])
            out = root / "build"
            launcher = str(root / "launcher tools" / "sccache.exe")

            def commands(config_env, *extra):
                cmake("-S", self.root, "-B", out, "-G", "Ninja", f"-DSTDX={ROOT}",
                      "-DHOST_CPU=arm64", "-DPLATFORM=macos", *extra, env=config_env)
                compiled = {}
                for line in (out / "build.ninja").read_text().splitlines():
                    if line.startswith("build "):
                        output = line
                    elif line.startswith("  COMMAND = ") and host_cjc in line:
                        cmd = shlex.split(line.split(" = ", 1)[1])
                        if host_cjc in cmd:
                            compiled[output] = cmd
                return compiled

            direct = commands(env)
            for suffix in (f"modules/{TARGET}/stdx/stdx.chir.a", IMAGE,
                           "host-closure/lib/" + HOST + "/libstdx.chir.dylib",
                           "host-closure/lib/" + HOST + "/libcangjie-flatbuffers.a"):
                self.assertTrue(any(suffix in output for output in direct), suffix)
            for cmd in direct.values():
                self.assertRegex(cmd[cmd.index(host_cjc) - 1], r"^[A-Z_]+=")

            launch_env = {**env, env_launcher: launcher + ";--mode;two words"}
            for settings, extra, prefix in [
                (launch_env, [], [launcher, "--mode", "two words"]),
                (env, [], []),  # removing the environment restores direct commands on reconfigure
                ({**launch_env, cmake_launcher: launcher}, [], [launcher]),
                (launch_env, [f"-D{cmake_launcher}="], []),
            ]:
                with self.subTest(prefix=prefix):
                    expected = {}
                    for output, cmd in direct.items():
                        i = cmd.index(host_cjc)
                        expected[output] = cmd[:i] + prefix + cmd[i:]
                    self.assertEqual(commands(settings, *extra), expected)

            path_cjc.unlink()
            path_cjc.touch(mode=0o755)
            with self.assertRaisesRegex(AssertionError, "must provide the public cjc selected on PATH"):
                commands(launch_env, f"-D{cmake_launcher}={launcher}")

    def test_architecture_including_nested_zlib(self):
        out, _, _ = self.configure()
        self.assertIn("CMAKE_OSX_ARCHITECTURES:STRING=x86_64", (out / "CMakeCache.txt").read_text())
        self.assertEqual((out / "ffi-config").read_text().splitlines(), ["x86_64", str(self.sdk)])
        # Run the real nested configure/build/install recipe with a no-language
        # zlib project; no platform compiler or third-party source is needed.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "zlib"
            source.mkdir()
            (source / "CMakeLists.txt").write_text("cmake_minimum_required(VERSION 3.16.5)\nproject(z NONE)\n")
            script = root / "check.cmake"
            script.write_text(f'set(CMAKE_TOOLCHAIN_FILE "{TOOLCHAIN}")\nset(CANGJIE_ZLIB_SOURCE_DIR "{source}")\n'
                              f'include("{ROOT}/build/common/modules/Zlib.cmake")\n')
            cmake("-P", script, cwd=root)
            cache = (root / "third_party/zlib-build/CMakeCache.txt").read_text()
            self.assertIn("CMAKE_OSX_ARCHITECTURES:STRING=x86_64", cache)

    def test_darwin_archiver(self):
        for platform, expected in [("macos", "ar"), ("ios", "ar"), ("ohos", "llvm-ar"),
                                   ("windows", "x86_64-w64-mingw32-ar")]:
            with self.subTest(platform=platform):
                _, graph, _ = self.configure(platform)
                commands = [line for line in graph.splitlines() if line.startswith("  COMMAND =")]
                for consumer in (" x ", " ARCHIVER "):
                    lines = [line for line in commands if consumer in line and
                             (consumer == " ARCHIVER " or "cd cangjieCJNATIVEChir &&" in line)]
                    self.assertTrue(lines, consumer)
                    required = f"/target/bin/{expected} x " if consumer == " x " else f" ARCHIVER /target/bin/{expected} "
                    self.assertTrue(all(required in line for line in lines), f"{platform}: expected {required}")

    def test_macos_target_pair(self):
        out, graph, install = self.configure()
        module = f"modules/{TARGET}/stdx"
        package = self.rule(graph, f"{module}/{MACRO}.a")
        self.assertIn("--target=x86_64-apple-darwin", package)
        self.assertIn("--output-type=staticlib", package)
        lib = f"lib/{TARGET}/{IMAGE}"
        link = self.rule(graph, lib)
        self.assertIn(f"{module}/chir.to_string_macro.o", link)
        self.assertIn("-arch x86_64", link)
        for variant in ("static", "dynamic"):
            dest = '${CMAKE_INSTALL_PREFIX}/' + f"{TARGET}/{variant}/stdx"
            for source in (f"{module}/{MACRO}.cjo", lib):
                entry = f'file(INSTALL DESTINATION "{dest}" TYPE FILE FILES "{out}/{source}")'
                self.assertTrue(entry in install, f"missing target macro install: {entry}")
        self.assertNotIn("host-closure/", install)

    def test_macos_linker_arguments(self):
        _, graph, _ = self.configure()
        link = self.rule(graph, f"lib/{TARGET}/libstdx.chir.dylib")
        self.assertIn("/ld64.lld ", link)
        self.assertIn(f"-syslibroot {self.sdk} -platform_version macos 12.0.0 15.2 ", link)
        self.assertNotIn("--sysroot=", link)
        self.assertNotIn("-B/target/bin", link)

    def sdk_info(self, *definitions, **env):
        return subprocess.run(["cmake", *definitions, "-P", ROOT / "build/common/modules/ReadDarwinSDKInfo.cmake"],
                              env={**self.env, **env}, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def test_default_sdk_uses_xcrun_for_path_and_version(self):
        result = self.sdk_info()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(f"CANGJIE_MACOSX_SDK_PATH: {self.sdk}\n", result.stdout)
        self.assertIn("CANGJIE_MACOSX_SDK_VERSION: 14.0\n", result.stdout)

    def test_cmake_sysroot_uses_named_version_fallback(self):
        with tempfile.TemporaryDirectory() as sdk:
            result = self.sdk_info(f"-DCMAKE_SYSROOT={sdk}")
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"CANGJIE_MACOSX_SDK_PATH: {sdk}\n", result.stdout)
            self.assertIn("CANGJIE_MACOSX_SDK_VERSION: 14.0\n", result.stdout)

    def test_missing_target_sysroot_stops_before_using_other_sdk(self):
        missing = self.root / "missing.sdk"
        result = self.sdk_info(f"-DCANGJIE_TARGET_SYSROOT={missing}", f"-DCMAKE_SYSROOT={self.sdk}")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(f"macOS SDK directory does not exist: {missing}", result.stdout)

    def test_missing_version_and_failed_xcrun_stops_configuration(self):
        with tempfile.TemporaryDirectory() as sdk:
            (Path(sdk) / "SDKSettings.json").write_text("{}")
            result = self.sdk_info(f"-DCANGJIE_TARGET_SYSROOT={sdk}", FIXTURE_VERSION_RC="7")
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("--show-sdk-version failed (rc=7", result.stdout)
            self.assertIn("fixture-version-error", result.stdout)

    def test_default_sdk_requires_success_and_nonempty_output(self):
        for env, option in (({"FIXTURE_PATH_RC": "7"}, "--show-sdk-path"),
                            ({"FIXTURE_SDK": ""}, "--show-sdk-path"),
                            ({"FIXTURE_VERSION_RC": "7"}, "--show-sdk-version"),
                            ({"FIXTURE_VERSION": ""}, "--show-sdk-version"),
                            ({"FIXTURE_VERSION": "unknown"}, "Invalid macOS SDK version")):
            with self.subTest(env=env):
                result = self.sdk_info(**env)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(option, result.stdout)

    def test_macos_host_macro_for_chir(self):
        for skip_plugin in (False, True):
            with self.subTest(skip_plugin=skip_plugin):
                out, graph, _ = self.configure(skip_plugin=skip_plugin)
                modules = f"host-closure/modules/{HOST}"
                published = f"host-closure/macros/{HOST}"
                host = self.rule(graph, f"{modules}/stdx/{IMAGE}")
                self.assertIn(f"CANGJIE_HOME={self.root}/host-sdk", host)
                self.assertIn(f"CANGJIE_PATH={out}/{modules}", host)
                self.assertIn("--compile-macro", host)
                self.assertNotIn("--target=", host)
                chir = self.rule(graph, f"modules/{TARGET}/stdx/stdx.chir.a")
                self.assertIn(f"{published}/stdx/{IMAGE}", chir.splitlines()[0])
                self.assertIn(f"modules/{TARGET}/stdx/{MACRO}.a", chir.splitlines()[0])
                self.assertIn(f"CANGJIE_PATH={out}/{published}:{out}/modules/{TARGET} ", chir)
                if not skip_plugin:
                    host_lib_dir = f"{self.root}/host-sdk/lib/{HOST}"
                    for host_lib in (f"host-closure/lib/{HOST}/libstdx.chir.dylib",
                                     f"host-closure/lib/{HOST}/libstdx.plugin.manager.dylib"):
                        host_rule = self.rule(graph, host_lib)
                        deps_line = host_rule.splitlines()[0]
                        self.assertIn(f"{host_lib_dir}/section.o", deps_line)
                        self.assertIn(f"{host_lib_dir}/cjstart.o", deps_line)
                        cmd_line = host_rule.splitlines()[1]
                        sec_idx = cmd_line.find(f"{host_lib_dir}/section.o")
                        start_idx = cmd_line.find(f"{host_lib_dir}/cjstart.o")
                        self.assertNotEqual(sec_idx, -1, f"missing section.o in {host_lib}")
                        self.assertNotEqual(start_idx, -1, f"missing cjstart.o in {host_lib}")
                        self.assertLess(sec_idx, start_idx, f"section.o must precede cjstart.o in {host_lib}")
                    host_chir = self.rule(graph, f"host-closure/lib/{HOST}/libstdx.chir.dylib")
                    self.assertIn(f"{published}/stdx/{IMAGE}", host_chir.splitlines()[0])
                    host_plugin = self.rule(graph, f"{modules}/stdx/lib-macro_stdx.plugin.dylib")
                    self.assertIn("--link-options", host_plugin)
                    self.assertIn(f"-rpath @loader_path/../../../lib/{HOST}", host_plugin)
                    self.assertNotIn("install_name_tool", host_plugin)
                    self.assertNotIn("macro_rpath_", host_plugin)

    def test_windows_shared_and_host_libs_link_dll_entry(self):
        _, cross_graph, _ = self.configure("windows")
        target_chir = self.rule(cross_graph, "lib/windows_x86_64_cjnative/libstdx.chir.dll")
        target_lib_dir = f"{self.root}/target-sdk/lib/windows_x86_64_cjnative"
        self.assertIn(f"{target_lib_dir}/cjstartdllentry.o", target_chir.splitlines()[0])
        self.assertIn(f"{target_lib_dir}/section.o", target_chir.splitlines()[1])
        self.assertIn(f"{target_lib_dir}/cjstart.o", target_chir.splitlines()[1])
        self.assertIn(f"{target_lib_dir}/cjstartdllentry.o", target_chir.splitlines()[1])
        self.assertIn("-Wl,-e,__CJ_DllMainCRTStartupV1", target_chir.splitlines()[1])
        self.assertIn("-lpthread", target_chir.splitlines()[1])

        _, native_graph, _ = self.configure(platform="windows-native", cpu="x86_64", without_syntax=False)
        host_lib_dir = f"{self.root}/host-sdk/lib/windows_x86_64_cjnative"
        for host_lib in ("host-closure/lib/windows_x86_64_cjnative/libstdx.chir.dll",
                         "host-closure/lib/windows_x86_64_cjnative/libstdx.plugin.manager.dll"):
            host_rule = self.rule(native_graph, host_lib)
            host_cmd = host_rule.splitlines()[1]
            self.assertIn(f"{host_lib_dir}/cjstartdllentry.o", host_rule.splitlines()[0])
            self.assertIn(f"{host_lib_dir}/section.o", host_cmd)
            self.assertIn(f"{host_lib_dir}/cjstart.o", host_cmd)
            self.assertIn(f"{host_lib_dir}/cjstartdllentry.o", host_cmd)
            self.assertIn("-Wl,-e,__CJ_DllMainCRTStartupV1", host_cmd)
            self.assertIn("-lpthread", host_cmd)
            # Under -static (-Bstatic), Windows DLL imports without .a/.dll.a must use -l:lib<name>.dll.
            self.assertIn("-l:libcangjie-runtime.dll", host_cmd)
            self.assertIn("-l:libboundscheck.dll", host_cmd)
            self.assertIn("-l:libcangjie-std-core.dll", host_cmd)
            self.assertNotIn(" -lcangjie-runtime", host_cmd)
            self.assertNotIn(" -lboundscheck", host_cmd)
            self.assertNotIn(" -lcangjie-std-core", host_cmd)
            if "plugin.manager" in host_lib:
                self.assertIn("-l:libstdx.chir.dll", host_cmd)
                self.assertNotIn(" -lstdx.chir", host_cmd)

        syntax_rule = self.rule(native_graph, "lib/windows_x86_64_cjnative/libstdx.syntax.dll")
        syntax_cmd = syntax_rule.splitlines()[1]
        self.assertIn("-lc++ -lunwind", syntax_cmd)
        self.assertNotIn("-lstdc++", syntax_cmd)
        self.assertEqual(syntax_cmd.count("-lclang_rt-builtins"), 1)

        # Native Windows archive extraction, merge, and host closure must use CMAKE_AR (llvm-ar), not unprefixed ar.
        self.assertIn("/fake/llvm-ar x ", native_graph)
        self.assertNotIn(" ar x ", native_graph)
        self.assertIn("ARCHIVER /fake/llvm-ar ", native_graph)
        self.assertNotIn("ARCHIVER ar ", native_graph)
        self.assertIn("-DHOST_AR=/fake/llvm-ar", native_graph)
        self.assertNotIn("-DHOST_AR=/usr/bin/ar", native_graph)

        # Cross MinGW-GCC (CMAKE_CXX_COMPILER_ID != Clang) keeps -lstdc++.
        _, cross_syntax_graph, _ = self.configure("windows", without_syntax=False)
        cross_syntax_cmd = self.rule(cross_syntax_graph, "lib/windows_x86_64_cjnative/libstdx.syntax.dll").splitlines()[1]
        self.assertIn("-lstdc++", cross_syntax_cmd)
        self.assertNotIn("-lc++ -lunwind", cross_syntax_cmd)

        collect_rule = self.rule(native_graph,
                                 "modules/windows_x86_64_cjnative/stdx/stdx.aspect_cj.plugins.collect_aspects.a")
        collect_cmd = collect_rule.splitlines()[1]
        self.assertRegex(collect_cmd, r'"CANGJIE_PATH=[^"]*;[^"]*"')
        self.assertRegex(collect_cmd, r'"PATH=[^"]*;[^"]*"')

    def test_windows_mingw_toolchain_preserves_selected_clang(self):
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp) / "probe.cmake"
            probe.write_text(f"""
set(CMAKE_BINARY_DIR "{tmp}/b")
set(CMAKE_C_COMPILER "/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang")
set(CMAKE_CXX_COMPILER "/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang++")
include("{ROOT}/build/common/mingw_x86_64_toolchain.cmake")
message(STATUS "CC=${{CMAKE_C_COMPILER}}")
message(STATUS "CXX=${{CMAKE_CXX_COMPILER}}")
message(STATUS "LLVM_CC=${{LLVM_BUILD_C_COMPILER}}")
""")
            out = cmake("-P", probe)
            self.assertIn("CC=/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang", out)
            self.assertIn("CXX=/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang++", out)
            self.assertIn("LLVM_CC=/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang", out)

    def test_windows_boundscheck_preserves_resolved_compiler(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "src"
            (src / "src").mkdir(parents=True)
            for name in ("memset_s.c", "snprintf_s.c", "vsnprintf_s.c", "secureprintoutput_a.c"):
                (src / "src" / name).write_text("void stub(void) {}\n")
            (src / "CMakeLists.txt").write_text((ROOT / "build/common/modules/BoundsCheck.cmake").read_text())
            fake_cc = root / "toolchain/x86_64-w64-mingw32-gcc"
            fake_cxx = root / "toolchain/x86_64-w64-mingw32-g++"
            fake_cc.parent.mkdir(parents=True)
            for tool in (fake_cc, fake_cxx):
                tool.write_text("#!/bin/sh\nexit 0\n")
                tool.chmod(0o755)
            out = root / "build"
            cmake("-S", src, "-B", out, "-G", "Ninja",
                  "-DMINGW=ON", "-DCMAKE_SYSTEM_NAME=Windows",
                  f"-DCMAKE_C_COMPILER={fake_cc}", "-DCMAKE_C_COMPILER_FORCED=TRUE",
                  "-DCMAKE_C_COMPILER_ID=Clang", "-DCMAKE_C_COMPILER_ID_RUN=TRUE",
                  f"-DCMAKE_CXX_COMPILER={fake_cxx}", "-DCMAKE_CXX_COMPILER_FORCED=TRUE",
                  "-DCMAKE_CXX_COMPILER_ID=Clang", "-DCMAKE_CXX_COMPILER_ID_RUN=TRUE")
            rules = (out / "CMakeFiles/rules.ninja").read_text()
            self.assertIn(f"${{LAUNCHER}}${{CODE_CHECK}}{fake_cc} ", rules)
            self.assertNotIn("${LAUNCHER}${CODE_CHECK}x86_64-w64-mingw32-gcc ", rules)

    def test_windows_flatbuffers_normalizes_cangjie_home(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sdk = root / "host-sdk"
            custom_schema = root / "custom-schema"
            (sdk / "third_party/flatbuffers/bin").mkdir(parents=True)
            (sdk / "third_party/flatbuffers/include/flatbuffers").mkdir(parents=True)
            (sdk / "third_party/flatbuffers/cangjie").mkdir(parents=True)
            (sdk / "schema").mkdir(parents=True)
            custom_schema.mkdir(parents=True)
            (sdk / "third_party/flatbuffers/bin/flatc").touch()
            (sdk / "third_party/flatbuffers/include/flatbuffers/flatbuffers.h").touch()
            (sdk / "schema/StdxChirFormat.fbs").touch()
            (custom_schema / "StdxChirFormat.fbs").touch()
            probe = root / "probe.cmake"
            probe.write_text(f"""
include("{ROOT}/build/common/modules/CangjieFlatbuffers.cmake")
message(STATUS "FB_DIR=${{CANGJIE_FLATBUFFERS_DIR}}")
message(STATUS "FB_FBS=${{CANGJIE_CHIR_FORMAT_FBS}}")
""")
            out = cmake("-P", probe, env={**os.environ, "CANGJIE_HOME": str(sdk)})
            self.assertIn(f"FB_DIR={sdk}/third_party/flatbuffers", out)
            self.assertIn(f"FB_FBS={sdk}/schema/StdxChirFormat.fbs", out)
            out_schema = cmake(f"-DCANGJIE_SCHEMA_DIR={custom_schema}", "-P", probe,
                               env={**os.environ, "CANGJIE_HOME": str(sdk)})
            self.assertIn(f"FB_FBS={custom_schema}/StdxChirFormat.fbs", out_schema)
            norm = root / "norm.cmake"
            norm.write_text("""
string(REPLACE "\\\\" "/" _norm "D:\\\\a\\\\cjcj\\\\host-sdk")
message(STATUS "NORM=${_norm}")
""")
            norm_out = cmake("-P", norm)
            self.assertIn("NORM=D:/a/cjcj/host-sdk", norm_out)
            fb_text = (ROOT / "build/common/modules/CangjieFlatbuffers.cmake").read_text()
            self.assertIn('string(REPLACE "\\\\" "/" _cangjie_home_cmake "$ENV{CANGJIE_HOME}")', fb_text)
            self.assertIn('string(REPLACE "\\\\" "/" _cangjie_schema_dir_cmake "${CANGJIE_SCHEMA_DIR}")', fb_text)

    def test_other_cross_targets_keep_host_macro_private(self):
        for platform in ("ios", "ohos", "windows"):
            with self.subTest(platform=platform):
                _, graph, install = self.configure(platform)
                self.assertIn(f"host-closure/modules/{HOST}/stdx/{IMAGE}", graph)
                self.assertFalse(MACRO in install, f"{platform} unexpectedly installs {MACRO}")
                self.assertIn("lib-macro_stdx.plugin", install)

    def test_native_intel_keeps_local_macro_install(self):
        out, graph, install = self.configure(cpu="x86_64")
        local = f"modules/{TARGET}/stdx/{IMAGE}"
        self.assertIn("--compile-macro", self.rule(graph, local))
        self.assertIn(f'"{out}/{local}"', install)
        self.assertNotIn(f"lib/{TARGET}/{IMAGE}", install)

    def test_linux_native_keeps_separate_install_image(self):
        out, graph, install = self.configure(platform="linux-native", cpu="x86_64")
        native = "linux_x86_64_cjnative"
        chir_rule = self.rule(graph, f"lib/{native}/libstdx.chir.so")
        self.assertIn(f"{self.root}/target-sdk/lib/{native}/cjld.shared.lds", chir_rule.splitlines()[0])
        self.assertIn(f"{self.root}/target-sdk/lib/{native}/cjstart.o", chir_rule.splitlines()[0])
        image = f"lib-macro_{MACRO}.so"
        self.assertIn("--compile-macro", self.rule(graph, f"modules/{native}/stdx/{image}"))
        self.assertIn(f'"{out}/install-macros/{native}/{image}"', install)
        self.assertIn(f'"{out}/modules/{native}/stdx/install-macros/{MACRO}.cjo"', install)

    def test_der_cert_key_usage_uses_opaque_asn1_string_accessors(self):
        der_cert = (ROOT / "src/stdx/crypto/x509/native/der_cert.c").read_text(encoding="utf-8")
        start = der_cert.index("extern uint16_t DYN_CJGetX509KeyUsage(")
        end = der_cert.index("// The Value of Extended Key Usage", start)
        func_src = der_cert[start:end]
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        self.assertIsNotNone(cc, "C compiler required to compile opaque ASN1_BIT_STRING harness")
        harness = f"""
#include <assert.h>
#include <stddef.h>
#include <stdint.h>

typedef struct x509_st X509;
typedef struct asn1_string_st ASN1_STRING;
typedef ASN1_STRING ASN1_BIT_STRING;
typedef struct DynMsg_s {{ int dummy; }} DynMsg;

#define NID_key_usage 83
#define KU_DECIPHER_ONLY 0x8000

static int g_len = 0;
static const unsigned char* g_data = NULL;
static int g_freed = 0;

static X509* DYN_d2i_X509(X509** a, const unsigned char** in, long len, DynMsg* m) {{
    (void)a; (void)in; (void)len; (void)m;
    return (X509*)0x1;
}}
static void* DYN_X509_get_ext_d2i(const X509* x, int nid, int* crit, int* idx, DynMsg* m) {{
    (void)x; (void)nid; (void)crit; (void)idx; (void)m;
    return (ASN1_BIT_STRING*)0x2;
}}
static int DYN_ASN1_STRING_length(const ASN1_STRING* x, DynMsg* m) {{
    (void)x; (void)m;
    return g_len;
}}
static const unsigned char* DYN_ASN1_STRING_get0_data(const ASN1_STRING* x, DynMsg* m) {{
    (void)x; (void)m;
    return g_data;
}}
static void DYN_ASN1_BIT_STRING_free(ASN1_BIT_STRING* a, DynMsg* m) {{
    (void)a; (void)m;
    g_freed++;
}}
static void DYN_X509_free(X509* a, DynMsg* m) {{
    (void)a; (void)m;
}}

{func_src}

int main(void) {{
    DynMsg msg = {{0}};
    const unsigned char dummy = 0;
    const unsigned char b1[1] = {{0x80}};
    const unsigned char b2[2] = {{0x05, 0x02}};
    const unsigned char b3[2] = {{0x01, 0x80}};

    g_len = 0; g_data = b1;
    assert(DYN_CJGetX509KeyUsage(&dummy, 1, &msg) == 0x0000);
    g_len = 2; g_data = NULL;
    assert(DYN_CJGetX509KeyUsage(&dummy, 1, &msg) == 0x0000);
    g_len = 1; g_data = b1;
    assert(DYN_CJGetX509KeyUsage(&dummy, 1, &msg) == 0x0080);
    g_len = 2; g_data = b2;
    assert(DYN_CJGetX509KeyUsage(&dummy, 1, &msg) == 0x0205);
    g_len = 2; g_data = b3;
    assert(DYN_CJGetX509KeyUsage(&dummy, 1, &msg) == 0x0101);
    assert(g_freed == 5);
    return 0;
}}
"""
        with tempfile.TemporaryDirectory(prefix="der_cert_opaque_") as td:
            cfile = Path(td) / "test_key_usage.c"
            exe = Path(td) / "test_key_usage"
            cfile.write_text(harness, encoding="utf-8")
            comp = subprocess.run([cc, "-std=gnu11", "-Wall", "-Werror", str(cfile), "-o", str(exe)],
                                  capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"opaque ASN1_BIT_STRING compile failed:\n{comp.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"test_key_usage failed:\n{run.stderr}")

    def test_windows_openssl_loader_probes_v3_then_v4_pairs(self):
        src = (ROOT / "src/stdx/dynamicLoader/opensslSymbols.c").read_text(encoding="utf-8")
        start = src.index("static BOOL CALLBACK EnsureLoadedOnceCallback(")
        end = src.index("static void EnsureLoaded(void)", start)
        cb = src[start:end]
        v3_pos = cb.find("{ OPENSSLPATH, OPENSSLPATHSSL }")
        v4_pos = cb.find('{ "libcrypto-4-x64.dll", "libssl-4-x64.dll" }')
        self.assertGreater(v3_pos, 0)
        self.assertGreater(v4_pos, v3_pos)
        self.assertIn("FreeLibrary(crypto)", cb)
        self.assertIn("FreeLibrary(ssl)", cb)


if __name__ == "__main__":
    unittest.main()
