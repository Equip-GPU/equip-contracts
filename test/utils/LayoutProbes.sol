// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {GpuEscrow} from "../../src/GpuEscrow.sol";
import {PayRouter} from "../../src/PayRouter.sol";

/// @notice Compile-only probes that expose the ERC-7201 namespaced structs as ordinary state, so
/// `forge inspect <Probe> storageLayout` reports their field order, offsets and types.
/// `scripts/check-storage-layout.mjs` compares that output with `contracts/layout/*.json`.
/// Never deployed.
contract GpuEscrowLayoutProbe {
    GpuEscrow.EscrowStorage internal s;
}

contract PayRouterLayoutProbe {
    PayRouter.RouterStorage internal s;
}
