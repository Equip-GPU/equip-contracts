// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/Script.sol";
import {MainnetBase} from "./MainnetBase.s.sol";

/// @title DeployMainnetDryRun
/// @notice DRY RUN ONLY. Simulates the CA-independent core deployment (ProviderRegistry, GpuEscrow,
/// PayRouter, TimelockController) against a fork of Robinhood Chain mainnet 4663 to validate
/// configuration. It never deploys mock assets and refuses to broadcast.
/// @dev Phase 4 (ADR-81): shares the fail-closed guards of MainnetBase (canonical Safe v1.4.1
/// validation including EIP-7702 owner checks, pinned USDG, 48 h timelock) in non-strict mode, and
/// prints the manifest hash and the predicted (not reserved) addresses. The broadcast-capable script
/// is DeployMainnet.s.sol; mainnet deployment still requires the external release gates
/// (ARCHITECTURE.md §18, RG-01..RG-05). No $EQUIP address is needed or accepted.
/// Usage (simulation only, no --broadcast):
///   forge script script/DeployMainnetDryRun.s.sol --fork-url "$MAINNET_RPC_URL"
contract DeployMainnetDryRun is MainnetBase {
    function run() external returns (Deployment memory d) {
        require(!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast), "dry run never broadcasts (use DeployMainnet)");
        require(!vm.isContext(VmSafe.ForgeContext.ScriptResume), "dry run never broadcasts (use DeployMainnet)");
        require(block.chainid == 4663, "dry run expects a Robinhood Chain mainnet 4663 fork");
        Config memory c = config();
        _rejectUnsafe(c, false);
        console2.log("MANIFEST_HASH");
        console2.logBytes32(_manifestHash(c));
        _printPredicted(c);
        d = _deploy(c);
        _assertDeployment(c, d);
        _writeManifest("deployments/4663.dry-run.json", c, d, "mainnet DRY RUN (fork simulation, not deployed)");
    }
}
