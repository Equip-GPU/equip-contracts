// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";

interface ISafeProxyFactory {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface ISafeAdmin {
    function enableModule(address module) external;
    function setGuard(address guard) external;
    function setFallbackHandler(address handler) external;
}

/// @notice Installs the real Safe v1.4.1 runtime bytecode (fetched read-only from Robinhood Chain 4663,
/// codehash-equal to Ethereum mainnet; test/fixtures/safe-v1.4.1) at the canonical addresses and creates
/// real Safe proxies through the canonical factory. Used by SafeValidator and deployment guard tests and
/// by nothing else. No network access.
abstract contract SafeFixture is Test {
    address internal constant SAFE_L2 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address internal constant SAFE_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant SAFE_FALLBACK = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;
    uint256 private _saltNonce;

    function _hex(string memory name) private view returns (bytes memory) {
        string memory raw = vm.readFile(string.concat("test/fixtures/safe-v1.4.1/", name));
        return vm.parseBytes(vm.trim(raw));
    }

    function installSafeV141() internal {
        vm.etch(SAFE_L2, _hex("SafeL2.runtime.hex"));
        vm.etch(SAFE_FACTORY, _hex("SafeProxyFactory.runtime.hex"));
        vm.etch(SAFE_FALLBACK, _hex("CompatibilityFallbackHandler.runtime.hex"));
    }

    function createSafe(address[] memory owners, uint256 threshold) internal returns (address) {
        bytes memory init = abi.encodeWithSignature(
            "setup(address[],uint256,address,bytes,address,address,uint256,address)",
            owners,
            threshold,
            address(0),
            bytes(""),
            SAFE_FALLBACK,
            address(0),
            uint256(0),
            address(0)
        );
        return ISafeProxyFactory(SAFE_FACTORY).createProxyWithNonce(SAFE_L2, init, ++_saltNonce);
    }

    function owners(uint256 n, string memory tag) internal returns (address[] memory o) {
        o = new address[](n);
        for (uint256 i; i < n; ++i) {
            o[i] = makeAddr(string.concat(tag, vm.toString(i)));
        }
    }
}
