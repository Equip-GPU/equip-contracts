// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ProviderRegistry} from "../src/ProviderRegistry.sol";
import {IProviderRegistry} from "../src/interfaces/IProviderRegistry.sol";
import {GpuEscrow} from "../src/GpuEscrow.sol";
import {IGpuEscrowTypes} from "../src/interfaces/IGpuEscrow.sol";
import {PayRouter} from "../src/PayRouter.sol";
import {MockUSDG, MockANT} from "../src/mocks/MockTokens.sol";
import {MockSwapRouter} from "../src/mocks/MockSwapRouter.sol";

/// @title DeployBase
/// @notice Shared deployment, governance handover, post-deployment assertions and registry output.
/// @dev Order: (mocks) -> TimelockController -> ProviderRegistry (+fixture catalog) -> GpuEscrow
/// implementation and proxy (initialized in the same transaction) -> PayRouter implementation and
/// proxy -> wiring -> role handover to the timelock -> deployer renounces every role. The deployer
/// never keeps a privileged role; `_assertDeployment` fails the script otherwise.
abstract contract DeployBase is Script {
    struct Config {
        address deployer;
        address governance;
        address pauser;
        address unpauser;
        address disputeResolver;
        address catalog;
        address provisioner;
        address admissionSigner;
        address treasury;
        address payoutReseller;
        address payoutDirect;
        uint256 timelockDelay;
        bool deployMocks;
        address usdg;
        uint256 antRate;
        uint256 venueLiquidity;
        bool faucet;
        bool fixtureCatalog;
        IGpuEscrowTypes.Params params;
        /// @dev Reuse an already deployed TimelockController instead of creating one
        /// (ADR-89). Zero deploys a new timelock. Validated in `_assertDeployment` and, on mainnet, in
        /// MainnetBase._rejectUnsafe.
        address existingTimelock;
        /// @dev PayRouter allowlist applied by the deployer before the admin role is handed to the
        /// timelock (real assets only; mock deployments configure their own venue). Empty skips it.
        address[] allowedTokens;
        address swapTarget;
        address swapSpender;
        bytes4 swapSelector;
    }

    struct Deployment {
        address timelock;
        address registry;
        address escrowImpl;
        address escrow;
        address routerImpl;
        address router;
        address usdg;
        address ant;
        address venue;
    }

    string internal constant CATALOG_PATH = "deployments/fixtures/catalog.json";

    function _paramsFromEnv(address treasury) internal view returns (IGpuEscrowTypes.Params memory p) {
        string memory mode = vm.envOr("BILLING_MODE", string("minute"));
        p = IGpuEscrowTypes.Params({
            treasury: treasury,
            feeBps: uint16(vm.envOr("PROTOCOL_FEE_BPS", uint256(800))),
            startTimeout: uint32(vm.envOr("START_TIMEOUT_SECONDS", uint256(1800))),
            disputeWindow: uint32(vm.envOr("DISPUTE_WINDOW_SECONDS", uint256(86_400))),
            releaseDelay: uint32(vm.envOr("RELEASE_DELAY_SECONDS", uint256(3600))),
            billingUnitSeconds: keccak256(bytes(mode)) == keccak256("hourly") ? 3600 : 60,
            minBillUnits: 1,
            maxHours: uint32(vm.envOr("MAX_ORDER_HOURS", uint256(720))),
            maxOrderAmount: uint128(vm.envOr("MAX_ORDER_AMOUNT_USDG", uint256(1000)) * 1e6),
            maxDailyPerBuyer: uint128(vm.envOr("DEPLOY_MAX_DAILY_PER_BUYER_USDG", uint256(5000)) * 1e6)
        });
    }

    function _deploy(Config memory c) internal returns (Deployment memory d) {
        vm.startBroadcast(c.deployer);
        if (c.deployMocks) {
            d.usdg = address(new MockUSDG(c.deployer));
            d.ant = address(new MockANT(c.deployer));
            d.venue = address(new MockSwapRouter(c.deployer));
        } else {
            d.usdg = c.usdg;
        }

        if (c.existingTimelock != address(0)) {
            d.timelock = c.existingTimelock;
        } else {
            address[] memory gov = new address[](1);
            gov[0] = c.governance;
            d.timelock = address(new TimelockController(c.timelockDelay, gov, gov, address(0)));
        }

        ProviderRegistry registry = new ProviderRegistry(c.deployer, c.deployer, c.pauser);
        d.registry = address(registry);
        if (c.fixtureCatalog) _registerFixtureCatalog(registry, c);

        d.escrowImpl = address(new GpuEscrow());
        d.escrow = address(
            new ERC1967Proxy(
                d.escrowImpl,
                abi.encodeCall(
                    GpuEscrow.initialize,
                    (
                        d.usdg,
                        d.registry,
                        c.params,
                        GpuEscrow.InitRoles({
                            admin: c.deployer,
                            pauser: c.pauser,
                            unpauser: c.unpauser,
                            provisioner: c.provisioner,
                            permitSigner: c.admissionSigner,
                            disputeResolver: c.disputeResolver
                        })
                    )
                )
            )
        );
        d.routerImpl = address(new PayRouter());
        d.router = address(
            new ERC1967Proxy(
                d.routerImpl,
                abi.encodeCall(
                    PayRouter.initialize,
                    (d.escrow, PayRouter.InitRoles({admin: c.deployer, pauser: c.pauser, unpauser: c.unpauser}))
                )
            )
        );

        GpuEscrow escrow = GpuEscrow(d.escrow);
        PayRouter router = PayRouter(d.router);
        escrow.grantRole(escrow.PAYMENT_SOURCE_ROLE(), d.router);

        if (c.deployMocks) {
            router.setAllowedToken(d.ant, true);
            router.setSwapTarget(d.venue, d.venue, MockSwapRouter.swap.selector);
            MockSwapRouter(d.venue).setRate(d.ant, d.usdg, c.antRate);
            MockUSDG(d.usdg).mint(d.venue, c.venueLiquidity);
            if (c.faucet) {
                MockUSDG(d.usdg).configureFaucet(true, 1_000e6, 1 days);
                MockANT(d.ant).configureFaucet(true, 10e18, 1 days);
            }
            _handOverMock(MockUSDG(d.usdg), c);
            _handOverMock(MockANT(d.ant), c);
            MockSwapRouter v = MockSwapRouter(d.venue);
            v.grantRole(v.DEFAULT_ADMIN_ROLE(), c.governance);
            v.grantRole(v.OPERATOR_ROLE(), c.governance);
            v.renounceRole(v.OPERATOR_ROLE(), c.deployer);
            v.renounceRole(v.DEFAULT_ADMIN_ROLE(), c.deployer);
        } else if (c.allowedTokens.length > 0) {
            // Pinned allowlist while the deployer is still admin, so no 48 h timelock round is needed.
            router.setSwapTarget(c.swapTarget, c.swapSpender, c.swapSelector);
            for (uint256 i; i < c.allowedTokens.length; ++i) {
                router.setAllowedToken(c.allowedTokens[i], true);
            }
        }

        // Governance handover: timelock becomes the only admin; deployer renounces everything.
        registry.grantRole(registry.DEFAULT_ADMIN_ROLE(), d.timelock);
        registry.grantRole(registry.CATALOG_ROLE(), c.catalog);
        registry.renounceRole(registry.CATALOG_ROLE(), c.deployer);
        registry.renounceRole(registry.DEFAULT_ADMIN_ROLE(), c.deployer);
        escrow.grantRole(escrow.DEFAULT_ADMIN_ROLE(), d.timelock);
        escrow.renounceRole(escrow.DEFAULT_ADMIN_ROLE(), c.deployer);
        router.grantRole(router.DEFAULT_ADMIN_ROLE(), d.timelock);
        router.renounceRole(router.DEFAULT_ADMIN_ROLE(), c.deployer);
        vm.stopBroadcast();
    }

    function _handOverMock(MockUSDG t, Config memory c) private {
        t.grantRole(t.DEFAULT_ADMIN_ROLE(), c.governance);
        t.grantRole(t.MINTER_ROLE(), c.governance);
        t.renounceRole(t.MINTER_ROLE(), c.deployer);
        t.renounceRole(t.DEFAULT_ADMIN_ROLE(), c.deployer);
    }

    function _handOverMock(MockANT t, Config memory c) private {
        t.grantRole(t.DEFAULT_ADMIN_ROLE(), c.governance);
        t.grantRole(t.MINTER_ROLE(), c.governance);
        t.renounceRole(t.MINTER_ROLE(), c.deployer);
        t.renounceRole(t.DEFAULT_ADMIN_ROLE(), c.deployer);
    }

    function _registerFixtureCatalog(ProviderRegistry registry, Config memory c) private {
        string memory json = vm.readFile(CATALOG_PATH);
        bytes32[] memory providerIds = vm.parseJsonBytes32Array(json, ".providerIds");
        uint256[] memory supply = vm.parseJsonUintArray(json, ".providerSupplyModels");
        string[] memory uris = vm.parseJsonStringArray(json, ".providerUris");
        for (uint256 i; i < providerIds.length; ++i) {
            address payout = supply[i] == 0 ? c.payoutReseller : c.payoutDirect;
            registry.registerProvider(providerIds[i], payout, IProviderRegistry.SupplyModel(supply[i]), uris[i]);
        }
        bytes32[] memory skuIds = vm.parseJsonBytes32Array(json, ".skuIds");
        uint256[] memory providerIndex = vm.parseJsonUintArray(json, ".skuProviderIndex");
        string[] memory prices = vm.parseJsonStringArray(json, ".skuPrices");
        string[] memory gpuTypes = vm.parseJsonStringArray(json, ".skuGpuTypes");
        uint256[] memory maxUnits = vm.parseJsonUintArray(json, ".skuMaxUnits");
        for (uint256 i; i < skuIds.length; ++i) {
            registry.setSku(
                skuIds[i],
                IProviderRegistry.Sku({
                    providerId: providerIds[providerIndex[i]],
                    pricePerUnitHour: uint128(vm.parseUint(prices[i])),
                    maxUnitsPerOrder: uint16(maxUnits[i]),
                    active: true,
                    gpuType: gpuTypes[i]
                })
            );
        }
    }

    /// @notice Post-deployment sanity checks. Reverts (failing the script) on any mismatch.
    function _assertDeployment(Config memory c, Deployment memory d) internal view {
        GpuEscrow escrow = GpuEscrow(d.escrow);
        PayRouter router = PayRouter(d.router);
        ProviderRegistry registry = ProviderRegistry(d.registry);
        TimelockController tl = TimelockController(payable(d.timelock));

        require(block.chainid == _expectedChainId(), "chain id mismatch");
        require(d.escrow.code.length > 0 && d.router.code.length > 0 && d.registry.code.length > 0, "missing code");
        require(_implementation(d.escrow) == d.escrowImpl, "escrow implementation slot");
        require(_implementation(d.router) == d.routerImpl, "router implementation slot");
        require(IERC20Metadata(d.usdg).decimals() == 6, "usdg decimals");
        require(escrow.usdg() == d.usdg && escrow.registry() == d.registry, "escrow wiring");
        require(router.escrow() == d.escrow && router.usdg() == d.usdg, "router wiring");
        require(escrow.treasury() == c.treasury, "treasury");
        require(keccak256(bytes(escrow.INTERFACE_VERSION())) == keccak256("candidate-v1"), "interface version");

        (, string memory name, string memory version, uint256 chainId, address verifying,,) = escrow.eip712Domain();
        require(keccak256(bytes(name)) == keccak256("EQUIP GpuEscrow"), "eip712 name");
        require(keccak256(bytes(version)) == keccak256("1"), "eip712 version");
        require(chainId == block.chainid && verifying == d.escrow, "eip712 domain");

        if (c.existingTimelock != address(0)) require(d.timelock == c.existingTimelock, "existing timelock not used");
        require(tl.getMinDelay() == c.timelockDelay, "timelock delay");
        require(tl.hasRole(tl.PROPOSER_ROLE(), c.governance) && tl.hasRole(tl.EXECUTOR_ROLE(), c.governance), "timelock roles");
        require(!tl.hasRole(tl.DEFAULT_ADMIN_ROLE(), c.deployer) || c.deployer == d.timelock, "timelock admin");
        require(!tl.hasRole(tl.PROPOSER_ROLE(), c.deployer) && !tl.hasRole(tl.EXECUTOR_ROLE(), c.deployer), "deployer has timelock role");

        if (!c.deployMocks && c.allowedTokens.length > 0) {
            PayRouter.SwapTarget memory st = router.swapTarget(c.swapTarget);
            require(st.enabled && st.spender == c.swapSpender && st.selector == c.swapSelector, "swap target");
            for (uint256 i; i < c.allowedTokens.length; ++i) {
                require(router.isTokenAllowed(c.allowedTokens[i]), "allowed token");
            }
        }

        require(escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), d.timelock), "escrow admin");
        require(router.hasRole(router.DEFAULT_ADMIN_ROLE(), d.timelock), "router admin");
        require(registry.hasRole(registry.DEFAULT_ADMIN_ROLE(), d.timelock), "registry admin");
        require(escrow.hasRole(escrow.PROVISIONER_ROLE(), c.provisioner), "provisioner role");
        require(escrow.hasRole(escrow.PERMIT_SIGNER_ROLE(), c.admissionSigner), "permit signer role");
        require(escrow.hasRole(escrow.PAYMENT_SOURCE_ROLE(), d.router), "payment source role");
        require(escrow.hasRole(escrow.PAUSER_ROLE(), c.pauser) && escrow.hasRole(escrow.UNPAUSER_ROLE(), c.unpauser), "pause roles");
        require(escrow.hasRole(escrow.DISPUTE_RESOLVER_ROLE(), c.disputeResolver), "resolver role");
        require(registry.hasRole(registry.CATALOG_ROLE(), c.catalog), "catalog role");

        // Separation of duties.
        require(c.provisioner != c.admissionSigner, "provisioner == admission signer");
        require(c.provisioner != c.governance && c.admissionSigner != c.governance, "hot key == governance");
        require(c.provisioner != c.treasury && c.admissionSigner != c.treasury, "hot key == treasury");
        require(!escrow.hasRole(escrow.PROVISIONER_ROLE(), c.admissionSigner), "admission signer has provisioner role");
        require(!escrow.hasRole(escrow.PERMIT_SIGNER_ROLE(), c.provisioner), "provisioner has permit role");

        // No lingering deployer privileges.
        if (c.deployer != c.governance) {
            bytes32[7] memory escrowRoles = [
                escrow.DEFAULT_ADMIN_ROLE(),
                escrow.PAUSER_ROLE(),
                escrow.UNPAUSER_ROLE(),
                escrow.PROVISIONER_ROLE(),
                escrow.PERMIT_SIGNER_ROLE(),
                escrow.PAYMENT_SOURCE_ROLE(),
                escrow.DISPUTE_RESOLVER_ROLE()
            ];
            for (uint256 i; i < escrowRoles.length; ++i) {
                require(!escrow.hasRole(escrowRoles[i], c.deployer), "deployer keeps escrow role");
            }
            require(!router.hasRole(router.DEFAULT_ADMIN_ROLE(), c.deployer), "deployer keeps router admin");
            require(!router.hasRole(router.PAUSER_ROLE(), c.deployer), "deployer keeps router pauser");
            require(!registry.hasRole(registry.DEFAULT_ADMIN_ROLE(), c.deployer), "deployer keeps registry admin");
            require(!registry.hasRole(registry.CATALOG_ROLE(), c.deployer), "deployer keeps catalog");
            if (c.deployMocks) {
                require(!MockUSDG(d.usdg).hasRole(MockUSDG(d.usdg).MINTER_ROLE(), c.deployer), "deployer keeps mUSDG minter");
                require(!MockANT(d.ant).hasRole(MockANT(d.ant).MINTER_ROLE(), c.deployer), "deployer keeps mANT minter");
            }
        }
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _expectedChainId() internal view virtual returns (uint256);

    function _writeManifest(string memory path, Config memory c, Deployment memory d, string memory label) internal {
        string memory k = "deployment";
        vm.serializeString(k, "label", label);
        vm.serializeString(k, "interfaceVersion", "candidate-v1");
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeBool(k, "mockAssets", c.deployMocks);
        vm.serializeBool(k, "governanceIsContract", c.governance.code.length > 0);
        vm.serializeAddress(k, "timelock", d.timelock);
        vm.serializeUint(k, "timelockDelay", c.timelockDelay);
        vm.serializeAddress(k, "governance", c.governance);
        vm.serializeAddress(k, "pauser", c.pauser);
        vm.serializeAddress(k, "unpauser", c.unpauser);
        vm.serializeAddress(k, "disputeResolver", c.disputeResolver);
        vm.serializeAddress(k, "catalog", c.catalog);
        vm.serializeAddress(k, "provisioner", c.provisioner);
        vm.serializeAddress(k, "admissionSigner", c.admissionSigner);
        vm.serializeAddress(k, "treasury", c.treasury);
        vm.serializeAddress(k, "ProviderRegistry", d.registry);
        vm.serializeAddress(k, "GpuEscrowImplementation", d.escrowImpl);
        vm.serializeAddress(k, "GpuEscrow", d.escrow);
        vm.serializeAddress(k, "PayRouterImplementation", d.routerImpl);
        vm.serializeAddress(k, "PayRouter", d.router);
        vm.serializeAddress(k, "MockANT", d.ant);
        vm.serializeAddress(k, "MockSwapRouter", d.venue);
        string memory out = vm.serializeAddress(k, "USDG", d.usdg);
        vm.writeJson(out, path);
        console2.log("Deployment manifest written to", path);
    }
}
