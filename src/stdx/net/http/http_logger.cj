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

func httpLogStart(connId: ?UInt64, message: String, extra: Int64): StringBuilder {
    // Two decimal UInt64s and the delimiters fit in 64 bytes.
    let buf = StringBuilder(64 + message.size + extra)
    buf.append("[thread#")
    buf.append(Thread.currentThread.id)
    if (let Some(id) <- connId) {
        buf.append("][conn#")
        buf.append(id)
    }
    buf.append("] ")
    buf.append(message)
    return buf
}

func httpLogFinish(logger: Logger, level: LogLevel, buf: StringBuilder): Unit {
    logger.log(level, buf.toString(), noHttpAttrs)
}

// Keep the entry point used by previously compiled callers.
private func prefixedMessage(connId: ?UInt64, message: String): String {
    httpLogStart(connId, message, 0).toString()
}

func httpLogConn(logger: Logger, level: LogLevel, connId: ?UInt64, message: String) {
    httpLogFinish(logger, level, httpLogStart(connId, message, 0))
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
