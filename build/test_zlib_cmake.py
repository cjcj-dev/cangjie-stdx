"""Run with python3 -m unittest discover -s build -p 'test_zlib_cmake.py'."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ZLIB_MODULE = Path(__file__).resolve().parent / "common/modules/Zlib.cmake"

# The fixture uses zlib 1.3.2's default for testing. It has no compiler or SDK
# dependency, but exercises the real module's nested configure, build and install.
ZLIB_FIXTURE = """\
cmake_minimum_required(VERSION 3.16.5)
project(zlib_fixture NONE)

option(ZLIB_BUILD_TESTING "Enable Zlib Examples as tests" ON)
if(ZLIB_BUILD_TESTING)
    message(FATAL_ERROR "infcover -coverage must not be built")
endif()
if(NOT ZLIB_BUILD_TESTING STREQUAL "OFF")
    message(FATAL_ERROR "ZLIB_BUILD_TESTING must be explicitly OFF")
endif()

foreach(flag ZLIB_BUILD_SHARED ZLIB_BUILD_STATIC ZLIB_INSTALL)
    if(NOT "${${flag}}" STREQUAL "ON")
        message(FATAL_ERROR "${flag} must be explicitly ON")
    endif()
endforeach()

install(FILES CMakeLists.txt DESTINATION share/zlib-fixture)
"""


class ZlibCMake(unittest.TestCase):
    def check_zlib_options(self, ios):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "zlib"
            source.mkdir()
            (source / "CMakeLists.txt").write_text(ZLIB_FIXTURE, encoding="utf-8")
            harness = root / "configure-zlib.cmake"
            harness.write_text(
                'cmake_minimum_required(VERSION 3.16.5)\ninclude("${ZLIB_MODULE}")\n',
                encoding="utf-8",
            )
            command = ["cmake", f"-DIOS={ios}", f"-DZLIB_MODULE={ZLIB_MODULE}",
                       f"-DCANGJIE_ZLIB_SOURCE_DIR={source}", "-P", str(harness)]
            result = subprocess.run(command, cwd=root, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(result.returncode, 0, f"IOS={ios}\n{result.stdout}")
            installed = root / "third_party/zlib/share/zlib-fixture/CMakeLists.txt"
            self.assertTrue(installed.is_file(), f"IOS={ios}: fixture was not installed")

    def test_zlib_options_ios(self):
        self.check_zlib_options("ON")

    def test_zlib_options_non_ios(self):
        self.check_zlib_options("OFF")
