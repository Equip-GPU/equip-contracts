// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IGpuEscrow} from "./interfaces/IGpuEscrow.sol";
import {IProviderRegistry} from "./interfaces/IProviderRegistry.sol";

/// @title GpuEscrow
/// @notice USDG escrow for GPU rental orders with cumulative release, refunds and disputes
/// (ARCHITECTURE.md §9.3 and §9.3.1, interface candidate-v1).
/// @dev Accounting summary:
/// - amount = pricePerUnitHour x units x hours, priced on-chain from ProviderRegistry.
/// - accrued(t) = mulDiv(amount, billableSeconds, duration), where billableSeconds is the elapsed
///   time since confirmStart floored to the snapshotted billing unit (60 s or 3600 s) and capped at
///   the purchased duration. accrued(duration) == amount exactly.
/// - Fees are computed cumulatively on the total released amount, so repeated releases never drift.
/// - Products use plain checked arithmetic instead of Math.mulDiv (P4-01, ADR-79): every factor is
///   bounded by its type (amount, released <= uint128; duration <= uint32 hours x 3600 < 2^44;
///   feeBps <= 2000), so each product is below 2^172 and the floor result is identical to mulDiv.
/// - Conservation per order: amount == (amount - released - refunded) + released + refunded.
/// - Global backing: USDG balance >= outstanding + owed. Unsolicited USDG is never credited to any
///   order and only the excess above liabilities can be rescued to the treasury.
/// - Every accounting-relevant parameter (fee, treasury, payout, billing unit, minimum billed
///   units, start timeout, dispute window, release delay) is snapshotted per order.
/// Roles: DEFAULT_ADMIN_ROLE (timelock), PAUSER_ROLE, UNPAUSER_ROLE, PROVISIONER_ROLE,
/// PERMIT_SIGNER_ROLE (admission signer, separate from the provisioner), PAYMENT_SOURCE_ROLE
/// (PayRouter) and DISPUTE_RESOLVER_ROLE. Pause blocks order creation, confirmStart and releases;
/// exits (stop, cancel, finalize, disputes, owed withdrawals) stay available (§9.8).
/// Business values used on testnet are fixtures, not approved policy (OQ-10, OQ-11, OQ-12, OQ-22).
contract GpuEscrow is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    EIP712Upgradeable,
    UUPSUpgradeable,
    ReentrancyGuard,
    IGpuEscrow
{
    using SafeERC20 for IERC20;

    /// @notice Interface identifier of this implementation (OQ-58 candidate, not production-approved).
    string public constant INTERFACE_VERSION = "candidate-v1";

    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant PROVISIONER_ROLE = keccak256("PROVISIONER_ROLE");
    bytes32 public constant PERMIT_SIGNER_ROLE = keccak256("PERMIT_SIGNER_ROLE");
    bytes32 public constant PAYMENT_SOURCE_ROLE = keccak256("PAYMENT_SOURCE_ROLE");
    bytes32 public constant DISPUTE_RESOLVER_ROLE = keccak256("DISPUTE_RESOLVER_ROLE");

    bytes32 public constant ORDER_PERMIT_TYPEHASH = keccak256(
        "OrderPermit(address buyer,bytes32 skuId,uint16 units,uint32 durationSeconds,uint256 maxPrice,bytes32 reservationId,uint256 nonce,bytes32 accessKeyCommitment,uint8 paymentPath,address tokenIn,uint64 expiry)"
    );

    /// @notice Hard ceiling for the marketplace fee (20%). Approved values are lower (OQ-10).
    uint16 public constant MAX_FEE_BPS = 2_000;
    uint256 private constant HOUR = 3600;
    uint256 private constant BPS = 10_000;

    /// @notice Initial role holders. Optional roles may be the zero address and granted later.
    struct InitRoles {
        address admin;
        address pauser;
        address unpauser;
        address provisioner;
        address permitSigner;
        address disputeResolver;
    }

    /// @custom:storage-location erc7201:equip.storage.GpuEscrow
    struct EscrowStorage {
        IERC20 usdg;
        IProviderRegistry registry;
        Params params;
        uint256 orderCount;
        uint256 outstanding;
        uint256 totalOwed;
        mapping(uint256 orderId => Order) orders;
        mapping(uint256 nonce => bool) nonceUsed;
        mapping(address buyer => mapping(uint256 day => uint256)) dailyCreated;
        mapping(address account => uint256) owed;
    }

    struct CreateArgs {
        address buyer;
        address payer;
        bytes32 skuId;
        uint16 units;
        uint32 hours_;
        uint128 maxPrice;
        Source source;
        address tokenIn;
    }

    // keccak256(abi.encode(uint256(keccak256("equip.storage.GpuEscrow")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE_SLOT = 0x92739d7d2b68809ca543247be420bd1cf2db6bd1580b97b2e41962ca98159f00;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the proxy. Must be called in the proxy deployment transaction.
    /// @param usdg_ Settlement token; must report 6 decimals.
    /// @param registry_ ProviderRegistry used for pricing and payout snapshots.
    /// @param p Initial parameters (testnet fixtures until approved).
    /// @param r Initial role holders.
    function initialize(address usdg_, address registry_, Params calldata p, InitRoles calldata r)
        external
        initializer
    {
        if (
            usdg_ == address(0) || registry_ == address(0) || r.admin == address(0) || r.pauser == address(0)
                || r.unpauser == address(0)
        ) revert ZeroAddress();
        if (IERC20Metadata(usdg_).decimals() != 6) revert InvalidToken();
        __AccessControl_init();
        __Pausable_init();
        __EIP712_init("EQUIP GpuEscrow", "1");

        EscrowStorage storage $ = _s();
        $.usdg = IERC20(usdg_);
        $.registry = IProviderRegistry(registry_);
        _setParams(p);
        emit RegistryUpdated(registry_);

        _grantRole(DEFAULT_ADMIN_ROLE, r.admin);
        _grantRole(PAUSER_ROLE, r.pauser);
        _grantRole(UNPAUSER_ROLE, r.unpauser);
        if (r.provisioner != address(0)) _grantRole(PROVISIONER_ROLE, r.provisioner);
        if (r.permitSigner != address(0)) _grantRole(PERMIT_SIGNER_ROLE, r.permitSigner);
        if (r.disputeResolver != address(0)) _grantRole(DISPUTE_RESOLVER_ROLE, r.disputeResolver);
    }

    // ---------------------------------------------------------------- creation

    /// @notice Creates an order paid directly in USDG by the buyer (msg.sender).
    /// @dev Requires a valid OrderPermit with paymentPath 0 and tokenIn == address(0). The buyer
    /// must approve exactly the order amount; the deposit is validated by balance delta.
    function createOrder(
        bytes32 skuId,
        uint16 units,
        uint32 hours_,
        uint128 maxPricePerUnitHour,
        OrderPermit calldata permit,
        bytes calldata sig
    ) external nonReentrant whenNotPaused returns (uint256 orderId) {
        return _create(
            CreateArgs({
                buyer: msg.sender,
                payer: msg.sender,
                skuId: skuId,
                units: units,
                hours_: hours_,
                maxPrice: maxPricePerUnitHour,
                source: Source.Direct,
                tokenIn: address(0)
            }),
            permit,
            sig
        );
    }

    /// @notice Creates an order on behalf of `buyer`, funded by the calling payment source.
    /// @dev PAYMENT_SOURCE_ROLE only (PayRouter). The same permit checks apply as for createOrder,
    /// with paymentPath equal to `source` and the permit bound to `tokenIn`. Funds are pulled from
    /// msg.sender, never from the buyer.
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
    ) external nonReentrant whenNotPaused onlyRole(PAYMENT_SOURCE_ROLE) returns (uint256 orderId) {
        if (buyer == address(0)) revert ZeroAddress();
        if (source != uint8(Source.Router) && source != uint8(Source.Credit)) revert InvalidSource();
        return _create(
            CreateArgs({
                buyer: buyer,
                payer: msg.sender,
                skuId: skuId,
                units: units,
                hours_: hours_,
                maxPrice: maxPricePerUnitHour,
                source: Source(source),
                tokenIn: tokenIn
            }),
            permit,
            sig
        );
    }

    // ---------------------------------------------------------------- lifecycle

    /// @notice Confirms that the instance is ready; billing starts now.
    /// @dev PROVISIONER_ROLE. Only before the snapshotted start timeout; afterwards the buyer may
    /// cancel for a full refund, which removes the cancel/start race.
    function confirmStart(uint256 orderId) external nonReentrant whenNotPaused onlyRole(PROVISIONER_ROLE) {
        Order storage o = _orderIn(orderId, Status.Pending);
        if (block.timestamp >= uint256(o.createdAt) + o.startTimeout) revert StartTimeoutElapsed();
        o.status = Status.Active;
        o.startedAt = uint64(block.timestamp);
        emit OrderStarted(orderId, uint64(block.timestamp));
    }

    /// @notice Releases the amount currently releasable for one order. Callable by anyone.
    function release(uint256 orderId) external nonReentrant whenNotPaused {
        _release(orderId, _order(orderId));
    }

    /// @notice Releases several orders; orders with nothing releasable are skipped.
    function releaseMany(uint256[] calldata orderIds) external nonReentrant whenNotPaused {
        for (uint256 i; i < orderIds.length; ++i) {
            _release(orderIds[i], _order(orderIds[i]));
        }
    }

    /// @notice Marks an expired active order as Completed and releases what is releasable.
    /// @dev Callable by anyone. Allowed while paused (state transition only, no release).
    function finalize(uint256 orderId) external nonReentrant {
        Order storage o = _order(orderId);
        if (o.status == Status.Active) {
            uint256 end = _endOf(o);
            if (block.timestamp < end) revert OrderNotExpired();
            o.status = Status.Completed;
            o.endedAt = uint64(end);
            o.effectiveEnd = uint64(end);
            o.billed = o.amount;
            emit OrderCompleted(orderId);
        } else if (o.status != Status.Stopped && o.status != Status.Completed) {
            revert BadStatus(o.status);
        }
        if (!paused()) _release(orderId, o);
    }

    /// @notice Buyer stops an active order before expiry.
    /// @dev Bills elapsed time rounded up to the started billing unit with the snapshotted minimum,
    /// capped at the purchased duration. The refund is paid immediately; the billed remainder is
    /// released after the dispute window.
    function stop(uint256 orderId) external nonReentrant {
        Order storage o = _buyerOrder(orderId);
        _expect(o, Status.Active);
        uint256 duration = _duration(o);
        if (block.timestamp >= uint256(o.startedAt) + duration) revert OrderExpired();
        uint256 unit = o.billingUnitSeconds;
        uint256 units = Math.ceilDiv(block.timestamp - o.startedAt, unit);
        if (units < o.minBillUnits) units = o.minBillUnits;
        uint256 billable = Math.min(units * unit, duration);
        uint256 billed = uint256(o.amount) * billable / duration;
        _end(orderId, o, StopReason.User, uint64(o.startedAt + billable), billed);
    }

    /// @notice Provisioner stops an active order at a bounded effective end (provider failure or
    /// expiry handling).
    /// @dev effectiveEnd must satisfy startedAt <= effectiveEnd <= min(now, startedAt + duration).
    /// Billing floors to whole billing units. Funds already released are never unwound: if they
    /// exceed the accrued amount at effectiveEnd, CompensationShortfall is emitted.
    function stopByProvisioner(uint256 orderId, uint8 reason, uint64 effectiveEnd)
        external
        nonReentrant
        onlyRole(PROVISIONER_ROLE)
    {
        if (reason != uint8(StopReason.ProviderFailure) && reason != uint8(StopReason.Expiry)) {
            revert InvalidParams();
        }
        Order storage o = _orderIn(orderId, Status.Active);
        uint256 upper = Math.min(block.timestamp, _endOf(o));
        if (effectiveEnd < o.startedAt || effectiveEnd > upper) revert EffectiveEndOutOfBounds(effectiveEnd);
        _end(orderId, o, StopReason(reason), effectiveEnd, _accruedAt(o, effectiveEnd));
    }

    /// @notice Buyer cancels an unstarted order after the start timeout for a full refund.
    function cancelUnstarted(uint256 orderId) external nonReentrant {
        Order storage o = _buyerOrder(orderId);
        _expect(o, Status.Pending);
        if (block.timestamp < uint256(o.createdAt) + o.startTimeout) revert StartTimeoutNotReached();
        _cancel(orderId, o, false);
    }

    /// @notice Provisioner cancels an unstarted order (provisioning failed) for a full refund.
    function cancelByProvisioner(uint256 orderId) external nonReentrant onlyRole(PROVISIONER_ROLE) {
        _cancel(orderId, _orderIn(orderId, Status.Pending), true);
    }

    /// @notice Buyer opens a dispute. Freezes all releases for the order until resolution.
    /// @dev Allowed while active (until the dispute window after expiry ends) and after a stop or
    /// completion while the dispute window is open and funds remain unreleased.
    function openDispute(uint256 orderId) external nonReentrant {
        Order storage o = _buyerOrder(orderId);
        uint256 deadline;
        if (o.status == Status.Active) {
            deadline = _endOf(o) + o.disputeWindow;
        } else if (o.status == Status.Stopped || o.status == Status.Completed) {
            deadline = uint256(o.endedAt) + o.disputeWindow;
        } else {
            revert BadStatus(o.status);
        }
        if (block.timestamp >= deadline) revert DisputeWindowClosed();
        if (uint256(o.amount) - o.released - o.refunded == 0) revert NothingOwed();
        o.status = Status.Disputed;
        o.disputedAt = uint64(block.timestamp);
        emit DisputeOpened(orderId, uint64(block.timestamp));
    }

    /// @notice Resolves a dispute. The refund is bounded by the unreleased balance; the rest of the
    /// unreleased balance is released to the provider (fee applied cumulatively).
    function resolveDispute(uint256 orderId, uint128 refundToBuyer)
        external
        nonReentrant
        onlyRole(DISPUTE_RESOLVER_ROLE)
    {
        Order storage o = _orderIn(orderId, Status.Disputed);
        uint256 unreleased = uint256(o.amount) - o.released - o.refunded;
        if (refundToBuyer > unreleased) revert RefundAboveUnreleased(refundToBuyer, unreleased);
        uint256 toProvider = unreleased - refundToBuyer;
        o.status = Status.Resolved;
        if (o.endedAt == 0) o.endedAt = uint64(block.timestamp);
        o.billed = uint128(uint256(o.released) + toProvider);
        _bookRefund(o, refundToBuyer);
        emit DisputeResolved(orderId, refundToBuyer, uint128(toProvider));
        if (toProvider != 0) _payRelease(orderId, o, toProvider);
        _send(o.buyer, refundToBuyer);
    }

    /// @notice Withdraws payments that could not be delivered earlier (for example a temporarily
    /// blocked recipient). Always sends to msg.sender; no beneficiary substitution.
    function withdrawOwed() external nonReentrant {
        EscrowStorage storage $ = _s();
        uint256 amount = $.owed[msg.sender];
        if (amount == 0) revert NothingOwed();
        $.owed[msg.sender] = 0;
        $.totalOwed -= amount;
        emit OwedWithdrawn(msg.sender, amount);
        $.usdg.safeTransfer(msg.sender, amount);
    }

    // ---------------------------------------------------------------- admin

    /// @notice Updates parameters for future orders. Existing orders keep their snapshot.
    function setParams(Params calldata p) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setParams(p);
    }

    /// @notice Points the escrow to a new ProviderRegistry (timelocked admin).
    function setRegistry(address registry_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (registry_ == address(0)) revert ZeroAddress();
        _s().registry = IProviderRegistry(registry_);
        emit RegistryUpdated(registry_);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    /// @notice Fast revocation of an admission signer by the admin or the pauser. Granting stays
    /// with the timelocked admin.
    function revokePermitSigner(address signer) external {
        if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender) && !hasRole(PAUSER_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, PAUSER_ROLE);
        }
        _revokeRole(PERMIT_SIGNER_ROLE, signer);
    }

    /// @notice Sends tokens not owed to anyone to the treasury. For USDG only the excess above
    /// outstanding order liabilities and owed payments can be moved.
    function rescueExcess(address token, uint256 amount) external nonReentrant onlyRole(DEFAULT_ADMIN_ROLE) {
        EscrowStorage storage $ = _s();
        if (token == address($.usdg)) {
            uint256 liabilities = $.outstanding + $.totalOwed;
            uint256 bal = $.usdg.balanceOf(address(this));
            uint256 excess = bal > liabilities ? bal - liabilities : 0;
            if (amount > excess) revert RescueExceedsExcess(amount, excess);
        }
        address to = $.params.treasury;
        emit ExcessRescued(token, to, amount);
        IERC20(token).safeTransfer(to, amount);
    }

    // ---------------------------------------------------------------- views

    function getOrder(uint256 orderId) external view returns (Order memory) {
        return _s().orders[orderId];
    }

    /// @notice Amount accrued by an order at the current block time (0 unless started).
    function accruedOf(uint256 orderId) external view returns (uint256) {
        Order storage o = _s().orders[orderId];
        Status st = o.status;
        if (st == Status.Active || (st == Status.Disputed && o.endedAt == 0)) return _accruedAt(o, block.timestamp);
        if (st == Status.None || st == Status.Pending || st == Status.Cancelled) return 0;
        return o.billed;
    }

    /// @notice Gross amount releasable now (0 while paused is not reflected here).
    function releasableOf(uint256 orderId) external view returns (uint256) {
        return _releasable(_s().orders[orderId], block.timestamp);
    }

    function quoteAmount(bytes32 skuId, uint16 units, uint32 hours_, uint128 maxPricePerUnitHour)
        external
        view
        returns (uint128 amount)
    {
        (amount,,,) = _price(skuId, units, hours_, maxPricePerUnitHour);
    }

    function params() external view returns (Params memory) {
        return _s().params;
    }

    function usdg() external view returns (address) {
        return address(_s().usdg);
    }

    function registry() external view returns (address) {
        return address(_s().registry);
    }

    function treasury() external view returns (address) {
        return _s().params.treasury;
    }

    function orderCount() external view returns (uint256) {
        return _s().orderCount;
    }

    /// @notice Sum of amount - released - refunded over all orders.
    function outstandingLiabilities() external view returns (uint256) {
        return _s().outstanding;
    }

    function totalOwed() external view returns (uint256) {
        return _s().totalOwed;
    }

    function owedOf(address account) external view returns (uint256) {
        return _s().owed[account];
    }

    function isNonceUsed(uint256 nonce) external view returns (bool) {
        return _s().nonceUsed[nonce];
    }

    function dailyCreatedOf(address buyer, uint256 day) external view returns (uint256) {
        return _s().dailyCreated[buyer][day];
    }

    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice EIP-712 digest of a permit, for off-chain parity tests.
    function permitDigest(OrderPermit calldata permit) external view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ORDER_PERMIT_TYPEHASH, permit)));
    }

    // ---------------------------------------------------------------- internals

    function _create(CreateArgs memory a, OrderPermit calldata permit, bytes calldata sig)
        private
        returns (uint256 orderId)
    {
        EscrowStorage storage $ = _s();
        (uint128 amount, uint128 price, bytes32 providerId, address payout) =
            _price(a.skuId, a.units, a.hours_, a.maxPrice);
        _verifyPermit(a, permit, sig);

        uint256 day = block.timestamp / 1 days;
        uint256 daily = $.dailyCreated[a.buyer][day] + amount;
        if (daily > $.params.maxDailyPerBuyer) revert DailyCapExceeded(daily, $.params.maxDailyPerBuyer);
        $.dailyCreated[a.buyer][day] = daily;

        orderId = ++$.orderCount;
        Order storage o = $.orders[orderId];
        Params storage p = $.params;
        o.buyer = a.buyer;
        o.status = Status.Pending;
        o.source = a.source;
        o.units = a.units;
        o.feeBps = p.feeBps;
        o.hours_ = a.hours_;
        o.skuId = a.skuId;
        o.providerId = providerId;
        o.payout = payout;
        o.treasury = p.treasury;
        o.pricePerUnitHour = price;
        o.amount = amount;
        o.createdAt = uint64(block.timestamp);
        o.billingUnitSeconds = p.billingUnitSeconds;
        o.minBillUnits = p.minBillUnits;
        o.startTimeout = p.startTimeout;
        o.disputeWindow = p.disputeWindow;
        o.releaseDelay = p.releaseDelay;
        o.permitNonce = permit.nonce;
        o.accessKeyCommitment = permit.accessKeyCommitment;
        $.outstanding += amount;

        _emitCreated(orderId, o);

        uint256 before = $.usdg.balanceOf(address(this));
        $.usdg.safeTransferFrom(a.payer, address(this), amount);
        uint256 received = $.usdg.balanceOf(address(this)) - before;
        if (received != amount) revert DepositMismatch(amount, received);
    }

    function _emitCreated(uint256 orderId, Order storage o) private {
        emit OrderCreated(
            orderId,
            o.buyer,
            o.skuId,
            o.providerId,
            o.units,
            o.hours_,
            o.pricePerUnitHour,
            o.amount,
            o.feeBps,
            uint8(o.source),
            o.accessKeyCommitment,
            o.permitNonce,
            o.payout,
            o.treasury
        );
    }

    function _price(bytes32 skuId, uint16 units, uint32 hours_, uint128 maxPrice)
        private
        view
        returns (uint128 amount, uint128 price, bytes32 providerId, address payout)
    {
        EscrowStorage storage $ = _s();
        if (hours_ == 0 || hours_ > $.params.maxHours) revert InvalidHours();
        if (units == 0) revert InvalidUnits();
        uint16 maxUnits;
        bool active;
        (price, providerId, payout, maxUnits, active) = $.registry.skuQuote(skuId);
        if (!active || payout == address(0) || price == 0) revert SkuInactive(skuId);
        if (units > maxUnits) revert InvalidUnits();
        if (price > maxPrice) revert PriceAboveMax(price, maxPrice);
        uint256 total = uint256(price) * units * hours_;
        if (total > $.params.maxOrderAmount) revert AmountAboveCap(total, $.params.maxOrderAmount);
        amount = uint128(total);
    }

    function _verifyPermit(CreateArgs memory a, OrderPermit calldata permit, bytes calldata sig) private {
        EscrowStorage storage $ = _s();
        if (block.timestamp > permit.expiry) revert PermitExpired(permit.expiry);
        if ($.nonceUsed[permit.nonce]) revert PermitNonceUsed(permit.nonce);
        if (
            permit.buyer != a.buyer || permit.skuId != a.skuId || permit.units != a.units
                || uint256(permit.durationSeconds) != uint256(a.hours_) * HOUR || permit.maxPrice != a.maxPrice
                || permit.paymentPath != uint8(a.source) || permit.tokenIn != a.tokenIn
        ) revert PermitMismatch();
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(ORDER_PERMIT_TYPEHASH, permit)));
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecoverCalldata(digest, sig);
        if (err != ECDSA.RecoverError.NoError || !hasRole(PERMIT_SIGNER_ROLE, signer)) {
            revert InvalidPermitSigner(signer);
        }
        $.nonceUsed[permit.nonce] = true;
    }

    function _end(uint256 orderId, Order storage o, StopReason reason, uint64 effectiveEnd, uint256 billedRaw) private {
        uint256 billed = billedRaw;
        if (o.released > billed) {
            emit CompensationShortfall(orderId, uint128(o.released - billed));
            billed = o.released;
        }
        uint256 refund = uint256(o.amount) - billed - o.refunded;
        o.status = Status.Stopped;
        o.endedAt = uint64(block.timestamp);
        o.effectiveEnd = effectiveEnd;
        o.billed = uint128(billed);
        _bookRefund(o, refund);
        emit OrderStopped(orderId, uint8(reason), effectiveEnd, uint128(billed), uint128(refund), false);
        _send(o.buyer, refund);
    }

    function _cancel(uint256 orderId, Order storage o, bool byProvisioner) private {
        uint256 refund = uint256(o.amount) - o.released - o.refunded;
        o.status = Status.Cancelled;
        o.endedAt = uint64(block.timestamp);
        _bookRefund(o, refund);
        emit OrderCancelled(orderId, uint128(refund), byProvisioner);
        _send(o.buyer, refund);
    }

    /// @dev Books a refund against the order and the global liability (P4-01 shared helper).
    function _bookRefund(Order storage o, uint256 refund) private {
        o.refunded += uint128(refund);
        _s().outstanding -= refund;
    }

    function _release(uint256 orderId, Order storage o) private {
        uint256 gross = _releasable(o, block.timestamp);
        if (gross != 0) _payRelease(orderId, o, gross);
    }

    function _payRelease(uint256 orderId, Order storage o, uint256 gross) private {
        uint256 prev = o.released;
        uint256 next = prev + gross;
        uint256 fee = next * o.feeBps / BPS - prev * o.feeBps / BPS;
        uint256 net = gross - fee;
        o.released = uint128(next);
        _s().outstanding -= gross;
        uint256 duration = _duration(o);
        uint32 periodsPaid = uint32(next * duration / o.amount / o.billingUnitSeconds);
        emit Released(orderId, uint128(gross), uint128(net), uint128(fee), periodsPaid);
        _send(o.payout, net);
        _send(o.treasury, fee);
    }

    /// @dev Pays `amount` or records it as owed if the transfer fails (for example a blocklisted
    /// recipient), so exits and releases for other parties are never trapped.
    function _send(address to, uint256 amount) private {
        if (amount == 0) return;
        EscrowStorage storage $ = _s();
        if (!$.usdg.trySafeTransfer(to, amount)) {
            $.owed[to] += amount;
            $.totalOwed += amount;
            emit PaymentDeferred(to, amount);
        }
    }

    function _releasable(Order storage o, uint256 nowTs) private view returns (uint256) {
        uint256 upTo;
        if (o.status == Status.Active) {
            uint256 end = _endOf(o);
            if (nowTs >= end) {
                upTo = _endedReleasable(o, nowTs, end, o.amount);
            } else {
                upTo = nowTs >= uint256(o.startedAt) + o.releaseDelay ? _accruedAt(o, nowTs - o.releaseDelay) : 0;
            }
        } else if (o.status == Status.Stopped || o.status == Status.Completed) {
            upTo = _endedReleasable(o, nowTs, o.endedAt, o.billed);
        } else {
            return 0;
        }
        return upTo > o.released ? upTo - o.released : 0;
    }

    function _endedReleasable(Order storage o, uint256 nowTs, uint256 endedAt, uint256 billed)
        private
        view
        returns (uint256)
    {
        if (nowTs >= endedAt + o.disputeWindow) return billed;
        uint256 t = Math.min(nowTs, endedAt);
        if (t < uint256(o.startedAt) + o.releaseDelay) return 0;
        return Math.min(billed, _accruedAt(o, t - o.releaseDelay));
    }

    function _accruedAt(Order storage o, uint256 t) private view returns (uint256) {
        uint256 started = o.startedAt;
        if (started == 0 || t <= started) return 0;
        uint256 duration = _duration(o);
        uint256 elapsed = Math.min(t - started, duration);
        uint256 billable = elapsed - (elapsed % o.billingUnitSeconds);
        return uint256(o.amount) * billable / duration;
    }

    function _duration(Order storage o) private view returns (uint256) {
        return uint256(o.hours_) * HOUR;
    }

    function _endOf(Order storage o) private view returns (uint256) {
        return uint256(o.startedAt) + _duration(o);
    }

    function _order(uint256 orderId) private view returns (Order storage o) {
        o = _s().orders[orderId];
        if (o.status == Status.None) revert UnknownOrder(orderId);
    }

    /// @dev Shared status guard (P4-01): same errors and check order as the inlined form.
    function _expect(Order storage o, Status expected) private view {
        if (o.status != expected) revert BadStatus(o.status);
    }

    function _orderIn(uint256 orderId, Status expected) private view returns (Order storage o) {
        o = _order(orderId);
        _expect(o, expected);
    }

    function _buyerOrder(uint256 orderId) private view returns (Order storage o) {
        o = _order(orderId);
        if (msg.sender != o.buyer) revert NotBuyer();
    }

    function _setParams(Params calldata p) private {
        if (p.treasury == address(0)) revert ZeroAddress();
        if (
            p.feeBps > MAX_FEE_BPS || (p.billingUnitSeconds != 60 && p.billingUnitSeconds != 3600)
                || p.minBillUnits == 0 || uint256(p.minBillUnits) * p.billingUnitSeconds > HOUR || p.startTimeout < 60
                || p.startTimeout > 1 days || p.disputeWindow > 30 days || p.releaseDelay > 1 days || p.maxHours == 0
                || p.maxHours > 24 * 90 || p.maxOrderAmount == 0 || p.maxDailyPerBuyer < p.maxOrderAmount
        ) revert InvalidParams();
        _s().params = p;
        emit ParamsUpdated(p);
    }

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    function _s() private pure returns (EscrowStorage storage $) {
        assembly {
            $.slot := STORAGE_SLOT
        }
    }
}
