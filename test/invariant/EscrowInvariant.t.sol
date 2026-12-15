// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {Fixture} from "../utils/Fixture.sol";
import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {PayRouter} from "../../src/PayRouter.sol";
import {IGpuEscrowTypes} from "../../src/interfaces/IGpuEscrow.sol";
import {MockUSDG, MockANT} from "../../src/mocks/MockTokens.sol";
import {MockSwapRouter} from "../../src/mocks/MockSwapRouter.sol";

/// @notice Drives random lifecycle actions across many orders for the invariant suite.
contract EscrowHandler is Test, IGpuEscrowTypes {
    GpuEscrow internal escrow;
    PayRouter internal router;
    MockUSDG internal usdg;
    MockANT internal ant;
    MockSwapRouter internal venue;
    bytes32 internal sku;
    uint128 internal price;
    uint256 internal signerKey;
    address internal provisioner;
    address internal resolver;
    address internal admin;
    address[3] internal buyers;

    uint256[] public ids;
    uint256 public ghostDeposited;
    uint256 public ghostDonated;
    uint256 internal nonce = 1_000_000;
    mapping(uint256 id => Status) public lastStatus;
    bool public badTransition;
    mapping(bytes32 action => uint256) public successes;

    constructor(
        GpuEscrow e,
        PayRouter r,
        MockUSDG u,
        MockANT a,
        MockSwapRouter v,
        bytes32 s,
        uint128 p,
        uint256 key,
        address prov,
        address res,
        address adm
    ) {
        escrow = e;
        router = r;
        usdg = u;
        ant = a;
        venue = v;
        sku = s;
        price = p;
        signerKey = key;
        provisioner = prov;
        resolver = res;
        admin = adm;
        for (uint256 i; i < 3; ++i) {
            buyers[i] = address(uint160(0xB0000 + i));
        }
    }

    function _permit(address who, uint16 u, uint32 h, uint8 path, address tokenIn)
        internal
        returns (OrderPermit memory pm, bytes memory sig)
    {
        pm = OrderPermit({
            buyer: who,
            skuId: sku,
            units: u,
            durationSeconds: h * 3600,
            maxPrice: price,
            reservationId: bytes32(nonce),
            nonce: nonce++,
            accessKeyCommitment: keccak256("k"),
            paymentPath: path,
            tokenIn: tokenIn,
            expiry: uint64(block.timestamp + 600)
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, escrow.permitDigest(pm));
        sig = abi.encodePacked(r, s, v);
    }

    function _pick(uint256 seed) internal view returns (uint256 id, bool ok) {
        if (ids.length == 0) return (0, false);
        return (ids[seed % ids.length], true);
    }

    /// @dev Prefers an order in `want` status, scanning from a random offset.
    function _pickStatus(uint256 seed, Status want) internal view returns (uint256 id, bool ok) {
        uint256 n = ids.length;
        if (n == 0) return (0, false);
        for (uint256 i; i < n; ++i) {
            uint256 cand = ids[(seed + i) % n];
            if (escrow.getOrder(cand).status == want) return (cand, true);
        }
        return (ids[seed % n], true);
    }

    function _track(uint256 id) internal {
        Status s = escrow.getOrder(id).status;
        Status prev = lastStatus[id];
        if (s != prev && !_allowed(prev, s)) badTransition = true;
        lastStatus[id] = s;
    }

    /// SM-ESCROW transitions.
    function _allowed(Status a, Status b) internal pure returns (bool) {
        if (a == Status.None) return b == Status.Pending;
        if (a == Status.Pending) return b == Status.Active || b == Status.Cancelled;
        if (a == Status.Active) return b == Status.Stopped || b == Status.Completed || b == Status.Disputed;
        if (a == Status.Stopped || a == Status.Completed) return b == Status.Disputed;
        if (a == Status.Disputed) return b == Status.Resolved;
        return false;
    }

    function create(uint256 who, uint256 units, uint256 hours_) external {
        address b = buyers[who % 3];
        uint16 u = uint16(bound(units, 1, 4));
        uint32 h = uint32(bound(hours_, 1, 24));
        (OrderPermit memory pm, bytes memory sig) = _permit(b, u, h, 0, address(0));
        uint256 amount = uint256(price) * u * h;
        vm.prank(admin);
        usdg.mint(b, amount);
        vm.startPrank(b);
        usdg.approve(address(escrow), amount);
        try escrow.createOrder(sku, u, h, price, pm, sig) returns (uint256 id) {
            ids.push(id);
            ghostDeposited += amount;
            successes[keccak256(bytes("create"))]++;
            _track(id);
        } catch {}
        vm.stopPrank();
    }

    function payWithToken(uint256 who, uint256 units, uint256 hours_, uint256 extraBps) external {
        address b = buyers[who % 3];
        uint16 u = uint16(bound(units, 1, 4));
        uint32 h = uint32(bound(hours_, 1, 24));
        uint256 amount = uint256(price) * u * h;
        uint256 maxIn = (amount * 1e18 / 150e6) * (10_000 + bound(extraBps, 1, 5_000)) / 10_000;
        (OrderPermit memory pm, bytes memory sig) = _permit(b, u, h, 1, address(ant));
        vm.prank(admin);
        ant.mint(b, maxIn);
        PayRouter.PayParams memory p = PayRouter.PayParams({
            tokenIn: address(ant),
            maxAmountIn: maxIn,
            skuId: sku,
            units: u,
            hours_: h,
            maxPricePerUnitHour: price,
            swapTarget: address(venue),
            swapData: abi.encodeCall(MockSwapRouter.swap, (address(ant), address(usdg), maxIn, amount, address(router), uint64(block.timestamp))),
            minUsdgOut: amount,
            deadline: uint64(block.timestamp)
        });
        vm.startPrank(b);
        ant.approve(address(router), maxIn);
        try router.payWithToken(p, pm, sig) returns (uint256 id) {
            ids.push(id);
            ghostDeposited += amount;
            successes[keccak256(bytes("payWithToken"))]++;
            _track(id);
        } catch {}
        vm.stopPrank();
    }

    function start(uint256 seed) external {
        (uint256 id, bool ok) = _pickStatus(seed, Status.Pending);
        if (!ok) return;
        vm.prank(provisioner);
        try escrow.confirmStart(id) {
            successes[keccak256(bytes("confirmStart"))]++;
        } catch {}
        _track(id);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 90 minutes));
    }

    function release(uint256 seed) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok) return;
        try escrow.release(id) {
            successes[keccak256(bytes("release"))]++;
        } catch {}
        _track(id);
    }

    function stop(uint256 seed) external {
        (uint256 id, bool ok) = _pickStatus(seed, Status.Active);
        if (!ok) return;
        vm.prank(escrow.getOrder(id).buyer);
        try escrow.stop(id) {
            successes[keccak256(bytes("stop"))]++;
        } catch {}
        _track(id);
    }

    function providerStop(uint256 seed, uint256 frac) external {
        (uint256 id, bool ok) = _pickStatus(seed, Status.Active);
        if (!ok) return;
        Order memory o = escrow.getOrder(id);
        if (o.status != Status.Active) return;
        uint256 end = uint256(o.startedAt) + uint256(o.hours_) * 3600;
        uint256 upper = block.timestamp < end ? block.timestamp : end;
        uint256 eff = o.startedAt + bound(frac, 0, upper - o.startedAt);
        vm.prank(provisioner);
        try escrow.stopByProvisioner(id, 1, uint64(eff)) {
            successes[keccak256(bytes("stopByProvisioner"))]++;
        } catch {}
        _track(id);
    }

    function cancel(uint256 seed, bool byProvisioner) external {
        (uint256 id, bool ok) = _pick(seed);
        if (!ok) return;
        if (byProvisioner) {
            vm.prank(provisioner);
            try escrow.cancelByProvisioner(id) {
            successes[keccak256(bytes("cancelByProvisioner"))]++;
        } catch {}
        } else {
            vm.prank(escrow.getOrder(id).buyer);
            try escrow.cancelUnstarted(id) {
            successes[keccak256(bytes("cancelUnstarted"))]++;
        } catch {}
        }
        _track(id);
    }

    function finalize(uint256 seed) external {
        (uint256 id, bool ok) = _pickStatus(seed, seed % 2 == 0 ? Status.Active : Status.Completed);
        if (!ok) return;
        try escrow.finalize(id) {
            successes[keccak256(bytes("finalize"))]++;
        } catch {}
        _track(id);
    }

    function dispute(uint256 seed) external {
        (uint256 id, bool ok) = _pickStatus(seed, seed % 2 == 0 ? Status.Active : Status.Stopped);
        if (!ok) return;
        vm.prank(escrow.getOrder(id).buyer);
        try escrow.openDispute(id) {
            successes[keccak256(bytes("openDispute"))]++;
        } catch {}
        _track(id);
    }

    function resolve(uint256 seed, uint256 frac) external {
        (uint256 id, bool ok) = _pickStatus(seed, Status.Disputed);
        if (!ok) return;
        Order memory o = escrow.getOrder(id);
        if (o.status != Status.Disputed) return;
        uint256 unreleased = o.amount - o.released - o.refunded;
        vm.prank(resolver);
        try escrow.resolveDispute(id, uint128(bound(frac, 0, unreleased))) {
            successes[keccak256(bytes("resolveDispute"))]++;
        } catch {}
        _track(id);
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 1, 1_000e6);
        vm.prank(admin);
        usdg.mint(address(escrow), amount);
        ghostDonated += amount;
    }

    function idsLength() external view returns (uint256) {
        return ids.length;
    }
}

