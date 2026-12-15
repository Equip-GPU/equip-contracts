// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {SafeFixture, ISafeAdmin} from "../utils/SafeFixture.sol";
import {SafeValidator} from "../../script/lib/SafeValidator.sol";

contract SafeValidatorHarness is SafeValidator {
    function validate(address safe, SafeExpectation memory e) external view {
        _validateSafe(safe, e);
    }

    function proxyCodehash() external pure returns (bytes32) {
        return SAFE_PROXY_141_RUNTIME_CODEHASH;
    }
}

contract CodeStubSafe {
    function VERSION() external pure returns (string memory) {
        return "1.4.1";
    }
}

/// @notice Gap G2/G3 (P4-04): canonical Safe validation against real Safe v1.4.1 bytecode.
contract SafeValidatorTest is SafeFixture {
    SafeValidatorHarness internal v;

    function setUp() public {
        installSafeV141();
        v = new SafeValidatorHarness();
    }

    function _exp(string memory label, uint256 minT) internal pure returns (SafeValidator.SafeExpectation memory e) {
        e.label = label;
        e.minThreshold = minT;
    }

    function test_proxyRuntimeCodehashIsPinned() public {
        address safe = createSafe(owners(3, "o"), 2);
        assertEq(safe.codehash, v.proxyCodehash(), "pinned SafeProxy v1.4.1 runtime codehash");
    }

    function test_acceptsCanonical3of5AndExactOwners() public {
        address[] memory o = owners(5, "gov");
        address safe = createSafe(o, 3);
        SafeValidator.SafeExpectation memory e = _exp("governance", 3);
        v.validate(safe, e);
        e.owners = o;
        e.threshold = 3;
        v.validate(safe, e);
    }

    function test_rejectsLowThresholdWrongOwnersAndFakeSafe() public {
        address[] memory o = owners(3, "p");
        address safe = createSafe(o, 2);
        vm.expectRevert(bytes("governance: threshold below minimum"));
        v.validate(safe, _exp("governance", 3));

        SafeValidator.SafeExpectation memory e = _exp("pauser", 2);
        e.threshold = 3;
        vm.expectRevert(bytes("pauser: threshold mismatch"));
        v.validate(safe, e);

        e.threshold = 2;
        e.owners = owners(3, "q");
        vm.expectRevert(bytes("pauser: expected owner missing"));
        v.validate(safe, e);

        address fake = address(new CodeStubSafe());
        vm.expectRevert(bytes("ops: not a canonical Safe v1.4.1 proxy"));
        v.validate(fake, _exp("ops", 2));

        vm.expectRevert(bytes("ops: not a contract"));
        v.validate(makeAddr("eoa"), _exp("ops", 2));
    }

    function test_rejectsEip7702DelegatedAndContractOwners() public {
        address[] memory o = owners(3, "d");
        address safe = createSafe(o, 2);
        // EIP-7702 delegation designator: 0xef0100 || delegate address (23 bytes).
        vm.etch(o[1], abi.encodePacked(hex"ef0100", makeAddr("delegate")));
        vm.expectRevert(bytes("ops: owner has EIP-7702 delegation"));
        v.validate(safe, _exp("ops", 2));
        vm.etch(o[1], hex"6000");
        vm.expectRevert(bytes("ops: owner is not a plain EOA"));
        v.validate(safe, _exp("ops", 2));
    }

    function test_rejectsPublicDevKeyOwners() public {
        address[] memory o = owners(3, "k");
        o[2] = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
        address safe = createSafe(o, 2);
        vm.expectRevert(bytes("ops: owner is a public development key"));
        v.validate(safe, _exp("ops", 2));
    }

    function test_rejectsModulesGuardAndForeignFallbackHandler() public {
        address safe = createSafe(owners(3, "m"), 2);
        vm.prank(safe);
        ISafeAdmin(safe).enableModule(makeAddr("module"));
        vm.expectRevert(bytes("ops: modules enabled"));
        v.validate(safe, _exp("ops", 2));

        address safe2 = createSafe(owners(3, "n"), 2);
        vm.store(safe2, 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8, bytes32(uint256(0xbeef)));
        vm.expectRevert(bytes("ops: guard set"));
        v.validate(safe2, _exp("ops", 2));

        address safe3 = createSafe(owners(3, "f"), 2);
        vm.prank(safe3);
        ISafeAdmin(safe3).setFallbackHandler(makeAddr("handler"));
        vm.expectRevert(bytes("ops: unexpected fallback handler"));
        v.validate(safe3, _exp("ops", 2));
    }

    function test_rejectsNonCanonicalSingleton() public {
        address safe = createSafe(owners(3, "s"), 2);
        address forged = makeAddr("forged-singleton");
        vm.etch(forged, SAFE_L2.code);
        vm.store(safe, bytes32(0), bytes32(uint256(uint160(forged))));
        vm.expectRevert(bytes("ops: singleton is not canonical Safe v1.4.1"));
        v.validate(safe, _exp("ops", 2));
    }
}
