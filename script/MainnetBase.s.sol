// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {console2} from "forge-std/Script.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {DeployBase} from "./DeployBase.s.sol";
import {SafeValidator} from "./lib/SafeValidator.sol";

interface ITestToken {
    function IS_TEST_TOKEN() external view returns (bool);
}

/// @title MainnetBase
/// @notice Shared configuration and fail-closed guards for the Robinhood Chain mainnet 4663 scripts
/// (Phase 4, gaps G1-G5, P4-03..P4-06, ADR-76, ADR-81). Used by DeployMainnetDryRun (simulation only)
/// and DeployMainnet (broadcast-capable, human-operated, release-gated).
/// @dev No $EQUIP address is read or accepted. USDG is pinned to the documented address and its
/// proxy implementation can be pinned by address and codehash. Governance, pauser and operations must
/// be canonical Safe v1.4.1 proxies (SafeValidator). Predicted addresses are printed as predictions
/// only; nothing is reserved.
abstract contract MainnetBase is DeployBase, SafeValidator {
    uint256 internal constant MIN_PRODUCTION_DELAY = 48 hours;
    /// @dev USDG on Robinhood Chain mainnet (DEP-02; docs/evidence/phase-4/external-deps-4663.json).
    address internal constant USDG_4663 = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    function _expectedChainId() internal pure override returns (uint256) {
        return 4663;
    }

    function config() public view returns (Config memory c) {
        c.deployer = vm.envAddress("MAINNET_DEPLOYER_ADDRESS");
        c.governance = vm.envAddress("SAFE_GOVERNANCE_ADDRESS");
        c.pauser = vm.envAddress("SAFE_PAUSER_ADDRESS");
        c.unpauser = c.governance;
        c.disputeResolver = c.governance;
        c.catalog = vm.envAddress("SAFE_OPERATIONS_ADDRESS");
        c.provisioner = vm.envAddress("PROVISIONER_ADDRESS");
        c.admissionSigner = vm.envAddress("ADMISSION_SIGNER_ADDRESS");
        c.treasury = vm.envAddress("TREASURY_ADDRESS");
        c.payoutReseller = vm.envAddress("PROVIDER_PAYOUT_ADDRESS");
        c.payoutDirect = c.payoutReseller;
        c.timelockDelay = vm.envOr("MAINNET_TIMELOCK_DELAY_SECONDS", MIN_PRODUCTION_DELAY);
        c.deployMocks = false;
        c.usdg = vm.envAddress("USDG_ADDRESS");
        c.fixtureCatalog = false;
        c.params = _paramsFromEnv(c.treasury);
        // Reuse the live timelock and apply the pinned PayRouter allowlist
        // before the admin handover.
        c.existingTimelock = vm.envOr("EXISTING_TIMELOCK_ADDRESS", address(0));
        c.allowedTokens = vm.envOr("PAYROUTER_ALLOWED_TOKENS", ",", new address[](0));
        c.swapTarget = vm.envOr("PAYROUTER_SWAP_TARGET", address(0));
        c.swapSpender = vm.envOr("PAYROUTER_SWAP_SPENDER", address(0));
        c.swapSelector = bytes4(vm.envOr("PAYROUTER_SWAP_SELECTOR", bytes32(0)));
    }

    function _expectation(string memory label, string memory prefix, uint256 minThreshold)
        internal
        view
        returns (SafeExpectation memory e)
    {
        e.label = label;
        e.minThreshold = minThreshold;
        e.owners = vm.envOr(string.concat(prefix, "_OWNERS"), ",", new address[](0));
        e.threshold = vm.envOr(string.concat(prefix, "_THRESHOLD"), uint256(0));
    }

    /// @param strict Broadcast mode: exact Safe owners/thresholds and the USDG implementation pin are
    /// mandatory. Dry runs check structure and record what is missing.
    function _rejectUnsafe(Config memory c, bool strict) internal view {
        require(c.timelockDelay >= MIN_PRODUCTION_DELAY, "timelock delay below 48 h");

        // G4: settlement token.
        require(c.usdg == USDG_4663, "USDG address is not the documented 4663 USDG");
        require(c.usdg.code.length > 0, "USDG has no code on this chain");
        require(!_isTestToken(c.usdg), "mock token rejected");
        address usdgImpl = address(uint160(uint256(vm.load(c.usdg, ERC1967Utils.IMPLEMENTATION_SLOT))));
        address pinnedImpl = vm.envOr("EXPECTED_USDG_IMPLEMENTATION", address(0));
        bytes32 pinnedImplHash = vm.envOr("EXPECTED_USDG_IMPL_CODEHASH", bytes32(0));
        if (strict) require(pinnedImpl != address(0) && pinnedImplHash != bytes32(0), "USDG implementation pin required");
        if (pinnedImpl != address(0)) require(usdgImpl == pinnedImpl, "USDG implementation changed");
        if (pinnedImplHash != bytes32(0)) require(usdgImpl.codehash == pinnedImplHash, "USDG implementation codehash changed");

        // G2/G3: governance Safes.
        require(c.governance != c.pauser && c.governance != c.catalog && c.pauser != c.catalog, "Safes must be distinct");
        SafeExpectation memory g = _expectation("governance", "EXPECTED_GOVERNANCE", 3);
        SafeExpectation memory p = _expectation("pauser", "EXPECTED_PAUSER", 2);
        SafeExpectation memory o = _expectation("operations", "EXPECTED_OPERATIONS", 2);
        if (strict) {
            require(g.owners.length > 0 && g.threshold > 0, "governance owners/threshold pin required");
            require(p.owners.length > 0 && p.threshold > 0, "pauser owners/threshold pin required");
            require(o.owners.length > 0 && o.threshold > 0, "operations owners/threshold pin required");
        }
        _validateSafe(c.governance, g);
        _validateSafe(c.pauser, p);
        _validateSafe(c.catalog, o);

        // Existing timelock (ADR-89): same governance, at least 48 h, no stray proposer/executor/admin.
        if (c.existingTimelock != address(0)) {
            TimelockController tl = TimelockController(payable(c.existingTimelock));
            require(c.existingTimelock.code.length > 0, "existing timelock has no code");
            require(tl.getMinDelay() >= MIN_PRODUCTION_DELAY && tl.getMinDelay() == c.timelockDelay, "existing timelock delay");
            require(tl.hasRole(tl.PROPOSER_ROLE(), c.governance) && tl.hasRole(tl.EXECUTOR_ROLE(), c.governance), "existing timelock governance roles");
            require(tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), c.existingTimelock), "existing timelock is not self-administered");
            address[7] memory others = [c.deployer, c.pauser, c.catalog, c.provisioner, c.admissionSigner, c.treasury, c.payoutReseller];
            for (uint256 i; i < others.length; ++i) {
                require(
                    !tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), others[i]) && !tl.hasRole(tl.PROPOSER_ROLE(), others[i])
                        && !tl.hasRole(tl.EXECUTOR_ROLE(), others[i]) && !tl.hasRole(tl.CANCELLER_ROLE(), others[i]),
                    "existing timelock grants a role outside governance"
                );
            }
        }

        // PayRouter allowlist (ADR-89): mandatory when the run could broadcast.
        if (strict) require(c.allowedTokens.length > 0 && c.swapTarget != address(0), "PayRouter allowlist pin required");
        if (c.allowedTokens.length > 0) {
            require(c.swapTarget.code.length > 0 && c.swapSpender != address(0) && c.swapSelector != bytes4(0), "swap target config");
            for (uint256 i; i < c.allowedTokens.length; ++i) {
                require(c.allowedTokens[i].code.length > 0, "allowed token has no code");
                require(c.allowedTokens[i] != c.usdg, "USDG cannot be an input token");
            }
        }

        // Keys and recipients: no placeholders, no public dev keys, no code (KMS keys are plain EOAs).
        address[6] memory a = [c.deployer, c.provisioner, c.admissionSigner, c.treasury, c.payoutReseller, c.payoutDirect];
        for (uint256 i; i < a.length; ++i) {
            require(a[i] != address(0) && uint160(a[i]) > 0xffff, "placeholder address");
            require(!_isKnownDevKey(a[i]), "public development key rejected");
        }
        require(c.deployer.code.length == 0, "deployer must be a plain EOA (no EIP-7702 delegation)");
        require(c.provisioner.code.length == 0 && c.admissionSigner.code.length == 0, "hot keys must be plain EOAs");
        require(
            c.deployer != c.provisioner && c.deployer != c.admissionSigner && c.deployer != c.treasury,
            "deployer must not hold an operational role"
        );
    }

    function _isTestToken(address token) internal view returns (bool) {
        try ITestToken(token).IS_TEST_TOKEN() returns (bool isTest) {
            return isTest;
        } catch {
            return false;
        }
    }

    /// @notice Hash of everything the deployment depends on, including the deployer nonce (which fixes
    /// every created address). The operator passes it back as MANIFEST_HASH to broadcast.
    function _manifestHash(Config memory c) internal view returns (bytes32) {
        return keccak256(abi.encode("EQUIP-mainnet-candidate-v1", block.chainid, c, vm.getNonce(c.deployer)));
    }

    /// @notice Prints the deterministic CREATE addresses. Predictions only: nothing is reserved.
    function _printPredicted(Config memory c) internal view {
        uint64 n = vm.getNonce(c.deployer);
        console2.log("PREDICTED (not reserved, not deployed) for deployer nonce", uint256(n));
        if (c.existingTimelock != address(0)) {
            console2.log("  TimelockController  (existing)", c.existingTimelock);
        } else {
            console2.log("  TimelockController ", vm.computeCreateAddress(c.deployer, n));
            n += 1;
        }
        console2.log("  ProviderRegistry   ", vm.computeCreateAddress(c.deployer, n));
        console2.log("  GpuEscrow impl     ", vm.computeCreateAddress(c.deployer, n + 1));
        console2.log("  GpuEscrow proxy    ", vm.computeCreateAddress(c.deployer, n + 2));
        console2.log("  PayRouter impl     ", vm.computeCreateAddress(c.deployer, n + 3));
        console2.log("  PayRouter proxy    ", vm.computeCreateAddress(c.deployer, n + 4));
    }
}