/// @notice Setup and checks shared by the invariant suite and the handler sanity test.
abstract contract EscrowInvariantBase is Fixture {
    EscrowHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new EscrowHandler(escrow, router, usdg, ant, venue, SKU_ID, PRICE, signerKey, provisioner, resolver, admin);
        vm.startPrank(admin);
        usdg.grantRole(usdg.MINTER_ROLE(), address(handler));
        ant.grantRole(ant.MINTER_ROLE(), address(handler));
        Params memory p = defaultParams();
        p.maxDailyPerBuyer = type(uint128).max;
        escrow.setParams(p);
        vm.stopPrank();
    }

    function _sums() internal view returns (uint256 outstanding, uint256 released, uint256 refunded, uint256 fees) {
        uint256 n = handler.idsLength();
        for (uint256 i; i < n; ++i) {
            Order memory o = escrow.getOrder(handler.ids(i));
            outstanding += uint256(o.amount) - o.released - o.refunded;
            released += o.released;
            refunded += o.refunded;
            fees += uint256(o.released) * o.feeBps / 10_000;
        }
    }

    /// INV-E1 and INV-E11: liabilities are fully backed; donations are never credited to orders.
    function check_backing() internal view {
        (uint256 outstanding,,,) = _sums();
        assertEq(escrow.outstandingLiabilities(), outstanding);
        assertGe(usdg.balanceOf(address(escrow)), outstanding + escrow.totalOwed());
        assertEq(usdg.balanceOf(address(escrow)), outstanding + escrow.totalOwed() + handler.ghostDonated());
    }

    /// Global conservation: deposits == outstanding + released + refunded.
    function check_conservation() internal view {
        (uint256 outstanding, uint256 released, uint256 refunded,) = _sums();
        assertEq(handler.ghostDeposited(), outstanding + released + refunded);
    }

    /// INV-E2, INV-E4, INV-E8, INV-E9 per order.
    function check_perOrder() internal view {
        uint256 n = handler.idsLength();
        for (uint256 i; i < n; ++i) {
            uint256 id = handler.ids(i);
            Order memory o = escrow.getOrder(id);
            assertLe(uint256(o.released) + o.refunded, o.amount);
            assertLe(escrow.accruedOf(id), o.amount);
            if (o.status == Status.Cancelled || o.status == Status.Resolved) {
                assertEq(uint256(o.released) + o.refunded, o.amount);
            }
            if (o.status == Status.Stopped || o.status == Status.Completed) {
                assertEq(uint256(o.billed) + o.refunded, o.amount);
                assertLe(o.released, o.billed);
            }
            if (o.status == Status.Pending || o.status == Status.Cancelled) assertEq(o.released, 0);
        }
    }

    /// INV-E6 (cumulative form): treasury fees equal floor(released x feeBps) summed per order.
    function check_fees() internal view {
        (, uint256 released,, uint256 fees) = _sums();
        assertEq(usdg.balanceOf(treasury), fees);
        assertEq(usdg.balanceOf(payout) + usdg.balanceOf(treasury), released);
    }

    /// INV-E5: only SM-ESCROW transitions observed.
    function check_transitions() internal view {
        assertFalse(handler.badTransition());
    }

    /// INV-R1, INV-R2, INV-R3: router holds nothing and grants no allowance between calls.
    function check_router() internal view {
        assertEq(usdg.balanceOf(address(router)), 0);
        assertEq(ant.balanceOf(address(router)), 0);
        assertEq(ant.allowance(address(router), address(venue)), 0);
        assertEq(usdg.allowance(address(router), address(escrow)), 0);
    }

    /// INV-P1: one order per used nonce.
    function check_orderCount() internal view {
        assertEq(escrow.orderCount(), handler.idsLength());
    }
}

/// @notice Foundry invariant suite for ARCHITECTURE.md §9.9 (INV-E1/E2/E4/E5/E6/E8/E9/E11, R1/R2/R3, P1).
contract EscrowInvariantTest is EscrowInvariantBase {
    function setUp() public override {
        super.setUp();
        targetContract(address(handler));
    }

    function invariant_backing() public view {
        check_backing();
    }

    function invariant_conservation() public view {
        check_conservation();
    }

    function invariant_perOrder() public view {
        check_perOrder();
    }

    function invariant_fees() public view {
        check_fees();
    }

    function invariant_transitions() public view {
        check_transitions();
    }

    function invariant_router() public view {
        check_router();
    }

    function invariant_orderCount() public view {
        check_orderCount();
    }

    /// Logs how many actions succeeded, as evidence that the run exercised real transitions.
    function afterInvariant() public view {
        string[11] memory names = [
            "create", "payWithToken", "confirmStart", "release", "stop", "stopByProvisioner",
            "cancelByProvisioner", "cancelUnstarted", "finalize", "openDispute", "resolveDispute"
        ];
        for (uint256 i; i < names.length; ++i) {
            console2.log(names[i], handler.successes(keccak256(bytes(names[i]))));
        }
    }

}
