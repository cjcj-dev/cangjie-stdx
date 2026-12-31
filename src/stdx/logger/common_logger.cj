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
import std.sync.{AtomicBool, AtomicReference, Mutex}
import stdx.log.*

enum LogStyle {
    | SIMPLE
    | TEXT
    | JSON
}

class LogLevelBox {
    let value: LogLevel
    init(value: LogLevel) {
        this.value = value
    }
}

class CommonLoggerState {
    let mode: LogStyle
    let output: OutputStream
    let ioLock = Mutex()
    // Accessed only while holding ioLock, including through withAttrs children.
    let timestamp = LogTimestamp()
    let closed = AtomicBool(false)

    init(output: OutputStream, mode: LogStyle) {
        this.output = output
        this.mode = mode
    }
}

class CommonLogger <: Logger {
    let _attrs = ArrayList<Attr>()
    let _level: AtomicReference<LogLevelBox>
    let _state: CommonLoggerState

    init(output: OutputStream, mode: LogStyle) {
        _state = CommonLoggerState(output, mode)
        _level = AtomicReference<LogLevelBox>(LogLevelBox(LogLevel.INFO))
    }

    private init(state: CommonLoggerState, level: LogLevel, attrs: Array<Attr>) {
        _state = state
        _level = AtomicReference<LogLevelBox>(LogLevelBox(level))
        _attrs.add(all: attrs)
    }

    public mut prop level: LogLevel {
        get() {
            _level.load().value
        }
        set(v) {
            _level.store(LogLevelBox(v))
        }
    }

    public func withAttrs(attrs: Array<Attr>): CommonLogger {
        let nl = this.clone()
        nl._attrs.add(all: attrs)
        return nl
    }

    public func log(record: LogRecord): Unit {
        if (isClosed()) {
            return
        }
        // Snapshot the caller's mutable attributes before invoking any LogValue.
        let localRecord = if (_attrs.isEmpty()) {
            record.clone()
        } else {
            let attrs = _attrs.clone()
            attrs.add(all: record.attrs)
            LogRecord(record.time, record.level, record.message, attrs.toArray())
        }
        synchronized(_state.ioLock) {
            if (_state.closed.load()) {
                return
            }
            match (_state.mode) {
                case LogStyle.SIMPLE => logSimple(localRecord, _state.output, _state.timestamp)
                case LogStyle.TEXT => logText(localRecord, _state.output, _state.timestamp)
                case LogStyle.JSON => logJson(localRecord, _state.output, _state.timestamp)
            }
        }
    }

    public func isClosed(): Bool {
        _state.closed.load()
    }

    public func close(): Unit {
        if (isClosed()) {
            return
        }
        synchronized(_state.ioLock) {
            if (_state.closed.compareAndSwap(false, true)) {
                _state.output.flush()
            }
        }
    }

    func clone(): CommonLogger {
        CommonLogger(_state, _level.load().value, _attrs.toArray())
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
    quotedReplace(tw.bo, record.message)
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
