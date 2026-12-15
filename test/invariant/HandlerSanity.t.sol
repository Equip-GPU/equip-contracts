// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {EscrowInvariantBase} from "./EscrowInvariant.t.sol";

/// @notice Proves each invariant-handler action can succeed, so invariant runs exercise real
/// transitions rather than silently swallowed reverts.
contract HandlerSanityTest is EscrowInvariantBase {
    function _ok(string memory name) internal view returns (uint256) {
        return handler.successes(keccak256(bytes(name)));
    }

    function test_handlerActionsSucceed() public {
        handler.create(0, 1, 2); // order 1
        handler.payWithToken(1, 1, 2, 100); // order 2
        handler.create(2, 1, 2); // order 3
        handler.create(0, 1, 2); // order 4
        handler.start(0);
        handler.start(1);
        handler.start(2);
        assertEq(_ok("confirmStart"), 3);
        handler.cancel(3, true);
        assertEq(_ok("cancelByProvisioner"), 1);
        handler.warp(50 minutes);
        handler.release(0);
        handler.stop(0);
        handler.providerStop(0, 10 minutes);
        assertEq(_ok("stop"), 1);
        assertEq(_ok("stopByProvisioner"), 1);
        handler.dispute(0);
        handler.dispute(1);
        assertGe(_ok("openDispute"), 1);
        handler.resolve(0, 1e6);
        assertEq(_ok("resolveDispute"), 1);
        handler.warp(90 minutes);
        handler.finalize(0);
        handler.finalize(1);
        handler.donate(5e6);
        check_backing();
        check_conservation();
        check_perOrder();
        check_fees();
        check_transitions();
        check_router();
        check_orderCount();
    }
}
