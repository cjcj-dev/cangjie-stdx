/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package tar_r9_test

import std.collection.ArrayList
import std.fs.{Directory, File, FileInfo, OpenMode, Path, SymbolicLink, exists, remove}
import std.io.{ByteBuffer, InputStream}
import std.unittest.*
import std.unittest.testmacro.*
import stdx.compress.tar.*

private func readAllBytes(s: InputStream): Array<UInt8> {
    let out = ArrayList<UInt8>()
    let tmp = Array<UInt8>(1024, repeat: 0u8)
    while (true) {
        let n = s.read(tmp)
        if (n <= 0) {
            break
        }
        out.add(all: tmp[..n])
    }
    return out.toArray()
}

private func writeOctalField(hdr: Array<UInt8>, offset: Int64, length: Int64, value: Int64): Unit {
    var v = value
    var idx = offset + length - 2
    hdr[offset + length - 1] = 0u8
    while (idx >= offset) {
        hdr[idx] = UInt8(b'0') + UInt8(v & 7)
        v >>= 3
        idx -= 1
    }
}

private func writeAsciiField(hdr: Array<UInt8>, offset: Int64, text: String): Unit {
    let bytes = text.toArray()
    for (i in 0..bytes.size) {
        hdr[offset + i] = bytes[i]
    }
}

private func finalizeChecksum(hdr: Array<UInt8>): Unit {
    for (i in 148..156) {
        hdr[i] = b' '
    }
    var sum: Int64 = 0
    for (b in hdr) {
        sum += Int64(b)
    }
    writeOctalField(hdr, 148, 7, sum)
    hdr[155] = b' '
}

private func makeRawTarHeader(
    name: String,
    typeFlag: UInt8,
    size: Int64,
    linkName!: String = "",
    magic!: String = "ustar ",
    version!: Array<UInt8> = [b' ', 0u8],
    rawMtime!: ?Array<UInt8> = None
): Array<UInt8> {
    let hdr = Array<UInt8>(512, repeat: 0u8)
    writeAsciiField(hdr, 0, name)
    writeOctalField(hdr, 100, 8, 0o644)
    writeOctalField(hdr, 108, 8, 0)
    writeOctalField(hdr, 116, 8, 0)
    writeOctalField(hdr, 124, 12, size)
    if (let Some(mt) <- rawMtime) {
        for (i in 0..mt.size) {
            hdr[136 + i] = mt[i]
        }
    } else {
        writeOctalField(hdr, 136, 12, 1700000000)
    }
    hdr[156] = typeFlag
    if (!linkName.isEmpty()) {
        writeAsciiField(hdr, 157, linkName)
    }
    writeAsciiField(hdr, 257, magic)
    hdr[263] = version[0]
    hdr[264] = version[1]
    finalizeChecksum(hdr)
    return hdr
}

