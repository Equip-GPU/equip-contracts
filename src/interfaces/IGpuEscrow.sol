// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @title IGpuEscrowTypes
/// @notice Shared types, errors and events of GpuEscrow (interface candidate-v1).
/// @dev Candidate-v1 is the developer-instructed baseline for local and testnet work (2026-12-02).
/// The production interface remains PROVISIONAL until the Head Developer approves it (OQ-58) and
/// an independent audit is complete.
interface IGpuEscrowTypes {
    /// @notice Escrow status (USER_FLOWS.md SM-ESCROW). Financial state only; GPU state is off-chain.
    enum Status {
        None,
        Pending,
        Active,
        Stopped,
        Completed,
        Cancelled,
        Disputed,
        Resolved
    }

    /// @notice Entry point that funded the order.
    enum Source {
        Direct,
        Router,
        Credit
    }

    enum StopReason {
        User,
        ProviderFailure,
        Expiry
    }

    /// @notice EIP-712 admission permit signed by an address holding PERMIT_SIGNER_ROLE.
    /// @dev `maxPrice` is the maximum price per unit-hour (USDG base units) and must equal the
    /// `maxPricePerUnitHour` argument. `durationSeconds` must equal `hours_ * 3600`.
    /// `paymentPath` is 0 (direct), 1 (router) or 2 (credit) and must match the entry point.
    /// `tokenIn` is the zero address for the direct path and the input token for the router path.
    /// `reservationId` binds the permit to one backend reservation; it is covered by the signature
    /// and intentionally not stored on-chain (the backend matches orders by `nonce`).
    /// The permit is valid while `block.timestamp <= expiry`.
    struct OrderPermit {
        address buyer;
        bytes32 skuId;
        uint16 units;
        uint32 durationSeconds;
        uint256 maxPrice;
        bytes32 reservationId;
        uint256 nonce;
        bytes32 accessKeyCommitment;
        uint8 paymentPath;
        address tokenIn;
        uint64 expiry;
    }

    /// @notice Protocol parameters. New values apply only to orders created afterwards; every
    /// accounting-relevant value is snapshotted per order.
    /// @dev Values used on testnet are explicit fixtures, not approved business policy
    /// (OQ-10, OQ-11, OQ-12, OQ-22).
    struct Params {
        address treasury;
        uint16 feeBps;
        uint32 startTimeout;
        uint32 disputeWindow;
        uint32 releaseDelay;
        uint32 billingUnitSeconds;
        uint32 minBillUnits;
        uint32 maxHours;
        uint128 maxOrderAmount;
        uint128 maxDailyPerBuyer;
    }

    /// @notice Order record with the economic snapshot taken at creation.
    struct Order {
        address buyer;
        Status status;
        Source source;
        uint16 units;
        uint16 feeBps;
        uint32 hours_;
        bytes32 skuId;
        bytes32 providerId;
        address payout;
        address treasury;
        uint128 pricePerUnitHour;
        uint128 amount;
        uint128 released;
        uint128 refunded;
        uint128 billed;
        uint64 createdAt;
        uint64 startedAt;
        uint64 endedAt;
        uint64 effectiveEnd;
        uint64 disputedAt;
        uint32 billingUnitSeconds;
        uint32 minBillUnits;
        uint32 startTimeout;
        uint32 disputeWindow;
        uint32 releaseDelay;
        uint256 permitNonce;
        bytes32 accessKeyCommitment;
    }

    error ZeroAddress();
    error InvalidParams();
    error InvalidToken();
    error InvalidUnits();
    error InvalidHours();
    error SkuInactive(bytes32 skuId);
    error PriceAboveMax(uint256 price, uint256 maxPrice);
    error AmountAboveCap(uint256 amount, uint256 cap);
    error DailyCapExceeded(uint256 total, uint256 cap);
    error PermitExpired(uint64 expiry);
    error PermitNonceUsed(uint256 nonce);
    error PermitMismatch();
    error InvalidPermitSigner(address recovered);
    error InvalidSource();
    error NotBuyer();
    error BadStatus(Status status);
    error StartTimeoutNotReached();
    error StartTimeoutElapsed();
    error OrderExpired();
    error OrderNotExpired();
    error EffectiveEndOutOfBounds(uint64 effectiveEnd);
    error DisputeWindowClosed();
    error RefundAboveUnreleased(uint256 refund, uint256 unreleased);
    error DepositMismatch(uint256 expected, uint256 received);
    error RescueExceedsExcess(uint256 requested, uint256 excess);
    error NothingOwed();
    error UnknownOrder(uint256 orderId);

    event OrderCreated(
        uint256 indexed orderId,
        address indexed buyer,
        bytes32 indexed skuId,
        bytes32 providerId,
        uint16 units,
        uint32 hours_,
        uint128 pricePerUnitHour,
        uint128 amount,
        uint16 feeBps,
        uint8 source,
        bytes32 accessKeyCommitment,
        uint256 permitNonce,
        address payout,
        address treasury
    );
    event OrderStarted(uint256 indexed orderId, uint64 startedAt);
    /// @dev `periodsPaid` is the number of whole billing units covered by the cumulative released amount.
    event Released(uint256 indexed orderId, uint128 gross, uint128 providerNet, uint128 fee, uint32 periodsPaid);
    event OrderStopped(
        uint256 indexed orderId, uint8 reason, uint64 effectiveEnd, uint128 billed, uint128 refund, bool toCredit
    );
    event OrderCompleted(uint256 indexed orderId);
    event OrderCancelled(uint256 indexed orderId, uint128 refund, bool byProvisioner);
    event DisputeOpened(uint256 indexed orderId, uint64 openedAt);
    event DisputeResolved(uint256 indexed orderId, uint128 refundToBuyer, uint128 toProvider);
    /// @dev Emitted when funds released before a retroactive effectiveEnd exceed the amount accrued
    /// at effectiveEnd. The shortfall cannot be recovered on-chain and requires a dispute or manual
    /// compensation decision (BR-33).
    event CompensationShortfall(uint256 indexed orderId, uint128 shortfall);
    event PaymentDeferred(address indexed to, uint256 amount);
    event OwedWithdrawn(address indexed to, uint256 amount);
    event ParamsUpdated(Params params);
    event RegistryUpdated(address registry);
    event ExcessRescued(address indexed token, address indexed to, uint256 amount);
}

/// @title IGpuEscrow
/// @notice External interface used by PayRouter and off-chain services.
interface IGpuEscrow is IGpuEscrowTypes {
    function createOrder(
        bytes32 skuId,
        uint16 units,
        uint32 hours_,
        uint128 maxPricePerUnitHour,
        OrderPermit calldata permit,
        bytes calldata sig
    ) external returns (uint256 orderId);

    function createOrderFor(
        address buyer,
        bytes32 skuId,
        uint16 units,
        uint32 hours_,
        uint128 maxPricePerUnitHour,
        uint8 source,
        address tokenIn,
        OrderPermit calldata permit,
        bytes calldata sig
    ) external returns (uint256 orderId);

    function quoteAmount(bytes32 skuId, uint16 units, uint32 hours_, uint128 maxPricePerUnitHour)
        external
        view
        returns (uint128 amount);

    function usdg() external view returns (address);

    function treasury() external view returns (address);
}
