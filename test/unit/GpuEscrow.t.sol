// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Fixture} from "../utils/Fixture.sol";
import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {IProviderRegistry} from "../../src/interfaces/IProviderRegistry.sol";
import {MockUSDG, MockANT} from "../../src/mocks/MockTokens.sol";

contract GpuEscrowV2Mock is GpuEscrow {
    function version2() external pure returns (uint256) {
        return 2;
    }
}

contract GpuEscrowTest is Fixture {
    // ------------------------------------------------------------ initialization and upgrades

    function test_initialize_setsStateAndRoles() public view {
        assertEq(escrow.usdg(), address(usdg));
        assertEq(escrow.registry(), address(registry));
        assertEq(escrow.treasury(), treasury);
        assertEq(escrow.INTERFACE_VERSION(), "candidate-v1");
        assertTrue(escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(escrow.hasRole(escrow.PAUSER_ROLE(), pauser));
        assertTrue(escrow.hasRole(escrow.UNPAUSER_ROLE(), unpauser));
        assertTrue(escrow.hasRole(escrow.PROVISIONER_ROLE(), provisioner));
        assertTrue(escrow.hasRole(escrow.PERMIT_SIGNER_ROLE(), permitSigner));
        assertTrue(escrow.hasRole(escrow.DISPUTE_RESOLVER_ROLE(), resolver));
        assertFalse(escrow.hasRole(escrow.PROVISIONER_ROLE(), permitSigner));
        assertEq(escrow.params().feeBps, 800);
    }

    function test_initialize_onlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        escrow.initialize(address(usdg), address(registry), defaultParams(), _roles());
    }

    function test_implementation_isLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        escrowImpl.initialize(address(usdg), address(registry), defaultParams(), _roles());
    }

    function test_initialize_rejectsWrongDecimals() public {
        MockANT eighteen = new MockANT(admin);
        GpuEscrow impl = new GpuEscrow();
        vm.expectRevert(InvalidToken.selector);
        new ERC1967Proxy(
            address(impl), abi.encodeCall(GpuEscrow.initialize, (address(eighteen), address(registry), defaultParams(), _roles()))
        );
    }

    function test_initialize_rejectsZeroAddresses() public {
        GpuEscrow impl = new GpuEscrow();
        GpuEscrow.InitRoles memory r = _roles();
        r.admin = address(0);
        vm.expectRevert(ZeroAddress.selector);
        new ERC1967Proxy(address(impl), abi.encodeCall(GpuEscrow.initialize, (address(usdg), address(registry), defaultParams(), r)));
        vm.expectRevert(ZeroAddress.selector);
        new ERC1967Proxy(address(impl), abi.encodeCall(GpuEscrow.initialize, (address(0), address(registry), defaultParams(), _roles())));
    }

    function test_initialize_optionalRolesMayBeEmpty() public {
        GpuEscrow impl = new GpuEscrow();
        GpuEscrow.InitRoles memory r = _roles();
        r.provisioner = address(0);
        r.permitSigner = address(0);
        r.disputeResolver = address(0);
        GpuEscrow e = GpuEscrow(
            address(new ERC1967Proxy(address(impl), abi.encodeCall(GpuEscrow.initialize, (address(usdg), address(registry), defaultParams(), r))))
        );
        assertFalse(e.hasRole(e.PROVISIONER_ROLE(), address(0)));
    }

    function test_upgrade_onlyAdmin() public {
        GpuEscrowV2Mock v2 = new GpuEscrowV2Mock();
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, bytes32(0)));
        escrow.upgradeToAndCall(address(v2), "");

        uint256 id = createDirect(buyer, 1, 2);
        vm.prank(admin);
        escrow.upgradeToAndCall(address(v2), "");
        assertEq(GpuEscrowV2Mock(address(escrow)).version2(), 2);
        // State survives the upgrade (ERC-7201 namespaced storage).
        assertEq(escrow.getOrder(id).buyer, buyer);
        assertEq(escrow.outstandingLiabilities(), amountOf(1, 2));
    }

    // ------------------------------------------------------------ creation

    function test_createOrder_happyPathSnapshotsEconomics() public {
        uint256 balBefore = usdg.balanceOf(buyer);
        uint256 id = createDirect(buyer, 2, 3);
        Order memory o = escrow.getOrder(id);
        assertEq(id, 1);
        assertEq(o.buyer, buyer);
        assertEq(uint8(o.status), uint8(Status.Pending));
        assertEq(uint8(o.source), uint8(Source.Direct));
        assertEq(o.amount, amountOf(2, 3));
        assertEq(o.pricePerUnitHour, PRICE);
        assertEq(o.payout, payout);
        assertEq(o.treasury, treasury);
        assertEq(o.feeBps, 800);
        assertEq(o.billingUnitSeconds, 60);
        assertEq(o.startTimeout, 1800);
        assertEq(o.permitNonce, 1);
        assertEq(o.accessKeyCommitment, keccak256("ssh-ed25519 AAAA test"));
        assertEq(usdg.balanceOf(buyer), balBefore - amountOf(2, 3));
        assertEq(usdg.balanceOf(address(escrow)), amountOf(2, 3));
        assertEq(escrow.outstandingLiabilities(), amountOf(2, 3));
        assertTrue(escrow.isNonceUsed(1));
        assertEq(escrow.orderCount(), 1);
    }

    function test_createOrder_emitsOrderCreated() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), PRICE);
        vm.expectEmit(true, true, true, true, address(escrow));
        emit OrderCreated(1, buyer, SKU_ID, PROVIDER_ID, 1, 1, PRICE, PRICE, 800, 0, p.accessKeyCommitment, p.nonce, payout, treasury);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.stopPrank();
    }

    function test_createOrder_registryChangesDoNotAffectExistingOrders() public {
        uint256 id = createDirect(buyer, 1, 4);
        vm.prank(catalog);
        registry.setSku(
            SKU_ID,
            IProviderRegistry.Sku({providerId: PROVIDER_ID, pricePerUnitHour: PRICE * 2, maxUnitsPerOrder: 8, active: true, gpuType: "H100-80GB"})
        );
        vm.prank(catalog);
        registry.proposePayout(PROVIDER_ID, other);
        vm.prank(admin);
        registry.acceptPayout(PROVIDER_ID);
        Params memory np = defaultParams();
        np.feeBps = 1_000;
        np.treasury = other;
        vm.prank(admin);
        escrow.setParams(np);
        Order memory o = escrow.getOrder(id);
        assertEq(o.pricePerUnitHour, PRICE);
        assertEq(o.payout, payout);
        assertEq(o.feeBps, 800);
        assertEq(o.treasury, treasury);
    }

    function test_createOrder_rejectsInactiveOrUnknownSku() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        p.skuId = keccak256("unknown");
        bytes memory sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(SkuInactive.selector, p.skuId));
        escrow.createOrder(p.skuId, 1, 1, PRICE, p, sig);

        vm.prank(pauser);
        registry.deactivateProvider(PROVIDER_ID);
        OrderPermit memory p2 = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig2 = sign(p2);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(SkuInactive.selector, SKU_ID));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p2, sig2);
    }

    function test_createOrder_rejectsPriceAboveMax() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        p.maxPrice = PRICE - 1;
        bytes memory sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(PriceAboveMax.selector, PRICE, PRICE - 1));
        escrow.createOrder(SKU_ID, 1, 1, PRICE - 1, p, sig);
    }

    function test_createOrder_rejectsUnitsAndHoursOutOfBounds() public {
        OrderPermit memory p = permitFor(buyer, 9, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(InvalidUnits.selector);
        escrow.createOrder(SKU_ID, 9, 1, PRICE, p, sig);

        p = permitFor(buyer, 0, 1, 0, address(0));
        sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(InvalidUnits.selector);
        escrow.createOrder(SKU_ID, 0, 1, PRICE, p, sig);

        p = permitFor(buyer, 1, 0, 0, address(0));
        sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(InvalidHours.selector);
        escrow.createOrder(SKU_ID, 1, 0, PRICE, p, sig);

        p = permitFor(buyer, 1, 721, 0, address(0));
        sig = sign(p);
        vm.prank(buyer);
        vm.expectRevert(InvalidHours.selector);
        escrow.createOrder(SKU_ID, 1, 721, PRICE, p, sig);
    }

    function test_createOrder_rejectsAboveOrderCap() public {
        // 8 units x 60 h x 2.5 = 1,200 > 1,000 cap
        OrderPermit memory p = permitFor(buyer, 8, 60, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), amountOf(8, 60));
        vm.expectRevert(abi.encodeWithSelector(AmountAboveCap.selector, amountOf(8, 60), uint256(1_000e6)));
        escrow.createOrder(SKU_ID, 8, 60, PRICE, p, sig);
        vm.stopPrank();
    }

    function test_createOrder_dailyCapPerBuyerResetsNextDay() public {
        // 8 x 50 x 2.5 = 1,000 each; five fit in 5,000, the sixth fails.
        for (uint256 i; i < 5; ++i) createDirect(buyer, 8, 50);
        OrderPermit memory p = permitFor(buyer, 8, 50, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), amountOf(8, 50));
        vm.expectRevert(abi.encodeWithSelector(DailyCapExceeded.selector, uint256(6_000e6), uint256(5_000e6)));
        escrow.createOrder(SKU_ID, 8, 50, PRICE, p, sig);
        vm.stopPrank();
        assertEq(escrow.dailyCreatedOf(buyer, block.timestamp / 1 days), 5_000e6);
        vm.warp(block.timestamp + 1 days);
        createDirect(buyer, 8, 50);
    }

    function test_createOrder_rejectsInsufficientAllowance() public {
        OrderPermit memory p = permitFor(buyer, 1, 2, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), amountOf(1, 2) - 1);
        vm.expectRevert();
        escrow.createOrder(SKU_ID, 1, 2, PRICE, p, sig);
        vm.stopPrank();
        // The failed attempt did not consume the nonce.
        assertFalse(escrow.isNonceUsed(p.nonce));
    }

    function test_createOrder_rejectsInsufficientBalance() public {
        OrderPermit memory p = permitFor(other, 1, 2, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(other);
        usdg.approve(address(escrow), amountOf(1, 2));
        vm.expectRevert();
        escrow.createOrder(SKU_ID, 1, 2, PRICE, p, sig);
        vm.stopPrank();
        assertFalse(escrow.isNonceUsed(p.nonce));
    }

    // ------------------------------------------------------------ permit

    function test_permit_expiredRejectedAtBoundary() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), PRICE);
        vm.warp(p.expiry + 1);
        vm.expectRevert(abi.encodeWithSelector(PermitExpired.selector, p.expiry));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        // block.timestamp == expiry is still valid.
        vm.warp(p.expiry);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.stopPrank();
    }

    function test_permit_nonceSingleUse() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), PRICE * 2);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.expectRevert(abi.encodeWithSelector(PermitNonceUsed.selector, p.nonce));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.stopPrank();
    }

    function test_permit_rejectsEveryParameterSubstitution() public {
        vm.prank(buyer);
        usdg.approve(address(escrow), type(uint256).max);
        // buyer
        _expectMismatch(_mutate(0), other);
        // sku, units, duration, maxPrice, paymentPath, tokenIn
        for (uint8 f = 1; f <= 6; ++f) {
            _expectMismatch(_mutate(f), buyer);
        }
    }

    function test_permit_stolenPermitCannotBeUsedByAnotherCaller() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(other);
        vm.expectRevert(PermitMismatch.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.stopPrank();
    }

    function test_permit_signedFieldsCannotBeAltered() public {
        // reservationId, accessKeyCommitment and expiry are only bound by the signature.
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE);
        OrderPermit memory q = p;
        q.accessKeyCommitment = keccak256("attacker key");
        vm.prank(buyer);
        vm.expectPartialRevert(InvalidPermitSigner.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, q, sig);
        q = p;
        q.expiry = p.expiry + 1 days;
        vm.prank(buyer);
        vm.expectPartialRevert(InvalidPermitSigner.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, q, sig);
        q = p;
        q.reservationId = bytes32(uint256(1));
        vm.prank(buyer);
        vm.expectPartialRevert(InvalidPermitSigner.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, q, sig);
    }

    function test_permit_wrongSignerAndProvisionerKeyRejected() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = signWith(0xBAD, p);
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(InvalidPermitSigner.selector, vm.addr(0xBAD)));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        // A provisioner key is not an admission signer.
        uint256 provKey = 0xB0B;
        bytes32 provRole = escrow.PROVISIONER_ROLE();
        vm.prank(admin);
        escrow.grantRole(provRole, vm.addr(provKey));
        sig = signWith(provKey, p);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(InvalidPermitSigner.selector, vm.addr(provKey)));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
    }

    function test_permit_malformedSignatureRejected() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(InvalidPermitSigner.selector, address(0)));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, hex"1234");
    }

    function test_permit_wrongDomainChainOrContractRejected() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE);
        // Same permit replayed against another escrow proxy (different verifyingContract).
        GpuEscrow other2 = GpuEscrow(
            address(new ERC1967Proxy(address(escrowImpl), abi.encodeCall(GpuEscrow.initialize, (address(usdg), address(registry), defaultParams(), _roles()))))
        );
        vm.prank(buyer);
        usdg.approve(address(other2), PRICE);
        vm.prank(buyer);
        vm.expectPartialRevert(InvalidPermitSigner.selector);
        other2.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        // Same permit on another chain id.
        uint256 chain = block.chainid;
        vm.chainId(46630);
        vm.prank(buyer);
        vm.expectPartialRevert(InvalidPermitSigner.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.chainId(chain);
        vm.prank(buyer);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
    }

    function test_permit_signerRotationAndFastRevocation() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE * 2);
        vm.prank(pauser);
        escrow.revokePermitSigner(permitSigner);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(InvalidPermitSigner.selector, permitSigner));
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        // Pauser cannot grant; only the admin can.
        uint256 newKey = 0xC0FFEE;
        bytes32 role = escrow.PERMIT_SIGNER_ROLE();
        vm.prank(pauser);
        vm.expectRevert();
        escrow.grantRole(role, vm.addr(newKey));
        vm.prank(admin);
        escrow.grantRole(role, vm.addr(newKey));
        bytes memory sig2 = signWith(newKey, p);
        vm.prank(buyer);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig2);
        vm.prank(other);
        vm.expectRevert();
        escrow.revokePermitSigner(vm.addr(newKey));
    }

    function test_permit_directEntryCannotUseRouterPermitAndCreateForRequiresRole() public {
        OrderPermit memory p = permitFor(buyer, 1, 1, 1, address(ant));
        bytes memory sig = sign(p);
        vm.prank(buyer);
        usdg.approve(address(escrow), PRICE);
        vm.prank(buyer);
        vm.expectRevert(PermitMismatch.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.prank(buyer);
        vm.expectRevert();
        escrow.createOrderFor(buyer, SKU_ID, 1, 1, PRICE, 1, address(ant), p, sig);
    }

    function test_createOrderFor_validatesSourceAndBuyer() public {
        address src = makeAddr("source");
        vm.startPrank(admin);
        escrow.grantRole(escrow.PAYMENT_SOURCE_ROLE(), src);
        usdg.mint(src, 10e6);
        vm.stopPrank();
        OrderPermit memory p = permitFor(buyer, 1, 1, 1, address(ant));
        bytes memory sig = sign(p);
        vm.startPrank(src);
        usdg.approve(address(escrow), PRICE);
        vm.expectRevert(InvalidSource.selector);
        escrow.createOrderFor(buyer, SKU_ID, 1, 1, PRICE, 0, address(ant), p, sig);
        vm.expectRevert(ZeroAddress.selector);
        escrow.createOrderFor(address(0), SKU_ID, 1, 1, PRICE, 1, address(ant), p, sig);
        vm.expectRevert(PermitMismatch.selector);
        escrow.createOrderFor(buyer, SKU_ID, 1, 1, PRICE, 1, address(usdg), p, sig);
        uint256 id = escrow.createOrderFor(buyer, SKU_ID, 1, 1, PRICE, 1, address(ant), p, sig);
        vm.stopPrank();
        assertEq(escrow.getOrder(id).buyer, buyer);
        assertEq(uint8(escrow.getOrder(id).source), uint8(Source.Router));
        assertEq(usdg.balanceOf(src), 10e6 - PRICE);
    }

    // ------------------------------------------------------------ start and timeout

    function test_confirmStart_onlyProvisionerBeforeTimeout() public {
        uint256 id = createDirect(buyer, 1, 2);
        vm.prank(other);
        vm.expectRevert();
        escrow.confirmStart(id);
        vm.warp(block.timestamp + 1800);
        vm.prank(provisioner);
        vm.expectRevert(StartTimeoutElapsed.selector);
        escrow.confirmStart(id);
    }

    function test_confirmStart_twiceReverts() public {
        uint256 id = createAndStart(buyer, 1, 2);
        vm.prank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Active));
        escrow.confirmStart(id);
        vm.expectRevert(abi.encodeWithSelector(UnknownOrder.selector, 99));
        vm.prank(provisioner);
        escrow.confirmStart(99);
    }

    function test_cancelUnstarted_fullRefundAfterTimeoutOnly() public {
        uint256 id = createDirect(buyer, 2, 2);
        uint256 bal = usdg.balanceOf(buyer);
        vm.prank(buyer);
        vm.expectRevert(StartTimeoutNotReached.selector);
        escrow.cancelUnstarted(id);
        vm.warp(block.timestamp + 1800);
        vm.prank(other);
        vm.expectRevert(NotBuyer.selector);
        escrow.cancelUnstarted(id);
        vm.prank(buyer);
        escrow.cancelUnstarted(id);
        assertEq(usdg.balanceOf(buyer), bal + amountOf(2, 2));
        Order memory o = escrow.getOrder(id);
        assertEq(uint8(o.status), uint8(Status.Cancelled));
        assertEq(o.refunded, o.amount);
        assertEq(escrow.outstandingLiabilities(), 0);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Cancelled));
        escrow.cancelUnstarted(id);
    }

    function test_cancelByProvisioner_fullRefund() public {
        uint256 id = createDirect(buyer, 1, 3);
        uint256 bal = usdg.balanceOf(buyer);
        vm.prank(other);
        vm.expectRevert();
        escrow.cancelByProvisioner(id);
        vm.prank(provisioner);
        escrow.cancelByProvisioner(id);
        assertEq(usdg.balanceOf(buyer), bal + amountOf(1, 3));
        vm.prank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Cancelled));
        escrow.cancelByProvisioner(id);
    }

    function test_race_cancelAfterTimeoutBlocksLateStart() public {
        uint256 id = createDirect(buyer, 1, 1);
        vm.warp(block.timestamp + 1800);
        vm.prank(buyer);
        escrow.cancelUnstarted(id);
        vm.prank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Cancelled));
        escrow.confirmStart(id);
    }

    function test_race_startBeforeTimeoutBlocksCancel() public {
        uint256 id = createAndStart(buyer, 1, 1);
        vm.warp(block.timestamp + 1800);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Active));
        escrow.cancelUnstarted(id);
    }

    // ------------------------------------------------------------ release and fees

    function test_release_respectsDelayAndIsCumulative() public {
        uint256 id = createAndStart(buyer, 1, 10); // 25 mUSDG over 10 h
        uint256 amount = amountOf(1, 10);
        vm.warp(block.timestamp + 30 minutes);
        assertEq(escrow.releasableOf(id), 0); // releaseDelay 1 h
        vm.warp(block.timestamp + 90 minutes); // elapsed 2 h -> releasable accrued(1 h)
        assertEq(escrow.releasableOf(id), amount / 10);
        escrow.release(id);
        assertEq(usdg.balanceOf(payout), amount / 10 - feeOn(amount / 10));
        assertEq(usdg.balanceOf(treasury), feeOn(amount / 10));
        assertEq(escrow.releasableOf(id), 0);
        escrow.release(id); // no-op
        vm.warp(block.timestamp + 61 seconds);
        uint256 r2 = escrow.releasableOf(id);
        assertEq(r2, amount * 60 / 36_000);
        escrow.release(id);
        Order memory o = escrow.getOrder(id);
        assertEq(o.released, amount / 10 + r2);
        assertEq(usdg.balanceOf(treasury), feeOn(o.released));
        assertEq(usdg.balanceOf(payout) + usdg.balanceOf(treasury), o.released);
    }

    function test_release_feesAreCumulativeWithoutDrift() public {
        // Price chosen so per-minute fees would round differently if computed per release.
        vm.prank(catalog);
        registry.setSku(
            SKU_ID,
            IProviderRegistry.Sku({providerId: PROVIDER_ID, pricePerUnitHour: 1_000_003, maxUnitsPerOrder: 8, active: true, gpuType: "H100-80GB"})
        );
        OrderPermit memory p = permitFor(buyer, 1, 5, 0, address(0));
        p.maxPrice = 1_000_003;
        bytes memory sig = sign(p);
        vm.startPrank(buyer);
        usdg.approve(address(escrow), 5_000_015);
        uint256 id = escrow.createOrder(SKU_ID, 1, 5, 1_000_003, p, sig);
        vm.stopPrank();
        vm.prank(provisioner);
        escrow.confirmStart(id);
        vm.warp(block.timestamp + 1 hours);
        for (uint256 i; i < 200; ++i) {
            vm.warp(block.timestamp + 60);
            escrow.release(id);
        }
        Order memory o = escrow.getOrder(id);
        assertEq(usdg.balanceOf(treasury), o.released * 800 / 10_000);
        assertEq(usdg.balanceOf(payout), o.released - o.released * 800 / 10_000);
    }

    function test_releaseMany_skipsNothingReleasable() public {
        uint256 a = createAndStart(buyer, 1, 4);
        uint256 b = createDirect(buyer, 1, 4); // pending
        vm.warp(block.timestamp + 2 hours);
        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        escrow.releaseMany(ids);
        assertEq(escrow.getOrder(a).released, amountOf(1, 4) / 4);
        assertEq(escrow.getOrder(b).released, 0);
    }

    function test_release_unknownOrderReverts() public {
        vm.expectRevert(abi.encodeWithSelector(UnknownOrder.selector, 7));
        escrow.release(7);
    }

    // ------------------------------------------------------------ stop and effectiveEnd

    function test_stop_buyerBillsStartedMinuteWithMinimum() public {
        uint256 id = createAndStart(buyer, 1, 2); // 5 mUSDG over 120 min
        uint256 amount = amountOf(1, 2);
        uint256 bal = usdg.balanceOf(buyer);
        vm.warp(block.timestamp + 10); // 10 s -> minimum 1 minute
        vm.prank(buyer);
        escrow.stop(id);
        Order memory o = escrow.getOrder(id);
        uint256 billed = amount * 60 / 7200;
        assertEq(o.billed, billed);
        assertEq(o.refunded, amount - billed);
        assertEq(usdg.balanceOf(buyer), bal + amount - billed);
        assertEq(uint8(o.status), uint8(Status.Stopped));
        assertEq(o.effectiveEnd, o.startedAt + 60);
    }

    function test_stop_roundsUpPartialMinute() public {
        uint256 id = createAndStart(buyer, 1, 2);
        uint256 amount = amountOf(1, 2);
        vm.warp(block.timestamp + 61 minutes + 1);
        vm.prank(buyer);
        escrow.stop(id);
        assertEq(escrow.getOrder(id).billed, amount * (62 * 60) / 7200);
    }

    function test_stop_onlyBuyerOnlyActiveBeforeExpiry() public {
        uint256 id = createDirect(buyer, 1, 1);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Pending));
        escrow.stop(id);
        vm.prank(provisioner);
        escrow.confirmStart(id);
        vm.prank(other);
        vm.expectRevert(NotBuyer.selector);
        escrow.stop(id);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(buyer);
        vm.expectRevert(OrderExpired.selector);
        escrow.stop(id);
    }

    function test_stop_thenRemainderReleasableAfterDisputeWindow() public {
        uint256 id = createAndStart(buyer, 1, 10);
        vm.warp(block.timestamp + 3 hours);
        escrow.release(id); // releases accrued(2 h)
        vm.prank(buyer);
        escrow.stop(id); // billed 3 h
        Order memory o = escrow.getOrder(id);
        assertEq(o.billed, amountOf(1, 10) * 3 / 10);
        assertEq(o.released, amountOf(1, 10) * 2 / 10);
        assertEq(escrow.releasableOf(id), 0);
        vm.warp(block.timestamp + 1 days - 1);
        assertEq(escrow.releasableOf(id), 0);
        vm.warp(block.timestamp + 1);
        escrow.finalize(id);
        o = escrow.getOrder(id);
        assertEq(o.released, o.billed);
        assertEq(uint256(o.released) + o.refunded, o.amount);
        assertEq(escrow.outstandingLiabilities(), 0);
        assertEq(usdg.balanceOf(address(escrow)), 0);
    }

    function test_stopByProvisioner_boundsAndFloor() public {
        uint256 id = createAndStart(buyer, 1, 4);
        uint64 started = escrow.getOrder(id).startedAt;
        vm.warp(block.timestamp + 90 minutes);
        vm.startPrank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(EffectiveEndOutOfBounds.selector, started - 1));
        escrow.stopByProvisioner(id, 1, started - 1);
        vm.expectRevert(abi.encodeWithSelector(EffectiveEndOutOfBounds.selector, uint64(block.timestamp + 1)));
        escrow.stopByProvisioner(id, 1, uint64(block.timestamp + 1));
        vm.expectRevert(InvalidParams.selector);
        escrow.stopByProvisioner(id, 0, started);
        vm.expectRevert(InvalidParams.selector);
        escrow.stopByProvisioner(id, 3, started);
        escrow.stopByProvisioner(id, 1, started + 30 minutes + 59);
        vm.stopPrank();
        Order memory o = escrow.getOrder(id);
        assertEq(o.billed, amountOf(1, 4) * 30 / 240);
        assertEq(o.effectiveEnd, started + 30 minutes + 59);
        vm.prank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Stopped));
        escrow.stopByProvisioner(id, 1, started);
    }

    function test_stopByProvisioner_afterExpiryCappedAtDuration() public {
        uint256 id = createAndStart(buyer, 1, 1);
        uint64 started = escrow.getOrder(id).startedAt;
        vm.warp(block.timestamp + 5 hours);
        vm.prank(provisioner);
        vm.expectRevert(abi.encodeWithSelector(EffectiveEndOutOfBounds.selector, started + 2 hours));
        escrow.stopByProvisioner(id, 2, started + 2 hours);
        vm.prank(provisioner);
        escrow.stopByProvisioner(id, 2, started + 1 hours);
        assertEq(escrow.getOrder(id).billed, amountOf(1, 1));
    }

    function test_stopByProvisioner_retroactiveCannotUnwindReleases() public {
        uint256 id = createAndStart(buyer, 1, 10);
        uint64 started = escrow.getOrder(id).startedAt;
        vm.warp(block.timestamp + 5 hours);
        escrow.release(id); // releases accrued(4 h) = 10 mUSDG
        uint256 released = escrow.getOrder(id).released;
        uint256 shortfall = released - amountOf(1, 10) / 10;
        vm.expectEmit(true, false, false, true, address(escrow));
        emit CompensationShortfall(id, uint128(shortfall));
        vm.prank(provisioner);
        escrow.stopByProvisioner(id, 1, started + 1 hours);
        Order memory o = escrow.getOrder(id);
        assertEq(o.billed, released);
        assertEq(o.refunded, o.amount - released);
        assertEq(uint256(o.released) + o.refunded, o.amount);
    }

    // ------------------------------------------------------------ expiry and finalize

    function test_finalize_expiryBillsFullAmountAfterWindow() public {
        uint256 id = createAndStart(buyer, 2, 3);
        vm.expectRevert(OrderNotExpired.selector);
        escrow.finalize(id);
        vm.warp(block.timestamp + 3 hours);
        escrow.finalize(id);
        Order memory o = escrow.getOrder(id);
        assertEq(uint8(o.status), uint8(Status.Completed));
        assertEq(o.billed, o.amount);
        assertEq(o.released, o.amount * 2 / 3); // accrued(end - releaseDelay)
        vm.warp(block.timestamp + 1 days);
        escrow.finalize(id);
        o = escrow.getOrder(id);
        assertEq(o.released, o.amount);
        assertEq(usdg.balanceOf(payout) + usdg.balanceOf(treasury), o.amount);
        assertEq(usdg.balanceOf(treasury), feeOn(o.amount));
    }

    function test_release_activePastExpiryHonoursDisputeWindow() public {
        uint256 id = createAndStart(buyer, 1, 2);
        vm.warp(block.timestamp + 10 hours);
        // Not finalized, but past expiry: only accrued(end - delay) is releasable until the window ends.
        assertEq(escrow.releasableOf(id), amountOf(1, 2) / 2);
        vm.warp(block.timestamp + 16 hours);
        assertEq(escrow.releasableOf(id), amountOf(1, 2));
    }

    function test_finalize_rejectsTerminalOrPending() public {
        uint256 id = createDirect(buyer, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Pending));
        escrow.finalize(id);
    }

    // ------------------------------------------------------------ disputes

    function test_dispute_freezesReleasesAndResolveIsBounded() public {
        uint256 id = createAndStart(buyer, 1, 4);
        vm.warp(block.timestamp + 2 hours);
        escrow.release(id);
        vm.prank(other);
        vm.expectRevert(NotBuyer.selector);
        escrow.openDispute(id);
        vm.prank(buyer);
        escrow.openDispute(id);
        vm.warp(block.timestamp + 1 hours);
        assertEq(escrow.releasableOf(id), 0);
        escrow.release(id);
        Order memory o = escrow.getOrder(id);
        uint256 unreleased = o.amount - o.released;
        vm.prank(resolver);
        vm.expectRevert(abi.encodeWithSelector(RefundAboveUnreleased.selector, unreleased + 1, unreleased));
        escrow.resolveDispute(id, uint128(unreleased + 1));
        vm.prank(other);
        vm.expectRevert();
        escrow.resolveDispute(id, 1);
        uint256 bal = usdg.balanceOf(buyer);
        vm.prank(resolver);
        escrow.resolveDispute(id, uint128(unreleased / 2));
        o = escrow.getOrder(id);
        assertEq(uint8(o.status), uint8(Status.Resolved));
        assertEq(usdg.balanceOf(buyer), bal + unreleased / 2);
        assertEq(uint256(o.released) + o.refunded, o.amount);
        assertEq(usdg.balanceOf(treasury), feeOn(o.released));
        assertEq(escrow.outstandingLiabilities(), 0);
        vm.prank(resolver);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Resolved));
        escrow.resolveDispute(id, 0);
    }

    function test_dispute_afterStopWithinWindowOnly() public {
        uint256 id = createAndStart(buyer, 1, 4);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(buyer);
        escrow.stop(id);
        vm.warp(block.timestamp + 1 days);
        vm.prank(buyer);
        vm.expectRevert(DisputeWindowClosed.selector);
        escrow.openDispute(id);
    }

    function test_dispute_afterStopFullRefundResolution() public {
        uint256 id = createAndStart(buyer, 1, 4);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(buyer);
        escrow.stop(id);
        vm.prank(buyer);
        escrow.openDispute(id);
        Order memory o = escrow.getOrder(id);
        vm.prank(resolver);
        escrow.resolveDispute(id, uint128(o.amount - o.released - o.refunded));
        o = escrow.getOrder(id);
        assertEq(o.refunded, o.amount);
        assertEq(o.released, 0);
    }

    function test_dispute_rejectedOnPendingCancelledOrSettled() public {
        uint256 id = createDirect(buyer, 1, 1);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(BadStatus.selector, Status.Pending));
        escrow.openDispute(id);
        uint256 id2 = createAndStart(buyer, 1, 1);
        vm.warp(block.timestamp + 1 hours);
        escrow.finalize(id2);
        vm.warp(block.timestamp + 2 days);
        vm.prank(buyer);
        vm.expectRevert(DisputeWindowClosed.selector);
        escrow.openDispute(id2);
    }

    function test_dispute_nothingOwedRejected() public {
        uint256 id = createAndStart(buyer, 1, 1);
        vm.warp(block.timestamp + 1 hours);
        escrow.finalize(id);
        // Force-release by resolving a dispute is the only way to settle within the window, so
        // instead set a zero dispute window order to reach a settled state quickly.
        Params memory np = defaultParams();
        np.disputeWindow = 0;
        np.releaseDelay = 0;
        vm.prank(admin);
        escrow.setParams(np);
        uint256 id2 = createAndStart(buyer, 1, 1);
        vm.warp(block.timestamp + 1 hours);
        escrow.finalize(id2);
        assertEq(escrow.getOrder(id2).released, escrow.getOrder(id2).amount);
        vm.prank(buyer);
        vm.expectRevert(DisputeWindowClosed.selector);
        escrow.openDispute(id2);
    }

    // ------------------------------------------------------------ pause matrix

    function test_pause_blocksCreationStartReleaseButNotExits() public {
        uint256 pending = createDirect(buyer, 1, 2);
        uint256 active = createAndStart(buyer, 1, 2);
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        bytes memory sig = sign(p);
        vm.prank(other);
        vm.expectRevert();
        escrow.pause();
        vm.prank(pauser);
        escrow.pause();
        vm.prank(buyer);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        vm.prank(provisioner);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.confirmStart(pending);
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.release(active);
        // Exits remain open.
        vm.prank(buyer);
        escrow.cancelUnstarted(pending);
        escrow.finalize(active);
        assertEq(uint8(escrow.getOrder(active).status), uint8(Status.Completed));
        assertEq(escrow.getOrder(active).released, 0);
        vm.prank(buyer);
        escrow.openDispute(active);
        vm.prank(resolver);
        escrow.resolveDispute(active, 0);
        // Pauser cannot unpause; unpauser can.
        vm.prank(pauser);
        vm.expectRevert();
        escrow.unpause();
        vm.prank(unpauser);
        escrow.unpause();
    }

    // ------------------------------------------------------------ owed payments and rescue

    function test_blockedRecipientIsOwedAndCanWithdrawLater() public {
        uint256 id = createAndStart(buyer, 1, 2);
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(admin);
        usdg.setBlocked(buyer, true);
        vm.prank(buyer);
        escrow.stop(id); // refund cannot be delivered
        Order memory o = escrow.getOrder(id);
        assertEq(escrow.owedOf(buyer), o.refunded);
        assertEq(escrow.totalOwed(), o.refunded);
        vm.prank(buyer);
        vm.expectRevert();
        escrow.withdrawOwed();
        vm.prank(admin);
        usdg.setBlocked(buyer, false);
        uint256 bal = usdg.balanceOf(buyer);
        vm.prank(buyer);
        escrow.withdrawOwed();
        assertEq(usdg.balanceOf(buyer), bal + o.refunded);
        assertEq(escrow.totalOwed(), 0);
        vm.prank(buyer);
        vm.expectRevert(NothingOwed.selector);
        escrow.withdrawOwed();
    }

    function test_rescue_onlyExcessAboveLiabilities() public {
        createDirect(buyer, 2, 2);
        vm.prank(admin);
        usdg.mint(address(escrow), 7e6); // unsolicited transfer
        vm.prank(other);
        vm.expectRevert();
        escrow.rescueExcess(address(usdg), 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(RescueExceedsExcess.selector, uint256(7e6 + 1), uint256(7e6)));
        escrow.rescueExcess(address(usdg), 7e6 + 1);
        vm.prank(admin);
        escrow.rescueExcess(address(usdg), 7e6);
        assertEq(usdg.balanceOf(treasury), 7e6);
        assertEq(usdg.balanceOf(address(escrow)), escrow.outstandingLiabilities());
        // Other tokens can be rescued fully.
        vm.prank(admin);
        ant.mint(address(escrow), 1e18);
        vm.prank(admin);
        escrow.rescueExcess(address(ant), 1e18);
        assertEq(ant.balanceOf(treasury), 1e18);
    }

    function test_unsolicitedTransferNotCreditedToOrders() public {
        uint256 id = createAndStart(buyer, 1, 1);
        vm.prank(admin);
        usdg.mint(address(escrow), 123e6);
        vm.warp(block.timestamp + 10);
        vm.prank(buyer);
        escrow.stop(id);
        Order memory o = escrow.getOrder(id);
        assertEq(uint256(o.billed) + o.refunded, o.amount);
        assertEq(usdg.balanceOf(address(escrow)) - escrow.outstandingLiabilities(), 123e6);
    }

    // ------------------------------------------------------------ admin params

    function test_setParams_validation() public {
        Params memory p = defaultParams();
        vm.prank(other);
        vm.expectRevert();
        escrow.setParams(p);
        vm.startPrank(admin);
        p.feeBps = 2_001;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.billingUnitSeconds = 30;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.minBillUnits = 0;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.minBillUnits = 61;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.startTimeout = 59;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.startTimeout = 1 days + 1;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.disputeWindow = 31 days;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.releaseDelay = 1 days + 1;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.maxHours = 0;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.maxHours = 24 * 90 + 1;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.maxOrderAmount = 0;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.maxDailyPerBuyer = p.maxOrderAmount - 1;
        vm.expectRevert(InvalidParams.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.treasury = address(0);
        vm.expectRevert(ZeroAddress.selector);
        escrow.setParams(p);
        p = defaultParams();
        p.billingUnitSeconds = 3600;
        escrow.setParams(p);
        vm.stopPrank();
        assertEq(escrow.params().billingUnitSeconds, 3600);
    }

    function test_hourlyBillingSnapshotAppliesToNewOrdersOnly() public {
        uint256 minuteOrder = createAndStart(buyer, 1, 3);
        Params memory p = defaultParams();
        p.billingUnitSeconds = 3600;
        vm.prank(admin);
        escrow.setParams(p);
        uint256 hourOrder = createAndStart(buyer, 1, 3);
        vm.warp(block.timestamp + 61 minutes);
        vm.prank(buyer);
        escrow.stop(minuteOrder);
        vm.prank(buyer);
        escrow.stop(hourOrder);
        assertEq(escrow.getOrder(minuteOrder).billed, amountOf(1, 3) * 61 / 180);
        assertEq(escrow.getOrder(hourOrder).billed, amountOf(1, 3) * 2 / 3);
    }

    function test_setRegistry() public {
        vm.prank(other);
        vm.expectRevert();
        escrow.setRegistry(other);
        vm.prank(admin);
        vm.expectRevert(ZeroAddress.selector);
        escrow.setRegistry(address(0));
        vm.prank(admin);
        escrow.setRegistry(other);
        assertEq(escrow.registry(), other);
    }

    function test_views() public {
        uint256 id = createDirect(buyer, 1, 2);
        assertEq(escrow.accruedOf(id), 0);
        assertEq(escrow.accruedOf(999), 0);
        vm.prank(provisioner);
        escrow.confirmStart(id);
        vm.warp(block.timestamp + 30 minutes + 30);
        assertEq(escrow.accruedOf(id), amountOf(1, 2) * 30 / 120);
        vm.prank(buyer);
        escrow.openDispute(id);
        assertEq(escrow.accruedOf(id), amountOf(1, 2) * 30 / 120);
        uint256 id2 = createAndStart(buyer, 1, 2);
        vm.prank(buyer);
        escrow.stop(id2);
        assertEq(escrow.accruedOf(id2), escrow.getOrder(id2).billed);
        assertEq(escrow.quoteAmount(SKU_ID, 2, 3, PRICE), amountOf(2, 3));
        assertTrue(escrow.DOMAIN_SEPARATOR() != bytes32(0));
    }

    // ------------------------------------------------------------ helpers

    function _roles() internal view returns (GpuEscrow.InitRoles memory) {
        return GpuEscrow.InitRoles({
            admin: admin,
            pauser: pauser,
            unpauser: unpauser,
            provisioner: provisioner,
            permitSigner: permitSigner,
            disputeResolver: resolver
        });
    }

    /// @dev Returns a permit whose field `f` differs from the call made by `_expectMismatch`.
    function _mutate(uint8 f) internal returns (OrderPermit memory p) {
        p = permitFor(buyer, 1, 1, 0, address(0));
        if (f == 1) p.skuId = keccak256("other sku");
        if (f == 2) p.units = 2;
        if (f == 3) p.durationSeconds = 7200;
        if (f == 4) p.maxPrice = PRICE + 1;
        if (f == 5) p.paymentPath = 1;
        if (f == 6) p.tokenIn = address(ant);
    }

    function _expectMismatch(OrderPermit memory p, address caller) internal {
        bytes memory sig = sign(p);
        vm.prank(caller);
        vm.expectRevert(PermitMismatch.selector);
        escrow.createOrder(SKU_ID, 1, 1, PRICE, p, sig);
        assertFalse(escrow.isNonceUsed(p.nonce));
    }

    /// @dev Liveness property: a dispute freezes the unreleased balance until
    /// the DISPUTE_RESOLVER acts; there is no on-chain timeout. Neither party nor anyone else can release.
    function test_dispute_withoutResolverStaysFrozenIndefinitely() public {
        uint256 id = createAndStart(buyer, 1, 1);
        vm.warp(block.timestamp + 30 minutes);
        vm.prank(buyer);
        escrow.openDispute(id);
        vm.warp(block.timestamp + 365 days);
        assertEq(escrow.releasableOf(id), 0, "nothing releasable after a year");
        escrow.release(id);
        assertEq(escrow.getOrder(id).released, 0, "release is a no-op");
        vm.expectRevert();
        escrow.finalize(id);
        vm.prank(buyer);
        vm.expectRevert();
        escrow.stop(id);
        vm.prank(provisioner);
        vm.expectRevert();
        escrow.stopByProvisioner(id, 1, uint64(block.timestamp));
        assertEq(escrow.outstandingLiabilities(), amountOf(1, 1), "funds remain locked as a liability");
    }
}
