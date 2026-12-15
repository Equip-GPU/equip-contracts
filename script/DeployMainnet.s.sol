// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/Script.sol";
import {MainnetBase} from "./MainnetBase.s.sol";

/// @title DeployMainnet
/// @notice Broadcast-capable deployment of the CA-independent EQUIP core to Robinhood Chain mainnet
/// 4663 (Phase 4 gap G1/G5, P4-03/P4-06, ADR-76, ADR-81). Prepared as code only: running it with
/// --broadcast against mainnet is a HUMAN action that additionally requires every external release
/// gate (independent audit, legal, approved parameters, Safes + 48 h timelock, KMS signers, written
/// go/no-go; ARCHITECTURE.md §18). The agent never broadcasts it.
/// @dev Fail-closed guards, in addition to MainnetBase (strict mode):
/// - chain 4663 and EXPECTED_CHAIN_ID=4663;
/// - never resumes (`--resume`): a partial deployment is reconciled with verify-deployment first;
/// - broadcast requires ALLOW_MAINNET_BROADCAST=1, MANIFEST_HASH equal to the hash printed by the
///   simulation, the pinned deployer nonce (EXPECTED_DEPLOYER_NONCE) and no private-key variables in
///   the environment (keystore `--account` or hardware wallet only; the wrapper
///   scripts/deploy-mainnet.mjs also rejects `--private-key`);
/// - fork rehearsal (FORK_REHEARSAL=1) broadcasts only when the fork marker contract planted by the
///   local Anvil fork exists. The marker cannot exist on the real chain, so a rehearsal pointed at a
///   remote 4663 RPC by mistake reverts before any transaction.
/// Output: deployments/4663.json (real), 4663.fork-rehearsal.json or 4663.simulation.json (ignored).
contract DeployMainnet is MainnetBase {
    /// @dev Marker address for local fork rehearsals: keccak256("equip.fork-rehearsal.marker").
    address internal constant FORK_MARKER = address(uint160(uint256(keccak256("equip.fork-rehearsal.marker"))));

    function _forbidPrivateKeyEnv() internal view {
        string[4] memory names = ["DEPLOYER_PRIVATE_KEY", "PRIVATE_KEY", "ETH_PRIVATE_KEY", "MAINNET_PRIVATE_KEY"];
        for (uint256 i; i < names.length; ++i) {
            require(bytes(vm.envOr(names[i], string(""))).length == 0, "private key variables are forbidden for mainnet");
        }
    }

    function _isForkRehearsal() internal view returns (bool) {
        return vm.envOr("FORK_REHEARSAL", false);
    }

    function _forkMarkerPresent() internal view returns (bool) {
        bytes32 token = vm.envOr("FORK_REHEARSAL_TOKEN", bytes32(0));
        return token != bytes32(0) && keccak256(FORK_MARKER.code) == keccak256(abi.encodePacked(token));
    }

    /// @notice Mode guards (separate so the broadcast branch is unit-testable through a harness).
    function _checkModeGuards(Config memory c, bytes32 manifest, bool broadcast, bool rehearsal) internal view {
        if (rehearsal) {
            require(_forkMarkerPresent(), "FORK_REHEARSAL set but no local fork marker: refusing (remote RPC?)");
        }
        if (broadcast) {
            _forbidPrivateKeyEnv();
            require(vm.envOr("MANIFEST_HASH", bytes32(0)) == manifest, "MANIFEST_HASH does not match this configuration and nonce");
            require(vm.getNonce(c.deployer) == vm.envOr("EXPECTED_DEPLOYER_NONCE", type(uint256).max), "deployer nonce differs from the pinned nonce");
            if (!rehearsal) {
                require(
                    keccak256(bytes(vm.envOr("ALLOW_MAINNET_BROADCAST", string("")))) == keccak256("1"),
                    "ALLOW_MAINNET_BROADCAST=1 is required (human operator only)"
                );
                require(!_forkMarkerPresent(), "fork marker present: this is not the real chain");
            }
        }
    }

    function run() external returns (Deployment memory d) {
        require(block.chainid == 4663, "DeployMainnet: Robinhood Chain mainnet 4663 only");
        require(vm.envOr("EXPECTED_CHAIN_ID", uint256(0)) == 4663, "EXPECTED_CHAIN_ID must be 4663");
        require(!vm.isContext(VmSafe.ForgeContext.ScriptResume), "resume forbidden: reconcile the partial deployment first");
        bool broadcast = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        bool rehearsal = _isForkRehearsal();
        Config memory c = config();
        bytes32 manifest = _manifestHash(c);

        _checkModeGuards(c, manifest, broadcast, rehearsal);
        // Strict pins whenever the run could broadcast or is a rehearsal of the real procedure.
        _rejectUnsafe(c, broadcast || rehearsal);

        console2.log(broadcast ? (rehearsal ? "MODE: FORK REHEARSAL BROADCAST (local fork only)" : "MODE: MAINNET BROADCAST") : "MODE: SIMULATION (no broadcast)");
        console2.log("MANIFEST_HASH");
        console2.logBytes32(manifest);
        _printPredicted(c);

        d = _deploy(c);
        _assertDeployment(c, d);
        string memory path = !broadcast
            ? "deployments/4663.simulation.json"
            : rehearsal ? "deployments/4663.fork-rehearsal.json" : "deployments/4663.json";
        string memory label = !broadcast
            ? "mainnet SIMULATION (not deployed)"
            : rehearsal ? "mainnet FORK REHEARSAL (local fork, not deployed)" : "Robinhood Chain mainnet 4663";
        _writeManifest(path, c, d, label);
    }
}
