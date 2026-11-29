import meterapi.Meter
import stdx.contract.macros.*

@Contract[inherits from meterapi.Meter]
class Reader <: Meter {
    public func measure(renamed: Int64): Int64 { renamed }
}

class Positive {
    @Contract[requires n > 0]
    public Positive(public let n: Int64) {}
}

@Contract
struct Box {
    private var stored: Int64 = 1

    @Contract[
        set variable saved: Int64 = 0
        set requires value >= 0
        set ensures saved == value
        get ensures r: r == stored
    ]
    public mut prop item: Int64 {
        get() { stored }
        set(n) {
            @ghost(saved = n)
            stored = n
        }
    }
}

// A type-level auxiliary name must leave a member parameter of the same name alone.
@Contract[variable cached: Int64 = 42]
class Names {
    public func choose(cached: Int64): Int64 { cached }
}

class Trace {
    var digits = 0
    func record(n: Int64): Bool {
        digits = digits * 10 + n
        true
    }
}

func loopCase(stop: Bool, enabled: Bool): Bool {
    let trace = Trace()
    var iterations = 0
    @loopInvariant[trace.record(3)](do {
        trace.record(1)
        iterations++
        try {
            if (stop) { break }
            continue
        } finally {
            trace.record(2)
        }
    } while (trace.record(4) && iterations < 2))
    let expected = if (stop) { 12 } else if (enabled) { 12341234 } else { 124124 }
    println("trace=${trace.digits} expected=${expected}")
    trace.digits == expected
}

func primaryCase(enabled: Bool): Bool {
    if (Positive(3).n != 3) { return false }
    try {
        return Positive(-1).n == -1 && !enabled
    } catch (_: ContractCheckRequiresException) { return enabled }
}

func propertyCase(enabled: Bool): Bool {
    var box = Box()
    box.item = 7
    if (box.item != 7) { return false }
    try {
        box.item = -1
        return box.item == -1 && !enabled
    } catch (_: ContractCheckRequiresException) { return enabled && box.item == 7 }
}

func inheritedCase(enabled: Bool): Bool {
    let meter: Meter = Reader()
    if (meter.measure(5) != 5) { return false }
    try {
        return meter.measure(-1) == -1 && !enabled
    } catch (_: ContractCheckRequiresException) { return enabled }
}

main(args: Array<String>): Int64 {
    if (args.size != 2) { return 2 }
    let enabled = args[0] == "on"
    if (args[0] == "demoted") { disableContractChecks() }
    if (contractCheckEnabled() != enabled) { return 3 }
    let ok = match (args[1]) {
        case "continue" => loopCase(false, enabled)
        case "break" => loopCase(true, enabled)
        case "shadow" => Names().choose(7) == 7
        case "primary" => primaryCase(enabled)
        case "property" => propertyCase(enabled)
        case "inherit" => inheritedCase(enabled)
        case _ => false
    }
    println("ASSERT ${args[0]} ${args[1]} = ${ok}")
    if (ok) { 0 } else { 1 }
}
