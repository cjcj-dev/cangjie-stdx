/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/compress/*.cj and link tar_gzip_cleanup_fixture.c with
// the linker options --wrap=CJ_ZlibStreamEncodeFini and --wrap=CJ_ZlibStreamDecodeFini.
package stdx.compress

import std.fs.*
import std.io.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.compress.tar.TarException

foreign func TarGzipEncodeFiniCount(): Int64

foreign func TarGzipDecodeFiniCount(): Int64

func withTempDir(action: (Path) -> Unit): Unit {
    let dir = Directory.createTemp(Path("/tmp"))
    try {
        action(dir)
    } finally {
        remove(dir, recursive: true)
    }
}

@Test
func testArchiveFailureReleasesCompressor() {
    withTempDir {
        dir =>
        let source = dir.join("source")
        Directory.create(source)
        File.writeTo(source.join("a.txt"), "content".toArray())

        let missing = ByteBuffer()
        var before = unsafe { TarGzipEncodeFiniCount() }
        @ExpectThrows[TarException](TarGzip.archive(fromDir: dir.join("missing"), destStream: missing,
            includeBaseDirectory: false))
        @Expect(unsafe { TarGzipEncodeFiniCount() } - before, 1)
        @Expect(missing.length, 0)

        // fail after an entry is written, when compressed data is pending
        before = unsafe { TarGzipEncodeFiniCount() }
        let filter = {path: Path => if (path.fileName == "a.txt") { throw IllegalStateException("filter") } else { true }}
        let partial = dir.join("partial.tar.gz")
        @ExpectThrows[IllegalStateException](TarGzip.archive(fromDir: source, filter: filter, destFile: partial,
            includeBaseDirectory: true))
        @Expect(unsafe { TarGzipEncodeFiniCount() } - before, 1)
        @Expect(File.readFrom(partial).size, 0)
    }
}

@Test
func testExtractFailureReleasesDecompressor() {
    withTempDir {
        dir =>
        let source = dir.join("source")
        Directory.create(source)
        File.writeTo(source.join("a.txt"), "content".toArray())
        let archive = dir.join("a.tar.gz")
        TarGzip.archive(fromDir: source, destFile: archive, includeBaseDirectory: false)

        let target = dir.join("target")
        Directory.create(target)
        var before = unsafe { TarGzipDecodeFiniCount() }
        TarGzip.extract(fromTarGzip: archive, destDir: target, overwrite: false)
        @Expect(unsafe { TarGzipDecodeFiniCount() } - before, 1)
        @Expect(String.fromUtf8(File.readFrom(target.join("a.txt"))), "content")

        before = unsafe { TarGzipDecodeFiniCount() }
        @ExpectThrows[TarException](TarGzip.extract(fromTarGzip: archive, destDir: target, overwrite: false))
        @Expect(unsafe { TarGzipDecodeFiniCount() } - before, 1)
    }
}
