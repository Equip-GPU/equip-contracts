// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title ICreditAdapter
/// @notice Planning interface for the deferred credit milestone (ARCHITECTURE.md §9.5, OQ-57).
/// @dev Interface only. No adapter is implemented or deployed in Phase 3, no lending protocol
/// authorization is requested, and live borrowing remains disabled pending scope approval.
interface ICreditAdapter {
    struct CreditParams {
        bytes32 marketId;
        bytes32 skuId;
        uint16 units;
        uint32 hours_;
        uint128 maxPricePerUnitHour;
    }

    function borrowCapacity(address user, bytes32 marketId) external view returns (uint256 usdg);

    function healthFactor(address user, bytes32 marketId) external view returns (uint256 wad);

    function payWithCredit(CreditParams calldata p) external returns (uint256 orderId);

    /// @notice Called by GpuEscrow only, to repay debt with a refund and forward any remainder.
    function onRefund(uint256 orderId, address buyer, uint256 amount) external;
}
