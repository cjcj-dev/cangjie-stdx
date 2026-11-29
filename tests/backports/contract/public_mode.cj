// Set and witness the runtime mode before the unchanged public.cj main runs.
import std.env.getVariable
import stdx.contract.runtime.{contractCheckEnabled, disableContractChecks}

private let publicMode = configureMode()

private func configureMode(): Unit {
    let mode = getVariable("CONTRACT_TEST_MODE") ?? ""
    let before = contractCheckEnabled()
    if (mode == "demoted") { disableContractChecks() }
    println("mode=${mode} before=${before} enabled=${contractCheckEnabled()}")
}
