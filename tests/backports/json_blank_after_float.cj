/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// A consumer of the installed stdx. Exits 0 when every blank after ':' is a real space.
// Build with --cfg local_mode_api=on or off, matching the installed stdx.

import stdx.encoding.json.*

const EXPECTED = "{\"a\": 1,\"b\": 2}"

func heapText(first: JsonValue): String {
    let obj = JsonObject()
    obj.put("a", first)
    obj.put("b", JsonInt(2))
    obj.toJsonString(0, bracketInNewLine: false, indent: "")
}

func normalize(text: String): String {
    text.replace("\n", "")
}

func checkText(name: String, text: String): Bool {
    var ok = normalize(text) == EXPECTED
    try {
        let parsed = JsonValue.fromStr(text).asObject()["b"].asInt().getValue()
        ok = ok && parsed == 2
    } catch (e: Exception) {
        println("${name}: rejected by JsonValue.fromStr: ${normalize(e.message)}")
        ok = false
    }
    println("${name}: ${normalize(text)} ${if (ok) { "PASS" } else { "FAIL" }}")
    ok
}

@When[local_mode_api == "on"]
func checkLocal(): Bool {
    let obj: JsonObject @local! = JsonObject() @local!
    obj.put("a", JsonFloat(1.0) @local!)
    obj.put("b", JsonInt(2) @local!)
    let text: String @local! = obj.toJsonString(0, bracketInNewLine: false, indent: "")
    let ok: Bool = text.contains("\"b\": 2")
    println("local float: ${if (ok) { "PASS" } else { "FAIL" }}")
    ok
}

@When[local_mode_api != "on"]
func checkLocal(): Bool {
    true
}

main(): Int64 {
    // The integer spelling never trims, so it is the control for the expected text.
    let control = checkText("heap int", heapText(JsonInt(1)))
    let float = checkText("heap float", heapText(JsonFloat(1.0)))
    let local = checkLocal()
    if (control && float && local) { 0 } else { 1 }
}
