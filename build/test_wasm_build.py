"""Host checks for Wasm targets: python3 -m unittest discover -s build -p 'test_wasm*.py'."""

import importlib.util
import logging
import os
from pathlib import Path
import shutil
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
    """Verify build.py option handling and compiler discovery for Wasm and native targets."""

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

    def run_build(self, argv, is_windows=False, **env):
        merged_env = {**self.env, **env}
        with patch.object(driver, "BUILD_DIR", str(self.root / "out")), \
             patch.object(driver, "CMAKE_BUILD_DIR", str(self.root / "out" / "build")), \
             patch.object(driver, "LOG", logging.getLogger(__name__), create=True), \
             patch.object(driver, "IS_MACOS", False), patch.object(driver, "IS_WINDOWS", is_windows), \
             patch.object(driver, "IS_ARM", False), \
             patch.dict(os.environ, merged_env, clear=True), \
             patch.object(driver.subprocess, "Popen") as popen, \
             patch.object(sys, "argv", ["build.py", "build", "-t", "release", *argv]):
            popen.return_value.stdout.readline.return_value = b""
            popen.return_value.returncode = 0
            driver.main()
            configure = next(c for c in popen.call_args_list if c.args[0][0] == "cmake")
            return configure.args[0], configure.kwargs["env"], os.path.basename(configure.kwargs["cwd"])

    def test_wasm_targets_and_relative_paths(self):
        cwd = os.getcwd()
        self.addCleanup(os.chdir, cwd)
        os.chdir(self.root)
        for target in ("wasm32-wasi", "wasm32-js", "wasm32-wasip2", "wasm32-wasip3"):
            with self.subTest(target=target):
                args, env, build_dir = self.run_build([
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
                self.assertEqual(env["CC"], f"{self.root}/llvm/clang")
                self.assertEqual(env["CXX"], f"{self.root}/llvm/clang++")

    def test_wasm_compiler_from_cangjie_home_with_empty_path(self):
        sdk_llvm = self.root / "sdk" / "third_party" / "llvm" / "bin"
        for name in ("clang", "clang++"):
            executable(sdk_llvm / name)
        _, env, _ = self.run_build(
            ["--target", "wasm32-wasi", "--target-sysroot", str(self.root / "wasi-sysroot")],
            PATH="",
            CANGJIE_HOME=str(self.root / "sdk"),
        )
        self.assertEqual(env["CC"], str(sdk_llvm / "clang"))
        self.assertEqual(env["CXX"], str(sdk_llvm / "clang++"))

    def test_wasm_compiler_windows_exe_host(self):
        win_llvm = self.root / "win_sdk" / "third_party" / "llvm" / "bin"
        for name in ("clang.exe", "clang++.exe"):
            executable(win_llvm / name)
        _, env, _ = self.run_build(
            ["--target", "wasm32-wasi", "--target-sysroot", str(self.root / "wasi-sysroot")],
            is_windows=True,
            PATH="",
            CANGJIE_HOME=str(self.root / "win_sdk"),
        )
        self.assertEqual(env["CC"], str(win_llvm / "clang.exe"))
        self.assertEqual(env["CXX"], str(win_llvm / "clang++.exe"))

    def test_wasm_compiler_never_falls_back_to_gcc_or_crashes(self):
        gcc_only = self.root / "gcc_only"
        for name in ("gcc", "g++"):
            executable(gcc_only / name)
        # Must fail cleanly with SystemExit(1) when only gcc/g++ exist in PATH.
        with self.assertRaises(SystemExit) as cm:
            self.run_build(
                ["--target", "wasm32-wasi", "--target-sysroot", str(self.root / "wasi-sysroot")],
                PATH=str(gcc_only),
            )
        self.assertNotEqual(cm.exception.code, 0)
        # Must fail cleanly with SystemExit(1) (never TypeError) when PATH is empty.
        with self.assertRaises(SystemExit) as cm2:
            self.run_build(
                ["--target", "wasm32-js", "--target-sysroot", str(self.root / "wasi-sysroot")],
                PATH="",
            )
        self.assertNotEqual(cm2.exception.code, 0)

    def test_wasm_threads_build_args_forwarded(self):
        args, _, _ = self.run_build([
            "--target", "wasm32-wasi",
            "--target-toolchain", str(self.root / "llvm"),
            "--target-sysroot", str(self.root / "wasi-sysroot"),
            "--build-args=--wasm-threads",
        ])
        self.assertIn("-DCANGJIE_BUILD_ARGS=--wasm-threads", args)

    def test_native_build_unaffected_by_wasm_support(self):
        args, _, build_dir = self.run_build([])
        self.assertEqual(build_dir, "build")
        self.assertIn("-DCMAKE_TOOLCHAIN_FILE=../../build/common/linux_x86_64_toolchain.cmake", args)
        self.assertFalse(any(a.startswith("-DTRIPLE=") for a in args))


class WasmToolchainAndPackages(unittest.TestCase):
    """Verify wasm32_toolchain.cmake guards and WasmStdxPackages.cmake package selection."""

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
            "log", "logger", "string_intern", "crypto", "crypto.common", "crypto.digest",
            "crypto.crypto", "effect", "actors", "unittest", "unittest.data", "compress",
            "compress.zlib", "compress.tar",
        ):
            self.assertIn(expected, pkgs)
        for excluded in ("net.http", "net.tls", "crypto.keys", "crypto.kit", "crypto.x509", "fuzz", "chir", "syntax"):
            self.assertNotIn(excluded, pkgs)
        self.assertEqual(len(pkgs), 23)

    def test_wasm32_wasip2_packages(self):
        for without_effect in (False, True):
            with self.subTest(without_effect=without_effect):
                base = self.query_packages("wasm32-wasi", without_effect)
                pkgs = self.query_packages("wasm32-wasip2", without_effect)
                self.assertCountEqual(pkgs, [*base, "net", "net.http"])

    def test_wasm32_wasip3_packages(self):
        for without_effect in (False, True):
            with self.subTest(without_effect=without_effect):
                base = self.query_packages("wasm32-wasi", without_effect)
                pkgs = self.query_packages("wasm32-wasip3", without_effect)
                self.assertCountEqual(pkgs, [*base, "net", "net.http"])
        self.assertEqual(len(self.query_packages("wasm32-wasip3", False)), 25)

    def test_wasip2_and_wasip3_http_dependencies(self):
        with tempfile.TemporaryDirectory() as tmp:
            for triple in ("wasm32-wasip2", "wasm32-wasip3"):
                for module in ("LibraryDependencies", "LibraryDependenciesV2"):
                    with self.subTest(triple=triple, module=module):
                        script = Path(tmp) / "deps.cmake"
                        script.write_text(
                            f'set(TRIPLE "{triple}")\n'
                            f'include("{ROOT / "build/libs" / module}.cmake")\n'
                            'message(STATUS "HTTP=${NET_HTTP_DEPENDENCIES}")\n'
                        )
                        res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
                        self.assertIn("cangjieUrl", res.stdout)
                        self.assertNotIn("Tls", res.stdout)

    def test_wasip3_selects_p2_fallback_and_p3_when_libc_present(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name in ("clang", "clang++", "llvm-ar", "llvm-ranlib"):
                executable(root / "bin" / name)
            script = root / "probe_p3.cmake"
            script.write_text(
                'set(TRIPLE "wasm32-wasip3")\n'
                f'set(CANGJIE_TARGET_SYSROOT "{root}")\n'
                f'set(CANGJIE_TARGET_TOOLCHAIN "{root / "bin"}")\n'
                f'include("{ROOT / "build/common/wasm32_toolchain.cmake"}")\n'
                'message(STATUS "TARGETS=${CMAKE_C_COMPILER_TARGET},${CMAKE_CXX_COMPILER_TARGET}")\n'
            )
            res = subprocess.run(["cmake", "-P", str(script)], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("wasm32-wasip2/wasi/api.h", res.stderr)

            (root / "include/wasm32-wasip2/wasi").mkdir(parents=True)
            (root / "include/wasm32-wasip2/wasi/api.h").touch()
            res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
            self.assertIn("TARGETS=wasm32-wasip2,wasm32-wasip2", res.stdout)

            (root / "lib/wasm32-wasip3").mkdir(parents=True)
            (root / "lib/wasm32-wasip3/libc.a").touch()
            res = subprocess.run(["cmake", "-P", str(script)], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("wasm32-wasip3/wasi/api.h", res.stderr)

            (root / "include/wasm32-wasip3/wasi").mkdir(parents=True)
            (root / "include/wasm32-wasip3/wasi/api.h").touch()
            res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
            self.assertIn("TARGETS=wasm32-wasip3,wasm32-wasip3", res.stdout)

    def test_wasip2_and_wasip3_reject_wasm_threads(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name in ("clang", "clang++", "llvm-ar", "llvm-ranlib"):
                executable(root / "bin" / name)
            (root / "include/wasm32-wasip2/wasi").mkdir(parents=True)
            (root / "include/wasm32-wasip2/wasi/api.h").touch()
            (root / "include/wasm32-wasip2/cjcj_network.h").touch()
            for triple in ("wasm32-wasip2", "wasm32-wasip3"):
                with self.subTest(triple=triple):
                    out = root / f"b-{triple}"
                    res = subprocess.run(
                        [
                            "cmake",
                            "-S", str(ROOT),
                            "-B", str(out),
                            f"-DCMAKE_TOOLCHAIN_FILE={ROOT / 'build/common/wasm32_toolchain.cmake'}",
                            f"-DTRIPLE={triple}",
                            f"-DCANGJIE_TARGET_SYSROOT={root}",
                            f"-DCANGJIE_TARGET_TOOLCHAIN={root / 'bin'}",
                            "-DCANGJIE_BUILD_ARGS=--wasm-threads",
                        ],
                        capture_output=True,
                        text=True,
                    )
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn(f"{triple} does not support --wasm-threads", res.stderr)

    def test_wasip2_requires_target_headers_and_selects_p2_clang(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name in ("clang", "clang++", "llvm-ar", "llvm-ranlib"):
                executable(root / "bin" / name)
            script = root / "probe.cmake"
            script.write_text(
                'set(TRIPLE "wasm32-wasip2")\n'
                f'set(CANGJIE_TARGET_SYSROOT "{root}")\n'
                f'set(CANGJIE_TARGET_TOOLCHAIN "{root / "bin"}")\n'
                f'include("{ROOT / "build/common/wasm32_toolchain.cmake"}")\n'
                'message(STATUS "TARGETS=${CMAKE_C_COMPILER_TARGET},${CMAKE_CXX_COMPILER_TARGET}")\n'
            )
            include = root / "include"
            (include / "wasi").mkdir(parents=True)
            (include / "wasi/api.h").touch()
            for header in ("wasi/api.h", "cjcj_network.h"):
                res = subprocess.run(["cmake", "-P", str(script)], capture_output=True, text=True)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(f"wasm32-wasip2/{header}", res.stderr)
                path = include / "wasm32-wasip2" / header
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
            self.assertIn("TARGETS=wasm32-wasip2,wasm32-wasip2", res.stdout)

    def test_wasm32_js_omits_fs_packages(self):
        pkgs = self.query_packages("wasm32-js")
        for expected in ("compress.zlib", "crypto.digest", "crypto.crypto"):
            self.assertIn(expected, pkgs)
        for fs_pkg in ("compress", "compress.tar", "unittest.data"):
            self.assertNotIn(fs_pkg, pkgs)
        self.assertEqual(len(pkgs), 20)

    def test_toolchain_fails_cleanly_when_tool_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / "sr" / "include" / "wasi").mkdir(parents=True)
            (root / "sr" / "include" / "wasi" / "api.h").write_text("")
            incomplete = root / "incomplete_bin"
            for name in ("clang", "clang++", "llvm-ranlib"):  # intentionally omit llvm-ar
                executable(incomplete / name)
            script = root / "probe.cmake"
            script.write_text(
                'set(TRIPLE "wasm32-wasi")\n'
                f'set(CANGJIE_TARGET_SYSROOT "{root / "sr"}")\n'
                f'set(CANGJIE_TARGET_TOOLCHAIN "{incomplete}")\n'
                f'include("{ROOT / "build/common/wasm32_toolchain.cmake"}")\n'
            )
            res = subprocess.run(["cmake", "-P", str(script)], capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("CMAKE_AR", res.stderr)

    def test_toolchain_sets_find_root_mode_and_discovers_all_tools(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            (root / "sr" / "include" / "wasi").mkdir(parents=True)
            (root / "sr" / "include" / "wasi" / "api.h").write_text("")
            complete = root / "bin"
            for name in ("clang", "clang++", "llvm-ar", "llvm-ranlib"):
                executable(complete / name)
            script = root / "probe_ok.cmake"
            script.write_text(
                'set(TRIPLE "wasm32-wasi")\n'
                f'set(CANGJIE_TARGET_SYSROOT "{root / "sr"}")\n'
                f'set(CANGJIE_TARGET_TOOLCHAIN "{complete}")\n'
                f'include("{ROOT / "build/common/wasm32_toolchain.cmake"}")\n'
                'message(STATUS "MODE=${CMAKE_FIND_ROOT_PATH_MODE_PROGRAM}")\n'
                'message(STATUS "CC=${CMAKE_C_COMPILER}")\n'
                'message(STATUS "AR=${CMAKE_AR}")\n'
            )
            res = subprocess.run(["cmake", "-P", str(script)], check=True, capture_output=True, text=True)
            self.assertIn("-- MODE=NEVER", res.stdout)
            self.assertIn(f"-- CC={complete / 'clang'}", res.stdout)
            self.assertIn(f"-- AR={complete / 'llvm-ar'}", res.stdout)


class WasmP3HttpComponentWiring(unittest.TestCase):
    """Verify src/wasip3/net/http/wire_component.py binary component wiring and fail-closed guards."""

    @classmethod
    def setUpClass(cls):
        wire_spec = importlib.util.spec_from_file_location(
            "wasip3_wire_component", ROOT / "src/wasip3/net/http/wire_component.py"
        )
        cls.wirer = importlib.util.module_from_spec(wire_spec)
        wire_spec.loader.exec_module(cls.wirer)

    def make_base_component(self, *, with_http_table=True, table_is_func=False, with_realloc=True):
        w = self.wirer
        types = [
            b"\x60\x04\x7f\x7f\x7f\x7f\x01\x7f",  # (i32,i32,i32,i32)->i32
            b"\x60\x00\x01\x7f",                  # ()->i32
        ]
        funcs = [0, 1]
        bodies = [
            b"\x00\x41\x40\x0b",  # cabi_realloc -> 64
            b"\x00\x41\x00\x0b",  # run -> 0
        ]
        exports = [
            w.encode_name("memory") + b"\x02\x00",
            w.encode_name("run") + b"\x00\x01",
        ]
        if with_realloc:
            exports.append(w.encode_name("cabi_realloc") + b"\x00\x00")
        if with_http_table:
            kind = b"\x00\x01" if table_is_func else b"\x01\x00"
            exports.append(w.encode_name(w.HTTP_TABLE_EXPORT) + kind)

        core = bytearray(w.CORE_HEADER)
        core += w.encode_section(1, w.encode_vec(types))
        core += w.encode_section(3, w.encode_vec([w.uleb(f) for f in funcs]))
        if with_http_table and not table_is_func:
            core += w.encode_section(4, w.encode_vec([b"\x70\x00" + w.uleb(33)]))
        core += w.encode_section(5, w.encode_vec([b"\x00\x01"]))
        core += w.encode_section(7, w.encode_vec(exports))
        core += w.encode_section(10, w.encode_vec([w.uleb(len(b)) + b for b in bodies]))

        comp = bytearray(w.COMPONENT_HEADER)
        comp += w.encode_section(1, bytes(core))
        comp += w.encode_section(2, w.uleb(1) + b"\x00\x00\x00")  # instantiate core module 0 with 0 args
        # Alias run, lift async wasi:cli/run@0.3.0 so Wasmtime can run it as a P3 command.
        comp += w.encode_section(6, w.uleb(1) + b"\x00\x00\x01\x00" + w.encode_name("run"))
        comp += w.encode_section(7, w.uleb(1) + b"\x6a\x00\x00")  # type 0: (result)
        comp += w.encode_section(7, w.uleb(1) + b"\x43\x00\x00\x00")  # type 1: async func() -> (result)
        comp += w.encode_section(8, w.uleb(1) + b"\x00\x00\x00\x00\x01")  # canon lift core func 0 as type 1
        comp += w.encode_section(5, w.uleb(1) + b"\x01\x01" + w.encode_extern_name("run") + b"\x01\x00")
        comp += w.encode_section(11, w.uleb(1) + w.encode_extern_name("wasi:cli/run@0.3.0") + b"\x05\x00\x00")
        return bytes(comp)

    def test_passthrough_when_http_unused(self):
        base = self.make_base_component(with_http_table=False)
        self.assertEqual(self.wirer.wire_component_bytes(base), base)

    def test_wires_http_imports_and_is_idempotent(self):
        base = self.make_base_component(with_http_table=True)
        wired = self.wirer.wire_component_bytes(base)
        self.assertNotEqual(wired, base)
        self.assertIn(b"wasi:http/types@0.3.0", wired)
        self.assertIn(b"wasi:http/client@0.3.0", wired)
        self.assertEqual(self.wirer.wire_component_bytes(wired), wired)

        wasmtime = os.environ.get("WASMTIME") or shutil.which("wasmtime")
        if wasmtime:
            with tempfile.TemporaryDirectory() as tmp:
                comp = Path(tmp) / "wired.wasm"
                comp.write_bytes(wired)
                res = subprocess.run(
                    [
                        str(wasmtime), "run",
                        "-W", "exceptions=y",
                        "-W", "component-model-async=y",
                        "-S", "p3=y",
                        "-S", "http=y",
                        str(comp),
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode, 0, res.stderr)

    def test_fail_closed_preserves_existing_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad_table = Path(tmp) / "bad_table.wasm"
            bad_table.write_bytes(self.make_base_component(table_is_func=True))
            out = Path(tmp) / "out.wasm"
            sentinel = b"preserve-existing-component"
            out.write_bytes(sentinel)
            with self.assertRaises(self.wirer.WasmComponentError):
                self.wirer.wire_component_file(bad_table, out)
            self.assertEqual(out.read_bytes(), sentinel)

            no_realloc = Path(tmp) / "no_realloc.wasm"
            no_realloc.write_bytes(self.make_base_component(with_realloc=False))
            with self.assertRaises(self.wirer.WasmComponentError):
                self.wirer.wire_component_file(no_realloc, out)
            self.assertEqual(out.read_bytes(), sentinel)


if __name__ == "__main__":
    unittest.main()
