import stdx.contract.macros.*

main() {
    @loopInvariant[true](do {
        let _contract_do_while_first_iteration = 1
        println(_contract_do_while_first_iteration)
    } while (false))
}
