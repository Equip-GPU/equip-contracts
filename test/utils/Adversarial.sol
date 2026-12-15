// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PayRouter} from "../../src/PayRouter.sol";
import {IGpuEscrowTypes} from "../../src/interfaces/IGpuEscrow.sol";

/// @notice Token that burns 1% on every transfer (fee-on-transfer); PayRouter must reject it.
contract FeeOnTransferToken is ERC20 {
    constructor() ERC20("Fee Token", "FEE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @notice Token that re-enters PayRouter during transferFrom.
contract ReentrantToken is ERC20 {
    PayRouter public router;
    bool public armed;

    constructor() ERC20("Reentrant", "RE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(PayRouter r) external {
        router = r;
        armed = true;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (armed) {
            armed = false;
            PayRouter.PayParams memory p;
            IGpuEscrowTypes.OrderPermit memory permit;
            router.payWithToken(p, permit, "");
        }
        return super.transferFrom(from, to, value);
    }
}

/// @notice Swap target that tries to pull more than approved or to drain the router.
contract MaliciousSwapTarget {
    function swap(address token, address from, uint256 amount) external {
        IERC20(token).transferFrom(from, address(this), amount);
    }

    function steal(address token, address from, uint256 amount) external {
        IERC20(token).transferFrom(from, address(this), amount);
    }
}

/// @notice Swap target that sends extra input tokens back to the router during the swap.
contract RefundingSwapTarget {
    function swap(address token, address router, uint256 extra) external {
        IERC20(token).transfer(router, extra);
    }
}

/// @notice Six-decimal token that burns 1% on transfer, used as a broken settlement token.
contract FeeOnTransferUsd is FeeOnTransferToken {
    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// @notice Token with admin-style slashing, so a swap target can shrink the router's balance.
contract SlashableToken is ERC20 {
    constructor() ERC20("Slashable", "SL") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function slash(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @notice Swap target that slashes the router's input balance below its starting value.
contract SlashingSwapTarget {
    function swap(address token, address router, uint256 amount) external {
        SlashableToken(token).slash(router, amount);
    }
}

/// @notice Token whose approve(spender, 0) is ignored once an allowance exists.
contract StickyApprovalToken is ERC20 {
    constructor() ERC20("Sticky", "ST") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function approve(address spender, uint256 value) public override returns (bool) {
        if (value == 0 && allowance(msg.sender, spender) != 0) return true;
        return super.approve(spender, value);
    }
}

/// @notice Token whose transfer() reports success without moving funds when armed.
contract LyingTransferToken is ERC20 {
    bool public lie;

    constructor() ERC20("Liar", "LIE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setLie(bool v) external {
        lie = v;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (lie) return true;
        return super.transfer(to, value);
    }
}

/// @notice Swap target that pulls part of the input and pays a fixed USDG amount.
contract PartialPullSwapTarget {
    function swap(address tokenIn, address usdg, address router, uint256 pull, uint256 pay) external {
        IERC20(tokenIn).transferFrom(router, address(this), pull);
        IERC20(usdg).transfer(router, pay);
    }
}

/// @notice Escrow stand-in that never pulls the approved USDG.
contract NonPullingEscrow {
    address public usdg;
    address public treasury;

    constructor(address usdg_) {
        usdg = usdg_;
        treasury = msg.sender;
    }

    function quoteAmount(bytes32, uint16, uint32, uint128) external pure returns (uint128) {
        return 1e6;
    }

    function createOrderFor(
        address,
        bytes32,
        uint16,
        uint32,
        uint128,
        uint8,
        address,
        IGpuEscrowTypes.OrderPermit calldata,
        bytes calldata
    ) external pure returns (uint256) {
        return 1;
    }
}
