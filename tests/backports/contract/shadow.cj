import stdx.contract.macros.*

@Contract[
    variable cached: Int64 = 10
    ensures r: r == 3 && cached == 10
]
func localBinding(): Int64 {
    let (cached, extra) = (1, 2)
    cached + extra
}
main(): Int64 { if (localBinding() == 3) { 0 } else { 1 } }
