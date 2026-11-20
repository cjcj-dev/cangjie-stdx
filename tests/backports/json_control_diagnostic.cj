import stdx.encoding.json.*

func rejects(input: String, expected: String): Bool {
    try {
        JsonValue.fromStr(input)
    } catch (e: JsonException) {
        println("JsonException: ${e.message}")
        return e.message == expected
    }
    return false
}

main(args: Array<String>): Int64 {
    if (args.size != 1) {
        return 2
    }
    let pos = "Invalid JSON data: Parse Error: [Line]: 1, [Pos]: "
    let newline = ", [Error]: Unexpected character: '\\n'."
    let reason = " Unescaped control character in JSON string."
    let ok = match (args[0]) {
        case "raw" => rejects("\"first\nsecond\"", pos + "7" + newline + reason)
        case "after-escape" => rejects("\"first\\t\nsecond\"", pos + "9" + newline + reason)
        case "escaped" =>
            let json = "\"first\\nsecond\""
            let value = JsonValue.fromStr(json)
            value.asString().getValue() == "first\nsecond" && value.toString() == json
        case "bad-escape" => rejects("\"first\\q\"", pos + "8, [Error]: Unexpected character: 'q'.")
        // At the escape selector this same byte is an invalid escape, not a raw string character.
        case "bad-escape-newline" => rejects("\"first\\\nsecond\"", pos + "8" + newline)
        case "object-key" => rejects("{\n  \"é\t\":0}", "Invalid JSON data: Parse Error: [Line]: 2, [Pos]: 3, " +
            "[Error]: Unexpected character: '\\t'." + reason)
        case _ => return 2
    }
    println("ASSERT ${args[0]} result=${ok}")
    return if (ok) { 0 } else { 1 }
}
