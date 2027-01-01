// Compile with stdx.chir sources to construct malformed wire fixtures without a public API.
package stdx.chir

main(): Unit {
    for (count in [2, 3, 4]) {
        let pkg = Package("varray_test", AccessLevel.Public)
        let fn = pkg.addFunction(FuncType.get(Array<Type>(), UnitType.get()), "f", "f", "varray_test")
        let body = fn.addBody()
        let entry = body.appendBlock()
        body.setEntryBlock(entry)
        let builder = CHIRBuilder(entry)
        let item = IntLiteral.get(IntType.getInt64(), UInt64(1))
        let expr = builder.createVArrayBuilder(IntType.getInt64(), item, item, item)
        if (count == 2) { expr._operands.remove(at: 2) }
        if (count == 4) { expr._operands.add(item) }
        builder.createExit()
        let (pointer, length) = serializePackage(pkg)
        try {
            let decoded = deserializePackage(pointer, length)
            assert(count == 3 && decoded.functions[0].body.getOrThrow().entryBlock.exprs[0] is VArrayBuilder,
                "unexpected successful decode with ${count} operands")
        } catch (e: CHIRException) {
            assert(count != 3 && e.message.contains("VArrayBuilder operand count: ${count}"), e.message)
        } finally {
            unsafe { freeSerializedMemory() }
        }
    }
}
