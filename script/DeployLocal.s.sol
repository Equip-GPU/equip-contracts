// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {DeployBase} from "./DeployBase.s.sol";

/// @title DeployLocal
/// @notice Deploys the full candidate-v1 stack with mock assets on a local Anvil chain (31337).
/// @dev Uses Anvil's well-known development accounts, which are public and hold no value:
/// 0 deployer, 1 governance, 2 provisioner, 3 admission signer, 4 treasury, 5 reseller payout,
/// 6 direct-host payout. Run with an unlocked sender, for example:
///   forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --unlocked \
///     --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
/// The timelock delay is 0 on local chains only so tests can execute admin calls immediately.
contract DeployLocal is DeployBase {
    function _expectedChainId() internal pure override returns (uint256) {
        return 31337;
    }

    function run() external returns (Deployment memory d) {
        require(block.chainid == 31337, "DeployLocal: chain 31337 only");
        Config memory c;
        c.deployer = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
        c.governance = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
        c.pauser = c.governance;
        c.unpauser = c.governance;
        c.disputeResolver = c.governance;
        c.catalog = c.governance;
        c.provisioner = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
        c.admissionSigner = 0x90F79bf6EB2c4f870365E785982E1f101E93b906;
        c.treasury = 0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65;
        c.payoutReseller = 0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc;
        c.payoutDirect = 0x976EA74026E726554dB657fA54763abd0C3a0aa9;
        c.timelockDelay = 0;
        c.deployMocks = true;
        c.antRate = 150e6;
        c.venueLiquidity = 10_000_000e6;
        c.faucet = true;
        c.fixtureCatalog = true;
        c.params = _paramsFromEnv(c.treasury);
        d = _deploy(c);
        _assertDeployment(c, d);
        _writeManifest("deployments/31337.json", c, d, "local-anvil (mock assets, simulated supply)");
    }
}
