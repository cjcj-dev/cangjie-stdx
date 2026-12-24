"""Host checks for Wasm targets: python3 -m unittest discover -s build -p 'test_wasm*.py'."""

import importlib.util
import logging
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]

spec = importlib.util.spec_from_file_location("stdx_build", ROOT / "build.py")
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)


def executable(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n")
    path.chmod(0o755)


class WasmDriverOptions(unittest.TestCase):
    """Verify build.py option handling for wasm32-wasi, wasm32-js, and native targets."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / "wasi-sysroot" / "include" / "wasi").mkdir(parents=True)
        (self.root / "wasi-sysroot" / "include" / "wasi" / "api.h").write_text("")
        for name in ("clang", "clang++", "llvm-ar", "llvm-ranlib"):
            executable(self.root / "llvm" / name)
            executable(self.root / "path" / name)
        self.env = {"PATH": str(self.root / "path")}

    def run_build(self, argv, **env):
        with patch.object(driver, "BUILD_DIR", str(self.root / "out")), \
             patch.object(driver, "CMAKE_BUILD_DIR", str(self.root / "out" / "build")), \
             patch.object(driver, "LOG", logging.getLogger(__name__), create=True), \
             patch.object(driver, "IS_MACOS", False), patch.object(driver, "IS_WINDOWS", False), \
             patch.object(driver, "IS_ARM", False), \
             patch.dict(os.environ, {**self.env, **env}, clear=True), \
             patch.object(driver.subprocess, "Popen") as popen, \
             patch.object(sys, "argv", ["build.py", "build", "-t", "release", *argv]):
            popen.return_value.stdout.readline.return_value = b""
            popen.return_value.returncode = 0
            driver.main()
            configure = popen.call_args_list[0]
            return configure.args[0], configure.kwargs["env"], os.path.basename(configure.kwargs["cwd"])

    def test_wasm_targets_and_relative_paths(self):
        cwd = os.getcwd()
        self.addCleanup(os.chdir, cwd)
        os.chdir(self.root)
        for target in ("wasm32-wasi", "wasm32-js"):
            with self.subTest(target=target):
                args, _, build_dir = self.run_build([
                    "--target", target,
                    "--target-toolchain", "llvm",
                    "--target-sysroot", "wasi-sysroot",
                ])
                self.assertEqual(build_dir, f"build-libs-{target}")
                for definition in (
                    "CMAKE_TOOLCHAIN_FILE=../../build/common/wasm32_toolchain.cmake",
                    f"TRIPLE={target}",
                    f"CANGJIE_TARGET_TOOLCHAIN={self.root}/llvm",
                    f"CANGJIE_TARGET_SYSROOT={self.root}/wasi-sysroot",
                ):
                    self.assertIn("-D" + definition, args)

    def test_native_build_unaffected_by_wasm_support(self):
        args, _, build_dir = self.run_build([])
        self.assertEqual(build_dir, "build")
        self.assertIn("-DCMAKE_TOOLCHAIN_FILE=../../build/common/linux_x86_64_toolchain.cmake", args)
        self.assertFalse(any(a.startswith("-DTRIPLE=") for a in args))


class WasmPackageList(unittest.TestCase):
    """Verify WasmStdxPackages.cmake selects the expected guest packages per triple."""

    def query_packages(self, triple, without_effect=False):
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "query.cmake"
            script.write_text(
                f'list(APPEND CMAKE_MODULE_PATH "{ROOT / "build/libs"}")\n'
                f'set(TRIPLE "{triple}")\n'
                f'set(CANGJIE_BUILD_WITHOUT_EFFECT_HANDLERS {"ON" if without_effect else "OFF"})\n'
                'include(WasmStdxPackages)\n'
                'message(STATUS "PKGS=${CANGJIE_WASM_STDX_PACKAGES}")\n'
            )
            res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
            for line in res.stdout.splitlines():
                if line.startswith("-- PKGS="):
                    return line[len("-- PKGS="):].split(";")
            self.fail("PKGS marker missing from cmake -P output")

    def test_wasm32_wasi_packages(self):
        pkgs = self.query_packages("wasm32-wasi")
        for expected in (
            "stdx", "encoding", "encoding.base64", "encoding.hex", "encoding.url",
            "encoding.json", "encoding.json.stream", "serialization", "serialization.serialization",
            "log", "logger", "string_intern", "crypto", "crypto.common", "effect", "actors",
            "unittest", "unittest.data", "compress", "compress.zlib", "compress.tar",
        ):
            self.assertIn(expected, pkgs)
        for excluded in ("net.http", "net.tls", "crypto.digest", "crypto.keys", "crypto.x509", "fuzz", "chir", "syntax"):
            self.assertNotIn(excluded, pkgs)
        self.assertEqual(len(pkgs), 21)

    def test_wasm32_js_omits_fs_packages(self):
        pkgs = self.query_packages("wasm32-js")
        self.assertIn("compress.zlib", pkgs)
        for fs_pkg in ("compress", "compress.tar", "unittest.data"):
            self.assertNotIn(fs_pkg, pkgs)
        self.assertEqual(len(pkgs), 18)


if __name__ == "__main__":
    unittest.main()
