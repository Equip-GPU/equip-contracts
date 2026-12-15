// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Fixture} from "../utils/Fixture.sol";
import {PayRouter} from "../../src/PayRouter.sol";
import {MockSwapRouter} from "../../src/mocks/MockSwapRouter.sol";

/// @notice Property-based tests for accrual, settlement, rounding and swap accounting.
contract EscrowFuzzTest is Fixture {
    function _bounds(uint256 units, uint256 hours_) internal pure returns (uint16 u, uint32 h) {
        u = uint16(bound(units, 1, 8));
        h = uint32(bound(hours_, 1, 50)); // 8 x 50 x 2.5 = 1,000 cap
    }

    /// INV-E9: accrual is monotonic, bounded by amount, exact at full duration and zero at start.
    function testFuzz_accrualMonotonicAndExactAtEnd(uint256 units, uint256 hours_, uint256 t1, uint256 t2) public {
        (uint16 u, uint32 h) = _bounds(units, hours_);
        uint256 id = createAndStart(buyer, u, h);
        uint256 amount = amountOf(u, h);
        uint256 start = block.timestamp;
        assertEq(escrow.accruedOf(id), 0);
        t1 = bound(t1, 0, uint256(h) * 3600 + 10 days);
        t2 = bound(t2, t1, uint256(h) * 3600 + 10 days);
        vm.warp(start + t1);
        uint256 a1 = escrow.accruedOf(id);
        vm.warp(start + t2);
        uint256 a2 = escrow.accruedOf(id);
        assertLe(a1, a2);
        assertLe(a2, amount);
        vm.warp(start + uint256(h) * 3600);
        assertEq(escrow.accruedOf(id), amount);
    }

    /// Conservation and fee rounding for a buyer stop at any time, after arbitrary releases.
    function testFuzz_userStopConservation(uint256 units, uint256 hours_, uint256 releaseAt, uint256 stopAt) public {
        (uint16 u, uint32 h) = _bounds(units, hours_);
        uint256 id = createAndStart(buyer, u, h);
        uint256 start = block.timestamp;
        uint256 duration = uint256(h) * 3600;
        stopAt = bound(stopAt, 0, duration - 1);
        releaseAt = bound(releaseAt, 0, stopAt);
        vm.warp(start + releaseAt);
        escrow.release(id);
        vm.warp(start + stopAt);
        uint256 buyerBefore = usdg.balanceOf(buyer);
        vm.prank(buyer);
        escrow.stop(id);
        Order memory o = escrow.getOrder(id);
        assertEq(uint256(o.billed) + o.refunded, o.amount);
        assertEq(usdg.balanceOf(buyer) - buyerBefore, o.refunded);
        assertGe(o.billed, o.released);
        // User stop bills at least one minute and at most the elapsed time rounded up to a minute.
        uint256 minutesBilled = (stopAt + 59) / 60;
        if (minutesBilled == 0) minutesBilled = 1;
        if (minutesBilled * 60 > duration) minutesBilled = duration / 60;
        assertEq(o.billed, o.amount * minutesBilled * 60 / duration);
        vm.warp(block.timestamp + 1 days);
        escrow.finalize(id);
        o = escrow.getOrder(id);
        assertEq(o.released, o.billed);
        assertEq(uint256(o.released) + o.refunded, o.amount);
        assertEq(usdg.balanceOf(treasury), uint256(o.released) * 800 / 10_000);
        assertEq(usdg.balanceOf(payout) + usdg.balanceOf(treasury), o.released);
        assertEq(usdg.balanceOf(address(escrow)), 0);
        assertEq(escrow.outstandingLiabilities(), 0);
    }

    /// Provider stop: bounded effectiveEnd, floor billing, never below released.
    function testFuzz_providerStop(uint256 units, uint256 hours_, uint256 nowOffset, uint256 endOffset, uint256 releaseAt)
        public
    {
        (uint16 u, uint32 h) = _bounds(units, hours_);
        uint256 id = createAndStart(buyer, u, h);
        uint256 start = block.timestamp;
        uint256 duration = uint256(h) * 3600;
        nowOffset = bound(nowOffset, 0, duration + 2 days);
        releaseAt = bound(releaseAt, 0, nowOffset);
        vm.warp(start + releaseAt);
        escrow.release(id);
        vm.warp(start + nowOffset);
        uint256 upper = nowOffset < duration ? nowOffset : duration;
        endOffset = bound(endOffset, 0, upper);
        uint256 released = escrow.getOrder(id).released;
        vm.prank(provisioner);
        escrow.stopByProvisioner(id, 1, uint64(start + endOffset));
        Order memory o = escrow.getOrder(id);
        uint256 floorBilled = o.amount * (endOffset - endOffset % 60) / duration;
        assertEq(o.billed, floorBilled > released ? floorBilled : released);
        assertEq(uint256(o.billed) + o.refunded, o.amount);
    }

    /// Repeated releases at random intervals never drift from cumulative fee rounding.
    function testFuzz_releaseSequenceFeesCumulative(uint256 units, uint256 hours_, uint256 seed) public {
        (uint16 u, uint32 h) = _bounds(units, hours_);
        uint256 id = createAndStart(buyer, u, h);
        for (uint256 i; i < 25; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(block.timestamp + bound(seed, 1, 2 hours));
            escrow.release(id);
            Order memory o = escrow.getOrder(id);
            assertEq(usdg.balanceOf(treasury), uint256(o.released) * 800 / 10_000);
            assertLe(o.released, escrow.accruedOf(id));
        }
    }

    /// Dispute resolution is bounded by the unreleased balance and conserves funds.
    function testFuzz_disputeResolution(uint256 units, uint256 hours_, uint256 at, uint256 refundFrac) public {
        (uint16 u, uint32 h) = _bounds(units, hours_);
        uint256 id = createAndStart(buyer, u, h);
        at = bound(at, 0, uint256(h) * 3600 - 1);
        vm.warp(block.timestamp + at);
        escrow.release(id);
        vm.prank(buyer);
        escrow.openDispute(id);
        Order memory o = escrow.getOrder(id);
        uint256 unreleased = o.amount - o.released - o.refunded;
        uint256 refund = bound(refundFrac, 0, unreleased);
        vm.prank(resolver);
        escrow.resolveDispute(id, uint128(refund));
        o = escrow.getOrder(id);
        assertEq(uint256(o.released) + o.refunded, o.amount);
        assertEq(usdg.balanceOf(treasury), uint256(o.released) * 800 / 10_000);
        assertEq(usdg.balanceOf(address(escrow)), 0);
    }

    /// PayRouter: per-transaction deltas, exact refunds and zero allowances for any rate and fill.
    function testFuzz_payRouterAccounting(uint256 rate, uint256 maxIn, uint16 fillBps, uint256 donation) public {
        uint256 amount = amountOf(2, 4);
        rate = bound(rate, 1e6, 10_000e6);
        maxIn = bound(maxIn, 1e15, 100e18);
        fillBps = uint16(bound(fillBps, 1, 10_000));
        donation = bound(donation, 0, 1_000e6);
        vm.startPrank(admin);
        venue.setRate(address(ant), address(usdg), rate);
        venue.setMode(MockSwapRouter.Mode.PartialFill);
        venue.setPartialFillBps(fillBps);
        ant.mint(buyer, 100e18);
        usdg.mint(address(router), donation);
        vm.stopPrank();
        uint256 used = maxIn * fillBps / 10_000;
        uint256 out = used * rate / 1e18;
        PayRouter.PayParams memory p = PayRouter.PayParams({
            tokenIn: address(ant),
            maxAmountIn: maxIn,
            skuId: SKU_ID,
            units: 2,
            hours_: 4,
            maxPricePerUnitHour: PRICE,
            swapTarget: address(venue),
            swapData: abi.encodeCall(MockSwapRouter.swap, (address(ant), address(usdg), maxIn, 0, address(router), uint64(block.timestamp))),
            minUsdgOut: 0,
            deadline: uint64(block.timestamp)
        });
        OrderPermit memory permit = permitFor(buyer, 2, 4, 1, address(ant));
        bytes memory sig = sign(permit);
        uint256 antBefore = ant.balanceOf(buyer);
        uint256 usdgBefore = usdg.balanceOf(buyer);
        vm.startPrank(buyer);
        ant.approve(address(router), maxIn);
        if (out < amount) {
            vm.expectRevert(abi.encodeWithSelector(PayRouter.InsufficientOutput.selector, out, amount));
            router.payWithToken(p, permit, sig);
            vm.stopPrank();
            assertEq(ant.balanceOf(buyer), antBefore);
            return;
        }
        router.payWithToken(p, permit, sig);
        vm.stopPrank();
        assertEq(ant.balanceOf(buyer), antBefore - used);
        assertEq(usdg.balanceOf(buyer), usdgBefore + out - amount);
        assertEq(usdg.balanceOf(address(router)), donation);
        assertEq(ant.balanceOf(address(router)), 0);
        assertEq(ant.allowance(address(router), address(venue)), 0);
        assertEq(usdg.allowance(address(router), address(escrow)), 0);
    }
}
