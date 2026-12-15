// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {SafeValidator} from "./lib/SafeValidator.sol";

interface ISafeProxyFactory141 {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
    function proxyCreationCode() external pure returns (bytes memory);
}

/// @title CreateSafes
/// @notice Creates the three EQUIP governance Safes on Robinhood Chain mainnet 4663 through the
/// canonical Safe v1.4.1 factory (SafeL2 singleton, canonical fallback handler, no modules, no guard):
/// governance (min 3-of-n), pauser (min 2-of-n) and operations (min 2-of-n). The resulting addresses
/// are the SAFE_GOVERNANCE_ADDRESS / SAFE_PAUSER_ADDRESS / SAFE_OPERATIONS_ADDRESS inputs of
/// DeployMainnet, and the same EXPECTED_*_OWNERS / EXPECTED_*_THRESHOLD variables pin both scripts.
/// @dev Broadcasting is a HUMAN action (keystore `--account` or `--ledger`); the agent only simulates
/// and rehearses on a local fork. Fail-closed guards:
/// - chain 4663 and EXPECTED_CHAIN_ID=4663; no `--resume`;
/// - every owner unique, non-zero, a plain EOA (no code, no EIP-7702 delegation), not a public
///   development key; thresholds at or above the minimum and not above the owner count;
/// - the canonical factory, singleton and fallback handler carry the pinned codehashes;
/// - predicted addresses must be empty (an existing Safe is never "re-created");
/// - broadcast requires ALLOW_MAINNET_BROADCAST=1, no private-key variables in the environment and
///   EXPECTED_SAFE_{GOVERNANCE,PAUSER,OPERATIONS}_ADDRESS equal to the addresses printed by the
///   simulation (a changed owner list, threshold or salt changes the address and aborts the run);
/// - a fork rehearsal (FORK_REHEARSAL=1) broadcasts only when the local fork marker exists;
/// - after creation every Safe is re-validated with SafeValidator (exact owners and threshold).
/// Output: deployments/4663.safes.json (real), 4663.safes.fork-rehearsal.json or
/// 4663.safes.simulation.json (both ignored by Git).
contract CreateSafes is Script, SafeValidator {
    /// @dev Marker address for local fork rehearsals (same as DeployMainnet).
    address internal constant FORK_MARKER = address(uint160(uint256(keccak256("equip.fork-rehearsal.marker"))));

    struct SafeSpec {
        string label;
        string prefix;
        uint256 minThreshold;
        address[] owners;
        uint256 threshold;
        uint256 saltNonce;
        address predicted;
    }

    function _forbidPrivateKeyEnv() internal view {
        string[4] memory names = ["DEPLOYER_PRIVATE_KEY", "PRIVATE_KEY", "ETH_PRIVATE_KEY", "MAINNET_PRIVATE_KEY"];
        for (uint256 i; i < names.length; ++i) {
            require(bytes(vm.envOr(names[i], string(""))).length == 0, "private key variables are forbidden for mainnet");
        }
    }

    function _forkMarkerPresent() internal view returns (bool) {
        bytes32 token = vm.envOr("FORK_REHEARSAL_TOKEN", bytes32(0));
        return token != bytes32(0) && keccak256(FORK_MARKER.code) == keccak256(abi.encodePacked(token));
    }

    function _initializer(address[] memory owners, uint256 threshold) internal pure returns (bytes memory) {
        return abi.encodeWithSignature(
            "setup(address[],uint256,address,bytes,address,address,uint256,address)",
            owners,
            threshold,
            address(0),
            bytes(""),
            SAFE_FALLBACK_HANDLER_141,
            address(0),
            uint256(0),
            address(0)
        );
    }

    /// @notice CREATE2 address the canonical factory assigns for (owners, threshold, saltNonce).
    function _predict(address[] memory owners, uint256 threshold, uint256 saltNonce) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked(keccak256(_initializer(owners, threshold)), saltNonce));
        bytes memory deploymentData = abi.encodePacked(
            ISafeProxyFactory141(SAFE_PROXY_FACTORY_141).proxyCreationCode(), uint256(uint160(SAFE_L2_SINGLETON_141))
        );
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), SAFE_PROXY_FACTORY_141, salt, keccak256(deploymentData)))))
        );
    }

    function _spec(string memory label, string memory prefix, uint256 minThreshold, uint256 saltNonce)
        internal
        view
        returns (SafeSpec memory s)
    {
        s.label = label;
        s.prefix = prefix;
        s.minThreshold = minThreshold;
        s.owners = vm.envAddress(string.concat("EXPECTED_", prefix, "_OWNERS"), ",");
        s.threshold = vm.envUint(string.concat("EXPECTED_", prefix, "_THRESHOLD"));
        s.saltNonce = saltNonce;
    }

    function _checkSpec(SafeSpec memory s) internal view {
        require(s.threshold >= s.minThreshold, string.concat(s.label, ": threshold below minimum"));
        require(s.owners.length >= s.threshold && s.owners.length > 1, string.concat(s.label, ": too few owners"));
        for (uint256 i; i < s.owners.length; ++i) {
            address o = s.owners[i];
            require(o != address(0) && uint160(o) > 0xffff, string.concat(s.label, ": placeholder owner"));
            require(!_isEip7702Delegated(o), string.concat(s.label, ": owner has EIP-7702 delegation"));
            require(_isPlainEoa(o), string.concat(s.label, ": owner is not a plain EOA"));
            require(!_isKnownDevKey(o), string.concat(s.label, ": owner is a public development key"));
            for (uint256 j = i + 1; j < s.owners.length; ++j) {
                require(o != s.owners[j], string.concat(s.label, ": duplicate owner"));
            }
        }
    }

    function _checkCanonicalSafeContracts() internal view {
        require(SAFE_PROXY_FACTORY_141.code.length > 0, "Safe factory missing on this chain");
        require(SAFE_L2_SINGLETON_141.codehash == SAFE_L2_SINGLETON_141_CODEHASH, "SafeL2 singleton codehash mismatch");
        require(
            SAFE_FALLBACK_HANDLER_141.codehash == SAFE_FALLBACK_HANDLER_141_CODEHASH, "fallback handler codehash mismatch"
        );
    }

    /// @notice Mode guards (separate so the broadcast branch is unit-testable through a harness).
    function _checkModeGuards(SafeSpec[3] memory specs, bool broadcast, bool rehearsal) internal view {
        if (rehearsal) {
            require(_forkMarkerPresent(), "FORK_REHEARSAL set but no local fork marker: refusing (remote RPC?)");
        }
        if (!broadcast) return;
        _forbidPrivateKeyEnv();
        for (uint256 i; i < 3; ++i) {
            address pinned = vm.envOr(string.concat("EXPECTED_SAFE_", specs[i].prefix, "_ADDRESS"), address(0));
            require(
                pinned == specs[i].predicted,
                string.concat(specs[i].label, ": EXPECTED_SAFE_", specs[i].prefix, "_ADDRESS does not match the simulation")
            );
        }
        if (!rehearsal) {
            require(
                keccak256(bytes(vm.envOr("ALLOW_MAINNET_BROADCAST", string("")))) == keccak256("1"),
                "ALLOW_MAINNET_BROADCAST=1 is required (human operator only)"
            );
            require(!_forkMarkerPresent(), "fork marker present: this is not the real chain");
        }
    }

    function _specs() internal view returns (SafeSpec[3] memory specs) {
        uint256 salt = vm.envUint("SAFE_SALT_NONCE");
        require(salt != 0, "SAFE_SALT_NONCE must be a non-zero, unique number");
        specs[0] = _spec("governance", "GOVERNANCE", 3, salt);
        specs[1] = _spec("pauser", "PAUSER", 2, salt + 1);
        specs[2] = _spec("operations", "OPERATIONS", 2, salt + 2);
        for (uint256 i; i < 3; ++i) {
            _checkSpec(specs[i]);
            specs[i].predicted = _predict(specs[i].owners, specs[i].threshold, specs[i].saltNonce);
            require(specs[i].predicted.code.length == 0, string.concat(specs[i].label, ": Safe already exists at the predicted address"));
        }
        require(
            specs[0].predicted != specs[1].predicted && specs[0].predicted != specs[2].predicted
                && specs[1].predicted != specs[2].predicted,
            "Safes must be distinct"
        );
    }

    function run() external returns (address governance, address pauser, address operations) {
        require(block.chainid == 4663, "CreateSafes: Robinhood Chain mainnet 4663 only");
        require(vm.envOr("EXPECTED_CHAIN_ID", uint256(0)) == 4663, "EXPECTED_CHAIN_ID must be 4663");
        require(!vm.isContext(VmSafe.ForgeContext.ScriptResume), "resume forbidden: check the existing Safes first");
        bool broadcast = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        bool rehearsal = vm.envOr("FORK_REHEARSAL", false);

        _checkCanonicalSafeContracts();
        SafeSpec[3] memory specs = _specs();
        _checkModeGuards(specs, broadcast, rehearsal);

        console2.log(
            broadcast ? (rehearsal ? "MODE: FORK REHEARSAL BROADCAST (local fork only)" : "MODE: MAINNET BROADCAST") : "MODE: SIMULATION (no broadcast)"
        );
        for (uint256 i; i < 3; ++i) {
            console2.log(string.concat("EXPECTED_SAFE_", specs[i].prefix, "_ADDRESS"), specs[i].predicted);
        }

        address[3] memory created;
        vm.startBroadcast();
        for (uint256 i; i < 3; ++i) {
            created[i] = ISafeProxyFactory141(SAFE_PROXY_FACTORY_141).createProxyWithNonce(
                SAFE_L2_SINGLETON_141, _initializer(specs[i].owners, specs[i].threshold), specs[i].saltNonce
            );
        }
        vm.stopBroadcast();

        for (uint256 i; i < 3; ++i) {
            require(created[i] == specs[i].predicted, string.concat(specs[i].label, ": created address differs from prediction"));
            _validateSafe(
                created[i],
                SafeExpectation({
                    label: specs[i].label,
                    minThreshold: specs[i].minThreshold,
                    owners: specs[i].owners,
                    threshold: specs[i].threshold
                })
            );
        }
        (governance, pauser, operations) = (created[0], created[1], created[2]);

        string memory path = !broadcast
            ? "deployments/4663.safes.simulation.json"
            : rehearsal ? "deployments/4663.safes.fork-rehearsal.json" : "deployments/4663.safes.json";
        string memory k = "safes";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "saltNonce", specs[0].saltNonce);
        vm.serializeAddress(k, "singleton", SAFE_L2_SINGLETON_141);
        vm.serializeAddress(k, "factory", SAFE_PROXY_FACTORY_141);
        vm.serializeAddress(k, "governance", governance);
        vm.serializeUint(k, "governanceThreshold", specs[0].threshold);
        vm.serializeAddress(k, "pauser", pauser);
        vm.serializeUint(k, "pauserThreshold", specs[1].threshold);
        vm.serializeAddress(k, "operations", operations);
        string memory json = vm.serializeUint(k, "operationsThreshold", specs[2].threshold);
        vm.writeJson(json, path);
        console2.log("written", path);
    }
}
