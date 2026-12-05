// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {FrameTxLib} from "../frame/FrameTxLib.sol";

/// @dev Namespaced storage slot of the leanSPHINCS public key:
///      `keccak256("frametx.leansphincs.pubkey") - 1`. A fixed slot instead of
///      slot 0 keeps the key clear of whatever an upgraded proxy or a previously
///      delegated EOA already stored.
bytes32 constant LEAN_SPHINCS_PUBKEY_SLOT =
    bytes32(uint256(keccak256("frametx.leansphincs.pubkey")) - 1);

/// @title  LeanSphincsAccount
/// @notice Post-quantum EIP-8141 account authorized only by an EIP-8288
///         leanSPHINCS dependency.
/// @dev    The account verifies no signature itself. The transaction declares a
///         `DEP_VERIFY` frame carrying the triple
///         `(LEANSPHINCS_SCHEME, 0, pubKey)`. Block validity then requires the
///         recursive STARK to prove a leanSPHINCS signature by `pubKey` over the
///         transaction's signature hash, which the zero data hash stands for.
///         `validate()` checks that such a triple names this account's key and
///         approves. Nothing else here is privileged.
///
///         There is no constructor: one deployed instance is a code template,
///         and every account runs that same code. A new account is created by
///         `LeanSphincsFactory`, an EOA migrates through `LeanSphincsMigrator`
///         (both store the key, then adopt this code with EIP-8298
///         `SETCODEFROM`), and a proxy points at the template and calls
///         `setPubKey`. The template itself has no key and cannot validate.
contract LeanSphincsAccount {
    event PubKeySet(bytes32 pubKey);

    error NotSelf();
    error ZeroPubKey();
    error NoLeanSphincsDependency();
    error NothingToApprove();

    /// @notice VERIFY-frame entry point.
    /// @param frameIndex The `DEP_VERIFY` frame carrying this account's triple.
    /// @param tripleIndex The triple's position in that frame's data.
    /// @dev    The triple must be `(0x10, 0, pubKey())`. A non-zero data hash is a
    ///         signature over some other message and does not authorize this
    ///         transaction, and a leanSTARK triple with the same 32 bytes is not a
    ///         signature at all. Both indices arrive as VERIFY calldata, which the
    ///         signature hash covers, so they cannot be re-routed after signing.
    ///         The dependency frame may sit anywhere: dependencies bind the whole
    ///         transaction body, whatever their position.
    function validate(uint256 frameIndex, uint256 tripleIndex) external {
        bytes32 key = pubKey();
        // dependencyCount is 0 for any frame that is not DEP_VERIFY.
        if (
            key == bytes32(0) || tripleIndex >= FrameTxLib.dependencyCount(frameIndex)
                || FrameTxLib.dependencyScheme(frameIndex, tripleIndex)
                    != FrameTxLib.DEP_SCHEME_LEANSPHINCS
                || FrameTxLib.frameDataLoad(frameIndex, tripleIndex * 96 + 32) != bytes32(0)
                || FrameTxLib.dependencyVkHash(frameIndex, tripleIndex) != key
        ) revert NoLeanSphincsDependency();

        // BOTH when self-relayed, EXECUTION when a paymaster pays,
        // PAYMENT when this account pays for another sender.
        uint256 scope = FrameTxLib.frameAllowedScope(FrameTxLib.currentFrameIndex());
        if (scope == FrameTxLib.SCOPE_NONE) revert NothingToApprove();
        FrameTxLib.approve(scope);
    }

    /// @notice The leanSPHINCS public key that authorizes this account,
    ///         `PK.seed (16 bytes) || PK.root (16 bytes)`.
    function pubKey() public view returns (bytes32 key) {
        bytes32 slot = LEAN_SPHINCS_PUBKEY_SLOT;
        assembly {
            key := sload(slot)
        }
    }

    /// @notice Rotate the key, or set it once after a proxy upgrade.
    /// @dev    Reachable only from a SENDER frame targeting this account, where
    ///         the caller is the account itself.
    function setPubKey(bytes32 newPubKey) external {
        if (msg.sender != address(this)) revert NotSelf();
        if (newPubKey == bytes32(0)) revert ZeroPubKey();
        bytes32 slot = LEAN_SPHINCS_PUBKEY_SLOT;
        assembly {
            sstore(slot, newPubKey)
        }
        emit PubKeySet(newPubKey);
    }

    /// @dev APPROVE_PAYMENT needs a balance that covers `max_cost`.
    receive() external payable {}
}
