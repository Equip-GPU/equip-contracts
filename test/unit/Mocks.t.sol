// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {MockUSDG, MockANT} from "../../src/mocks/MockTokens.sol";
import {MockERC20} from "../../src/mocks/MockERC20.sol";
import {MockSwapRouter} from "../../src/mocks/MockSwapRouter.sol";

contract MocksTest is Test {
    address internal admin = makeAddr("admin");
    address internal user = makeAddr("user");
    MockUSDG internal usdg;
    MockANT internal ant;
    MockSwapRouter internal venue;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdg = new MockUSDG(admin);
        ant = new MockANT(admin);
        venue = new MockSwapRouter(admin);
    }

    function test_metadataClearlyLabelsTestAssets() public view {
        assertEq(usdg.decimals(), 6);
        assertEq(ant.decimals(), 18);
        assertEq(usdg.symbol(), "mUSDG");
        assertEq(ant.symbol(), "mANT");
        assertTrue(usdg.IS_TEST_TOKEN());
        assertTrue(ant.IS_TEST_TOKEN());
        assertTrue(venue.IS_TEST_VENUE());
    }

    function test_mintRestrictedToMinter() public {
        vm.prank(user);
        vm.expectRevert();
        usdg.mint(user, 1);
        vm.prank(admin);
        usdg.mint(user, 5);
        assertEq(usdg.balanceOf(user), 5);
    }

    function test_faucetDisabledByDefaultThenRateLimited() public {
        vm.prank(user);
        vm.expectRevert(MockERC20.FaucetDisabled.selector);
        usdg.faucet();
        vm.prank(user);
        vm.expectRevert();
        usdg.configureFaucet(true, 100e6, 1 days);
        vm.prank(admin);
        usdg.configureFaucet(true, 100e6, 1 days);
        vm.prank(user);
        usdg.faucet();
        assertEq(usdg.balanceOf(user), 100e6);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(MockERC20.FaucetCooldown.selector, block.timestamp + 1 days));
        usdg.faucet();
        vm.warp(block.timestamp + 1 days);
        vm.prank(user);
        usdg.faucet();
        assertEq(usdg.balanceOf(user), 200e6);
    }

    function test_blocklistSimulatesTransferRestrictions() public {
        vm.prank(admin);
        usdg.mint(user, 10);
        vm.prank(user);
        vm.expectRevert();
        usdg.setBlocked(user, true);
        vm.prank(admin);
        usdg.setBlocked(user, true);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(MockERC20.Blocked.selector, user));
        usdg.transfer(admin, 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(MockERC20.Blocked.selector, user));
        usdg.mint(user, 1);
        vm.prank(admin);
        usdg.setBlocked(user, false);
        vm.prank(user);
        usdg.transfer(admin, 1);
    }

    function test_venueQuotesAndRoles() public {
        vm.expectRevert(MockSwapRouter.NoRate.selector);
        venue.quoteOut(address(ant), address(usdg), 1e18);
        vm.expectRevert(MockSwapRouter.NoRate.selector);
        venue.quoteIn(address(ant), address(usdg), 1e6);
        vm.prank(user);
        vm.expectRevert();
        venue.setRate(address(ant), address(usdg), 1);
        vm.startPrank(admin);
        venue.setRate(address(ant), address(usdg), 150e6);
        venue.setPartialFillBps(2_500);
        vm.stopPrank();
        assertEq(venue.quoteOut(address(ant), address(usdg), 2e18), 300e6);
        assertEq(venue.quoteIn(address(ant), address(usdg), 151e6), 1006666666666666667);
        assertEq(venue.partialFillBps(), 2_500);
    }

    function test_venueSlippageCheckInNormalMode() public {
        vm.startPrank(admin);
        venue.setRate(address(ant), address(usdg), 150e6);
        usdg.mint(address(venue), 1_000e6);
        ant.mint(user, 1e18);
        vm.stopPrank();
        vm.startPrank(user);
        ant.approve(address(venue), 1e18);
        vm.expectRevert(abi.encodeWithSelector(MockSwapRouter.Slippage.selector, uint256(150e6), uint256(151e6)));
        venue.swap(address(ant), address(usdg), 1e18, 151e6, user, uint64(block.timestamp));
        uint256 out = venue.swap(address(ant), address(usdg), 1e18, 150e6, user, uint64(block.timestamp));
        vm.stopPrank();
        assertEq(out, 150e6);
        assertEq(usdg.balanceOf(user), 150e6);
    }
}
