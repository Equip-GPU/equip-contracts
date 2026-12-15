// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IProviderRegistry
/// @notice Curated GPU providers and their SKUs (ARCHITECTURE.md §9.2, interface candidate-v1).
/// @dev The registry never moves funds. GpuEscrow snapshots price and payout at order creation, so
/// registry edits never change the economics of existing orders.
interface IProviderRegistry {
    /// @notice Supply model of a provider. Informational only; the escrow carries no logic for it.
    enum SupplyModel {
        Reseller,
        DirectUsdg
    }

    struct Provider {
        address payout;
        bool active;
        bool exists;
        SupplyModel supplyModel;
        string metadataURI;
    }

    struct Sku {
        bytes32 providerId;
        /// @dev USDG base units (6 decimals) per GPU unit-hour.
        uint128 pricePerUnitHour;
        uint16 maxUnitsPerOrder;
        bool active;
        string gpuType;
    }

    error ZeroId();
    error ZeroAddress();
    error ProviderExists(bytes32 id);
    error UnknownProvider(bytes32 id);
    error NoPendingPayout(bytes32 id);
    error InvalidSku();
    error EmptyMetadata();

    event ProviderRegistered(bytes32 indexed id, address payout, SupplyModel supplyModel, string uri);
    event ProviderMetadataUpdated(bytes32 indexed id, string uri);
    event PayoutProposed(bytes32 indexed id, address payout);
    event PayoutChanged(bytes32 indexed id, address payout);
    event ProviderDeactivated(bytes32 indexed id);
    event ProviderActivated(bytes32 indexed id);
    event SkuSet(bytes32 indexed skuId, bytes32 indexed providerId, uint128 price, uint16 maxUnits, bool active);

    /// @notice Returns the data GpuEscrow needs to price and snapshot an order.
    /// @return price USDG base units per unit-hour.
    /// @return providerId Provider of the SKU.
    /// @return payout Current payout address of the provider.
    /// @return maxUnits Maximum GPU units per order.
    /// @return active True only when both the SKU and its provider are active.
    function skuQuote(bytes32 skuId)
        external
        view
        returns (uint128 price, bytes32 providerId, address payout, uint16 maxUnits, bool active);
}
