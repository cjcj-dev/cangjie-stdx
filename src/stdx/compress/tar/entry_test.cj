/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.compress.tar

import std.io.{ByteBuffer, readToEnd}
import std.time.DateTime
import std.unittest.*
import std.unittest.testmacro.*

private func header(name: String, uid!: Int32 = 0, gid!: Int32 = 0): TarHeader {
    return TarHeader(
        format: TarEntryFormat.Gnu,
        name: name,
        mode: 0o644,
        mTime: DateTime.UnixEpoch,
        entryType: TarEntryType.RegularFile,
        checksum: 0,
        size: 0,
        uid: uid,
        gid: gid,
        linkName: ""
    )
}

private func fields(): TarHeaderBuffer {
    let buffer = TarHeaderBuffer()
    "0000644".encodeTo(buffer[FieldLocation.MODE])
    "0000000".encodeTo(buffer[FieldLocation.UID])
    "0000000".encodeTo(buffer[FieldLocation.GID])
    "00000000000".encodeTo(buffer[FieldLocation.SIZE])
    "00000000000".encodeTo(buffer[FieldLocation.M_TIME])
    buffer[FieldLocation.TYPE_FLAG][0] = TarEntryType.RegularFile.flag
    GNU_MAGIC.encodeTo(buffer[FieldLocation.MAGIC])
    GNU_VERSION.encodeTo(buffer[FieldLocation.VERSION])
    return buffer
}

private func readBack(buffer: TarHeaderBuffer): TarEntry {
    let archive = ByteBuffer()
    buffer.writeTo(archive)
    archive.write(Array<UInt8>(2 * TAR_BLOCK_SIZE, repeat: 0))
    return TarReader(archive).iterator().next().getOrThrow()
}

@Test
class OwnerAndNameEncodingTest {
    /* GNU tar stores identifiers above 0o7777777 in base-256. */
    @TestCase
    func largeOwnerIds(): Unit {
        let buffer = fields()
        "big".encodeTo(buffer[FieldLocation.NAME])
        let id: Array<UInt8> = [0x80, 0, 0, 0, 0, 0x2D, 0xC6, 0xC0]
        id.copyTo(buffer[FieldLocation.UID], 0, 0, id.size)
        id.copyTo(buffer[FieldLocation.GID], 0, 0, id.size)
        let entry = readBack(buffer)
        @Expect(entry.uid, 3000000)
        @Expect(entry.gid, 3000000)
    }

    /* A writer that keeps the full name in an extension cuts the header copy at a byte limit. */
    @TestCase
    func nameFieldCutInsideCharacter(): Unit {
        let full = unsafe { "中".rawData() }
        for (lead in 97..101) {
            let buffer = fields()
            let name = Array<UInt8>(FieldLocation.NAME.length, { i =>
                if (i < lead) { b'a' } else { full[(i - lead) % full.size] }
            })
            name.copyTo(buffer[FieldLocation.NAME], 0, 0, name.size)
            name.copyTo(buffer[FieldLocation.LINK_NAME], 0, 0, name.size)
            let expected = "a" * (if (lead > 100) { 100 } else { lead }) + (if (lead == 97) { "中" } else { "" })
            let entry = readBack(buffer)
            @Expect(entry.name, expected)
            @Expect(entry.linkName, expected)
        }
    }

    @TestCase
    func invalidNameIsStillRejected(): Unit {
        let buffer = fields()
        let name: Array<UInt8> = [b'a', 0xE4, 0xB8, b'b']
        name.copyTo(buffer[FieldLocation.NAME], 0, 0, name.size)
        @ExpectThrows[IllegalArgumentException](readBack(buffer))
    }

    @TestCase
    func negativeValuesAreRejected(): Unit {
        let out = ByteBuffer()
        @ExpectThrows[TarException](GnuTarEntry(header("a", uid: -2)).writeTo(out))
        @ExpectThrows[TarException](GnuTarEntry(header("a", gid: -2)).writeTo(out))
        @Expect(readToEnd(out).size, 0)
    }
}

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
