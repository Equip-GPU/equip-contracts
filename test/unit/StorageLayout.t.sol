// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Fixture} from "../utils/Fixture.sol";

/// @notice Storage layout guard for the upgradeable contracts (Phase 4, P4-01/P4-02 and 4.8).
/// @dev GpuEscrow and PayRouter keep all state in ERC-7201 namespaced structs. These tests pin
/// (1) the EQUIP namespace slot formula (ADR-89), (2) the position of the leading fields that the proxies on
/// testnet 46630 already hold, and (3) the packed Params slot. The full struct layout is pinned by
/// `scripts/check-storage-layout.mjs` against `contracts/layout/*.json` using the probes in
/// `test/utils/LayoutProbes.sol`. A failing test here means an upgrade would corrupt state.
contract StorageLayoutTest is Fixture {
    function _erc7201(string memory id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function _addrAt(address target, bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(target, slot))));
    }

    function test_escrowNamespaceSlotAndLeadingFields() public view {
        bytes32 base = _erc7201("equip.storage.GpuEscrow");
        assertEq(base, 0x92739d7d2b68809ca543247be420bd1cf2db6bd1580b97b2e41962ca98159f00, "namespace slot");
        assertEq(_addrAt(address(escrow), base), address(usdg), "slot+0 usdg");
        assertEq(_addrAt(address(escrow), bytes32(uint256(base) + 1)), address(registry), "slot+1 registry");
        // Params starts at slot+2 with the treasury in the low 20 bytes.
        assertEq(_addrAt(address(escrow), bytes32(uint256(base) + 2)), treasury, "slot+2 params.treasury");
    }

    function test_escrowCountersFollowParams() public {
        bytes32 base = _erc7201("equip.storage.GpuEscrow");
        createDirect(buyer, 1, 1);
        // Params occupies three slots (treasury..disputeWindow | releaseDelay..maxOrderAmount | maxDailyPerBuyer), so
        // orderCount is slot+5 and outstanding is slot+6.
        assertEq(uint256(vm.load(address(escrow), bytes32(uint256(base) + 5))), escrow.orderCount(), "orderCount");
        assertEq(
            uint256(vm.load(address(escrow), bytes32(uint256(base) + 6))), escrow.outstandingLiabilities(), "outstanding"
        );
        assertEq(uint256(vm.load(address(escrow), bytes32(uint256(base) + 7))), escrow.totalOwed(), "totalOwed");
    }

    function test_routerNamespaceSlotAndLeadingFields() public view {
        bytes32 base = _erc7201("equip.storage.PayRouter");
        assertEq(base, 0x40f1aad1b8985ea3e5d5f4bdbcb81eb57f1e6b3735d7021e627de5cd4e3f5b00, "namespace slot");
        assertEq(_addrAt(address(router), base), address(escrow), "slot+0 escrow");
        assertEq(_addrAt(address(router), bytes32(uint256(base) + 1)), address(usdg), "slot+1 usdg");
    }

    function test_implementationsHoldNoState() public view {
        bytes32 escrowBase = _erc7201("equip.storage.GpuEscrow");
        bytes32 routerBase = _erc7201("equip.storage.PayRouter");
        address escrowImpl = _addrAt(address(escrow), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc);
        address routerImpl = _addrAt(address(router), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc);
        assertTrue(escrowImpl.code.length > 0 && routerImpl.code.length > 0, "implementations deployed");
        assertEq(vm.load(escrowImpl, escrowBase), bytes32(0), "escrow implementation is uninitialized");
        assertEq(vm.load(routerImpl, routerBase), bytes32(0), "router implementation is uninitialized");
    }
}
