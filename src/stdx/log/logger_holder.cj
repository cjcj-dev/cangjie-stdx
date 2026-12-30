/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.log

import std.collection.ArrayList
import std.sync.{AtomicUInt64, AtomicReference, AtomicOptionReference, Mutex}

let loggerHolderList = ArrayList<LoggerHolder>()
let globalMtx = Mutex()

class LoggerHolder <: Logger {
    static let id = AtomicUInt64(0)
    let objId: UInt64
    let _attrs = ArrayList<Attr>()
    let holderRef = AtomicOptionReference<Logger>()
    let mtx = Mutex()

    init() {
        objId = id.fetchAdd(1) + 1
    }

    func getLogger(): ?Logger {
        holderRef.load()
    }

    func setLogger(l: Logger): Unit {
        holderRef.store(Some(l.withAttrs(_attrs.toArray())))
    }

    public mut prop level: LogLevel {
        get() {
            match (holderRef.load()) {
                case Some(l) => l.level
                case _ => LogLevel.OFF
            }
        }
        set(v) {
            match (holderRef.load()) {
                case Some(l) => l.level = v
                case _ => ()
            }
        }
    }

    public func log(record: LogRecord): Unit {
        match (holderRef.load()) {
            case Some(l) => l.log(record)
            case _ => ()
        }
    }

    public func withAttrs(attrs: Array<Attr>): Logger {
        if (let Some(l) <- holderRef.load()) {
            return l.withAttrs(attrs)
        }
        synchronized(globalMtx) {
            match (holderRef.load()) {
                case Some(l) => l.withAttrs(attrs)
                case _ =>
                    if (attrs.size > 0) {
                        let nh = this.clone()
                        loggerHolderList.add(nh)
                        nh.level = this.level
                        nh._attrs.add(all: attrs)
                        return nh
                    }
                    return this
            }
        }
    }

    public func isClosed(): Bool {
        match (holderRef.load()) {
            case Some(l) => l.isClosed()
            case _ => return false
        }
    }

    public func close(): Unit {
        match (holderRef.load()) {
            case Some(l) => l.close()
            case _ => ()
        }
    }
    func clone(): LoggerHolder {
        let cl = LoggerHolder()
        cl.level = this.level
        cl._attrs.add(all: this._attrs)
        return cl
    }
}

let h = LoggerHolder()
let defaultHolder = AtomicReference<LoggerHolder>(h)

let _ = {
    => loggerHolderList.add(h)
}()
