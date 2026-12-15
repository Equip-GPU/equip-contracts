// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Fixture} from "../utils/Fixture.sol";
import {PayRouter} from "../../src/PayRouter.sol";
import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {MockSwapRouter} from "../../src/mocks/MockSwapRouter.sol";
import {
    FeeOnTransferToken,
    FeeOnTransferUsd,
    ReentrantToken,
    MaliciousSwapTarget,
    RefundingSwapTarget,
    SlashableToken,
    SlashingSwapTarget,
    StickyApprovalToken,
    LyingTransferToken,
    PartialPullSwapTarget,
    NonPullingEscrow
} from "../utils/Adversarial.sol";

contract PayRouterV2Mock is PayRouter {
    function version2() external pure returns (uint256) {
        return 2;
    }
}

contract PayRouterTest is Fixture {
    uint16 internal constant UNITS = 2;
    uint32 internal constant HOURS = 4;

    function _params(uint256 maxIn, uint256 minOut) internal view returns (PayRouter.PayParams memory p) {
        uint256 amount = amountOf(UNITS, HOURS);
        p = PayRouter.PayParams({
            tokenIn: address(ant),
            maxAmountIn: maxIn,
            skuId: SKU_ID,
            units: UNITS,
            hours_: HOURS,
            maxPricePerUnitHour: PRICE,
            swapTarget: address(venue),
            swapData: abi.encodeCall(
                MockSwapRouter.swap, (address(ant), address(usdg), maxIn, amount, address(router), uint64(block.timestamp + 300))
            ),
            minUsdgOut: minOut,
            deadline: uint64(block.timestamp + 300)
        });
    }

    function _pay(PayRouter.PayParams memory p) internal returns (uint256 id) {
        OrderPermit memory permit = permitFor(buyer, UNITS, HOURS, 1, address(ant));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        ant.approve(address(router), p.maxAmountIn);
        id = router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function _expectPayRevert(PayRouter.PayParams memory p, bytes memory err) internal {
        OrderPermit memory permit = permitFor(buyer, UNITS, HOURS, 1, address(ant));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        ant.approve(address(router), p.maxAmountIn);
        if (err.length == 0) vm.expectRevert();
        else vm.expectRevert(err);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
        assertFalse(escrow.isNonceUsed(permit.nonce));
    }

    function test_initialize() public view {
        assertEq(router.escrow(), address(escrow));
        assertEq(router.usdg(), address(usdg));
        assertTrue(router.isTokenAllowed(address(ant)));
        assertEq(router.swapTarget(address(venue)).spender, address(venue));
        assertEq(router.INTERFACE_VERSION(), "candidate-v1");
    }

    function test_initialize_onlyOnceAndImplementationLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        router.initialize(address(escrow), PayRouter.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser}));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        routerImpl.initialize(address(escrow), PayRouter.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser}));
        PayRouter impl = new PayRouter();
        vm.expectRevert(PayRouter.ZeroAddress.selector);
        new ERC1967Proxy(
            address(impl), abi.encodeCall(PayRouter.initialize, (address(0), PayRouter.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser})))
        );
    }

    function test_pay_happyPathRefundsExcessUsdg() public {
        uint256 amount = amountOf(UNITS, HOURS); // 20 mUSDG
        uint256 maxIn = 0.2e18; // 30 mUSDG at 150 per token
        uint256 antBefore = ant.balanceOf(buyer);
        uint256 usdgBefore = usdg.balanceOf(buyer);
        uint256 id = _pay(_params(maxIn, amount));
        Order memory o = escrow.getOrder(id);
        assertEq(o.buyer, buyer);
        assertEq(uint8(o.source), uint8(Source.Router));
        assertEq(o.amount, amount);
        assertEq(ant.balanceOf(buyer), antBefore - maxIn);
        assertEq(usdg.balanceOf(buyer), usdgBefore + 30e6 - amount);
        assertEq(usdg.balanceOf(address(router)), 0);
        assertEq(ant.balanceOf(address(router)), 0);
        assertEq(ant.allowance(address(router), address(venue)), 0);
        assertEq(usdg.allowance(address(router), address(escrow)), 0);
    }

    function test_pay_partialFillRefundsUnusedInput() public {
        vm.prank(admin);
        venue.setMode(MockSwapRouter.Mode.PartialFill); // uses 50%
        uint256 maxIn = 0.4e18; // 50% = 0.2 tokens = 30 mUSDG
        uint256 antBefore = ant.balanceOf(buyer);
        _pay(_params(maxIn, 0));
        assertEq(ant.balanceOf(buyer), antBefore - 0.2e18);
        assertEq(ant.balanceOf(address(router)), 0);
    }

    function test_pay_preservesPreexistingRouterBalances() public {
        vm.startPrank(admin);
        ant.mint(address(router), 5e18);
        usdg.mint(address(router), 77e6);
        vm.stopPrank();
        uint256 usdgBefore = usdg.balanceOf(buyer);
        _pay(_params(0.2e18, 0));
        assertEq(ant.balanceOf(address(router)), 5e18);
        assertEq(usdg.balanceOf(address(router)), 77e6);
        assertEq(usdg.balanceOf(buyer), usdgBefore + 10e6);
    }

    function test_pay_insufficientOutputReverts() public {
        uint256 amount = amountOf(UNITS, HOURS);
        // 0.1 token = 15 mUSDG < 20 required
        PayRouter.PayParams memory p = _params(0.1e18, 0);
        p.swapData = abi.encodeCall(MockSwapRouter.swap, (address(ant), address(usdg), 0.1e18, 0, address(router), p.deadline));
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.InsufficientOutput.selector, uint256(15e6), amount));
        // minUsdgOut above output also reverts
        p = _params(0.2e18, 31e6);
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.InsufficientOutput.selector, uint256(30e6), uint256(31e6)));
    }

    function test_pay_shortOutputAndWrongRecipientRevertAtomically() public {
        uint256 antBefore = ant.balanceOf(buyer);
        vm.prank(admin);
        venue.setMode(MockSwapRouter.Mode.ShortOutput);
        _expectPayRevert(_params(0.2e18, 0), "");
        vm.prank(admin);
        venue.setMode(MockSwapRouter.Mode.WrongRecipient);
        _expectPayRevert(_params(0.2e18, 0), "");
        assertEq(ant.balanceOf(buyer), antBefore);
        assertEq(escrow.orderCount(), 0);
    }

    function test_pay_swapRevertBubbles() public {
        vm.prank(admin);
        venue.setMode(MockSwapRouter.Mode.Revert);
        _expectPayRevert(_params(0.2e18, 0), abi.encodeWithSelector(MockSwapRouter.ForcedRevert.selector));
    }

    function test_pay_cannotPullMoreThanApproved() public {
        vm.prank(admin);
        venue.setMode(MockSwapRouter.Mode.PullExtra);
        _expectPayRevert(_params(0.2e18, 0), "");
    }

    function test_pay_expiredQuoteRejected() public {
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        vm.warp(p.deadline + 1);
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.DeadlinePassed.selector, p.deadline));
    }

    function test_pay_venueDeadlineRejected() public {
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.swapData = abi.encodeCall(MockSwapRouter.swap, (address(ant), address(usdg), 0.2e18, 0, address(router), uint64(block.timestamp - 1)));
        _expectPayRevert(p, abi.encodeWithSelector(MockSwapRouter.Expired.selector, uint64(block.timestamp - 1)));
    }

    function test_pay_tokenTargetSelectorAllowlists() public {
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.tokenIn = address(usdg);
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.TokenNotAllowed.selector, address(usdg)));

        p = _params(0.2e18, 0);
        p.swapTarget = address(0xdead);
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.SwapTargetNotAllowed.selector, address(0xdead)));

        p = _params(0.2e18, 0);
        p.swapData = abi.encodeCall(MockSwapRouter.setMode, (MockSwapRouter.Mode.Normal));
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.SelectorNotAllowed.selector, MockSwapRouter.setMode.selector));

        p = _params(0.2e18, 0);
        p.swapData = hex"01";
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.SelectorNotAllowed.selector, bytes4(0)));

        vm.prank(pauser);
        router.disableToken(address(ant));
        _expectPayRevert(_params(0.2e18, 0), abi.encodeWithSelector(PayRouter.TokenNotAllowed.selector, address(ant)));
    }

    function test_pay_disabledTarget() public {
        vm.prank(pauser);
        router.disableSwapTarget(address(venue));
        _expectPayRevert(_params(0.2e18, 0), abi.encodeWithSelector(PayRouter.SwapTargetNotAllowed.selector, address(venue)));
        vm.prank(other);
        vm.expectRevert();
        router.disableSwapTarget(address(venue));
    }

    function test_pay_permitMustMatchRouterPath() public {
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        // Direct-path permit used through the router.
        OrderPermit memory permit = permitFor(buyer, UNITS, HOURS, 0, address(0));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        ant.approve(address(router), p.maxAmountIn);
        vm.expectRevert(PermitMismatch.selector);
        router.payWithToken(p, permit, sig);
        // Router permit bound to another token.
        permit = permitFor(buyer, UNITS, HOURS, 1, address(usdg));
        sig = sign(permit);
        vm.expectRevert(PermitMismatch.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
        // Permit issued to the buyer cannot be used by another caller.
        permit = permitFor(buyer, UNITS, HOURS, 1, address(ant));
        sig = sign(permit);
        vm.prank(admin);
        ant.mint(other, 1e18);
        vm.startPrank(other);
        ant.approve(address(router), p.maxAmountIn);
        vm.expectRevert(PermitMismatch.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_pay_rejectsFeeOnTransferToken() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.mint(buyer, 1e18);
        vm.prank(admin);
        router.setAllowedToken(address(fot), true);
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.tokenIn = address(fot);
        OrderPermit memory permit = permitFor(buyer, UNITS, HOURS, 1, address(fot));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        fot.approve(address(router), p.maxAmountIn);
        vm.expectRevert(abi.encodeWithSelector(PayRouter.InputMismatch.selector, uint256(0.2e18), uint256(0.198e18)));
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_pay_reentrancyBlocked() public {
        ReentrantToken re = new ReentrantToken();
        re.mint(buyer, 1e18);
        vm.prank(admin);
        router.setAllowedToken(address(re), true);
        re.arm(router);
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.tokenIn = address(re);
        OrderPermit memory permit = permitFor(buyer, UNITS, HOURS, 1, address(re));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        re.approve(address(router), p.maxAmountIn);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_pay_maliciousTargetCannotDrainBuyerOrRouter() public {
        MaliciousSwapTarget bad = new MaliciousSwapTarget();
        vm.prank(admin);
        router.setSwapTarget(address(bad), address(bad), MaliciousSwapTarget.steal.selector);
        vm.prank(buyer);
        ant.approve(address(router), type(uint256).max); // even an excessive buyer approval
        vm.prank(buyer);
        ant.approve(address(bad), 0);
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.swapTarget = address(bad);
        // Try to pull the buyer's tokens through the target: buyer never approved the target.
        p.swapData = abi.encodeCall(MaliciousSwapTarget.steal, (address(ant), buyer, 1e18));
        _expectPayRevert(p, "");
        // Try to pull more than the exact router allowance.
        p.swapData = abi.encodeCall(MaliciousSwapTarget.steal, (address(ant), address(router), 0.2e18 + 1));
        _expectPayRevert(p, "");
        // Pulling exactly the input but returning no USDG fails the output check.
        p.swapData = abi.encodeCall(MaliciousSwapTarget.steal, (address(ant), address(router), 0.2e18));
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.InsufficientOutput.selector, uint256(0), amountOf(UNITS, HOURS)));
    }

    function test_pay_inputReturnedAboveMaxReverts() public {
        RefundingSwapTarget rt = new RefundingSwapTarget();
        vm.prank(admin);
        ant.mint(address(rt), 1e18);
        vm.prank(admin);
        router.setSwapTarget(address(rt), address(rt), RefundingSwapTarget.swap.selector);
        PayRouter.PayParams memory p = _params(0.2e18, 0);
        p.swapTarget = address(rt);
        p.swapData = abi.encodeCall(RefundingSwapTarget.swap, (address(ant), address(router), 1));
        _expectPayRevert(p, abi.encodeWithSelector(PayRouter.ExcessInputSpent.selector, uint256(0.2e18 + 1), uint256(0.2e18)));
    }

    function test_pay_pausedRouterOrEscrowBlocks() public {
        vm.prank(pauser);
        router.pause();
        _expectPayRevert(_params(0.2e18, 0), abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
        vm.prank(pauser);
        vm.expectRevert();
        router.unpause();
        vm.prank(unpauser);
        router.unpause();
        vm.prank(pauser);
        escrow.pause();
        _expectPayRevert(_params(0.2e18, 0), abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));
    }

    function test_pay_routerWithoutPaymentSourceRoleFails() public {
        bytes32 role = escrow.PAYMENT_SOURCE_ROLE();
        vm.prank(admin);
        escrow.revokeRole(role, address(router));
        _expectPayRevert(_params(0.2e18, 0), "");
    }

    function test_admin_allowlistValidation() public {
        vm.startPrank(admin);
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setAllowedToken(address(usdg), true);
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setAllowedToken(address(escrow), true);
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setAllowedToken(address(0), true);
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setAllowedToken(address(venue), true);
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(usdg), address(venue), bytes4(0x12345678));
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(escrow), address(venue), bytes4(0x12345678));
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(router), address(venue), bytes4(0x12345678));
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(venue), address(escrow), bytes4(0x12345678));
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(ant), address(venue), bytes4(0x12345678));
        vm.expectRevert(PayRouter.InvalidSwapTarget.selector);
        router.setSwapTarget(address(venue), address(ant), bytes4(0x12345678));
        vm.expectRevert(PayRouter.ZeroAddress.selector);
        router.setSwapTarget(address(venue), address(venue), bytes4(0));
        router.setAllowedToken(address(ant), false);
        vm.stopPrank();
        assertFalse(router.isTokenAllowed(address(ant)));
        vm.prank(other);
        vm.expectRevert();
        router.setAllowedToken(address(ant), true);
        vm.prank(other);
        vm.expectRevert();
        router.setSwapTarget(address(venue), address(venue), bytes4(0x12345678));
        vm.prank(other);
        vm.expectRevert();
        router.disableToken(address(ant));
    }

    function test_rescue_onlyAdminToTreasury() public {
        vm.prank(admin);
        ant.mint(address(router), 3e18);
        vm.prank(other);
        vm.expectRevert();
        router.rescue(address(ant), 3e18);
        vm.prank(admin);
        router.rescue(address(ant), 3e18);
        assertEq(ant.balanceOf(treasury), 3e18);
    }

    function test_upgrade_onlyAdmin() public {
        PayRouterV2Mock v2 = new PayRouterV2Mock();
        vm.prank(other);
        vm.expectRevert();
        router.upgradeToAndCall(address(v2), "");
        vm.prank(admin);
        router.upgradeToAndCall(address(v2), "");
        assertEq(PayRouterV2Mock(address(router)).version2(), 2);
        assertTrue(router.isTokenAllowed(address(ant)));
    }
}

