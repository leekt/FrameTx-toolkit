// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LeanSphincsFixtures} from "./LeanSphincsAccount.t.sol";
import {IFrameVm} from "./FrameTest.sol";
import {LeanSphincsAccount, LEAN_SPHINCS_PUBKEY_SLOT} from "../src/accounts/LeanSphincsAccount.sol";
import {LeanSphincsMigrator} from "../src/accounts/LeanSphincsMigrator.sol";
import {LeanSphincsFactory} from "../src/accounts/LeanSphincsFactory.sol";
import {OwnerAccount} from "../src/deprecated/OwnerAccount.sol";
import {KernelV33FrameAccount} from "../src/deprecated/KernelV33FrameAccount.sol";

import {Kernel} from "kernel-v3.3/Kernel.sol";
import {KernelFactory} from "kernel-v3.3/factory/KernelFactory.sol";
import {IEntryPoint} from "kernel-v3.3/interfaces/IEntryPoint.sol";
import {IHook, IValidator} from "kernel-v3.3/interfaces/IERC7579Modules.sol";
import {PackedUserOperation} from "kernel-v3.3/interfaces/PackedUserOperation.sol";
import {ERC1967_IMPLEMENTATION_SLOT} from "kernel-v3.3/types/Constants.sol";
import {ValidationId} from "kernel-v3.3/types/Types.sol";
import {ValidatorLib} from "kernel-v3.3/utils/ValidationTypeLib.sol";
import {ECDSAValidator} from "kernel-v3.3/validator/ECDSAValidator.sol";

