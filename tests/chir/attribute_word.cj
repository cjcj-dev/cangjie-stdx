// Compile with src/stdx/chir/{attribute,chir_exception}.cj as a separate main.
package stdx.chir

private func check(condition: Bool, label: String): Unit {
    if (!condition) { throw CHIRException(label) }
}

private func checkBit(attr: Attribute, i: Int64, name: String): Unit {
    let mask = UInt64(1) << UInt64(i)
    var flags = AttributeInfo(mask)
    check(flags.testAttr(attr), "read bit ${i}: ${name}")
    check(flags.toString() == "[${name}]", "print bit ${i}: ${name}")
    flags.setAttr(attr, false)
    check(flags.getRawAttrs() == 0, "clear bit ${i}")
    flags.setAttr(attr, true)
    check(flags.getRawAttrs() == mask, "write bit ${i}")
}

main(): Unit {
    // Feed a single wire bit, independently of the enum's conversion or traversal.
    let names = ["static", "public", "private", "protected", "abstract", "virtual", "override", "redef",
        "sealed", "foreign", "mut", "final", "operator", "readOnly", "compileTimeVal", "imported",
        "generic_instantiated", "noDebugInfo", "generic", "internal", "compilerAdd", "noReflectInfo",
        "noInline", "nonRecompile", "unreachable", "noSideEffect", "common", "specific", "skip_analysis",
        "deserialized", "initializer", "unsafe", "javaMirror", "javaImpl", "objCMirror", "hasInitedField",
        "javaHasDefault", "previouslyDeserialized", "doesNotThrow", "objCImpl", "matchPattern",
        "pluginAdded", "demode", "exclave"]
    var failed = 0
    var attr = Attribute.AttrBegin
    for (i in 0..names.size) {
        attr = attr.getNextAttribute()
        try {
            checkBit(attr, i, names[i])
        } catch (e: CHIRException) {
            println(e.message)
            failed++
        }
    }
    check(attr.getNextAttribute() == Attribute.AttrEnd, "last successor")
    check(Attribute.AttrEnd.toUInt64() == UInt64(names.size), "ATTR_END ordinal")
    for (sentinel in [Attribute.AttrBegin, Attribute.AttrEnd]) {
        var flags = AttributeInfo(UInt64.Max)
        check(!flags.testAttr(sentinel), "sentinel read as a wire bit")
        try {
            flags.setAttr(sentinel, false)
        } catch (_: CHIRException) {
            continue
        }
        throw CHIRException("sentinel accepted as a wire bit")
    }
    check(failed == 0, "failed bits: ${failed}/${names.size}")
    println("CHIR attribute word: ${names.size} bits and both sentinels passed")
}
