/*
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/compress/tar/*.cj.
package stdx.compress.tar

import std.io.ByteBuffer
import std.time.DateTime
import std.unittest.*
import std.unittest.testmacro.*

private func emptyFileHeader(format: TarEntryFormat, name: String): TarHeader {
    TarHeader(format: format, name: name, mode: 0o644, mTime: DateTime.UnixEpoch,
        entryType: TarEntryType.RegularFile, checksum: 0, size: 0, uid: 0, gid: 0, linkName: "")
}

@Test
func testUstarPathSplit() {
    let prefix = String(Array<Rune>(155, repeat: r'p'))
    let name = String(Array<Rune>(100, repeat: r'n'))
    let path = "${prefix}/${name}"
    let buffer = ByteBuffer()
    UstarTarEntry(emptyFileHeader(TarEntryFormat.Ustar, path)).writeTo(buffer)
    @Expect(TarReader(buffer).tryGetNextEntry()?.name, Some(path))

    for (invalid in ["${prefix}p/${name}", "${path}n", "${prefix}/"]) {
        let entry = UstarTarEntry(emptyFileHeader(TarEntryFormat.Ustar, invalid))
        @ExpectThrows[TarException](entry.writeTo(ByteBuffer()))
    }
}

@Test
func testPaxPathAcrossBlocks() {
    // The record includes the length, a space, "path=" and a newline.
    for (length in [501, 502, 503, 1012, 1013, 1014, 1600]) {
        let name = String(Array<Rune>(length, repeat: r'a'))
        let buffer = ByteBuffer()
        PaxTarEntry(emptyFileHeader(TarEntryFormat.Pax, name)).writeTo(buffer)
        @Expect(TarReader(buffer).tryGetNextEntry()?.name, Some(name))
    }
}

@Test
func testWindowsPathPrefixComparison() {
    let prefix = "//?/unc/".toArray()
    @Expect(prefix.equalsIgnoreCaseAndSlash("\\\\?\\UNC\\"))
    @Expect(!prefix.equalsIgnoreCaseAndSlash("\\\\.\\UNC\\"))
    @Expect(!prefix.equalsIgnoreCaseAndSlash("\\\\?xUNC\\"))
    @Expect(!"[".toArray().equalsIgnoreCaseAndSlash("{"))
}
