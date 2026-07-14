// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/SOSBridge.sol";

/// @dev Mock RISC Zero verifier. It accepts ONLY the (seal, imageId, journalDigest)
///      triples explicitly allowed, so a test can assert exactly which digest the
///      bridge derived and passed to verify(). This lets us test the on-chain
///      journal-binding logic without running a real RISC Zero proof.
contract MockVerifier is IRiscZeroVerifier {
    mapping(bytes32 => bool) public allowed;

    function allow(bytes calldata seal, bytes32 imageId, bytes32 journalDigest) external {
        allowed[keccak256(abi.encode(seal, imageId, journalDigest))] = true;
    }

    function verify(bytes calldata seal, bytes32 imageId, bytes32 journalDigest) external view {
        require(
            allowed[keccak256(abi.encode(seal, imageId, journalDigest))],
            "mock: proof not allowed for these journal outputs"
        );
    }
}

contract SOSBridgeTest is Test {
    SOSBridge bridge;
    MockVerifier mockVerifier;
    WrappedSOS wsos;

    /// Local copy of SOSBridge's event so `vm.expectEmit` can match it (Solidity
    /// cannot `emit` an event declared in another contract by qualified name).
    event ValidatorSetUpdated(
        bytes32 oldValidatorSetHash, bytes32 newValidatorSetHash, uint32 newEpoch, uint64 atSosHeight
    );

    bytes32 constant IMAGE_ID = bytes32(uint256(0xBEEF));
    bytes32 constant VT_IMAGE_ID = bytes32(uint256(0xF00D)); // valset-transition guest id
    bytes32 constant VALSET = bytes32(uint256(0x1234));
    uint32 constant GENESIS_EPOCH = 0;
    uint32 constant CHAIN_ID = 0x534F53; // SOS chain id ("BQP")
    uint64 constant SOS_GENESIS_TIMESTAMP = 1_700_000_000;
    uint32 constant SOS_BLOCK_TIME_SECS = 5;
    uint32 constant CLAIM_WINDOW_SECS = 31_536_000;
    uint64 constant MAX_TVL_SATS = 10_000;
    uint64 constant MAX_DEPOSIT_SATS = 1_000;
    bytes constant SEAL = hex"01";

    function setUp() public {
        mockVerifier = new MockVerifier();
        bridge = new SOSBridge(
            address(mockVerifier),
            IMAGE_ID,
            VT_IMAGE_ID,
            VALSET,
            GENESIS_EPOCH,
            CHAIN_ID,
            SOS_GENESIS_TIMESTAMP,
            SOS_BLOCK_TIME_SECS,
            CLAIM_WINDOW_SECS,
            MAX_TVL_SATS,
            MAX_DEPOSIT_SATS
        );
        wsos = bridge.wsos();
    }

    function _oneOp(bytes32 lockId, uint64 amount, uint64 relayFee)
        internal
        pure
        returns (SOSBridge.BridgeOperation[] memory ops)
    {
        ops = new SOSBridge.BridgeOperation[](1);
        ops[0] = SOSBridge.BridgeOperation({
            lockId: lockId, ethRecipient: address(0xCAFE), amount: amount, relayFee: relayFee
        });
    }

    function _domainOf(SOSBridge target) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("SOS_BRIDGE_DOMAIN_V1", CHAIN_ID, block.chainid, address(target)));
    }

    /// Mirrors the contract's journal reconstruction EXACTLY.
    function _digest(
        bytes32 domain,
        bytes32 blockHash,
        uint64 height,
        bytes32 valset,
        uint32 epoch,
        uint32 chainId,
        SOSBridge.BridgeOperation[] memory ops
    ) internal pure returns (bytes32) {
        return sha256(abi.encode(domain, blockHash, height, valset, epoch, chainId, ops));
    }

    function _allowFor(
        SOSBridge target,
        bytes32 blockHash,
        uint64 height,
        bytes32 valset,
        uint32 epoch,
        uint32 chainId,
        SOSBridge.BridgeOperation[] memory ops
    ) internal {
        mockVerifier.allow(
            SEAL, IMAGE_ID, _digest(target.bridgeDomain(), blockHash, height, valset, epoch, chainId, ops)
        );
    }

    function _allow(
        bytes32 blockHash,
        uint64 height,
        bytes32 valset,
        uint32 epoch,
        uint32 chainId,
        SOSBridge.BridgeOperation[] memory ops
    ) internal {
        _allowFor(bridge, blockHash, height, valset, epoch, chainId, ops);
    }

    // ── Happy path: a proof bound to these exact outputs mints wSOS ──
    function test_processDeposits_mints_on_bound_proof() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        assertEq(wsos.balanceOf(address(0xCAFE)), 990, "recipient gets amount - relayFee");
        assertEq(wsos.balanceOf(address(this)), 10, "submitter gets relayFee");
        assertTrue(bridge.isLockProcessed(ops[0].lockId), "lock marked processed");
        assertEq(bridge.lastProcessedHeight(), 5);
    }

    function test_bridgeDomain_is_bound_to_both_chains_and_contract_address() public {
        bytes32 expected = keccak256(abi.encodePacked("SOS_BRIDGE_DOMAIN_V1", CHAIN_ID, block.chainid, address(bridge)));
        assertEq(bridge.bridgeDomain(), expected);

        SOSBridge another = new SOSBridge(
            address(mockVerifier),
            IMAGE_ID,
            VT_IMAGE_ID,
            VALSET,
            GENESIS_EPOCH,
            CHAIN_ID,
            SOS_GENESIS_TIMESTAMP,
            SOS_BLOCK_TIME_SECS,
            CLAIM_WINDOW_SECS,
            MAX_TVL_SATS,
            MAX_DEPOSIT_SATS
        );
        assertTrue(another.bridgeDomain() != bridge.bridgeDomain());
    }

    function test_processDeposits_rejects_proof_for_another_domain() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        bytes32 wrongDomain = bytes32(uint256(0xDEAD));
        mockVerifier.allow(SEAL, IMAGE_ID, _digest(wrongDomain, bytes32(0), 5, VALSET, 0, CHAIN_ID, ops));

        vm.expectRevert(SOSBridge.BridgeDomainMismatch.selector);
        bridge.processDeposits(SEAL, wrongDomain, bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    function test_processDeposits_reverts_after_enabled_claim_window() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        vm.warp(uint256(SOS_GENESIS_TIMESTAMP) + uint256(5 * SOS_BLOCK_TIME_SECS) + uint256(CLAIM_WINDOW_SECS) + 1);

        vm.expectRevert(SOSBridge.ClaimWindowExpired.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    function test_processDeposits_no_expiry_mode_allows_final_lock() public {
        SOSBridge noExpiryBridge = new SOSBridge(
            address(mockVerifier),
            IMAGE_ID,
            VT_IMAGE_ID,
            VALSET,
            GENESIS_EPOCH,
            CHAIN_ID,
            0,
            0,
            0,
            MAX_TVL_SATS,
            MAX_DEPOSIT_SATS
        );
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allowFor(noExpiryBridge, bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        vm.warp(type(uint64).max);

        noExpiryBridge.processDeposits(SEAL, _domainOf(noExpiryBridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        assertEq(noExpiryBridge.wsos().balanceOf(address(0xCAFE)), 990);
        assertTrue(noExpiryBridge.isLockProcessed(ops[0].lockId));
    }

    function test_constructor_reverts_on_incomplete_enabled_claim_window_config() public {
        vm.expectRevert(SOSBridge.InvalidClaimWindowConfig.selector);
        new SOSBridge(
            address(mockVerifier),
            IMAGE_ID,
            VT_IMAGE_ID,
            VALSET,
            GENESIS_EPOCH,
            CHAIN_ID,
            0,
            0,
            1,
            MAX_TVL_SATS,
            MAX_DEPOSIT_SATS
        );
    }

    function test_constructor_reverts_on_invalid_tvl_limits() public {
        vm.expectRevert(SOSBridge.InvalidTvlLimitConfig.selector);
        new SOSBridge(address(mockVerifier), IMAGE_ID, VT_IMAGE_ID, VALSET, GENESIS_EPOCH, CHAIN_ID, 0, 0, 0, 0, 1);

        vm.expectRevert(SOSBridge.InvalidTvlLimitConfig.selector);
        new SOSBridge(address(mockVerifier), IMAGE_ID, VT_IMAGE_ID, VALSET, GENESIS_EPOCH, CHAIN_ID, 0, 0, 0, 100, 101);
    }

    function test_processDeposits_reverts_above_per_deposit_limit() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), MAX_DEPOSIT_SATS + 1, 0);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        vm.expectRevert(
            abi.encodeWithSelector(SOSBridge.DepositLimitExceeded.selector, MAX_DEPOSIT_SATS + 1, MAX_DEPOSIT_SATS)
        );
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    function test_processDeposits_reverts_when_batch_exceeds_tvl() public {
        SOSBridge limited = new SOSBridge(
            address(mockVerifier), IMAGE_ID, VT_IMAGE_ID, VALSET, GENESIS_EPOCH, CHAIN_ID, 0, 0, 0, 1_000, 1_000
        );
        SOSBridge.BridgeOperation[] memory ops = new SOSBridge.BridgeOperation[](2);
        ops[0] = SOSBridge.BridgeOperation(bytes32(uint256(0xA1)), address(0xCAFE), 600, 0);
        ops[1] = SOSBridge.BridgeOperation(bytes32(uint256(0xB2)), address(0xBEEF), 600, 0);
        _allowFor(limited, bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        vm.expectRevert(abi.encodeWithSelector(SOSBridge.TvlLimitExceeded.selector, uint256(1_200), uint64(1_000)));
        limited.processDeposits(SEAL, _domainOf(limited), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    function test_burn_restores_tvl_capacity() public {
        SOSBridge limited = new SOSBridge(
            address(mockVerifier), IMAGE_ID, VT_IMAGE_ID, VALSET, GENESIS_EPOCH, CHAIN_ID, 0, 0, 0, 1_000, 1_000
        );
        SOSBridge.BridgeOperation[] memory first = _oneOp(bytes32(uint256(0xA1)), 1_000, 0);
        _allowFor(limited, bytes32(0), 5, VALSET, 0, CHAIN_ID, first);
        limited.processDeposits(SEAL, _domainOf(limited), bytes32(0), 5, VALSET, 0, CHAIN_ID, first);

        vm.prank(address(0xCAFE));
        limited.burnForWithdrawal(400, bytes32(uint256(0x1234)));

        SOSBridge.BridgeOperation[] memory second = _oneOp(bytes32(uint256(0xB2)), 400, 0);
        _allowFor(limited, bytes32(0), 6, VALSET, 0, CHAIN_ID, second);
        limited.processDeposits(SEAL, _domainOf(limited), bytes32(0), 6, VALSET, 0, CHAIN_ID, second);

        assertEq(limited.outstandingTvl(), 1_000);
        (uint64 cap, uint64 perDeposit, uint256 outstanding, uint256 available) = limited.bridgeLimits();
        assertEq(cap, 1_000);
        assertEq(perDeposit, 1_000);
        assertEq(outstanding, 1_000);
        assertEq(available, 0);
    }

    function test_processDeposits_reverts_on_empty_batch_without_advancing_height() public {
        SOSBridge.BridgeOperation[] memory ops = new SOSBridge.BridgeOperation[](0);

        vm.expectRevert(SOSBridge.EmptyBatch.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        assertEq(bridge.lastProcessedHeight(), 0);
    }

    // ── BINDING: a proof allowed for one set of operations cannot be reused with
    //    DIFFERENT operations — the derived digest changes and verify rejects it. ──
    function test_processDeposits_reverts_when_operations_differ_from_proof() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops); // proof bound to amount=1000

        // Submit a larger amount with the SAME seal: digest differs -> rejected.
        ops[0].amount = 1_000_000;
        vm.expectRevert(bytes("mock: proof not allowed for these journal outputs"));
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    // ── BINDING: height/valset/epoch are also part of the journal. ──
    function test_processDeposits_reverts_when_height_differs_from_proof() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops); // proof bound to height=5
        vm.expectRevert(bytes("mock: proof not allowed for these journal outputs"));
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 6, VALSET, 0, CHAIN_ID, ops); // submit height=6
    }

    // ── A proof bound to a different validator set is rejected by the contract
    //    check (after the proof itself verifies against its own digest). ──
    function test_processDeposits_reverts_on_validator_set_mismatch() public {
        bytes32 wrongValset = bytes32(uint256(0x9999));
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, wrongValset, 0, CHAIN_ID, ops);
        vm.expectRevert(SOSBridge.ValidatorSetMismatch.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, wrongValset, 0, CHAIN_ID, ops);
    }

    // ── A proof for a DIFFERENT SOS chain id is rejected — anti cross-chain /
    //    testnet / fork replay (chainId is bound into block_hash_v4 + the journal). ──
    function test_processDeposits_reverts_on_chain_id_mismatch() public {
        uint32 wrongChain = CHAIN_ID + 1;
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, wrongChain, ops); // proof bound to the wrong chain
        vm.expectRevert(SOSBridge.ChainIdMismatch.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, wrongChain, ops);
    }

    // ── Height must not REGRESS across batches; EQUAL height is allowed (two
    //    locks in the SAME SOS block are proven one per receipt — per-lock replay
    //    protection is processedLockIds, tested below). ──
    function test_processDeposits_reverts_on_regressing_height() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        SOSBridge.BridgeOperation[] memory ops2 = _oneOp(bytes32(uint256(0xB2)), 1000, 10);
        _allow(bytes32(0), 4, VALSET, 0, CHAIN_ID, ops2); // LOWER height 4: stale batch
        vm.expectRevert(SOSBridge.InvalidBlockHeight.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 4, VALSET, 0, CHAIN_ID, ops2);
    }

    // ── A SECOND lock in the SAME SOS block (equal height, different lock id)
    //    must process fine — the single-lock-per-proof pipeline submits it as a
    //    separate batch at the same sosBlockHeight. ──
    function test_processDeposits_allows_second_lock_at_same_height() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        SOSBridge.BridgeOperation[] memory ops2 = _oneOp(bytes32(uint256(0xB2)), 500, 5);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops2); // same height 5, new lock id
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops2);

        assertEq(bridge.lastProcessedHeight(), 5);
        assertTrue(bridge.processedLockIds(bytes32(uint256(0xA1))));
        assertTrue(bridge.processedLockIds(bytes32(uint256(0xB2))));
    }

    // ── Replaying the SAME single-lock batch at the same height must revert on
    //    the per-lock guard (the anti-replay that the height check no longer
    //    needs to provide at equal height). ──
    function test_processDeposits_reverts_on_replayed_batch_at_same_height() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops); // byte-identical replay
        vm.expectRevert(abi.encodeWithSelector(SOSBridge.LockAlreadyProcessed.selector, ops[0].lockId));
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    // ── A lock id can only be minted once, even across advancing heights. ──
    function test_processDeposits_reverts_on_replayed_lock() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);

        _allow(bytes32(0), 6, VALSET, 0, CHAIN_ID, ops); // same lock id, higher height
        vm.expectRevert(abi.encodeWithSelector(SOSBridge.LockAlreadyProcessed.selector, ops[0].lockId));
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 6, VALSET, 0, CHAIN_ID, ops);
    }

    // ── relayFee may not exceed the locked amount. ──
    function test_processDeposits_reverts_on_relay_fee_over_amount() public {
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 100, 200);
        _allow(bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
        vm.expectRevert(SOSBridge.InvalidRelayFee.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, VALSET, 0, CHAIN_ID, ops);
    }

    // ── Validator-set transition (P5b) ──────────────────────────────────────

    bytes32 constant NEW_VALSET = bytes32(uint256(0x5555));

    /// Mirror the contract's transition-journal reconstruction EXACTLY.
    function _vtDigest(bytes32 oldHash, bytes32 newHash, uint32 newEpoch, uint64 atHeight, uint32 chainId)
        internal
        pure
        returns (bytes32)
    {
        return sha256(abi.encode(oldHash, newHash, newEpoch, atHeight, chainId));
    }

    function _allowVt(bytes32 oldHash, bytes32 newHash, uint32 newEpoch, uint64 atHeight, uint32 chainId) internal {
        mockVerifier.allow(SEAL, VT_IMAGE_ID, _vtDigest(oldHash, newHash, newEpoch, atHeight, chainId));
    }

    // ── Happy path: a transition proof bound to these exact outputs advances the
    //    tracked validator set + epoch. ──
    function test_updateValidatorSet_advances_on_bound_proof() public {
        _allowVt(VALSET, NEW_VALSET, 1, 100, CHAIN_ID);

        vm.expectEmit(false, false, false, true);
        emit ValidatorSetUpdated(VALSET, NEW_VALSET, 1, 100);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 1, 100, CHAIN_ID);

        assertEq(bridge.validatorSetHash(), NEW_VALSET, "tracked set advanced");
        assertEq(bridge.currentEpoch(), 1, "epoch advanced");
    }

    // ── After a transition, a deposit proof under the NEW set verifies, and one
    //    under the OLD set is rejected — the bridge now follows the rotation. ──
    function test_deposit_under_new_valset_after_transition() public {
        _allowVt(VALSET, NEW_VALSET, 1, 100, CHAIN_ID);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 1, 100, CHAIN_ID);

        // Deposit proven under the NEW valset is accepted.
        SOSBridge.BridgeOperation[] memory ops = _oneOp(bytes32(uint256(0xA1)), 1000, 10);
        _allow(bytes32(0), 5, NEW_VALSET, 1, CHAIN_ID, ops);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 5, NEW_VALSET, 1, CHAIN_ID, ops);
        assertEq(wsos.balanceOf(address(0xCAFE)), 990);

        // A deposit still proven under the OLD valset is now rejected.
        SOSBridge.BridgeOperation[] memory ops2 = _oneOp(bytes32(uint256(0xB2)), 1000, 10);
        _allow(bytes32(0), 6, VALSET, 0, CHAIN_ID, ops2);
        vm.expectRevert(SOSBridge.ValidatorSetMismatch.selector);
        bridge.processDeposits(SEAL, _domainOf(bridge), bytes32(0), 6, VALSET, 0, CHAIN_ID, ops2);
    }

    // ── BINDING: a transition proof bound to one NEW set cannot install a different
    //    one — the derived digest changes and verify rejects it. ──
    function test_updateValidatorSet_reverts_when_new_hash_differs_from_proof() public {
        _allowVt(VALSET, NEW_VALSET, 1, 100, CHAIN_ID); // proof bound to NEW_VALSET
        bytes32 attackerValset = bytes32(uint256(0xDEAD));
        vm.expectRevert(bytes("mock: proof not allowed for these journal outputs"));
        bridge.updateValidatorSet(SEAL, VALSET, attackerValset, 1, 100, CHAIN_ID);
    }

    // ── The transition must rotate FROM the currently-tracked set. ──
    function test_updateValidatorSet_reverts_on_stale_old_hash() public {
        bytes32 wrongOld = bytes32(uint256(0x9999));
        _allowVt(wrongOld, NEW_VALSET, 1, 100, CHAIN_ID);
        vm.expectRevert(SOSBridge.ValidatorSetMismatch.selector);
        bridge.updateValidatorSet(SEAL, wrongOld, NEW_VALSET, 1, 100, CHAIN_ID);
    }

    // ── Epoch must strictly advance (anti replay / rollback). ──
    function test_updateValidatorSet_reverts_on_non_advancing_epoch() public {
        // currentEpoch is GENESIS_EPOCH (0); a transition to epoch 0 is rejected.
        _allowVt(VALSET, NEW_VALSET, 0, 100, CHAIN_ID);
        vm.expectRevert(SOSBridge.InvalidEpoch.selector);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 0, 100, CHAIN_ID);
    }

    // ── A replayed transition (same epoch again) is rejected after it lands once. ──
    function test_updateValidatorSet_reverts_on_replayed_transition() public {
        _allowVt(VALSET, NEW_VALSET, 1, 100, CHAIN_ID);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 1, 100, CHAIN_ID);

        // Re-submitting: oldHash no longer matches (set already advanced) -> mismatch.
        _allowVt(VALSET, NEW_VALSET, 1, 100, CHAIN_ID);
        vm.expectRevert(SOSBridge.ValidatorSetMismatch.selector);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 1, 100, CHAIN_ID);
    }

    // ── A transition for a DIFFERENT SOS chain id is rejected. ──
    function test_updateValidatorSet_reverts_on_chain_id_mismatch() public {
        uint32 wrongChain = CHAIN_ID + 1;
        _allowVt(VALSET, NEW_VALSET, 1, 100, wrongChain);
        vm.expectRevert(SOSBridge.ChainIdMismatch.selector);
        bridge.updateValidatorSet(SEAL, VALSET, NEW_VALSET, 1, 100, wrongChain);
    }
}
