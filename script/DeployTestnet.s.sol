// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {VmSafe} from "forge-std/Vm.sol";
import {DeployBase} from "./DeployBase.s.sol";

/// @title DeployTestnet
/// @notice Deploys the candidate-v1 stack with MOCK assets to Robinhood Chain testnet 46630.
/// @dev Requires explicit developer authorization (Phase 3.7). Never run against mainnet: the chain
/// guard rejects any chain other than 46630. The developer broadcasts with an encrypted Foundry
/// keystore; private keys are never passed in environment variables, chat or command history:
///   forge script script/DeployTestnet.s.sol --rpc-url "$RPC_URL_PRIMARY" \
///     --account <testnet-deployer-account> --sender "$DEPLOYER_ADDRESS" --broadcast
/// Required public addresses (environment, no secrets): DEPLOYER_ADDRESS, TESTNET_GOVERNANCE_ADDRESS,
/// PROVISIONER_ADDRESS, ADMISSION_SIGNER_ADDRESS, TREASURY_ADDRESS. Optional: PROVIDER_PAYOUT_ADDRESS,
/// DIRECT_HOST_PAYOUT_ADDRESS, TESTNET_PAUSER_ADDRESS, TESTNET_TIMELOCK_DELAY_SECONDS.
/// Governance on testnet may be a single developer-controlled signer; the manifest records
/// `governanceIsContract=false` and the setup is labeled testnet-only, never a production multisig.
/// Business parameters are testnet fixtures (OQ-10/11/12/22), not approved policy.
contract DeployTestnet is DeployBase {
    function _expectedChainId() internal pure override returns (uint256) {
        return 46630;
    }

    function run() external returns (Deployment memory d) {
        require(block.chainid == 46630, "DeployTestnet: Robinhood Chain testnet 46630 only");
        Config memory c = config();
        d = _deploy(c);
        _assertDeployment(c, d);
        // Only a real broadcast produces the deployment manifest; simulations write a dry-run file so no
        // simulated address can be mistaken for a deployment record.
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        _writeManifest(
            broadcasting ? "deployments/46630.json" : "deployments/46630.dry-run.json",
            c,
            d,
            broadcasting
                ? "robinhood-testnet (mock assets, simulated supply, testnet-only governance)"
                : "robinhood-testnet DRY RUN (simulation only, nothing deployed)"
        );
    }

    /// @notice Resolved configuration, also used by the dry run to print the manifest.
    function config() public view returns (Config memory c) {
        c.deployer = vm.envAddress("DEPLOYER_ADDRESS");
        c.governance = vm.envAddress("TESTNET_GOVERNANCE_ADDRESS");
        c.pauser = vm.envOr("TESTNET_PAUSER_ADDRESS", c.governance);
        c.unpauser = c.governance;
        c.disputeResolver = c.governance;
        c.catalog = c.governance;
        c.provisioner = vm.envAddress("PROVISIONER_ADDRESS");
        c.admissionSigner = vm.envAddress("ADMISSION_SIGNER_ADDRESS");
        c.treasury = vm.envAddress("TREASURY_ADDRESS");
        c.payoutReseller = vm.envOr("PROVIDER_PAYOUT_ADDRESS", c.treasury);
        c.payoutDirect = vm.envOr("DIRECT_HOST_PAYOUT_ADDRESS", c.payoutReseller);
        c.timelockDelay = vm.envOr("TESTNET_TIMELOCK_DELAY_SECONDS", uint256(300));
        c.deployMocks = true;
        c.antRate = 150e6;
        c.venueLiquidity = 1_000_000e6;
        c.faucet = true;
        c.fixtureCatalog = true;
        c.params = _paramsFromEnv(c.treasury);
        require(c.deployer != c.governance, "deployer must differ from governance");
        require(c.deployer != c.provisioner && c.deployer != c.admissionSigner, "deployer must not be a hot key");
    }
}
