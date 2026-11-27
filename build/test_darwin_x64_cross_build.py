"""Configure-only checks: python3 -m unittest discover -s build -p 'test_darwin*.py'."""
import importlib.util
import logging
import os
from pathlib import Path
import re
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
        (cls.root / "CMakeLists.txt").symlink_to(FIXTURE)
        (cls.root / "stdx").symlink_to(ROOT / "src/stdx", target_is_directory=True)
        host = cls.root / "host-sdk"
        (host / "bin").mkdir(parents=True)
        (host / "bin/cjc").touch(mode=0o755)  # configure only checks identity on PATH
        xcrun = host / "bin/xcrun"
        xcrun.write_text('#!/bin/sh\ncase "$3" in\n'
                         '  --show-sdk-path) echo "$2";;\n'
                         '  --show-sdk-version) [ "$2" = "/target/MacOSX.sdk" ] && echo 15.0;;\nesac\n')
        xcrun.chmod(0o755)
        (host / "third_party/flatbuffers/cangjie").mkdir(parents=True)
        cls.env = dict(os.environ, CANGJIE_HOME=str(cls.root / "target-sdk"),
                       STDX_HOST_CANGJIE_HOME=str(host), PATH=str(host / "bin") + os.pathsep + os.environ["PATH"])
        cls.graphs = {}

    def configure(self, platform="macos", cpu="arm64", skip_plugin=False):
        out = self.root / f"{platform}-{cpu}-{skip_plugin}"
        if out not in self.graphs:
            cmake("-S", self.root, "-B", out, "-G", "Ninja", f"-DSTDX={ROOT}", f"-DHOST_CPU={cpu}",
                  f"-DPLATFORM={platform}", f"-DCANGJIE_BUILD_WITHOUT_PLUGIN={int(skip_plugin)}",
                  "-DCMAKE_OSX_ARCHITECTURES=arm64", env=self.env)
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
            with (patch.object(driver, "BUILD_DIR", tmp),
                  patch.object(driver, "LOG", logging.getLogger(__name__), create=True),
                  patch.object(driver, "IS_MACOS", True), patch.object(driver, "IS_WINDOWS", False),
                  patch.dict(os.environ), patch.object(driver.subprocess, "Popen") as popen,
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
                self.assertEqual(build.kwargs["cwd"], str(cwd))
                sys.argv = ["build.py", "install", "--prefix", str(root / "sdk/stdx")]
                driver.main()
                self.assertEqual(popen.call_args.args[0], ["cmake", "--install", ".", "--prefix", str(root / "sdk/stdx")])
                self.assertEqual(popen.call_args.kwargs["cwd"], str(cwd))

    def test_architecture_including_nested_zlib(self):
        out, _, _ = self.configure()
        self.assertIn("CMAKE_OSX_ARCHITECTURES:STRING=x86_64", (out / "CMakeCache.txt").read_text())
        self.assertEqual((out / "ffi-config").read_text().splitlines(), ["x86_64", "/target/MacOSX.sdk"])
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
        self.assertIn("-syslibroot /target/MacOSX.sdk", link)
        self.assertIn("-platform_version macos 12.0.0 15.0", link)
        self.assertNotIn("--sysroot=", link)
        self.assertNotIn("-B/target/bin", link)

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
                    host_chir = self.rule(graph, f"host-closure/lib/{HOST}/libstdx.chir.dylib")
                    self.assertIn(f"{published}/stdx/{IMAGE}", host_chir.splitlines()[0])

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
        image = f"lib-macro_{MACRO}.so"
        self.assertIn("--compile-macro", self.rule(graph, f"modules/{native}/stdx/{image}"))
        self.assertIn(f'"{out}/install-macros/{native}/{image}"', install)
        self.assertIn(f'"{out}/modules/{native}/stdx/install-macros/{MACRO}.cjo"', install)


if __name__ == "__main__":
    unittest.main()
