package stdx.aspect_cj.plugins.weave_aspects

import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
func testAnnotationFileValidation(): Unit {
    let root = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp")
    try {
        let file = root.join("aspects@target.annoinfo")
        let record = "aspects\ninit\nInsertAtEntry\naspects\nlog\n0\nfalse\nfalse\ntarget\n\nwork\n() -> Unit\nfalse\nfalse\n"
        let (empty, skipped) = readAnnoInfo(root, "target")
        @Expect(empty.isEmpty() && skipped.isEmpty())
        File.writeTo(file, (record + record).toArray())
        let (initializers, records) = readAnnoInfo(root, "target")
        @Expect(initializers["aspects"], "init")
        @Expect(records.size, 2)
        for (bad in ["aspects\ninit\n", record.replace("\n0\n", "\n-1\n"), record.replace("\n0\n", "\nx\n"),
            record.replace("false", "invalid"), record.replace("log\n", "\n"), record.replace("init", "other")]) {
            File.writeTo(file, (record + bad).toArray())
            let error = @ExpectThrows[IllegalArgumentException](readAnnoInfo(root, "target"))
            if (let Some(diagnostic) <- error) {
                @Expect(diagnostic.message.contains("aspects@target.annoinfo, record 2"))
            }
        }
    } finally {
        remove(root, recursive: true)
    }
}
