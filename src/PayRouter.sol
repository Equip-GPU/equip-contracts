// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {IGpuEscrow, IGpuEscrowTypes} from "./interfaces/IGpuEscrow.sol";

/// @title PayRouter
/// @notice Swaps an allowlisted stock token into USDG through an allowlisted swap target and creates
/// a GpuEscrow order in one transaction (ARCHITECTURE.md §9.4, ADR-47, interface candidate-v1).
/// @dev Paying with a stock token sells the tokens spent; it is not borrowing and does not keep
/// exposure to the asset. Sequence: deadline, allowlists and selector checks; registry price via
/// the escrow; pull exactly maxAmountIn (fee-on-transfer rejected); exact temporary allowance to the
/// allowlisted spender; call the target with value 0; reset the allowance; compute this
/// transaction's balance deltas; require usdgOut >= max(amount, minUsdgOut); exact allowance to the
/// escrow; createOrderFor(msg.sender, ...) with the buyer's OrderPermit (paymentPath 1, tokenIn
/// bound); refund only this transaction's unused input and excess USDG. Pre-existing or unsolicited
/// balances are never paid out and there is no global zero-balance requirement (griefing).
contract PayRouter is Initializable, AccessControlUpgradeable, PausableUpgradeable, UUPSUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    string public constant INTERFACE_VERSION = "candidate-v1";

    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");

    struct PayParams {
        address tokenIn;
        uint256 maxAmountIn;
        bytes32 skuId;
        uint16 units;
        uint32 hours_;
        uint128 maxPricePerUnitHour;
        address swapTarget;
        bytes swapData;
        uint256 minUsdgOut;
        uint64 deadline;
    }

    /// @notice Allowlisted swap target: the allowance spender and the only permitted selector.
    struct SwapTarget {
        address spender;
        bytes4 selector;
        bool enabled;
    }

    struct InitRoles {
        address admin;
        address pauser;
        address unpauser;
    }

    /// @custom:storage-location erc7201:equip.storage.PayRouter
    struct RouterStorage {
        IGpuEscrow escrow;
        IERC20 usdg;
        mapping(address token => bool) allowedToken;
        mapping(address target => SwapTarget) swapTargets;
    }

    // keccak256(abi.encode(uint256(keccak256("equip.storage.PayRouter")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE_SLOT = 0x40f1aad1b8985ea3e5d5f4bdbcb81eb57f1e6b3735d7021e627de5cd4e3f5b00;

    error ZeroAddress();
    error DeadlinePassed(uint64 deadline);
    error TokenNotAllowed(address token);
    error SwapTargetNotAllowed(address target);
    error SelectorNotAllowed(bytes4 selector);
    error InvalidSwapTarget();
    error InputMismatch(uint256 expected, uint256 received);
    error InsufficientOutput(uint256 out, uint256 required);
    error ExcessInputSpent(uint256 spent, uint256 maxAmountIn);
    error BalanceInvariant();
    error AllowanceNotCleared();

    event PaidWithToken(
        uint256 indexed orderId,
        address indexed buyer,
        address indexed tokenIn,
        uint256 amountIn,
        uint256 usdgOut,
        uint256 tokenRefund,
        uint256 usdgRefund
    );
    event TokenAllowed(address indexed token, bool allowed);
    event SwapTargetSet(address indexed target, address spender, bytes4 selector, bool enabled);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the proxy in its deployment transaction.
    function initialize(address escrow_, InitRoles calldata r) external initializer {
        if (escrow_ == address(0) || r.admin == address(0) || r.pauser == address(0) || r.unpauser == address(0)) {
            revert ZeroAddress();
        }
        __AccessControl_init();
        __Pausable_init();
        RouterStorage storage $ = _s();
        $.escrow = IGpuEscrow(escrow_);
        $.usdg = IERC20(IGpuEscrow(escrow_).usdg());
        _grantRole(DEFAULT_ADMIN_ROLE, r.admin);
        _grantRole(PAUSER_ROLE, r.pauser);
        _grantRole(UNPAUSER_ROLE, r.unpauser);
    }

    /// @notice Pays for an order with an allowlisted token. The buyer is always msg.sender.
    /// @param p Swap and order parameters. `swapData` must start with the target's allowlisted selector.
    /// @param permit Buyer's OrderPermit with paymentPath 1 and tokenIn == p.tokenIn.
    /// @param sig Admission signature over the permit.
    function payWithToken(PayParams calldata p, IGpuEscrowTypes.OrderPermit calldata permit, bytes calldata sig)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 orderId)
    {
        RouterStorage storage $ = _s();
        if (block.timestamp > p.deadline) revert DeadlinePassed(p.deadline);
        if (!$.allowedToken[p.tokenIn]) revert TokenNotAllowed(p.tokenIn);
        SwapTarget memory t = $.swapTargets[p.swapTarget];
        if (!t.enabled) revert SwapTargetNotAllowed(p.swapTarget);
        if (p.swapData.length < 4 || bytes4(p.swapData[:4]) != t.selector) {
            revert SelectorNotAllowed(p.swapData.length < 4 ? bytes4(0) : bytes4(p.swapData[:4]));
        }

        Ctx memory c;
        c.amount = $.escrow.quoteAmount(p.skuId, p.units, p.hours_, p.maxPricePerUnitHour);
        c.spender = t.spender;
        _swap($, p, c);

        $.usdg.forceApprove(address($.escrow), c.amount);
        orderId = $.escrow.createOrderFor(
            msg.sender,
            p.skuId,
            p.units,
            p.hours_,
            p.maxPricePerUnitHour,
            uint8(IGpuEscrowTypes.Source.Router),
            p.tokenIn,
            permit,
            sig
        );
        _settle($, p, c, orderId);
    }

    /// @dev Per-transaction accounting context (keeps payWithToken within the stack limit).
    struct Ctx {
        uint256 amount;
        uint256 tokenBefore;
        uint256 usdgBefore;
        uint256 usdgOut;
        uint256 tokenLeft;
        address spender;
    }

    function _swap(RouterStorage storage $, PayParams calldata p, Ctx memory c) private {
        IERC20 tokenIn = IERC20(p.tokenIn);
        c.tokenBefore = tokenIn.balanceOf(address(this));
        c.usdgBefore = $.usdg.balanceOf(address(this));

        tokenIn.safeTransferFrom(msg.sender, address(this), p.maxAmountIn);
        uint256 received = tokenIn.balanceOf(address(this)) - c.tokenBefore;
        if (received != p.maxAmountIn) revert InputMismatch(p.maxAmountIn, received);

        tokenIn.forceApprove(c.spender, p.maxAmountIn);
        Address.functionCall(p.swapTarget, p.swapData);
        tokenIn.forceApprove(c.spender, 0);

        uint256 tokenAfter = tokenIn.balanceOf(address(this));
        uint256 usdgAfter = $.usdg.balanceOf(address(this));
        if (usdgAfter < c.usdgBefore || tokenAfter < c.tokenBefore) revert BalanceInvariant();
        c.usdgOut = usdgAfter - c.usdgBefore;
        c.tokenLeft = tokenAfter - c.tokenBefore;
        if (c.tokenLeft > p.maxAmountIn) revert ExcessInputSpent(c.tokenLeft, p.maxAmountIn);
        uint256 required = c.amount > p.minUsdgOut ? c.amount : p.minUsdgOut;
        if (c.usdgOut < required) revert InsufficientOutput(c.usdgOut, required);
    }

    function _settle(RouterStorage storage $, PayParams calldata p, Ctx memory c, uint256 orderId) private {
        IERC20 tokenIn = IERC20(p.tokenIn);
        if ($.usdg.allowance(address(this), address($.escrow)) != 0) revert AllowanceNotCleared();
        if (tokenIn.allowance(address(this), c.spender) != 0) revert AllowanceNotCleared();

        uint256 usdgRefund = c.usdgOut - c.amount;
        if (c.tokenLeft != 0) tokenIn.safeTransfer(msg.sender, c.tokenLeft);
        if (usdgRefund != 0) $.usdg.safeTransfer(msg.sender, usdgRefund);

        if (tokenIn.balanceOf(address(this)) != c.tokenBefore || $.usdg.balanceOf(address(this)) != c.usdgBefore) {
            revert BalanceInvariant();
        }
        emit PaidWithToken(orderId, msg.sender, p.tokenIn, p.maxAmountIn - c.tokenLeft, c.usdgOut, c.tokenLeft, usdgRefund);
    }

    // ---------------------------------------------------------------- admin

    /// @notice Allows or disallows an input token (timelocked admin).
    function setAllowedToken(address token, bool allowed) external onlyRole(DEFAULT_ADMIN_ROLE) {
        RouterStorage storage $ = _s();
        if (token == address(0) || token == address($.usdg) || token == address($.escrow)) revert InvalidSwapTarget();
        if (allowed && $.swapTargets[token].enabled) revert InvalidSwapTarget();
        $.allowedToken[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    /// @notice Fast kill switch for an input token.
    function disableToken(address token) external onlyRole(PAUSER_ROLE) {
        _s().allowedToken[token] = false;
        emit TokenAllowed(token, false);
    }

    /// @notice Allowlists a swap target with its allowance spender and the single permitted selector.
    /// @dev The target and spender can never be USDG, the escrow, this router or an allowed input token.
    function setSwapTarget(address target, address spender, bytes4 selector) external onlyRole(DEFAULT_ADMIN_ROLE) {
        RouterStorage storage $ = _s();
        if (target == address(0) || spender == address(0) || selector == bytes4(0)) revert ZeroAddress();
        if (
            target == address($.usdg) || target == address($.escrow) || target == address(this)
                || spender == address($.usdg) || spender == address($.escrow) || spender == address(this)
                || $.allowedToken[target] || $.allowedToken[spender]
        ) revert InvalidSwapTarget();
        $.swapTargets[target] = SwapTarget({spender: spender, selector: selector, enabled: true});
        emit SwapTargetSet(target, spender, selector, true);
    }

    /// @notice Disables a swap target (admin or pauser).
    function disableSwapTarget(address target) external {
        if (!hasRole(DEFAULT_ADMIN_ROLE, msg.sender) && !hasRole(PAUSER_ROLE, msg.sender)) {
            revert AccessControlUnauthorizedAccount(msg.sender, PAUSER_ROLE);
        }
        SwapTarget storage t = _s().swapTargets[target];
        t.enabled = false;
        emit SwapTargetSet(target, t.spender, t.selector, false);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    /// @notice Moves tokens stranded in the router (unsolicited transfers) to the escrow treasury.
    /// @dev nonReentrant, so it can never run while a payment is executing. The router holds no
    /// user funds or escrow liabilities between transactions.
    function rescue(address token, uint256 amount) external nonReentrant onlyRole(DEFAULT_ADMIN_ROLE) {
        address to = _s().escrow.treasury();
        emit Rescued(token, to, amount);
        IERC20(token).safeTransfer(to, amount);
    }

    // ---------------------------------------------------------------- views

    function escrow() external view returns (address) {
        return address(_s().escrow);
    }

    function usdg() external view returns (address) {
        return address(_s().usdg);
    }

    function isTokenAllowed(address token) external view returns (bool) {
        return _s().allowedToken[token];
    }

    function swapTarget(address target) external view returns (SwapTarget memory) {
        return _s().swapTargets[target];
    }

    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    function _s() private pure returns (RouterStorage storage $) {
        assembly {
            $.slot := STORAGE_SLOT
        }
    }
}
