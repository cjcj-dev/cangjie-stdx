/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.logger

import std.collection.ArrayList
import std.io.OutputStream
import std.sync.{AtomicBool, Mutex}
import stdx.log.*

enum LogStyle {
    | SIMPLE
    | TEXT
    | JSON
}

class CommonLoggerState {
    let mode: LogStyle
    let output: OutputStream
    let ioLock = Mutex()
    // Accessed only while holding ioLock, including through withAttrs children.
    let timestamp = LogTimestamp()

    init(output: OutputStream, mode: LogStyle) {
        this.output = output
        this.mode = mode
    }
}

class CommonLogger <: Logger {
    let _attrs = ArrayList<Attr>()
    var _level = LogLevel.INFO
    let _state: CommonLoggerState
    let _closed = AtomicBool(false)

    init(output: OutputStream, mode: LogStyle) {
        _state = CommonLoggerState(output, mode)
    }

    private init(state: CommonLoggerState, level: LogLevel, attrs: Array<Attr>) {
        _state = state
        _level = level
        _attrs.add(all: attrs)
    }

    public mut prop level: LogLevel {
        get() {
            _level
        }
        set(v) {
            _level = v
        }
    }

    public func withAttrs(attrs: Array<Attr>): CommonLogger {
        if (attrs.size > 0) {
            let nl = this.clone()
            nl._attrs.add(all: attrs)
            return nl
        }
        return this
    }

    public func log(record: LogRecord): Unit {
        // Snapshot the caller's mutable attributes before invoking any LogValue.
        let localRecord = if (_attrs.isEmpty()) {
            record.clone()
        } else {
            let attrs = _attrs.clone()
            attrs.add(all: record.attrs)
            LogRecord(record.time, record.level, record.message, attrs.toArray())
        }
        synchronized(_state.ioLock) {
            match (_state.mode) {
                case LogStyle.SIMPLE => logSimple(localRecord, _state.output, _state.timestamp)
                case LogStyle.TEXT => logText(localRecord, _state.output, _state.timestamp)
                case LogStyle.JSON => logJson(localRecord, _state.output, _state.timestamp)
            }
        }
    }

    public func isClosed(): Bool {
        _closed.load()
    }

    public func close(): Unit {
        if (isClosed()) {
            return
        }
        synchronized(_state.ioLock) {
            if (_closed.compareAndSwap(false, true)) {
                _state.output.flush()
            }
        }
    }

    func clone(): CommonLogger {
        CommonLogger(_state, _level, _attrs.toArray())
    }
}

// Retain the original entry points for already compiled callers.
func writeLogRecordKeyValue(lw: LogWriter, record: LogRecord) {
    lw.writeKey("time")
    lw.writeDateTime(record.time)
    writeLogFields(lw, record)
}

private func writeLogFields(lw: LogWriter, record: LogRecord) {
    lw.writeKey("level")
    lw.writeString(record.level.toString())
    lw.writeKey("msg")
    lw.writeString(record.message)
    writeAttrs(lw, record.attrs)
}

private func writeAttrs(lw: LogWriter, attrs: Array<Attr>) {
    for ((key, value) in attrs) {
        lw.writeKey(key)
        lw.writeValue(value)
    }
}

func logSimple(record: LogRecord, output: OutputStream): Unit {
    logSimple(record, output, LogTimestamp())
}

func logSimple(record: LogRecord, output: OutputStream, timestamp: LogTimestamp): Unit {
    let tw = TextLogWriter(output)
    tw.start()
    timestamp.writeText(tw, record.time)
    tw.writeMessage(' ')
    tw.writeMessage(record.level.toString())
    tw.writeMessage(' ')
    tw.writeMessage(record.message)
    tw.writeMessage(' ')
    writeAttrs(tw, record.attrs)
    tw.end()
    tw.flush()
}

func logText(record: LogRecord, output: OutputStream): Unit {
    logText(record, output, LogTimestamp())
}

func logText(record: LogRecord, output: OutputStream, timestamp: LogTimestamp): Unit {
    let tw = TextLogWriter(output)
    tw.start()
    tw.writeKey("time")
    tw.beforeValue()
    timestamp.writeText(tw, record.time)
    writeLogFields(tw, record)
    tw.end()
    tw.flush()
}

func logJson(record: LogRecord, output: OutputStream): Unit {
    logJson(record, output, LogTimestamp())
}

func logJson(record: LogRecord, output: OutputStream, timestamp: LogTimestamp): Unit {
    let w = JsonLogWriter(output)
    w.startObject()
    w.writeKey("time")
    w.writeString(timestamp.json(record.time, w.jw.writeConfig.dateTimeFormat))
    writeLogFields(w, record)
    w.endObject()
    w.flush()
}
