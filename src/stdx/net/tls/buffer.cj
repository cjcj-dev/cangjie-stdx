/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

// The transport API takes managed arrays. Keep these views separate from the
// native BIO buffers so close can release SSL and both buffers during blocking
// socket I/O. Only the owner of fillLock or flushLock uses the respective view.
class TransportBuffer {
    private var bytes = Array<Byte>(4096, repeat: 0)

    func view(size: Int64): Array<Byte> {
        if (bytes.size < size) {
            bytes = Array<Byte>(size, repeat: 0)
        }
        bytes[..size]
    }
}
