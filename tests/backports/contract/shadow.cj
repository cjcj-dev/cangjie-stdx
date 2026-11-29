import stdx.contract.macros.*

@Contract[variable cached: Int64 = 10]
func localBinding(): Int64 {
    let (cached, extra) = (1, 2)
    cached + extra
}
main() { localBinding() }
