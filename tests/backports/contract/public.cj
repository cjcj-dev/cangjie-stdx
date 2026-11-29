import stdx.contract.macros.*
func done<T>(): T {
    throw Exception("condition")
}
main(): Int64 {
    try {
        @loopInvariant[true](do { println("body") } while (done()))
    } catch (e: Exception) {
        println(e.message)
        return 0
    }
    1
}
