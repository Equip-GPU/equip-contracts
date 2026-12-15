// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ProviderRegistry} from "../../src/ProviderRegistry.sol";
import {IProviderRegistry} from "../../src/interfaces/IProviderRegistry.sol";

contract ProviderRegistryTest is Test {
    ProviderRegistry internal reg;
    address internal admin = makeAddr("admin");
    address internal catalog = makeAddr("catalog");
    address internal pauser = makeAddr("pauser");
    address internal other = makeAddr("other");
    address internal payoutA = makeAddr("payoutA");
    address internal payoutB = makeAddr("payoutB");
    bytes32 internal constant P = keccak256("p1");
    bytes32 internal constant S = keccak256("s1");

    function setUp() public {
        reg = new ProviderRegistry(admin, catalog, pauser);
        vm.prank(catalog);
        reg.registerProvider(P, payoutA, IProviderRegistry.SupplyModel.DirectUsdg, "ipfs://p1");
    }

    function _sku(uint128 price, uint16 maxUnits, bool active) internal pure returns (IProviderRegistry.Sku memory) {
        return IProviderRegistry.Sku({providerId: P, pricePerUnitHour: price, maxUnitsPerOrder: maxUnits, active: active, gpuType: "A4000"});
    }

    function test_constructorRejectsZero() public {
        vm.expectRevert(IProviderRegistry.ZeroAddress.selector);
        new ProviderRegistry(address(0), catalog, pauser);
    }

    function test_registerProvider_validation() public {
        vm.startPrank(catalog);
        vm.expectRevert(IProviderRegistry.ZeroId.selector);
        reg.registerProvider(bytes32(0), payoutA, IProviderRegistry.SupplyModel.Reseller, "x");
        vm.expectRevert(IProviderRegistry.ZeroAddress.selector);
        reg.registerProvider(keccak256("p2"), address(0), IProviderRegistry.SupplyModel.Reseller, "x");
        vm.expectRevert(IProviderRegistry.EmptyMetadata.selector);
        reg.registerProvider(keccak256("p2"), payoutA, IProviderRegistry.SupplyModel.Reseller, "");
        vm.expectRevert(abi.encodeWithSelector(IProviderRegistry.ProviderExists.selector, P));
        reg.registerProvider(P, payoutA, IProviderRegistry.SupplyModel.Reseller, "x");
        vm.stopPrank();
        vm.prank(other);
        vm.expectRevert();
        reg.registerProvider(keccak256("p3"), payoutA, IProviderRegistry.SupplyModel.Reseller, "x");
        IProviderRegistry.Provider memory p = reg.getProvider(P);
        assertEq(p.payout, payoutA);
        assertTrue(p.active);
        assertEq(uint8(p.supplyModel), uint8(IProviderRegistry.SupplyModel.DirectUsdg));
    }

    function test_metadata() public {
        vm.prank(catalog);
        reg.setProviderMetadata(P, "ipfs://p1-v2");
        assertEq(reg.getProvider(P).metadataURI, "ipfs://p1-v2");
        vm.prank(catalog);
        vm.expectRevert(IProviderRegistry.EmptyMetadata.selector);
        reg.setProviderMetadata(P, "");
        vm.prank(catalog);
        vm.expectRevert(abi.encodeWithSelector(IProviderRegistry.UnknownProvider.selector, keccak256("nope")));
        reg.setProviderMetadata(keccak256("nope"), "x");
    }

    function test_payoutIsTwoStep() public {
        vm.prank(catalog);
        reg.proposePayout(P, payoutB);
        assertEq(reg.getProvider(P).payout, payoutA);
        assertEq(reg.pendingPayout(P), payoutB);
        vm.prank(catalog);
        vm.expectRevert();
        reg.acceptPayout(P);
        vm.prank(admin);
        reg.acceptPayout(P);
        assertEq(reg.getProvider(P).payout, payoutB);
        assertEq(reg.pendingPayout(P), address(0));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IProviderRegistry.NoPendingPayout.selector, P));
        reg.acceptPayout(P);
        vm.prank(catalog);
        vm.expectRevert(IProviderRegistry.ZeroAddress.selector);
        reg.proposePayout(P, address(0));
    }

    function test_skuAndQuote() public {
        vm.prank(catalog);
        reg.setSku(S, _sku(1_000_000, 4, true));
        (uint128 price, bytes32 pid, address payout, uint16 maxUnits, bool active) = reg.skuQuote(S);
        assertEq(price, 1_000_000);
        assertEq(pid, P);
        assertEq(payout, payoutA);
        assertEq(maxUnits, 4);
        assertTrue(active);
        assertEq(reg.getSku(S).gpuType, "A4000");
        vm.startPrank(catalog);
        vm.expectRevert(IProviderRegistry.InvalidSku.selector);
        reg.setSku(S, _sku(0, 4, true));
        vm.expectRevert(IProviderRegistry.InvalidSku.selector);
        reg.setSku(S, _sku(1, 0, true));
        vm.expectRevert(IProviderRegistry.ZeroId.selector);
        reg.setSku(bytes32(0), _sku(1, 1, true));
        IProviderRegistry.Sku memory bad = _sku(1, 1, true);
        bad.gpuType = "";
        vm.expectRevert(IProviderRegistry.InvalidSku.selector);
        reg.setSku(S, bad);
        bad = _sku(1, 1, true);
        bad.providerId = keccak256("nope");
        vm.expectRevert(abi.encodeWithSelector(IProviderRegistry.UnknownProvider.selector, keccak256("nope")));
        reg.setSku(S, bad);
        reg.setSku(S, _sku(1, 1, false));
        vm.stopPrank();
        (,,,, active) = reg.skuQuote(S);
        assertFalse(active);
        (,,,, active) = reg.skuQuote(keccak256("unknown"));
        assertFalse(active);
    }

    function test_deactivateByCatalogOrPauserAndReactivate() public {
        vm.prank(catalog);
        reg.setSku(S, _sku(1, 1, true));
        vm.prank(pauser);
        reg.deactivateProvider(P);
        (,,,, bool active) = reg.skuQuote(S);
        assertFalse(active);
        vm.prank(other);
        vm.expectRevert();
        reg.deactivateProvider(P);
        vm.prank(pauser);
        vm.expectRevert();
        reg.activateProvider(P);
        vm.prank(catalog);
        reg.activateProvider(P);
        (,,,, active) = reg.skuQuote(S);
        assertTrue(active);
        vm.prank(catalog);
        reg.deactivateProvider(P);
        assertFalse(reg.getProvider(P).active);
    }
}
