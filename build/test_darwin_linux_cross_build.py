"""Linux host checks for Apple targets: python3 -m unittest discover -s build -p 'test_darwin*.py'."""

import importlib.util
import logging
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
MODULES = ROOT / "build/common/modules"
TARGETS = {"darwin-aarch64": ("arm64", "aarch64"), "darwin-x86_64": ("x86_64", "x86_64")}
# The toolchain files find the LLVM tools next to the compiler, distributions may only add versioned names to PATH.
TOOLS = ("clang", "clang++", "llvm-ar", "llvm-ranlib", "llvm-strip", "llvm-install-name-tool")
LLVM = next((path for path in (Path(os.path.realpath(shutil.which(name) or "/")).parent
                               for name in ["clang"] + [f"clang-{version}" for version in range(23, 14, -1)])
             if all((path / tool).exists() for tool in TOOLS)), None)

spec = importlib.util.spec_from_file_location("stdx_build", ROOT / "build.py")
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)


def executable(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n")
    path.chmod(0o755)


class DriverOptions(unittest.TestCase):
    """The real parser, compiler selection and CMake definitions, without starting CMake."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / "MacOSX.sdk").mkdir()
        self.env = {"PATH": str(self.root / "path")}

    def run_build(self, target, *options, macos=False, **env):
        with patch.object(driver, "BUILD_DIR", str(self.root / "out")), \
             patch.object(driver, "LOG", logging.getLogger(__name__), create=True), \
             patch.object(driver, "IS_MACOS", macos), patch.object(driver, "IS_WINDOWS", False), \
             patch.dict(os.environ, {**self.env, **env}, clear=True), \
             patch.object(driver.subprocess, "Popen") as popen, \
             patch.object(sys, "argv", ["build.py", "build", "-t", "release", "--target", target, *options]):
            popen.return_value.stdout.readline.return_value = b""
            popen.return_value.returncode = 0
            driver.main()
            configure = popen.call_args_list[0]
            return configure.args[0], configure.kwargs["env"], os.path.basename(configure.kwargs["cwd"])

    def test_targets_and_absolute_paths(self):
        for name in ("clang", "clang++"):
            executable(self.root / "tools" / name)
        cwd = os.getcwd()
        self.addCleanup(os.chdir, cwd)
        os.chdir(self.root)
        for target, (arch, processor) in TARGETS.items():
            with self.subTest(target=target):
                args, env, build_dir = self.run_build(
                    target, "--target-toolchain", "tools", "--target-sysroot", "MacOSX.sdk",
                    "--target-lib", "openssl/lib", "--include", "headers", CC="gcc", CXX="g++")
                self.assertEqual(build_dir, f"build-libs-{arch}-apple-darwin")
                for definition in (f"CMAKE_TOOLCHAIN_FILE=../../build/common/darwin_{processor}_toolchain.cmake",
                                   f"CANGJIE_TARGET_SYSROOT={self.root}/MacOSX.sdk",
                                   f"CANGJIE_TARGET_TOOLCHAIN={self.root}/tools",
                                   f"CANGJIE_TARGET_LIB={self.root}/openssl/lib",
                                   f"CANGJIE_INCLUDE={self.root}/headers"):
                    self.assertIn("-D" + definition, args)
                self.assertEqual((env["CC"], env["CXX"]), (f"{self.root}/tools/clang", f"{self.root}/tools/clang++"))
                self.assertEqual(env["ZERO_AR_DATE"], "1")

    def test_compiler_selection(self):
        sdk = ("--target-sysroot", str(self.root / "MacOSX.sdk"))
        _, env, _ = self.run_build("darwin-aarch64", *sdk, CC="/llvm/clang-19", CXX="/llvm/clang++-19")
        self.assertEqual((env["CC"], env["CXX"]), ("/llvm/clang-19", "/llvm/clang++-19"))
        # GCC cannot produce Mach-O objects, so it is not a fallback for these targets.
        for name in ("gcc", "g++"):
            executable(self.root / "path" / name)
        with self.assertRaises(SystemExit):
            self.run_build("darwin-aarch64", *sdk)
        for name in ("clang-19", "clang++-19"):
            executable(self.root / "path" / name)
        _, env, _ = self.run_build("darwin-aarch64", *sdk)
        self.assertEqual(env["CC"], str(self.root / "path/clang-19"))

    def test_sdk_is_required_only_without_macos(self):
        for name in ("clang", "clang++"):
            executable(self.root / "path" / name)
        for target in ("darwin-aarch64", "darwin-x86_64", "ios-aarch64"):
            with self.subTest(target=target), self.assertRaises(SystemExit):
                self.run_build(target)
        args, _, _ = self.run_build("darwin-aarch64", MACOS_SDK_ROOT=str(self.root / "MacOSX.sdk"))
        self.assertIn(f"-DCANGJIE_TARGET_SYSROOT={self.root}/MacOSX.sdk", args)
        args, _, _ = self.run_build("darwin-x86_64", macos=True)
        self.assertIn("-DCANGJIE_TARGET_SYSROOT=", args)


@unittest.skipUnless(platform.system() == "Linux" and LLVM, "needs Linux and LLVM")
class Toolchain(unittest.TestCase):
    """Configure a small project through the production toolchain files and CMake's own Darwin platform."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        for name in ("MacOSX.sdk", "iPhoneOS17.5.sdk"):
            (self.root / name / "usr/include").mkdir(parents=True)
            (self.root / name / "SDKSettings.json").write_text(
                '{"Version": "15.2", "MaximumDeploymentTarget": "15.2.99"}')
        for name in ("xcrun", "codesign", "ld64.lld"):
            executable(self.root / "bin" / name)
        (self.root / "bin/xcrun").write_text(f"#!/bin/sh\necho \"$*\" >> {self.root}/xcrun.log\nexit 1\n")
        (self.root / "f.c").write_text("int f(void) { return 0; }\n")
        (self.root / "CMakeLists.txt").write_text(f"""
cmake_minimum_required(VERSION 3.16.5)
project(probe C CXX)
list(APPEND CMAKE_MODULE_PATH "{MODULES}")
if(MACOS)
    include(ReadDarwinSDKInfo)
endif()
if(WITH_OPENSSL)
    include(PrepareOpenSSL)
endif()
if(WITH_CANGJIE)
    set(TARGET_TRIPLE_DIRECTORY_PREFIX darwin_aarch64)
    set(CANGJIE_CODEGEN_CJNATIVE_BACKEND ON)
    include(AddCangjieSource)
    include({ROOT}/build/libs/AddAndCombineStaticLib.cmake)
    include({ROOT}/build/libs/MakeHostCJNATIVESharedLib.cmake)
    add_custom_target(host_cangjie_flatbuffers)
    add_cangjie_library(package IS_PACKAGE IS_CJNATIVE_BACKEND PACKAGE_NAME package MODULE_NAME stdx SOURCE_DIR ${{CMAKE_SOURCE_DIR}})
    add_cangjie_macro_library_in_local(macro HOST_CLOSURE PACKAGE_NAME macro MODULE_NAME stdx SOURCE_DIR ${{CMAKE_SOURCE_DIR}})
    add_and_combine_static_lib(TARGET combined OUTPUT_NAME libcombined.a LIBRARIES libf.a)
endif()
add_library(f SHARED f.c)
add_library(g SHARED f.c)
target_link_libraries(g f)
install(TARGETS f g DESTINATION lib)
message(STATUS "probe: ${{CMAKE_CROSSCOMPILING}} ${{TRIPLE}} ${{CMAKE_SYSTEM_NAME}} ${{CMAKE_SYSTEM_PROCESSOR}}")
message(STATUS "framework: ${{CMAKE_FIND_FRAMEWORK}}")
message(STATUS "tools: ${{CMAKE_AR}} ${{CMAKE_RANLIB}} ${{CMAKE_STRIP}}")
""")

    def configure(self, toolchain, sdk, *definitions, out=None, **env):
        out = out or Path(tempfile.mkdtemp(dir=self.root))
        inherited = {k: v for k, v in os.environ.items() if not k.startswith(("OPENSSL_", "CMAKE_", "MACOS"))}
        result = subprocess.run(
            ["cmake", "-S", self.root, "-B", out, "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
             f"-DCMAKE_TOOLCHAIN_FILE={ROOT}/build/common/{toolchain}", f"-DCANGJIE_TARGET_SYSROOT={self.root}/{sdk}",
             "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",  # the stub SDK has no libraries
             *definitions],
            env={**inherited, "CC": str(LLVM / "clang"), "CXX": str(LLVM / "clang++"),
                 "CMAKE_LINKER": f"{self.root}/bin/ld64.lld",
                 "PATH": f"{self.root}/bin{os.pathsep}{os.environ['PATH']}", **env},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        return result, out

    def test_macos(self):
        custom = self.root / "custom"
        custom.mkdir()
        for name in ("llvm-ar", "llvm-ranlib", "llvm-strip"):
            (custom / name).symlink_to(LLVM / name)
        for arch, processor in TARGETS.values():
            with self.subTest(arch=arch):
                result, out = self.configure(f"darwin_{processor}_toolchain.cmake", "MacOSX.sdk",
                                             CMAKE_AR=f"{custom}/llvm-ar",
                                             CMAKE_RANLIB=f"{custom}/llvm-ranlib", CMAKE_STRIP=f"{custom}/llvm-strip")
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertIn(f"probe: TRUE {arch}-apple-darwin Darwin {processor}\n", result.stdout)
                self.assertIn("framework: FIRST\n", result.stdout)
                self.assertIn(f"tools: {custom}/llvm-ar {custom}/llvm-ranlib {custom}/llvm-strip\n", result.stdout)
                graph = (out / "build.ninja").read_text() + (out / "CMakeFiles/rules.ninja").read_text()
                for flag in (f"--target={arch}-apple-macos12.0", f"-arch {arch}", f"-isysroot {self.root}/MacOSX.sdk",
                             f"-fuse-ld=lld --ld-path={self.root}/bin/ld64.lld", "INSTALLNAME_DIR = @rpath/"):
                    self.assertIn(flag, graph)
                # LLVM tools do not renew the signature of an arm64 image that is edited after linking.
                self.assertNotIn("install-name-tool", (out / "cmake_install.cmake").read_text())
                self.assertFalse((self.root / "xcrun.log").exists())

    def test_linker_path_survives_reconfiguration(self):
        linker = self.root / "bin/ld64.lld-20"
        executable(linker)
        out = None
        for run in (1, 2):
            with self.subTest(run=run):
                result, out = self.configure("darwin_aarch64_toolchain.cmake", "MacOSX.sdk", out=out,
                                             LDFLAGS="-fuse-ld=lld", CMAKE_LINKER=str(linker))
                self.assertEqual(result.returncode, 0, result.stdout)
                # CMake caches LDFLAGS, so the toolchain file finds -fuse-ld=lld already set in the second run.
                self.assertRegex((out / "CMakeCache.txt").read_text(), "CMAKE_SHARED_LINKER_FLAGS:STRING=.*-fuse-ld=lld")
                links = [line for line in (out / "build.ninja").read_text().splitlines() if "LINK_FLAGS =" in line]
                self.assertEqual(len(links), 2, links)
                for link in links:
                    self.assertEqual(link.split().count("-fuse-ld=lld"), 1, link)
                    self.assertEqual(link.split().count(f"--ld-path={linker}"), 1, link)

    def test_cangjie_commands(self):
        host = self.root / "host-sdk"
        executable(host / "bin/cjc")
        archiver = self.root / "custom/llvm-ar"
        archiver.parent.mkdir()
        archiver.symlink_to(LLVM / "llvm-ar")
        sdk = f"{self.root}/MacOSX.sdk"
        for definitions in ([], ["-DCANGJIE_TARGET_SYSROOT=", f"-DCMAKE_SYSROOT={sdk}"]):
            with self.subTest(definitions=definitions):
                result, out = self.configure(
                    "darwin_aarch64_toolchain.cmake", "MacOSX.sdk", "-DWITH_CANGJIE=ON",
                    f"-DCANGJIE_TARGET_TOOLCHAIN={LLVM}", *definitions, CMAKE_AR=str(archiver),
                    STDX_HOST_CANGJIE_HOME=str(host), PATH=f"{host}/bin{os.pathsep}{os.environ['PATH']}")
                self.assertEqual(result.returncode, 0, result.stdout)
                commands = [line for line in (out / "build.ninja").read_text().splitlines() if "COMMAND =" in line]
                target = [line for line in commands if "--output-type=staticlib" in line]
                macro = [line for line in commands if "--compile-macro" in line]
                combine = [line for line in commands if "MergeArchives.cmake" in line]
                self.assertEqual((len(target), len(macro), len(combine)), (1, 1, 1), commands)
                self.assertIn(f" --target=arm64-apple-darwin -B{LLVM} --sysroot={sdk} ", target[0])
                # The macro runs inside cjc on this host.
                self.assertIn(f" {host}/bin/cjc --compile-macro ", macro[0])
                self.assertNotIn("--target=", macro[0])
                self.assertNotIn("--sysroot", macro[0])
                self.assertIn(f" ARCHIVER {archiver} ", combine[0])

    def test_ios_uses_the_given_sdk(self):
        result, out = self.configure("ios_arm64_toolchain.cmake", "iPhoneOS17.5.sdk")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("probe: TRUE arm64-apple-ios11 iOS aarch64\n", result.stdout)
        graph = (out / "build.ninja").read_text() + (out / "CMakeFiles/rules.ninja").read_text()
        self.assertIn(f"-isysroot {self.root}/iPhoneOS17.5.sdk", graph)
        self.assertNotIn("Xcode.app", graph)

    def test_sdk_version_does_not_use_xcrun(self):
        (self.root / "MacOSX.sdk/SDKSettings.json").unlink()
        result, _ = self.configure("darwin_aarch64_toolchain.cmake", "MacOSX.sdk")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SDKSettings.json", result.stdout)
        self.assertFalse((self.root / "xcrun.log").exists())

    def test_openssl_comes_from_the_target_prefix(self):
        prefix = self.root / "openssl"
        (prefix / "include/openssl").mkdir(parents=True)
        (prefix / "lib").mkdir()
        (prefix / "include/openssl/ssl.h").touch()
        (prefix / "include/openssl/opensslv.h").write_text(
            "# define OPENSSL_VERSION_MAJOR 3\n# define OPENSSL_VERSION_MINOR 0\n# define OPENSSL_VERSION_PATCH 0\n"
            '# define OPENSSL_VERSION_STR "3.0.0"\n')
        for name in ("libssl.dylib", "libcrypto.dylib"):
            (prefix / "lib" / name).touch()
        for toolchain, sdk in (("darwin_aarch64_toolchain.cmake", "MacOSX.sdk"),
                               ("ios_arm64_toolchain.cmake", "iPhoneOS17.5.sdk")):
            for definitions, env in (([f"-DCANGJIE_TARGET_LIB={prefix}/lib"], {}), ([], {"OPENSSL_ROOT_DIR": str(prefix)})):
                with self.subTest(toolchain=toolchain, env=env):
                    result, out = self.configure(toolchain, sdk, "-DWITH_OPENSSL=ON", *definitions, **env)
                    self.assertEqual(result.returncode, 0, result.stdout)
                    cache = (out / "CMakeCache.txt").read_text()
                    self.assertIn(f"OPENSSL_INCLUDE_DIR:PATH={prefix}/include\n", cache)
                    self.assertIn(f"OPENSSL_SSL_LIBRARY:FILEPATH={prefix}/lib/libssl.dylib\n", cache)
        result, out = self.configure("darwin_aarch64_toolchain.cmake", "MacOSX.sdk", "-DWITH_OPENSSL=ON")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("OPENSSL_INCLUDE_DIR:PATH=OPENSSL_INCLUDE_DIR-NOTFOUND\n", (out / "CMakeCache.txt").read_text())


if __name__ == "__main__":
    unittest.main()
