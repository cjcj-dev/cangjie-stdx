// Copyright (c) Huawei Technologies Co., Ltd. 2027. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

// Compile separately with --enable-eh against stdx.effect built with --no-sub-pkg.
import stdx.effect.*

class Ask <: Command<Int64> {}

func ask(): Int64 { perform Ask() }

main(): Int64 {
    let resumed = try { ask() + 1 } handle (cmd: Ask) { resume with 41 }
    let returned = try { ask() + 1 } handle (cmd: Ask) { 77 }
    if (resumed != 42 || returned != 77) { return 1 }
    return 0
}
