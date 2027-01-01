/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.effect

import std.collection.ArrayList

// Protected declarations remain in the package metadata for effect lowering
// even with --no-sub-pkg, without becoming part of the public API.
protected class FrameBox {
    var ref: Option<HandlerFrame>

    init() {
        this.ref = None
    }
}

abstract class HandlerCase {
    protected open func tryHandle<R1>(cmd: Command<R1>, box!: FrameBox): Option<R1>
}

// This class represents the possible returns of an immediate handler
protected enum ImmediateHandlerReturn<T> {
    Result(T)
    | Exc(Exception)
    | Err(Error)
}

protected abstract class HandlerFrame {
    static let ACTIVE_FRAME_KEY = ThreadLocal<FrameBox>()

    public static func getActiveFrameBox(): FrameBox {
        match (ACTIVE_FRAME_KEY.get()) {
            case Some(box) => box
            case None =>
                let newBox = FrameBox()
                ACTIVE_FRAME_KEY.set(newBox)
                newBox
        }
    }

    public static func getActiveFrame(): Option<HandlerFrame> {
        getActiveFrameBox().ref
    }
    static func setActiveFrame(f: Option<HandlerFrame>) {
        getActiveFrameBox().ref = f
    }

    // The old array occupied three words. Keep parent, finalizer and the
    // derived frame's function at their existing offsets for compiled callers.
    private var first: ?HandlerCase = None
    private var second: ?HandlerCase = None
    private var extra: ?ArrayList<HandlerCase> = None
    protected var parent: Option<HandlerFrame> = None
    var finalizer: () -> Unit = {=>}
    public func setFinally(finalizer: () -> Unit): Unit {
        this.finalizer = finalizer
    }

    func addHandlerCase(h: HandlerCase) {
        if (first.isNone()) {
            first = h
        } else if (second.isNone()) {
            second = h
        } else {
            let rest = extra ?? ArrayList<HandlerCase>(2)
            rest.add(h)
            extra = rest
        }
    }

    public func setImmediateHandler<Cmd, Res, Ret>(h: (Cmd) -> ImmediateHandlerReturn<Res>): Unit {
        this.addHandlerCase(ImmediateHandlerCase<Cmd, Res, Ret>(this, h))
    }

    public static func perf<Cmd, Res>(cmd: Cmd): Res where Cmd <: Command<Res> {
        let mainBox = getActiveFrameBox()
        var maybeFrame = mainBox.ref
        while (let Some(frame) <- maybeFrame) {
            if (let Some(rest) <- frame.extra) {
                var i = rest.size
                while (i > 0) {
                    i--
                    if (let Some(result) <- rest[i].tryHandle(cmd, box: mainBox)) {
                        return result
                    }
                }
            }
            if (let Some(h) <- frame.second) {
                if (let Some(result) <- h.tryHandle(cmd, box: mainBox)) {
                    return result
                }
            }
            if (let Some(h) <- frame.first) {
                if (let Some(result) <- h.tryHandle(cmd, box: mainBox)) {
                    return result
                }
            }
            maybeFrame = frame.parent
        }
        cmd.defaultImpl()
    }
}
