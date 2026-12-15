// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @dev Minimal Safe v1.4.1 read interface (no Safe dependency is vendored).
interface ISafeRead {
    function VERSION() external view returns (string memory);
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function getModulesPaginated(address start, uint256 pageSize)
        external
        view
        returns (address[] memory array, address next);
    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);
}

/// @title SafeValidator
/// @notice Canonical Safe v1.4.1 validation for mainnet governance (Phase 4, gaps G2/G3, P4-04).
/// @dev Replaces the Phase 3 `code.length > 0` check. A governance, pauser or operations address is
/// accepted only if it is a canonical Safe v1.4.1 proxy (runtime codehash) pointing at a canonical
/// singleton, with the expected threshold and owners, no modules, no guard, a canonical (or empty)
/// fallback handler, and owners that are plain EOAs: no contract code and no EIP-7702 delegation
/// designator (code `0xef0100 || address`), and none of the publicly known development keys.
/// Codehashes and addresses: safe-global/safe-deployments v1.4.1, verified read-only on 4663 and
/// equal to Ethereum mainnet (docs/evidence/phase-4/external-deps-4663.json, block 127988253).
abstract contract SafeValidator {
    address internal constant SAFE_L2_SINGLETON_141 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address internal constant SAFE_SINGLETON_141 = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant SAFE_PROXY_FACTORY_141 = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant SAFE_FALLBACK_HANDLER_141 = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;
    bytes32 internal constant SAFE_L2_SINGLETON_141_CODEHASH =
        0xb1f926978a0f44a2c0ec8fe822418ae969bd8c3f18d61e5103100339894f81ff;
    bytes32 internal constant SAFE_SINGLETON_141_CODEHASH =
        0x1fe2df852ba3299d6534ef416eefa406e56ced995bca886ab7a553e6d0c5e1c4;
    bytes32 internal constant SAFE_FALLBACK_HANDLER_141_CODEHASH =
        0x7c6007a5d711cea8dfd5d91f5940ec29c7f200fe511eb1fc1397b367af3c42f9;
    /// @dev Runtime codehash of a SafeProxy created by the v1.4.1 factory (the singleton lives in
    /// storage slot 0, so every v1.4.1 proxy shares this runtime). Computed by executing the creation code returned
    /// by the 4663 factory's proxyCreationCode(); pinned by SafeValidator.t.sol.
    bytes32 internal constant SAFE_PROXY_141_RUNTIME_CODEHASH =
        0xd7d408ebcd99b2b70be43e20253d6d92a8ea8fab29bd3be7f55b10032331fb4c;

    address internal constant SENTINEL = address(0x1);
    // keccak256("guard_manager.guard.address")
    bytes32 internal constant GUARD_SLOT = 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
    // keccak256("fallback_manager.handler.address")
    bytes32 internal constant FALLBACK_HANDLER_SLOT = 0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;

    struct SafeExpectation {
        string label;
        uint256 minThreshold;
        /// @dev Exact expected owners (any order). Empty = only the structural checks (dry run).
        address[] owners;
        /// @dev Exact expected threshold. Zero = only the minimum.
        uint256 threshold;
    }

    function _readSlot(address safe, bytes32 slot) internal view returns (bytes32 v) {
        bytes memory raw = ISafeRead(safe).getStorageAt(uint256(slot), 1);
        require(raw.length == 32, "safe storage read");
        assembly {
            v := mload(add(raw, 32))
        }
    }

    /// @notice True for an address with no code; false for contracts and EIP-7702 delegated EOAs.
    function _isPlainEoa(address a) internal view returns (bool) {
        return a.code.length == 0;
    }

    function _isEip7702Delegated(address a) internal view returns (bool) {
        bytes memory c = a.code;
        return c.length == 23 && c[0] == 0xef && c[1] == 0x01 && c[2] == 0x00;
    }

    /// @notice Publicly known development keys (Anvil/Hardhat default mnemonic accounts 0-9).
    function _isKnownDevKey(address a) internal pure returns (bool) {
        return a == 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 || a == 0x70997970C51812dc3A010C7d01b50e0d17dc79C8
            || a == 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC || a == 0x90F79bf6EB2c4f870365E785982E1f101E93b906
            || a == 0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65 || a == 0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc
            || a == 0x976EA74026E726554dB657fA54763abd0C3a0aa9 || a == 0x14dC79964da2C08b23698B3D3cc7Ca32193d9955
            || a == 0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f || a == 0xa0Ee7A142d267C1f36714E4a8F75612F20a79720;
    }

    /// @notice Reverts unless `safe` is a canonical, correctly configured Safe v1.4.1.
    function _validateSafe(address safe, SafeExpectation memory e) internal view {
        require(safe.code.length > 0, string.concat(e.label, ": not a contract"));
        require(safe.codehash == SAFE_PROXY_141_RUNTIME_CODEHASH, string.concat(e.label, ": not a canonical Safe v1.4.1 proxy"));
        address singleton = address(uint160(uint256(_readSlot(safe, bytes32(0)))));
        require(
            (singleton == SAFE_L2_SINGLETON_141 && singleton.codehash == SAFE_L2_SINGLETON_141_CODEHASH)
                || (singleton == SAFE_SINGLETON_141 && singleton.codehash == SAFE_SINGLETON_141_CODEHASH),
            string.concat(e.label, ": singleton is not canonical Safe v1.4.1")
        );
        require(
            keccak256(bytes(ISafeRead(safe).VERSION())) == keccak256("1.4.1"), string.concat(e.label, ": VERSION != 1.4.1")
        );

        uint256 threshold = ISafeRead(safe).getThreshold();
        require(threshold >= e.minThreshold, string.concat(e.label, ": threshold below minimum"));
        if (e.threshold != 0) require(threshold == e.threshold, string.concat(e.label, ": threshold mismatch"));

        address[] memory owners = ISafeRead(safe).getOwners();
        require(owners.length >= threshold && owners.length > 1, string.concat(e.label, ": too few owners"));
        for (uint256 i; i < owners.length; ++i) {
            require(!_isEip7702Delegated(owners[i]), string.concat(e.label, ": owner has EIP-7702 delegation"));
            require(_isPlainEoa(owners[i]), string.concat(e.label, ": owner is not a plain EOA"));
            require(!_isKnownDevKey(owners[i]), string.concat(e.label, ": owner is a public development key"));
            for (uint256 j = i + 1; j < owners.length; ++j) {
                require(owners[i] != owners[j], string.concat(e.label, ": duplicate owner"));
            }
        }
        if (e.owners.length != 0) {
            require(e.owners.length == owners.length, string.concat(e.label, ": owner count mismatch"));
            for (uint256 i; i < e.owners.length; ++i) {
                bool found;
                for (uint256 j; j < owners.length; ++j) {
                    if (owners[j] == e.owners[i]) found = true;
                }
                require(found, string.concat(e.label, ": expected owner missing"));
            }
        }

        (address[] memory modules,) = ISafeRead(safe).getModulesPaginated(SENTINEL, 10);
        require(modules.length == 0, string.concat(e.label, ": modules enabled"));
        require(_readSlot(safe, GUARD_SLOT) == bytes32(0), string.concat(e.label, ": guard set"));
        address handler = address(uint160(uint256(_readSlot(safe, FALLBACK_HANDLER_SLOT))));
        require(
            handler == address(0)
                || (handler == SAFE_FALLBACK_HANDLER_141 && handler.codehash == SAFE_FALLBACK_HANDLER_141_CODEHASH),
            string.concat(e.label, ": unexpected fallback handler")
        );
    }

    /// @notice Owners shared between two Safes (informational: separation of duties).
    function _sharedOwners(address a, address b) internal view returns (uint256 n) {
        address[] memory oa = ISafeRead(a).getOwners();
        address[] memory ob = ISafeRead(b).getOwners();
        for (uint256 i; i < oa.length; ++i) {
            for (uint256 j; j < ob.length; ++j) {
                if (oa[i] == ob[j]) ++n;
            }
        }
    }
}