/// The three migration paths of docs/11-leansphincs-account.md, executed end to end.
/// Requires `enable_eip8298` (set in foundry.toml) for the EOA path.
contract LeanSphincsMigrationTest is LeanSphincsFixtures {
    bytes32 internal constant PUBKEY = keccak256("migrated leanSPHINCS key");
    uint256 internal constant EOA_KEY = 0xE0A8288;
    address internal constant ENTRY_POINT = address(0x4337);

    LeanSphincsAccount internal template;
    LeanSphincsFactory internal factory;

    function setUp() public {
        // The one shared code template. It has no key, so it cannot validate.
        template = new LeanSphincsAccount();
        factory = new LeanSphincsFactory(address(template));
    }

    function test_template_hasNoKeyAndRefuses() public {
        assertEq(template.pubKey(), bytes32(0));
        assertRefusesFrame(
            address(template),
            depContext(address(template), SCOPE_BOTH, triple(LEANSPHINCS, 0, bytes32(0))),
            "the keyless template must not validate"
        );
    }

    // ---------------------------------------------------------------------
    // 0. New account: factory initcode stores the key and adopts the template.
    // ---------------------------------------------------------------------

    function test_factory_createsAccountAtPredictedAddress() public {
        address predicted = factory.getAddress(PUBKEY);
        address account = factory.createAccount(PUBKEY);

        assertEq(account, predicted, "address is fixed by the key");
        assertEq(account.code, address(template).code, "runs exactly the template code");
        assertEq(LeanSphincsAccount(payable(account)).pubKey(), PUBKEY);
        assertApprovesFrame(
            account,
            depContext(account, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "the new account validates through its leanSPHINCS key"
        );
    }

    function test_factory_rejectsZeroKeyAndRedeploy() public {
        vm.expectRevert(LeanSphincsFactory.ZeroPubKey.selector);
        factory.createAccount(bytes32(0));

        factory.createAccount(PUBKEY);
        vm.expectRevert();
        factory.createAccount(PUBKEY);
    }

    // ---------------------------------------------------------------------
    // 1. EOA: EIP-7702 delegation to the migrator, then EIP-8298 SETCODEFROM.
    // ---------------------------------------------------------------------

    function test_eoa_migratesInPlaceAndDropsEcdsa() public {
        address eoa = vm.addr(EOA_KEY);
        vm.deal(eoa, 2 ether);
        LeanSphincsMigrator migrator = new LeanSphincsMigrator(address(template));

        // One type-4 transaction from the EOA: authorize, then call itself.
        vm.signAndAttachDelegation(address(migrator), EOA_KEY);
        vm.prank(eoa);
        LeanSphincsMigrator(eoa).migrate(PUBKEY);

        assertEq(eoa.code, address(template).code, "EOA must hold LeanSphincsAccount code");
        assertEq(eoa.balance, 2 ether, "funds stay at the same address");
        assertEq(LeanSphincsAccount(payable(eoa)).pubKey(), PUBKEY);
        // Regular code, not `0xef0100 || delegate`: EIP-3607 now rejects
        // transactions from the ECDSA key and EIP-7702 refuses to re-delegate.
        assertTrue(bytes3(eoa.code) != bytes3(0xef0100), "delegation indicator must be gone");

        assertApprovesFrame(
            eoa,
            depContext(eoa, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "the migrated EOA validates through its leanSPHINCS key"
        );
    }

    function test_eoa_migrateIsSelfOnly() public {
        address eoa = vm.addr(EOA_KEY);
        LeanSphincsMigrator migrator = new LeanSphincsMigrator(address(template));
        vm.signAndAttachDelegation(address(migrator), EOA_KEY);

        // A relayer of the authorization must not pick the key.
        vm.expectRevert(LeanSphincsMigrator.NotSelf.selector);
        LeanSphincsMigrator(eoa).migrate(PUBKEY);
    }

    function test_eoa_migrateRejectsZeroKey() public {
        address eoa = vm.addr(EOA_KEY);
        LeanSphincsMigrator migrator = new LeanSphincsMigrator(address(template));
        vm.signAndAttachDelegation(address(migrator), EOA_KEY);

        vm.prank(eoa);
        vm.expectRevert(LeanSphincsMigrator.ZeroPubKey.selector);
        LeanSphincsMigrator(eoa).migrate(bytes32(0));
    }

    function test_eoa_migratorRejectsMissingTemplate() public {
        vm.expectRevert(LeanSphincsMigrator.InvalidAccountCode.selector);
        new LeanSphincsMigrator(address(0xDEAD));
    }

    // ---------------------------------------------------------------------
    // 2. Upgradeable smart account: Kernel v3.3 proxy, upgradeTo + setPubKey.
    // ---------------------------------------------------------------------

    function test_kernel_upgradesInPlaceAndDropsEcdsaRail() public {
        uint256 ownerKey = 0xA11CE8288;
        ECDSAValidator validator = new ECDSAValidator();
        Kernel legacy = new Kernel(IEntryPoint(ENTRY_POINT));
        KernelFactory factory = new KernelFactory(address(legacy));
        ValidationId root = ValidatorLib.validatorToIdentifier(IValidator(address(validator)));
        address account = factory.createAccount(
            abi.encodeCall(
                Kernel.initialize,
                (root, IHook(address(0)), abi.encodePacked(vm.addr(ownerKey)), "", new bytes[](0))
            ),
            keccak256("kernel-to-leansphincs")
        );
        // The account may already run the EIP-8141 shim; the path is the same.
        vm.prank(ENTRY_POINT);
        Kernel(payable(account))
            .upgradeTo(address(new KernelV33FrameAccount(address(legacy), validator)));
        vm.deal(account, 1 ether);
        bytes32 proxyCodeHash = account.codehash;

        // Two SENDER frames to self in one atomic batch, authorized by the
        // existing ECDSA root: upgradeTo(template), then setPubKey(key).
        vm.prank(account);
        Kernel(payable(account)).upgradeTo(address(template));
        vm.prank(account);
        LeanSphincsAccount(payable(account)).setPubKey(PUBKEY);

        assertEq(
            address(uint160(uint256(vm.load(account, ERC1967_IMPLEMENTATION_SLOT)))),
            address(template)
        );
        assertEq(account.codehash, proxyCodeHash, "same proxy, same address");
        assertEq(account.balance, 1 ether);
        assertEq(LeanSphincsAccount(payable(account)).pubKey(), PUBKEY);

        assertApprovesFrame(
            account,
            depContext(account, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "the upgraded proxy validates through its leanSPHINCS key"
        );

        // The ECDSA owner lost every rail: no Frame validate(uint256)...
        IFrameVm.FrameTx memory ecdsa = verifyContext(account, SCOPE_BOTH, bytes32(0));
        ecdsa.frames[0].data = abi.encodeWithSignature("validate(uint256)", 0);
        ecdsa.signatures = new IFrameVm.FrameTxSignature[](1);
        ecdsa.signatures[0] = secpSig(vm.addr(ownerKey));
        assertRefusesFrame(account, ecdsa, "legacy ECDSA frame validation must be gone");

        // ...and no ERC-4337 validateUserOp or upgradeTo.
        PackedUserOperation memory op;
        op.sender = account;
        vm.prank(ENTRY_POINT);
        (bool ok,) = account.call(abi.encodeCall(Kernel.validateUserOp, (op, bytes32(0), 0)));
        assertFalse(ok, "legacy 4337 validation must be gone");
        vm.prank(ENTRY_POINT);
        (ok,) = account.call(abi.encodeCall(Kernel.upgradeTo, (address(legacy))));
        assertFalse(ok, "the old EntryPoint must not be able to roll back");
    }

    // ---------------------------------------------------------------------
    // 3. Non-upgradeable smart account: move assets to a new LeanSphincsAccount.
    // ---------------------------------------------------------------------

    function test_nonUpgradeable_movesFundsToNewAccount() public {
        address owner = address(0x0BEEF);
        address legacy = address(new OwnerAccount(owner));
        vm.deal(legacy, 3 ether);

        // The new account comes from the factory (anyone may deploy it: the
        // address commits to the key), then a SENDER frame from `legacy`,
        // authorized by its existing owner, sends it the balance. Tokens move
        // the same way.
        LeanSphincsAccount fresh = LeanSphincsAccount(payable(factory.createAccount(PUBKEY)));
        vm.prank(legacy);
        (bool sent,) = address(fresh).call{value: 3 ether}("");
        assertTrue(sent);

        assertEq(legacy.balance, 0);
        assertEq(address(fresh).balance, 3 ether);
        assertApprovesFrame(
            address(fresh),
            depContext(address(fresh), SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "the new account validates through its leanSPHINCS key"
        );
    }
}