@Test
class TarR9RegressionTest {
    @TestCase
    func ustarSplitsLongPrefixAndShortNameCorrectly(): Unit {
        let dir1 = StringBuilder()
        for (_ in 0..60) { dir1.append("a") }
        let dir2 = StringBuilder()
        for (_ in 0..55) { dir2.append("b") }
        let longPath = "${dir1.toString()}/${dir2.toString()}/leaf_file.txt"
        // Total length 60 + 1 + 55 + 1 + 13 = 130 > 100, prefix 116 <= 155, name 13 <= 100.
        let root = Directory.createTemp("/tmp")
        try {
            let srcFile = root.join("src.txt")
            File.writeTo(srcFile, "ustar-payload".toArray())
            let entry = UstarTarEntry(srcFile)
            entry.name = longPath
            let buf = ByteBuffer()
            entry.writeTo(buf)
            buf.write(Array<UInt8>(1024, repeat: 0u8))

            let reader = TarReader(buf)
            var foundName = ""
            var foundData = ""
            for (e in reader) {
                foundName = e.name
                if (let Some(s) <- e.stream) {
                    foundData = String.fromUtf8(readAllBytes(s))
                }
            }
            @Assert(foundName, longPath)
            @Assert(foundData, "ustar-payload")
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func gnuLongNameStripsTrailingNulAndExtractsCleanly(): Unit {
        let seg = StringBuilder()
        for (_ in 0..120) { seg.append("x") }
        let longName = "${seg.toString()}/file.txt"
        let root = Directory.createTemp("/tmp")
        try {
            let srcFile = root.join("src.txt")
            File.writeTo(srcFile, "gnu-long-ok".toArray())
            let entry = GnuTarEntry(srcFile)
            entry.name = longName
            let buf = ByteBuffer()
            entry.writeTo(buf)
            buf.write(Array<UInt8>(1024, repeat: 0u8))

            let outDir = root.join("out")
            Tar.extract(fromStream: buf, destDir: outDir, overwrite: true)
            let extracted = outDir.join(longName)
            @Assert(exists(extracted))
            @Assert(String.fromUtf8(File.readFrom(extracted)), "gnu-long-ok")
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func negativeGnuBase256MtimeParsesWithoutOvershift(): Unit {
        // 12-byte big-endian two's-complement for -1000: 10 x 0xFF, 0xFC, 0x18.
        let neg1000: Array<UInt8> = [
            0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8,
            0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFCu8, 0x18u8
        ]
        let hdr = makeRawTarHeader("pre1970.txt", b'0', 0, rawMtime: Some(neg1000))
        let buf = ByteBuffer()
        buf.write(hdr)
        buf.write(Array<UInt8>(1024, repeat: 0u8))

        let reader = TarReader(buf)
        var count = 0
        var secs: Int64 = 0
        for (e in reader) {
            count += 1
            @Assert(e.name, "pre1970.txt")
            secs = e.modificationTime.toUnixTimeStamp().toSeconds()
        }
        @Assert(count, 1)
        @Assert(secs, -1000)

        // Overflowing 12-byte negative value (< Int64.Min) throws TarException, not ArithmeticException.
        let overflowNeg: Array<UInt8> = [
            0xFFu8, 0xFEu8, 0x00u8, 0x00u8, 0x00u8, 0x00u8,
            0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8
        ]
        let badHdr = makeRawTarHeader("overflow.txt", b'0', 0, rawMtime: Some(overflowNeg))
        let badBuf = ByteBuffer()
        badBuf.write(badHdr)
        badBuf.write(Array<UInt8>(1024, repeat: 0u8))
        var threwTar = false
        try {
            for (_ in TarReader(badBuf)) {}
        } catch (_: TarException) {
            threwTar = true
        }
        @Assert(threwTar)
    }

    @TestCase
    func unsupportedGnuSpecialEntriesSkipTheirPayload(): Unit {
        let buf = ByteBuffer()
        // Precede the skipped volume header with a GNU long-name ('L') block to verify per-entry
        // metadata targeting the skipped special entry is cleared and never leaks to the next real entry.
        let staleName = "stale_skipped_vol_name\0".toArray()
        buf.write(makeRawTarHeader("././@LongLink", b'L', staleName.size))
        let staleBlock = Array<UInt8>(512, repeat: 0u8)
        staleName.copyTo(staleBlock, 0, 0, staleName.size)
        buf.write(staleBlock)
        // Volume header ('V') carrying 600 bytes of payload (2 blocks = 1024 bytes).
        buf.write(makeRawTarHeader("volhdr", b'V', 600))
        let payload = Array<UInt8>(1024, repeat: b'Z')
        buf.write(payload)
        // Real regular file following immediately after the 1024-byte payload.
        let content = "after-volhdr".toArray()
        buf.write(makeRawTarHeader("after.txt", b'0', content.size))
        let block = Array<UInt8>(512, repeat: 0u8)
        content.copyTo(block, 0, 0, content.size)
        buf.write(block)
        buf.write(Array<UInt8>(1024, repeat: 0u8))

        let reader = TarReader(buf)
        let names = ArrayList<String>()
        var data = ""
        for (e in reader) {
            names.add(e.name)
            if (let Some(s) <- e.stream) {
                data = String.fromUtf8(readAllBytes(s))
            }
        }
        @Assert(names.size, 1)
        @Assert(names[0], "after.txt")
        @Assert(data, "after-volhdr")
    }

    @TestCase
    func hardLinkToEscapingSymlinkInsideDestIsRejected(): Unit {
        let root = Directory.createTemp("/tmp")
        try {
            let outside = root.join("outside.txt")
            File.writeTo(outside, "do-not-touch".toArray())
            let dest = root.join("dest")
            Directory.create(dest)
            // Pre-existing symlink inside dest pointing outside dest.
            let preLink = dest.join("escape_link")
            SymbolicLink.create(preLink, to: outside)

            // Archive creates a hard link pointing at escape_link.
            let buf = ByteBuffer()
            buf.write(makeRawTarHeader("hard_escape", b'1', 0, linkName: "escape_link"))
            buf.write(Array<UInt8>(1024, repeat: 0u8))

            var rejected = false
            try {
                Tar.extract(fromStream: buf, destDir: dest, overwrite: true)
            } catch (_: TarException) {
                rejected = true
            }
            @Assert(rejected)
            @Assert(!exists(dest.join("hard_escape")))

            // Positive control: hard link to a regular file inside dest succeeds.
            let legit = dest.join("legit.txt")
            File.writeTo(legit, "safe".toArray())
            let okBuf = ByteBuffer()
            okBuf.write(makeRawTarHeader("legit_hard", b'1', 0, linkName: "legit.txt"))
            okBuf.write(Array<UInt8>(1024, repeat: 0u8))
            Tar.extract(fromStream: okBuf, destDir: dest, overwrite: true)
            @Assert(exists(dest.join("legit_hard")))
            @Assert(String.fromUtf8(File.readFrom(dest.join("legit_hard"))), "safe")
        } finally {
            remove(root, recursive: true)
        }
    }
}
