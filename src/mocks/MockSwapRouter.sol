// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MockSwapRouter
/// @notice TESTNET AND LOCAL ONLY. Deterministic swap venue for PayRouter tests. It plays the role
/// of an allowance-holder style target: the swap target is also the allowance spender. It is not
/// 0x and its quotes are not market prices.
/// @dev `rate[tokenIn][tokenOut]` is the amount of tokenOut base units paid per 1e18 base units of
/// tokenIn. Failure modes reproduce slippage, partial fills, misdirected output, reverts and
/// attempts to pull more than the approved amount.
contract MockSwapRouter is AccessControl {
    using SafeERC20 for IERC20;

    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bool public constant IS_TEST_VENUE = true;

    enum Mode {
        Normal,
        PartialFill,
        ShortOutput,
        Revert,
        WrongRecipient,
        PullExtra
    }

    mapping(address tokenIn => mapping(address tokenOut => uint256)) public rate;
    Mode public mode;
    /// @notice Fraction of the input actually used in PartialFill mode, in basis points.
    uint16 public partialFillBps = 5_000;
    address public sink;

    error Expired(uint64 deadline);
    error NoRate();
    error Slippage(uint256 out, uint256 minOut);
    error ForcedRevert();

    event RateSet(address indexed tokenIn, address indexed tokenOut, uint256 rate);
    event ModeSet(Mode mode);
    event Swapped(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, address recipient);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(OPERATOR_ROLE, admin);
        sink = admin;
    }

    function setRate(address tokenIn, address tokenOut, uint256 newRate) external onlyRole(OPERATOR_ROLE) {
        rate[tokenIn][tokenOut] = newRate;
        emit RateSet(tokenIn, tokenOut, newRate);
    }

    function setMode(Mode newMode) external onlyRole(OPERATOR_ROLE) {
        mode = newMode;
        emit ModeSet(newMode);
    }

    function setPartialFillBps(uint16 bps) external onlyRole(OPERATOR_ROLE) {
        partialFillBps = bps;
    }

    /// @notice Quote: output for an exact input.
    function quoteOut(address tokenIn, address tokenOut, uint256 amountIn) public view returns (uint256) {
        uint256 r = rate[tokenIn][tokenOut];
        if (r == 0) revert NoRate();
        return Math.mulDiv(amountIn, r, 1e18);
    }

    /// @notice Quote: input needed for an exact output (rounded up).
    function quoteIn(address tokenIn, address tokenOut, uint256 amountOut) external view returns (uint256) {
        uint256 r = rate[tokenIn][tokenOut];
        if (r == 0) revert NoRate();
        return Math.mulDiv(amountOut, 1e18, r, Math.Rounding.Ceil);
    }

    /// @notice Swaps up to `amountIn` of tokenIn from msg.sender into tokenOut for `recipient`.
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint64 deadline
    ) external returns (uint256 amountOut) {
        if (block.timestamp > deadline) revert Expired(deadline);
        Mode m = mode;
        if (m == Mode.Revert) revert ForcedRevert();
        uint256 used = amountIn;
        if (m == Mode.PartialFill) used = Math.mulDiv(amountIn, partialFillBps, 10_000);
        if (m == Mode.PullExtra) used = amountIn + 1;
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), used);
        amountOut = quoteOut(tokenIn, tokenOut, used);
        if (m == Mode.ShortOutput) amountOut = amountOut / 2;
        else if (amountOut < minAmountOut) revert Slippage(amountOut, minAmountOut);
        address to = m == Mode.WrongRecipient ? sink : recipient;
        IERC20(tokenOut).safeTransfer(to, amountOut);
        emit Swapped(tokenIn, tokenOut, used, amountOut, to);
    }
}
