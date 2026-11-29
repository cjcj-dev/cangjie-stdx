package meterapi

import stdx.contract.macros.*

@Contract
public interface Meter {
    @Contract[requires amount > 0]
    func measure(amount: Int64): Int64
}