/// @notice Defensive checks that only trigger with non-standard tokens or a broken escrow.
contract PayRouterDefensiveTest is Fixture {
    function _p(address tokenIn, address target, bytes memory data, uint256 maxIn) internal view returns (PayRouter.PayParams memory) {
        return PayRouter.PayParams({
            tokenIn: tokenIn,
            maxAmountIn: maxIn,
            skuId: SKU_ID,
            units: 1,
            hours_: 1,
            maxPricePerUnitHour: PRICE,
            swapTarget: target,
            swapData: data,
            minUsdgOut: 0,
            deadline: uint64(block.timestamp)
        });
    }

    function test_balanceDecreaseDuringSwapReverts() public {
        SlashableToken t = new SlashableToken();
        SlashingSwapTarget target = new SlashingSwapTarget();
        t.mint(buyer, 10e18);
        t.mint(address(router), 5e18); // pre-existing balance the target shrinks below its start
        vm.startPrank(admin);
        router.setAllowedToken(address(t), true);
        router.setSwapTarget(address(target), address(target), SlashingSwapTarget.swap.selector);
        vm.stopPrank();
        PayRouter.PayParams memory p = _p(address(t), address(target), abi.encodeCall(SlashingSwapTarget.swap, (address(t), address(router), 2e18)), 1e18);
        OrderPermit memory permit = permitFor(buyer, 1, 1, 1, address(t));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        t.approve(address(router), 1e18);
        vm.expectRevert(PayRouter.BalanceInvariant.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_stickyInputAllowanceReverts() public {
        StickyApprovalToken t = new StickyApprovalToken();
        PartialPullSwapTarget target = new PartialPullSwapTarget();
        t.mint(buyer, 10e18);
        vm.startPrank(admin);
        usdg.mint(address(target), 100e6);
        router.setAllowedToken(address(t), true);
        router.setSwapTarget(address(target), address(target), PartialPullSwapTarget.swap.selector);
        vm.stopPrank();
        PayRouter.PayParams memory p = _p(
            address(t), address(target), abi.encodeCall(PartialPullSwapTarget.swap, (address(t), address(usdg), address(router), 0.5e18, PRICE)), 1e18
        );
        OrderPermit memory permit = permitFor(buyer, 1, 1, 1, address(t));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        t.approve(address(router), 1e18);
        vm.expectRevert(PayRouter.AllowanceNotCleared.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_refundThatDoesNotMoveFundsReverts() public {
        LyingTransferToken t = new LyingTransferToken();
        PartialPullSwapTarget target = new PartialPullSwapTarget();
        t.mint(buyer, 10e18);
        t.setLie(true);
        vm.startPrank(admin);
        usdg.mint(address(target), 100e6);
        router.setAllowedToken(address(t), true);
        router.setSwapTarget(address(target), address(target), PartialPullSwapTarget.swap.selector);
        vm.stopPrank();
        PayRouter.PayParams memory p = _p(
            address(t), address(target), abi.encodeCall(PartialPullSwapTarget.swap, (address(t), address(usdg), address(router), 0.5e18, PRICE)), 1e18
        );
        OrderPermit memory permit = permitFor(buyer, 1, 1, 1, address(t));
        bytes memory sig = sign(permit);
        vm.startPrank(buyer);
        t.approve(address(router), 1e18);
        vm.expectRevert(PayRouter.BalanceInvariant.selector);
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
    }

    function test_escrowThatDoesNotPullReverts() public {
        NonPullingEscrow fake = new NonPullingEscrow(address(usdg));
        PayRouter r = PayRouter(
            address(
                new ERC1967Proxy(
                    address(new PayRouter()),
                    abi.encodeCall(PayRouter.initialize, (address(fake), PayRouter.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser})))
                )
            )
        );
        vm.startPrank(admin);
        r.setAllowedToken(address(ant), true);
        r.setSwapTarget(address(venue), address(venue), MockSwapRouter.swap.selector);
        vm.stopPrank();
        PayRouter.PayParams memory p = _p(
            address(ant), address(venue), abi.encodeCall(MockSwapRouter.swap, (address(ant), address(usdg), 0.1e18, 0, address(r), uint64(block.timestamp))), 0.1e18
        );
        OrderPermit memory permit = permitFor(buyer, 1, 1, 1, address(ant));
        vm.startPrank(buyer);
        ant.approve(address(r), 0.1e18);
        vm.expectRevert(PayRouter.AllowanceNotCleared.selector);
        r.payWithToken(p, permit, "");
        vm.stopPrank();
    }
}

/// @notice Escrow deposit check against a fee-on-transfer settlement token.
contract EscrowDepositMismatchTest is Fixture {
    function test_feeOnTransferSettlementTokenRejected() public {
        FeeOnTransferUsd bad = new FeeOnTransferUsd();
        GpuEscrow e = GpuEscrow(
            address(
                new ERC1967Proxy(
                    address(new GpuEscrow()),
                    abi.encodeCall(
                        GpuEscrow.initialize,
                        (
                            address(bad),
                            address(registry),
                            defaultParams(),
                            GpuEscrow.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser, provisioner: provisioner, permitSigner: permitSigner, disputeResolver: resolver})
                        )
                    )
                )
            )
        );
        bad.mint(buyer, 100e6);
        OrderPermit memory p = permitFor(buyer, 1, 1, 0, address(0));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, e.permitDigest(p));
        vm.startPrank(buyer);
        bad.approve(address(e), PRICE);
        vm.expectRevert(abi.encodeWithSelector(DepositMismatch.selector, uint256(PRICE), uint256(PRICE - PRICE / 100)));
        e.createOrder(SKU_ID, 1, 1, PRICE, p, abi.encodePacked(r, s, v));
        vm.stopPrank();
    }
}
