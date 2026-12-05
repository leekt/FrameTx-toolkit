// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {LEAN_SPHINCS_PUBKEY_SLOT} from "./LeanSphincsAccount.sol";

/// @notice Initcode of one LeanSphincsAccount: store the key, adopt the template's code.
/// @dev    EIP-8298 installs the adopted code when creation completes, in place of
///         this contract's own runtime. The account therefore pays no code deposit
///         for a fresh copy and runs exactly the template's code.
contract LeanSphincsInit {
    constructor(bytes32 pubKey, address template) {
        bytes32 slot = LEAN_SPHINCS_PUBKEY_SLOT;
        bool ok;
        assembly {
            sstore(slot, pubKey)
            ok := setcodefrom(template)
        }
        require(ok);
        assembly {
            // EIP-8298: initcode that adopted code must return no code.
            return(0, 0)
        }
    }
}

/// @title  LeanSphincsFactory
/// @notice Creates LeanSphincsAccounts at addresses determined by their key.
/// @dev    The salt is the key, so the address is known before deployment and
///         anyone may deploy it: the result is the same account whoever pays.
///         Requires EIP-8298 to be active.
contract LeanSphincsFactory {
    /// @notice Deployed LeanSphincsAccount whose code every account adopts.
    address public immutable template;

    error InvalidTemplate();
    error ZeroPubKey();

    constructor(address template_) {
        if (template_.code.length == 0) revert InvalidTemplate();
        template = template_;
    }

    /// @notice Deploy the account for `pubKey`; reverts if it already exists.
    function createAccount(bytes32 pubKey) external returns (address account) {
        if (pubKey == bytes32(0)) revert ZeroPubKey();
        account = address(new LeanSphincsInit{salt: pubKey}(pubKey, template));
    }

    /// @notice The address `createAccount(pubKey)` deploys to.
    function getAddress(bytes32 pubKey) external view returns (address) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(type(LeanSphincsInit).creationCode, abi.encode(pubKey, template))
        );
        return address(
            uint160(
                uint256(keccak256(abi.encodePacked(hex"ff", address(this), pubKey, initCodeHash)))
            )
        );
    }
}
