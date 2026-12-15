// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/// @title MockERC20
/// @notice TESTNET AND LOCAL ONLY. Mintable test token with a rate-limited faucet and an admin
/// blocklist that simulates transfer restrictions of real regulated tokens.
/// @dev Never deploy to mainnet: the mainnet deployment script rejects this bytecode. Minting is
/// restricted to MINTER_ROLE; the faucet is disabled by default and capped per call and per cooldown.
abstract contract MockERC20 is ERC20, AccessControl {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    /// @notice Always true. Lets deployment scripts and the backend reject mock assets on mainnet.
    bool public constant IS_TEST_TOKEN = true;

    uint8 private immutable _decimals;
    uint256 public faucetAmount;
    uint256 public faucetCooldown;
    bool public faucetEnabled;
    mapping(address account => uint256) public lastFaucetAt;
    mapping(address account => bool) public blocked;

    error FaucetDisabled();
    error FaucetCooldown(uint256 availableAt);
    error Blocked(address account);

    event FaucetConfigured(bool enabled, uint256 amount, uint256 cooldown);
    event BlockedSet(address indexed account, bool blocked);

    constructor(string memory name_, string memory symbol_, uint8 decimals_, address admin) ERC20(name_, symbol_) {
        _decimals = decimals_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(MINTER_ROLE, admin);
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) {
        _mint(to, amount);
    }

    /// @notice Mints `faucetAmount` to the caller at most once per cooldown, when enabled.
    function faucet() external {
        if (!faucetEnabled) revert FaucetDisabled();
        uint256 next = lastFaucetAt[msg.sender] + faucetCooldown;
        if (lastFaucetAt[msg.sender] != 0 && block.timestamp < next) revert FaucetCooldown(next);
        lastFaucetAt[msg.sender] = block.timestamp;
        _mint(msg.sender, faucetAmount);
    }

    function configureFaucet(bool enabled, uint256 amount, uint256 cooldown) external onlyRole(DEFAULT_ADMIN_ROLE) {
        faucetEnabled = enabled;
        faucetAmount = amount;
        faucetCooldown = cooldown;
        emit FaucetConfigured(enabled, amount, cooldown);
    }

    /// @notice Simulates an issuer blocklist (transfers from or to a blocked account revert).
    function setBlocked(address account, bool isBlocked) external onlyRole(DEFAULT_ADMIN_ROLE) {
        blocked[account] = isBlocked;
        emit BlockedSet(account, isBlocked);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert Blocked(from);
        if (blocked[to]) revert Blocked(to);
        super._update(from, to, value);
    }
}
