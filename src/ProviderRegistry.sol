// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IProviderRegistry} from "./interfaces/IProviderRegistry.sol";

/// @title ProviderRegistry
/// @notice Curated GPU providers and SKUs for the EQUIP marketplace (ARCHITECTURE.md §9.2).
/// @dev Non-upgradeable. Roles: DEFAULT_ADMIN_ROLE (timelock) accepts payout changes and manages
/// roles; CATALOG_ROLE (operations Safe) registers providers and SKUs; PAUSER_ROLE can deactivate a
/// provider quickly. Payout changes are two-step (propose by catalog, accept by the timelocked
/// admin) because payout redirection is a theft vector. The payout address is configurable per
/// provider and never hardcoded to EQUIP (ADR-40). Inclusion here does not imply any commercial
/// partnership with an upstream provider.
contract ProviderRegistry is AccessControl, IProviderRegistry {
    bytes32 public constant CATALOG_ROLE = keccak256("CATALOG_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    mapping(bytes32 id => Provider) private _providers;
    mapping(bytes32 id => address) public pendingPayout;
    mapping(bytes32 skuId => Sku) private _skus;

    /// @param admin Initial DEFAULT_ADMIN_ROLE holder (timelock on public networks).
    /// @param catalog Initial CATALOG_ROLE holder.
    /// @param pauser Initial PAUSER_ROLE holder.
    constructor(address admin, address catalog, address pauser) {
        if (admin == address(0) || catalog == address(0) || pauser == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(CATALOG_ROLE, catalog);
        _grantRole(PAUSER_ROLE, pauser);
    }

    /// @notice Registers a new provider in the active state.
    function registerProvider(bytes32 id, address payout, SupplyModel supplyModel, string calldata uri)
        external
        onlyRole(CATALOG_ROLE)
    {
        if (id == bytes32(0)) revert ZeroId();
        if (payout == address(0)) revert ZeroAddress();
        if (bytes(uri).length == 0) revert EmptyMetadata();
        Provider storage p = _providers[id];
        if (p.exists) revert ProviderExists(id);
        p.payout = payout;
        p.active = true;
        p.exists = true;
        p.supplyModel = supplyModel;
        p.metadataURI = uri;
        emit ProviderRegistered(id, payout, supplyModel, uri);
    }

    /// @notice Updates provider metadata (name, region, contact URI).
    function setProviderMetadata(bytes32 id, string calldata uri) external onlyRole(CATALOG_ROLE) {
        if (bytes(uri).length == 0) revert EmptyMetadata();
        Provider storage p = _existing(id);
        p.metadataURI = uri;
        emit ProviderMetadataUpdated(id, uri);
    }

    /// @notice First step of a payout change. Has no effect until the admin accepts it.
    function proposePayout(bytes32 id, address newPayout) external onlyRole(CATALOG_ROLE) {
        if (newPayout == address(0)) revert ZeroAddress();
        _existing(id);
        pendingPayout[id] = newPayout;
        emit PayoutProposed(id, newPayout);
    }

    /// @notice Second step of a payout change, executed by the timelocked admin.
    function acceptPayout(bytes32 id) external onlyRole(DEFAULT_ADMIN_ROLE) {
        Provider storage p = _existing(id);
        address next = pendingPayout[id];
        if (next == address(0)) revert NoPendingPayout(id);
        delete pendingPayout[id];
        p.payout = next;
        emit PayoutChanged(id, next);
    }

    /// @notice Deactivates a provider. New orders for its SKUs are rejected; existing orders keep
    /// their snapshotted payout.
    function deactivateProvider(bytes32 id) external {
        if (!hasRole(CATALOG_ROLE, msg.sender) && !hasRole(PAUSER_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, CATALOG_ROLE);
        }
        Provider storage p = _existing(id);
        p.active = false;
        emit ProviderDeactivated(id);
    }

    /// @notice Reactivates a provider.
    function activateProvider(bytes32 id) external onlyRole(CATALOG_ROLE) {
        Provider storage p = _existing(id);
        p.active = true;
        emit ProviderActivated(id);
    }

    /// @notice Creates or updates a SKU.
    function setSku(bytes32 skuId, Sku calldata sku) external onlyRole(CATALOG_ROLE) {
        if (skuId == bytes32(0)) revert ZeroId();
        _existing(sku.providerId);
        if (sku.pricePerUnitHour == 0 || sku.maxUnitsPerOrder == 0 || bytes(sku.gpuType).length == 0) {
            revert InvalidSku();
        }
        _skus[skuId] = sku;
        emit SkuSet(skuId, sku.providerId, sku.pricePerUnitHour, sku.maxUnitsPerOrder, sku.active);
    }

    /// @inheritdoc IProviderRegistry
    function skuQuote(bytes32 skuId)
        external
        view
        returns (uint128 price, bytes32 providerId, address payout, uint16 maxUnits, bool active)
    {
        Sku storage s = _skus[skuId];
        Provider storage p = _providers[s.providerId];
        return (s.pricePerUnitHour, s.providerId, p.payout, s.maxUnitsPerOrder, s.active && p.active && p.exists);
    }

    /// @notice Returns a provider record.
    function getProvider(bytes32 id) external view returns (Provider memory) {
        return _providers[id];
    }

    /// @notice Returns a SKU record.
    function getSku(bytes32 skuId) external view returns (Sku memory) {
        return _skus[skuId];
    }

    function _existing(bytes32 id) private view returns (Provider storage p) {
        p = _providers[id];
        if (!p.exists) revert UnknownProvider(id);
    }
}
