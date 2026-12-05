// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {LEAN_SPHINCS_PUBKEY_SLOT} from "./LeanSphincsAccount.sol";

/// @title  LeanSphincsMigrator
/// @notice One-shot EIP-7702 delegate that turns an EOA into a LeanSphincsAccount
///         at the same address, using EIP-8298 `SETCODEFROM`.
/// @dev    The EOA delegates here and calls `migrate` on itself in the same
///         type-4 transaction. `migrate` stores the leanSPHINCS key and adopts
///         the code of a deployed LeanSphincsAccount. When the transaction ends
///         the account holds regular code instead of a delegation indicator, so
///         the ECDSA key can no longer originate transactions (EIP-3607) or
///         re-delegate (EIP-7702). Requires EIP-8298 to be active.
contract LeanSphincsMigrator {
    /// @notice Deployed LeanSphincsAccount whose code the EOA adopts.
    address public immutable accountCode;

    error InvalidAccountCode();
    error NotSelf();
    error ZeroPubKey();
    error SetCodeFromFailed();

    constructor(address accountCode_) {
        if (accountCode_.code.length == 0) revert InvalidAccountCode();
        accountCode = accountCode_;
    }

    /// @param pubKey leanSPHINCS `PK.seed || PK.root`.
    function migrate(bytes32 pubKey) external {
        // Only the EOA itself: anyone can relay the 7702 authorization, but a
        // relayer must not be able to choose the key.
        if (msg.sender != address(this)) revert NotSelf();
        if (pubKey == bytes32(0)) revert ZeroPubKey();

        bytes32 slot = LEAN_SPHINCS_PUBKEY_SLOT;
        address source = accountCode;
        bool ok;
        assembly {
            sstore(slot, pubKey)
            ok := setcodefrom(source)
        }
        if (!ok) revert SetCodeFromFailed();
    }
}
