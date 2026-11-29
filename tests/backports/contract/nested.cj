import stdx.contract.macros.*

// Minimal composition case: the inner continue must reach its own condition.
func counts(): Bool {
    var outer = 0
    var inner = 0
    @loopInvariant[outer <= 2](do {
        outer++
        @loopInvariant[inner <= 4](do {
            inner++
            continue
        } while (inner % 2 != 0))
    } while (outer < 2))
    println("outer=${outer} inner=${inner}")
    outer == 2 && inner == 4
}

class Trace {
    var events = ""
    func mark(event: String): Bool {
        events += event
        true
    }
}

func transfers(enabled: Bool): Bool {
    let trace = Trace()
    var outer = 0
    @loopInvariant[trace.mark("O")](do {
        outer++
        var inner = 0
        try {
            @loopInvariant[trace.mark("I")](do {
                inner++
                try {
                    if (inner == 2) { break }
                    continue
                } finally { trace.mark("i") }
            } while (trace.mark("c") && inner < 2))
            if (outer == 2) { break }
            continue
        } finally { trace.mark("o") }
    } while (trace.mark("C") && outer < 2))
    let expected = if (enabled) { "iIcioOCiIcio" } else { "icioCicio" }
    println("events=${trace.events} expected=${expected}")
    trace.events == expected
}

main(args: Array<String>): Int64 {
    let enabled = args[0] == "on"
    if (args[0] == "demoted") { disableContractChecks() }
    if (contractCheckEnabled() != enabled) { return 3 }
    let ok = counts() && transfers(enabled)
    println("ASSERT ${args[0]} nested = ${ok}")
    if (ok) { 0 } else { 1 }
}
