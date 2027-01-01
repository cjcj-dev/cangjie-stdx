// Licensed under Apache-2.0 with Runtime Library Exception.

package stdx.logger

import std.io.ByteBuffer
import std.time.DateTime
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private struct NestedFields <: LogValue {
    NestedFields(let pairs: Array<(String, Int64)>) {}

    public func writeTo(writer: LogWriter): Unit {
        writer.startObject()
        for ((key, value) in pairs) {
            writer.writeKey(key)
            writer.writeInt(value)
        }
        writer.endObject()
    }
}

@Test
func nestedKeysCannotInjectFields() {
    let output = ByteBuffer()
    let logger = TextLogger(output)
    let time = DateTime.parse("2025-01-02T03:04:05Z")
    logger.log(LogRecord(time, LogLevel.INFO, "m", [("obj", NestedFields([("a:1,b", 2)]))]))
    @Expect(String.fromUtf8(output.bytes()).contains("{\"a:1,b\":2}"))
    output.clear()
    logger.log(LogRecord(time, LogLevel.INFO, "m", [("obj", NestedFields([("a", 1), ("b", 2)]))]))
    @Expect(String.fromUtf8(output.bytes()).contains("{a:1,b:2}"))
}

@Test
func newlinesStayWithinOneRecord() {
    let output = ByteBuffer()
    let time = DateTime.parse("2025-01-02T03:04:05Z")
    SimpleLogger(output).log(LogRecord(time, LogLevel.INFO, "a\nb\rc", []))
    @Expect(String.fromUtf8(output.bytes()), "2025-01-02T03:04:05Z INFO a\\nb\\rc \n")
}
