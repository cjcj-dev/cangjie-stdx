/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.compress.tar

import std.fs.Path
import std.io.{InputStream, OutputStream}

public class UstarTarEntry <: PosixTarEntry {
    init(header: TarHeader) {
        super(header)
    }

    init(header: TarHeader, stream: ?InputStream) {
        super(header, stream)
    }

    public init(path: String) {
        this(Path(path))
    }

    public init(path: Path) {
        super(path)

        _header.format = TarEntryFormat.Ustar
    }

    private func writeNameUsePrefix(buffer: TarHeaderBuffer) {
        var findFeasibleSeparator = false
        var name = ""
        var prefix = ""
        let maxPrefix = if (FieldLocation.PREFIX.length < _header.name.size) {
            FieldLocation.PREFIX.length
        } else {
            _header.name.size - 1
        }
        // POSIX USTAR stores leading directory in PREFIX (<= 155 bytes) and trailing path in NAME (<= 100 bytes).
        for (i in maxPrefix..=1 : -1) {
            if (_header.name[i] != b'/') {
                continue
            }
            let nameLen = _header.name.size - i - 1
            if (nameLen > 0 && nameLen <= FieldLocation.NAME.length) {
                prefix = _header.name[0..i]
                name = _header.name[i + 1.._header.name.size]
                findFeasibleSeparator = true
                break
            }
        }
        if (!findFeasibleSeparator) {
            throw TarException("Cannot split name '${_header.name}' into name and prefix within USTAR limits.")
        }
        name.encodeTo(buffer[FieldLocation.NAME])
        prefix.encodeTo(buffer[FieldLocation.PREFIX])
    }

    public override func writeTo(target: OutputStream): Unit {
        let buffer = TarHeaderBuffer()
        if (name.size > FieldLocation.NAME.length) {
            writeNameUsePrefix(buffer)
        } else {
            writeNameDirectly(buffer)
        }
        if (linkName.size > FieldLocation.LINK_NAME.length) {
            throw TarException("Link name '${linkName}' is too long: '${linkName.size}' bytes, maximum is '${FieldLocation.LINK_NAME.length}' bytes.")
        }
        writeLinkNameDirectly(buffer)
        writeCommonFieldsWithoutNameChecksumLinkName(buffer)
        writePosixFields(buffer, USTAR_MAGIC, USTAR_VERSION)

        buffer.writeTo(target)

        writeDataTo(target)
    }
}
