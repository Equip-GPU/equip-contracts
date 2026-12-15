// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {DeployMainnetDryRun} from "../../script/DeployMainnetDryRun.s.sol";
import {DeployMainnet} from "../../script/DeployMainnet.s.sol";
import {DeployTestnet} from "../../script/DeployTestnet.s.sol";
import {CreateSafes} from "../../script/CreateSafes.s.sol";
import {ISafeRead} from "../../script/lib/SafeValidator.sol";
import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {MockUSDG} from "../../src/mocks/MockTokens.sol";
import {PayRouter} from "../../src/PayRouter.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {SafeFixture} from "../utils/SafeFixture.sol";

/// @dev Stand-in contract with code, used only to satisfy "is a contract" checks in guard tests.
contract CodeStub {}

/// @dev A non-test 6-decimal token whose runtime is etched at the canonical USDG address in tests.
contract PlainUsd6 {
    function decimals() external pure returns (uint8) {
        return 6;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

/// @dev Exposes the broadcast-mode guards, which `forge test` cannot reach through a real broadcast.
contract DeployMainnetHarness is DeployMainnet {
    function checkModeGuards(bool broadcast, bool rehearsal) external view {
        Config memory c = config();
        _checkModeGuards(c, _manifestHash(c), broadcast, rehearsal);
    }

    function manifestHash() external view returns (bytes32) {
        return _manifestHash(config());
    }

    function forkMarker() external pure returns (address) {
        return FORK_MARKER;
    }
}

/// @dev Exposes the CreateSafes broadcast-mode guards and predictions.
contract CreateSafesHarness is CreateSafes {
    function checkModeGuards(bool broadcast, bool rehearsal) external view {
        _checkModeGuards(_specs(), broadcast, rehearsal);
    }

    function predicted() external view returns (address governance, address pauser, address operations) {
        SafeSpec[3] memory s = _specs();
        return (s[0].predicted, s[1].predicted, s[2].predicted);
    }
}

/// @notice Safety guards of the deployment scripts (Phase 4 gaps G1-G5). No broadcast happens here.
/// @dev Environment variables are process-global, so the mainnet scenarios run sequentially inside
/// one test function instead of parallel tests that could observe each other's variables.
contract DeployScriptsTest is SafeFixture {
    address internal constant USDG_4663 = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal gov;
    address internal pauser;
    address internal ops;
    address[] internal govOwners;

    function setUp() public {
        installSafeV141();
        govOwners = owners(5, "gov");
        gov = createSafe(govOwners, 3);
        pauser = createSafe(owners(3, "pause"), 2);
        ops = createSafe(owners(3, "ops"), 2);
        vm.etch(USDG_4663, address(new PlainUsd6()).code);
    }

    function _env() internal {
        vm.setEnv("MAINNET_DEPLOYER_ADDRESS", vm.toString(makeAddr("deployer")));
        vm.setEnv("SAFE_GOVERNANCE_ADDRESS", vm.toString(gov));
        vm.setEnv("SAFE_PAUSER_ADDRESS", vm.toString(pauser));
        vm.setEnv("SAFE_OPERATIONS_ADDRESS", vm.toString(ops));
        vm.setEnv("PROVISIONER_ADDRESS", vm.toString(makeAddr("provisioner")));
        vm.setEnv("ADMISSION_SIGNER_ADDRESS", vm.toString(makeAddr("admission")));
        vm.setEnv("TREASURY_ADDRESS", vm.toString(makeAddr("treasury")));
        vm.setEnv("PROVIDER_PAYOUT_ADDRESS", vm.toString(makeAddr("payout")));
        vm.setEnv("USDG_ADDRESS", vm.toString(USDG_4663));
        vm.setEnv("MAINNET_TIMELOCK_DELAY_SECONDS", "172800");
        vm.setEnv("EXPECTED_CHAIN_ID", "4663");
        vm.setEnv("FORK_REHEARSAL", "false");
        vm.setEnv("FORK_REHEARSAL_TOKEN", vm.toString(bytes32(0)));
        vm.setEnv("EXPECTED_USDG_IMPLEMENTATION", vm.toString(address(0)));
        vm.setEnv("EXPECTED_USDG_IMPL_CODEHASH", vm.toString(bytes32(0)));
        vm.setEnv("EXPECTED_GOVERNANCE_OWNERS", "");
        vm.setEnv("EXPECTED_GOVERNANCE_THRESHOLD", "0");
        vm.setEnv("EXPECTED_PAUSER_OWNERS", "");
        vm.setEnv("EXPECTED_PAUSER_THRESHOLD", "0");
        vm.setEnv("EXPECTED_OPERATIONS_OWNERS", "");
        vm.setEnv("EXPECTED_OPERATIONS_THRESHOLD", "0");
        vm.setEnv("ALLOW_MAINNET_BROADCAST", "");
        vm.setEnv("MANIFEST_HASH", vm.toString(bytes32(0)));
        vm.setEnv("EXPECTED_DEPLOYER_NONCE", "0");
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
        vm.setEnv("PRIVATE_KEY", "");
        vm.setEnv("ETH_PRIVATE_KEY", "");
        vm.setEnv("MAINNET_PRIVATE_KEY", "");
        vm.setEnv("EXISTING_TIMELOCK_ADDRESS", vm.toString(address(0)));
        vm.setEnv("PAYROUTER_ALLOWED_TOKENS", "");
        vm.setEnv("PAYROUTER_SWAP_TARGET", vm.toString(address(0)));
        vm.setEnv("PAYROUTER_SWAP_SPENDER", vm.toString(address(0)));
        vm.setEnv("PAYROUTER_SWAP_SELECTOR", vm.toString(bytes32(0)));
    }

    address internal stockA;
    address internal stockB;
    address internal swapVenue;

    /// @dev Pinned PayRouter allowlist (ADR-89): stand-in stock tokens and a 0x-style venue.
    function _allowlistEnv() internal {
        if (stockA == address(0)) {
            stockA = address(new CodeStub());
            stockB = address(new CodeStub());
            swapVenue = address(new CodeStub());
        }
        address[] memory t = new address[](2);
        t[0] = stockA;
        t[1] = stockB;
        vm.setEnv("PAYROUTER_ALLOWED_TOKENS", _join(t));
        vm.setEnv("PAYROUTER_SWAP_TARGET", vm.toString(swapVenue));
        vm.setEnv("PAYROUTER_SWAP_SPENDER", vm.toString(swapVenue));
        vm.setEnv("PAYROUTER_SWAP_SELECTOR", vm.toString(bytes32(bytes4(0x2213bc0b))));
    }

    function _join(address[] memory a) internal pure returns (string memory s) {
        for (uint256 i; i < a.length; ++i) {
            s = string.concat(s, i == 0 ? "" : ",", vm.toString(a[i]));
        }
    }

    function _pinAll() internal {
        address impl = address(new CodeStub());
        vm.store(USDG_4663, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc, bytes32(uint256(uint160(impl))));
        vm.setEnv("EXPECTED_USDG_IMPLEMENTATION", vm.toString(impl));
        vm.setEnv("EXPECTED_USDG_IMPL_CODEHASH", vm.toString(impl.codehash));
        vm.setEnv("EXPECTED_GOVERNANCE_OWNERS", _join(govOwners));
        vm.setEnv("EXPECTED_GOVERNANCE_THRESHOLD", "3");
        vm.setEnv("EXPECTED_PAUSER_OWNERS", _join(owners(3, "pause")));
        vm.setEnv("EXPECTED_PAUSER_THRESHOLD", "2");
        vm.setEnv("EXPECTED_OPERATIONS_OWNERS", _join(owners(3, "ops")));
        vm.setEnv("EXPECTED_OPERATIONS_THRESHOLD", "2");
        _allowlistEnv();
    }

    function test_mainnetScripts_failClosedGuards() public {
        DeployMainnetDryRun dry = new DeployMainnetDryRun();

        // Wrong chain.
        _env();
        vm.expectRevert(bytes("dry run expects a Robinhood Chain mainnet 4663 fork"));
        dry.run();
        vm.chainId(4663);

        // Short timelock.
        vm.setEnv("MAINNET_TIMELOCK_DELAY_SECONDS", "3600");
        vm.expectRevert(bytes("timelock delay below 48 h"));
        dry.run();
        _env();

        // G4: wrong token address, then a mock token at the documented address.
        MockUSDG mock = new MockUSDG(address(this));
        vm.setEnv("USDG_ADDRESS", vm.toString(address(mock)));
        vm.expectRevert(bytes("USDG address is not the documented 4663 USDG"));
        dry.run();
        _env();
        bytes memory plain = USDG_4663.code;
        vm.etch(USDG_4663, address(mock).code);
        vm.expectRevert(bytes("mock token rejected"));
        dry.run();
        vm.etch(USDG_4663, plain);

        // G4: a pinned USDG implementation that no longer matches.
        vm.setEnv("EXPECTED_USDG_IMPLEMENTATION", vm.toString(makeAddr("old-impl")));
        vm.expectRevert(bytes("USDG implementation changed"));
        dry.run();
        _env();

        // G2/G3: EOA, fake Safe, low threshold, EIP-7702 delegated owner.
        vm.setEnv("SAFE_GOVERNANCE_ADDRESS", vm.toString(makeAddr("eoa-governance")));
        vm.expectRevert(bytes("governance: not a contract"));
        dry.run();
        vm.setEnv("SAFE_GOVERNANCE_ADDRESS", vm.toString(address(new CodeStub())));
        vm.expectRevert(bytes("governance: not a canonical Safe v1.4.1 proxy"));
        dry.run();
        vm.setEnv("SAFE_GOVERNANCE_ADDRESS", vm.toString(createSafe(owners(3, "weak"), 2)));
        vm.expectRevert(bytes("governance: threshold below minimum"));
        dry.run();
        _env();
        vm.etch(govOwners[0], abi.encodePacked(hex"ef0100", makeAddr("delegate")));
        vm.expectRevert(bytes("governance: owner has EIP-7702 delegation"));
        dry.run();
        vm.etch(govOwners[0], "");

        // Keys: public development key and a delegated deployer.
        vm.setEnv("PROVISIONER_ADDRESS", vm.toString(address(0x70997970C51812dc3A010C7d01b50e0d17dc79C8)));
        vm.expectRevert(bytes("public development key rejected"));
        dry.run();
        _env();
        vm.etch(makeAddr("deployer"), abi.encodePacked(hex"ef0100", makeAddr("delegate")));
        vm.expectRevert(bytes("deployer must be a plain EOA (no EIP-7702 delegation)"));
        dry.run();
        vm.etch(makeAddr("deployer"), "");

        // A valid configuration simulates end to end with no residual deployer role.
        _env();
        DeployMainnetDryRun.Deployment memory d = dry.run();
        GpuEscrow escrow = GpuEscrow(d.escrow);
        assertTrue(escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), d.timelock), "timelock admin");
        assertFalse(escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), makeAddr("deployer")), "deployer has no admin");

        _deployMainnetModeGuards();
        _existingTimelockAndAllowlist();
        _createSafesGuards();
    }

    /// @dev Called from the single sequential test above (shared process environment).
    function _deployMainnetModeGuards() internal {
        vm.chainId(4663);
        _env();
        DeployMainnetHarness h = new DeployMainnetHarness();

        vm.setEnv("EXPECTED_CHAIN_ID", "1");
        vm.expectRevert(bytes("EXPECTED_CHAIN_ID must be 4663"));
        h.run();
        _env();

        // Fork rehearsal without the local marker (for example a remote RPC) refuses.
        vm.setEnv("FORK_REHEARSAL", "true");
        vm.expectRevert(bytes("FORK_REHEARSAL set but no local fork marker: refusing (remote RPC?)"));
        h.run();

        // With the marker, a rehearsal enforces the strict pins.
        bytes32 token = keccak256("rehearsal-token");
        vm.setEnv("FORK_REHEARSAL_TOKEN", vm.toString(token));
        vm.etch(h.forkMarker(), abi.encodePacked(token));
        vm.expectRevert(bytes("USDG implementation pin required"));
        h.run();
        _pinAll();
        vm.setEnv("PAYROUTER_ALLOWED_TOKENS", "");
        vm.expectRevert(bytes("PayRouter allowlist pin required"));
        h.run();
        _allowlistEnv();
        h.run();
        _env();
        vm.etch(h.forkMarker(), "");

        // Broadcast branch: private keys, manifest hash, nonce, human flag, marker on the real chain.
        _pinAll();
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0x01");
        vm.expectRevert(bytes("private key variables are forbidden for mainnet"));
        h.checkModeGuards(true, false);
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
        vm.expectRevert(bytes("MANIFEST_HASH does not match this configuration and nonce"));
        h.checkModeGuards(true, false);
        vm.setEnv("MANIFEST_HASH", vm.toString(h.manifestHash()));
        vm.setEnv("EXPECTED_DEPLOYER_NONCE", vm.toString(uint256(vm.getNonce(makeAddr("deployer"))) + 1));
        vm.expectRevert(bytes("deployer nonce differs from the pinned nonce"));
        h.checkModeGuards(true, false);
        vm.setEnv("EXPECTED_DEPLOYER_NONCE", vm.toString(uint256(vm.getNonce(makeAddr("deployer")))));
        vm.expectRevert(bytes("ALLOW_MAINNET_BROADCAST=1 is required (human operator only)"));
        h.checkModeGuards(true, false);
        vm.setEnv("ALLOW_MAINNET_BROADCAST", "1");
        h.checkModeGuards(true, false);
        vm.setEnv("FORK_REHEARSAL_TOKEN", vm.toString(token));
        vm.etch(h.forkMarker(), abi.encodePacked(token));
        vm.expectRevert(bytes("fork marker present: this is not the real chain"));
        h.checkModeGuards(true, false);
        _env();
    }

    function _envSafes(address[] memory o) internal {
        vm.setEnv("EXPECTED_CHAIN_ID", "4663");
        vm.setEnv("SAFE_SALT_NONCE", "1000");
        vm.setEnv("EXPECTED_GOVERNANCE_OWNERS", _join(o));
        vm.setEnv("EXPECTED_GOVERNANCE_THRESHOLD", "3");
        address[] memory three = new address[](3);
        (three[0], three[1], three[2]) = (o[0], o[1], o[2]);
        vm.setEnv("EXPECTED_PAUSER_OWNERS", _join(three));
        vm.setEnv("EXPECTED_PAUSER_THRESHOLD", "2");
        vm.setEnv("EXPECTED_OPERATIONS_OWNERS", _join(three));
        vm.setEnv("EXPECTED_OPERATIONS_THRESHOLD", "2");
        vm.setEnv("FORK_REHEARSAL", "false");
        vm.setEnv("FORK_REHEARSAL_TOKEN", vm.toString(bytes32(0)));
        vm.setEnv("ALLOW_MAINNET_BROADCAST", "");
        vm.setEnv("EXPECTED_SAFE_GOVERNANCE_ADDRESS", vm.toString(address(0)));
        vm.setEnv("EXPECTED_SAFE_PAUSER_ADDRESS", vm.toString(address(0)));
        vm.setEnv("EXPECTED_SAFE_OPERATIONS_ADDRESS", vm.toString(address(0)));
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
    }

    /// @dev Called from the single sequential test above (shared process environment).
    function _createSafesGuards() internal {
        vm.chainId(4663);
        CreateSafesHarness s = new CreateSafesHarness();
        address[] memory o = owners(5, "safe-owner");
        _envSafes(o);

        vm.setEnv("EXPECTED_CHAIN_ID", "1");
        vm.expectRevert(bytes("EXPECTED_CHAIN_ID must be 4663"));
        s.run();
        _envSafes(o);
        vm.setEnv("SAFE_SALT_NONCE", "0");
        vm.expectRevert(bytes("SAFE_SALT_NONCE must be a non-zero, unique number"));
        s.run();
        _envSafes(o);

        // Owner and threshold rules.
        vm.setEnv("EXPECTED_GOVERNANCE_THRESHOLD", "2");
        vm.expectRevert(bytes("governance: threshold below minimum"));
        s.run();
        _envSafes(o);
        vm.setEnv("EXPECTED_PAUSER_THRESHOLD", "4");
        vm.expectRevert(bytes("pauser: too few owners"));
        s.run();
        _envSafes(o);
        address[] memory dup = new address[](5);
        (dup[0], dup[1], dup[2], dup[3], dup[4]) = (o[0], o[1], o[2], o[3], o[0]);
        vm.setEnv("EXPECTED_GOVERNANCE_OWNERS", _join(dup));
        vm.expectRevert(bytes("governance: duplicate owner"));
        s.run();
        _envSafes(o);
        address[] memory dev = new address[](5);
        (dev[0], dev[1], dev[2], dev[3], dev[4]) = (o[0], o[1], o[2], o[3], 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266);
        vm.setEnv("EXPECTED_GOVERNANCE_OWNERS", _join(dev));
        vm.expectRevert(bytes("governance: owner is a public development key"));
        s.run();
        _envSafes(o);
        vm.etch(o[4], abi.encodePacked(hex"ef0100", makeAddr("delegate")));
        vm.expectRevert(bytes("governance: owner has EIP-7702 delegation"));
        s.run();
        vm.etch(o[4], address(new CodeStub()).code);
        vm.expectRevert(bytes("governance: owner is not a plain EOA"));
        s.run();
        vm.etch(o[4], "");

        // Rehearsal without the local fork marker refuses.
        vm.setEnv("FORK_REHEARSAL", "true");
        vm.expectRevert(bytes("FORK_REHEARSAL set but no local fork marker: refusing (remote RPC?)"));
        s.run();
        _envSafes(o);

        // Broadcast branch: private keys, address pins from the simulation, human flag, fork marker.
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "0x01");
        vm.expectRevert(bytes("private key variables are forbidden for mainnet"));
        s.checkModeGuards(true, false);
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
        vm.expectRevert(bytes("governance: EXPECTED_SAFE_GOVERNANCE_ADDRESS does not match the simulation"));
        s.checkModeGuards(true, false);
        (address pg, address pp, address po) = s.predicted();
        vm.setEnv("EXPECTED_SAFE_GOVERNANCE_ADDRESS", vm.toString(pg));
        vm.setEnv("EXPECTED_SAFE_PAUSER_ADDRESS", vm.toString(pp));
        vm.setEnv("EXPECTED_SAFE_OPERATIONS_ADDRESS", vm.toString(po));
        vm.expectRevert(bytes("ALLOW_MAINNET_BROADCAST=1 is required (human operator only)"));
        s.checkModeGuards(true, false);
        vm.setEnv("ALLOW_MAINNET_BROADCAST", "1");
        s.checkModeGuards(true, false);
        bytes32 token = keccak256("rehearsal-token");
        vm.setEnv("FORK_REHEARSAL_TOKEN", vm.toString(token));
        vm.etch(address(uint160(uint256(keccak256("equip.fork-rehearsal.marker")))), abi.encodePacked(token));
        vm.expectRevert(bytes("fork marker present: this is not the real chain"));
        s.checkModeGuards(true, false);
        vm.etch(address(uint160(uint256(keccak256("equip.fork-rehearsal.marker")))), "");
        _envSafes(o);

        // Valid configuration: three canonical Safes at the predicted addresses, exact owners/thresholds.
        (address g, address p, address op) = s.run();
        assertEq(g, pg, "governance address");
        assertEq(p, pp, "pauser address");
        assertEq(op, po, "operations address");
        assertEq(ISafeRead(g).getThreshold(), 3, "governance threshold");
        assertEq(ISafeRead(g).getOwners().length, 5, "governance owners");
        assertEq(ISafeRead(p).getThreshold(), 2, "pauser threshold");
        assertEq(ISafeRead(op).getThreshold(), 2, "operations threshold");

        // The same inputs never re-create an existing Safe.
        vm.expectRevert(bytes("governance: Safe already exists at the predicted address"));
        s.run();
        _env();
    }

    /// @notice The mainnet scripts reuse the live timelock, refuse a timelock
    /// that is weaker or grants roles outside governance, and apply the pinned PayRouter allowlist
    /// before the admin handover. Called from the single sequential test (shared process environment).
    function _existingTimelockAndAllowlist() internal {
        vm.chainId(4663);
        DeployMainnetDryRun dry = new DeployMainnetDryRun();
        address[] memory g = new address[](1);
        g[0] = gov;

        // Weaker delay is rejected.
        _env();
        vm.setEnv("EXISTING_TIMELOCK_ADDRESS", vm.toString(address(new TimelockController(3600, g, g, address(0)))));
        vm.expectRevert(bytes("existing timelock delay"));
        dry.run();

        // A proposer outside governance is rejected.
        _env();
        address[] memory gp = new address[](2);
        gp[0] = gov;
        gp[1] = makeAddr("deployer");
        vm.setEnv("EXISTING_TIMELOCK_ADDRESS", vm.toString(address(new TimelockController(172800, gp, g, address(0)))));
        vm.expectRevert(bytes("existing timelock grants a role outside governance"));
        dry.run();

        // A clean governance timelock is reused, nothing new is created, and the allowlist is applied.
        _env();
        _allowlistEnv();
        address live = address(new TimelockController(172800, g, g, address(0)));
        vm.setEnv("EXISTING_TIMELOCK_ADDRESS", vm.toString(live));
        DeployMainnetDryRun.Deployment memory d = dry.run();
        assertEq(d.timelock, live, "existing timelock reused");
        GpuEscrow escrow = GpuEscrow(d.escrow);
        PayRouter router = PayRouter(d.router);
        assertTrue(escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), live), "escrow admin is the live timelock");
        assertTrue(router.hasRole(router.DEFAULT_ADMIN_ROLE(), live), "router admin is the live timelock");
        assertFalse(router.hasRole(router.DEFAULT_ADMIN_ROLE(), makeAddr("deployer")), "deployer has no router admin");
        assertTrue(router.isTokenAllowed(stockA) && router.isTokenAllowed(stockB), "allowlist applied");
        PayRouter.SwapTarget memory st = router.swapTarget(swapVenue);
        assertTrue(st.enabled && st.spender == swapVenue && st.selector == bytes4(0x2213bc0b), "swap target applied");
        (, string memory name,,,,,) = escrow.eip712Domain();
        assertEq(name, "EQUIP GpuEscrow", "EQUIP EIP-712 domain");
        _env();
    }

    function test_testnetScript_rejectsOtherChains() public {
        DeployTestnet s = new DeployTestnet();
        vm.chainId(4663);
        vm.expectRevert(bytes("DeployTestnet: Robinhood Chain testnet 46630 only"));
        s.run();
    }
}
