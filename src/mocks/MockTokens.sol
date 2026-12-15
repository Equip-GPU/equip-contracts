// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {MockERC20} from "./MockERC20.sol";

/// @title MockUSDG
/// @notice TESTNET AND LOCAL ONLY. Six-decimal stand-in for USDG. Not a stablecoin and has no value.
contract MockUSDG is MockERC20 {
    constructor(address admin) MockERC20("Mock USDG (EQUIP testnet, no value)", "mUSDG", 6, admin) {}
}

/// @title MockANT
/// @notice TESTNET AND LOCAL ONLY. Eighteen-decimal stand-in for a tokenized AI equity. It is not
/// the real ANT stock token, represents no share and has no value.
contract MockANT is MockERC20 {
    constructor(address admin) MockERC20("Mock ANT (EQUIP testnet, not a real stock token)", "mANT", 18, admin) {}
}
