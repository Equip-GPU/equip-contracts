// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {ProviderRegistry} from "../../src/ProviderRegistry.sol";
import {IProviderRegistry} from "../../src/interfaces/IProviderRegistry.sol";
import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {IGpuEscrowTypes} from "../../src/interfaces/IGpuEscrow.sol";
import {PayRouter} from "../../src/PayRouter.sol";
import {MockUSDG, MockANT} from "../../src/mocks/MockTokens.sol";
import {MockSwapRouter} from "../../src/mocks/MockSwapRouter.sol";

/// @notice Shared deployment and permit helpers for the EQUIP contract tests.
/// @dev Business values below are isolated test fixtures, not approved policy (OQ-10/11/12/22).
abstract contract Fixture is Test, IGpuEscrowTypes {
    bytes32 internal constant PROVIDER_ID = keccak256("provider:simulated-1");
    bytes32 internal constant SKU_ID = keccak256("sku:h100-80gb");
    uint128 internal constant PRICE = 2_500_000; // 2.50 mUSDG per unit-hour (fixture)
    uint256 internal constant ANT_RATE = 150e6; // 150 mUSDG per 1 mANT (fixture)

    address internal admin = makeAddr("admin");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");
    address internal catalog = makeAddr("catalog");
    address internal provisioner = makeAddr("provisioner");
    address internal resolver = makeAddr("resolver");
    address internal treasury = makeAddr("treasury");
    address internal payout = makeAddr("payout");
    address internal buyer = makeAddr("buyer");
    address internal other = makeAddr("other");
    uint256 internal signerKey = 0xA11CE;
    address internal permitSigner;

    MockUSDG internal usdg;
    MockANT internal ant;
    ProviderRegistry internal registry;
    GpuEscrow internal escrow;
    GpuEscrow internal escrowImpl;
    PayRouter internal router;
    PayRouter internal routerImpl;
    MockSwapRouter internal venue;

    uint256 internal nextNonce = 1;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        permitSigner = vm.addr(signerKey);
        usdg = new MockUSDG(admin);
        ant = new MockANT(admin);
        registry = new ProviderRegistry(admin, catalog, pauser);

        vm.startPrank(catalog);
        registry.registerProvider(PROVIDER_ID, payout, IProviderRegistry.SupplyModel.Reseller, "ipfs://provider");
        registry.setSku(
            SKU_ID,
            IProviderRegistry.Sku({
                providerId: PROVIDER_ID,
                pricePerUnitHour: PRICE,
                maxUnitsPerOrder: 8,
                active: true,
                gpuType: "H100-80GB"
            })
        );
        vm.stopPrank();

        escrowImpl = new GpuEscrow();
        escrow = GpuEscrow(
            address(
                new ERC1967Proxy(
                    address(escrowImpl),
                    abi.encodeCall(
                        GpuEscrow.initialize,
                        (
                            address(usdg),
                            address(registry),
                            defaultParams(),
                            GpuEscrow.InitRoles({
                                admin: admin,
                                pauser: pauser,
                                unpauser: unpauser,
                                provisioner: provisioner,
                                permitSigner: permitSigner,
                                disputeResolver: resolver
                            })
                        )
                    )
                )
            )
        );

        routerImpl = new PayRouter();
        router = PayRouter(
            address(
                new ERC1967Proxy(
                    address(routerImpl),
                    abi.encodeCall(
                        PayRouter.initialize,
                        (address(escrow), PayRouter.InitRoles({admin: admin, pauser: pauser, unpauser: unpauser}))
                    )
                )
            )
        );

        venue = new MockSwapRouter(admin);
        vm.startPrank(admin);
        escrow.grantRole(escrow.PAYMENT_SOURCE_ROLE(), address(router));
        router.setAllowedToken(address(ant), true);
        router.setSwapTarget(address(venue), address(venue), MockSwapRouter.swap.selector);
        venue.setRate(address(ant), address(usdg), ANT_RATE);
        usdg.mint(address(venue), 10_000_000e6);
        usdg.mint(buyer, 100_000e6);
        ant.mint(buyer, 1_000e18);
        vm.stopPrank();
    }

    function defaultParams() internal view returns (Params memory) {
        return Params({
            treasury: treasury,
            feeBps: 800,
            startTimeout: 1800,
            disputeWindow: 1 days,
            releaseDelay: 1 hours,
            billingUnitSeconds: 60,
            minBillUnits: 1,
            maxHours: 720,
            maxOrderAmount: 1_000e6,
            maxDailyPerBuyer: 5_000e6
        });
    }

    function permitFor(address who, uint16 units, uint32 hours_, uint8 path, address tokenIn)
        internal
        returns (OrderPermit memory p)
    {
        p = OrderPermit({
            buyer: who,
            skuId: SKU_ID,
            units: units,
            durationSeconds: hours_ * 3600,
            maxPrice: PRICE,
            reservationId: keccak256(abi.encode("reservation", nextNonce)),
            nonce: nextNonce++,
            accessKeyCommitment: keccak256("ssh-ed25519 AAAA test"),
            paymentPath: path,
            tokenIn: tokenIn,
            expiry: uint64(block.timestamp + 600)
        });
    }

    function sign(OrderPermit memory p) internal view returns (bytes memory) {
        return signWith(signerKey, p);
    }

    function signWith(uint256 key, OrderPermit memory p) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, escrow.permitDigest(p));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Creates a direct USDG order for `who` and returns its id.
    function createDirect(address who, uint16 units, uint32 hours_) internal returns (uint256 id) {
        OrderPermit memory p = permitFor(who, units, hours_, 0, address(0));
        bytes memory sig = sign(p);
        vm.startPrank(who);
        usdg.approve(address(escrow), uint256(PRICE) * units * hours_);
        id = escrow.createOrder(SKU_ID, units, hours_, PRICE, p, sig);
        vm.stopPrank();
    }

    function createAndStart(address who, uint16 units, uint32 hours_) internal returns (uint256 id) {
        id = createDirect(who, units, hours_);
        vm.prank(provisioner);
        escrow.confirmStart(id);
    }

    function amountOf(uint16 units, uint32 hours_) internal pure returns (uint256) {
        return uint256(PRICE) * units * hours_;
    }

    function feeOn(uint256 total) internal pure returns (uint256) {
        return total * 800 / 10_000;
    }
}
