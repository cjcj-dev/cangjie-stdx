/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.console.Console
import std.env.*
import stdx.logger.SimpleLogger
import stdx.log.*

func mutexLogger(): Logger {
    let l = SimpleLogger(getStdOut())
    return l
}

// A LogRecord can replace its attrs, but a zero-length Array has no writable
// elements. Never share caller-supplied attributes between records.
private let noHttpAttrs = Array<Attr>()

private func prefixedMessage(connId: ?UInt64, message: String): String {
    // Two decimal UInt64s and the delimiters fit in 64 bytes.
    let buf = StringBuilder(64 + message.size)
    buf.append("[thread#")
    buf.append(Thread.currentThread.id)
    if (let Some(id) <- connId) {
        buf.append("][conn#")
        buf.append(id)
    }
    buf.append("] ")
    buf.append(message)
    return buf.toString()
}

func httpLogConn(logger: Logger, level: LogLevel, connId: ?UInt64, message: String) {
    logger.log(level, prefixedMessage(connId, message), noHttpAttrs)
}

func httpLog(logger: Logger, level: LogLevel, message: String, attrs: Array<Attr>) {
    logger.log(level, prefixedMessage(ThreadContext.connId, message), attrs)
}

func httpLogFatal(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.FATAL, message, attrs)
}

func httpLogError(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.ERROR, message, attrs)
}

func httpLogWarn(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.WARN, message, attrs)
}

func httpLogInfo(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.INFO, message, attrs)
}

func httpLogDebug(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.DEBUG, message, attrs)
}

func httpLogTrace(logger: Logger, message: String, attrs: Array<Attr>) {
    httpLog(logger, LogLevel.TRACE, message, attrs)
}
