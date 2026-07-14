// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./WrappedSOS.sol";

/**
 * @title SOSBridge
 * @notice Trustless bridge between SOS chain and Ethereum.
 *         Uses STARK proofs (verified via RISC Zero Groth16) to mint wSOS.
 *         No multisig, no oracle, no committee — just math.
 *
 * @dev Architecture:
 *   1. User locks SOS on SOS chain (BridgeLock UTXO)
 *   2. Relayer generates STARK proof of lock (guest-bridge-batch)
 *   3. Relayer wraps STARK as Groth16 and submits to this contract
 *   4. Contract verifies proof via RISC Zero verifier, mints wSOS
 *
 *   For withdrawals:
 *   1. User burns wSOS via this contract
 *   2. Relayer generates STARK proof of burn (guest-eth-burn-verifier)
 *   3. User submits proof to SOS chain to unlock BridgeLock UTXO
 */
contract SOSBridge {
    // ─── State ───────────────────────────────────────────────────

    /// @notice The wSOS ERC-20 token contract.
    WrappedSOS public immutable wsos;

    /// @notice The RISC Zero verifier contract (deployed on Ethereum mainnet/Sepolia).
    IRiscZeroVerifier public immutable verifier;

    /// @notice Expected image ID for guest-bridge-batch (identifies the exact guest program).
    bytes32 public immutable batchGuestImageId;

    /// @notice Expected image ID for the valset-transition guest (P5b). The contract
    ///         advances `validatorSetHash` only on a receipt from THIS exact guest.
    bytes32 public immutable valsetTransitionImageId;

    /// @notice Current SOS validator set hash (updated via proven epoch transitions).
    bytes32 public validatorSetHash;

    /// @notice Current SOS chain epoch.
    uint32 public currentEpoch;

    /// @notice The SOS chain id this bridge accepts proofs for. Bound into
    ///         block_hash_v4 and committed in the batch journal, so a block + QC
    ///         from another SOS chain/testnet/fork cannot be replayed here.
    uint32 public immutable expectedChainId;

    /// @notice Deployment-unique SOS/Ethereum bridge domain. It binds the SOS
    ///         lock, proof journal and this exact contract address.
    bytes32 public immutable bridgeDomain;

    /// @notice SOS genesis Unix timestamp (seconds). Anchors the optional claim-deadline clock.
    uint64 public immutable sosGenesisTimestamp;
    /// @notice Nominal SOS block time (seconds); maps a lock's sosBlockHeight to an
    ///         approximate wall-clock creation time (sosGenesisTimestamp + height*blockTime).
    ///         Safety does NOT rely on this being exact — it relies on the SOS-side refund
    ///         timeout being set far enough beyond claimWindowSecs that cumulative block-time
    ///         drift over a lock's lifetime cannot close the exclusivity gap.
    uint32 public immutable sosBlockTimeSecs;
    /// @notice Deposit claim window (seconds) after a lock's derived block time, after
    ///         which a claim is rejected. A value of zero explicitly disables expiry and
    ///         is safe only while SOS-side lock refunds are disabled by consensus.
    ///         When non-zero, it MUST be strictly less than the SOS-side refund timeout
    ///         (converted to seconds) minus a finality/skew margin.
    uint32 public immutable claimWindowSecs;

    /// @notice Maximum outstanding wSOS backing accepted by this deployment.
    uint64 public immutable maxTvlSats;
    /// @notice Maximum amount accepted in one proven SOS bridge operation.
    uint64 public immutable maxDepositSats;

    /// @notice Highest SOS block height processed.
    uint64 public lastProcessedHeight;

    /// @notice Processed lock IDs (replay protection).
    mapping(bytes32 => bool) public processedLockIds;

    /// @notice Burn records for withdrawal path (SOS chain reads these via STARK proof).
    mapping(uint256 => BurnRecord) public burns;
    uint256 public burnNonce;

    /// @notice Total wSOS minted (for accounting).
    uint256 public totalMinted;

    /// @notice Total wSOS burned (for accounting).
    uint256 public totalBurned;

    // ─── Structs ─────────────────────────────────────────────────

    struct BridgeOperation {
        bytes32 lockId;
        address ethRecipient;
        uint64 amount;
        uint64 relayFee;
    }

    struct BurnRecord {
        address burner;
        uint64 amount;
        bytes32 sosRecipientHash; // Hash of destination SOS address
        bool processed; // Set to true when SOS-side release is confirmed
    }

    // ─── Events ──────────────────────────────────────────────────

    event Deposit(
        bytes32 indexed lockId, address indexed ethRecipient, uint64 amount, uint64 relayFee, uint64 sosBlockHeight
    );

    event BurnForWithdrawal(uint256 indexed burnId, address indexed burner, uint64 amount, bytes32 sosRecipientHash);

    event ValidatorSetUpdated(
        bytes32 oldValidatorSetHash, bytes32 newValidatorSetHash, uint32 newEpoch, uint64 atSosHeight
    );

    // ─── Errors ──────────────────────────────────────────────────

    error InvalidProof();
    error LockAlreadyProcessed(bytes32 lockId);
    error InvalidBlockHeight();
    error ValidatorSetMismatch();
    error ChainIdMismatch();
    error BridgeDomainMismatch();
    error ZeroAmount();
    error InsufficientBalance();
    error InvalidRelayFee();
    error InvalidEpoch();
    error ClaimWindowExpired();
    error InvalidClaimWindowConfig();
    error InvalidTvlLimitConfig();
    error DepositLimitExceeded(uint64 requested, uint64 limit);
    error TvlLimitExceeded(uint256 projected, uint64 limit);
    error EmptyBatch();

    // ─── Constructor ─────────────────────────────────────────────

    constructor(
        address _verifier,
        bytes32 _batchGuestImageId,
        bytes32 _valsetTransitionImageId,
        bytes32 _genesisValidatorSetHash,
        uint32 _genesisEpoch,
        uint32 _expectedChainId,
        uint64 _sosGenesisTimestamp,
        uint32 _sosBlockTimeSecs,
        uint32 _claimWindowSecs,
        uint64 _maxTvlSats,
        uint64 _maxDepositSats
    ) {
        if (_claimWindowSecs != 0 && (_sosGenesisTimestamp == 0 || _sosBlockTimeSecs == 0)) {
            revert InvalidClaimWindowConfig();
        }
        if (_maxTvlSats == 0 || _maxDepositSats == 0 || _maxDepositSats > _maxTvlSats) {
            revert InvalidTvlLimitConfig();
        }

        verifier = IRiscZeroVerifier(_verifier);
        batchGuestImageId = _batchGuestImageId;
        valsetTransitionImageId = _valsetTransitionImageId;
        validatorSetHash = _genesisValidatorSetHash;
        // The epoch of the genesis validator set. `updateValidatorSet` requires every
        // transition to strictly advance this, so a transition cannot roll the tracked
        // set back to an epoch at or before genesis.
        currentEpoch = _genesisEpoch;
        expectedChainId = _expectedChainId;
        bridgeDomain =
            keccak256(abi.encodePacked("SOS_BRIDGE_DOMAIN_V1", _expectedChainId, block.chainid, address(this)));
        sosGenesisTimestamp = _sosGenesisTimestamp;
        sosBlockTimeSecs = _sosBlockTimeSecs;
        claimWindowSecs = _claimWindowSecs;
        maxTvlSats = _maxTvlSats;
        maxDepositSats = _maxDepositSats;

        // Deploy wSOS with this contract as the sole minter/burner
        wsos = new WrappedSOS(address(this));
    }

    // ─── Deposit (SOS → Ethereum) ────────────────────────────────

    /**
     * @notice Process a batch of bridge deposits proven by a guest-bridge-batch
     *         receipt, minting wSOS for each operation.
     *
     * @dev BINDING: the public outputs are bound to the verified receipt. The
     *      contract RECONSTRUCTS the exact journal the guest committed (the
     *      ABI-encoding of its public outputs), derives its digest on-chain, and
     *      verifies the proof against THAT digest. `journalDigest` is therefore
     *      NOT a caller input — the operations, height, epoch and validator-set
     *      hash cannot be supplied independently of the receipt that proved them.
     *      The guest (btp-proofs-guest-bridge-batch) commits the byte-identical
     *      ABI encoding via `env::commit_slice` (see P5a.2). The argument order
     *      and types here are the journal layout and MUST match the guest.
     *
     * @param seal                   The Groth16 proof bytes.
     * @param provenBridgeDomain     Deployment domain parsed from every proven lock.
     * @param blockHash              SOS block hash committed by the proof.
     * @param sosBlockHeight         SOS block height the operations are from.
     * @param provenValidatorSetHash Validator-set hash proven in the receipt.
     * @param epoch                  SOS epoch committed by the proof.
     * @param chainId                SOS chain id committed by the proof.
     * @param operations             Bridge operations committed by the proof.
     */
    function processDeposits(
        bytes calldata seal,
        bytes32 provenBridgeDomain,
        bytes32 blockHash,
        uint64 sosBlockHeight,
        bytes32 provenValidatorSetHash,
        uint32 epoch,
        uint32 chainId,
        BridgeOperation[] calldata operations
    ) external {
        if (operations.length == 0) {
            revert EmptyBatch();
        }

        // 1. Reconstruct the guest journal, derive its digest, and verify the
        //    proof against the DERIVED digest (RISC Zero journals are SHA-256).
        bytes32 journalDigest = sha256(
            abi.encode(
                provenBridgeDomain, blockHash, sosBlockHeight, provenValidatorSetHash, epoch, chainId, operations
            )
        );
        verifier.verify(seal, batchGuestImageId, journalDigest);

        // 2. The proof must target this exact deployment. The domain includes
        //    both chain ids and address(this), so another contract cannot accept
        //    the same otherwise-valid lock proof.
        if (provenBridgeDomain != bridgeDomain) {
            revert BridgeDomainMismatch();
        }

        // 3. The proof must be for THIS SOS chain. chainId is bound into
        //    block_hash_v4 (which the QC signs) and committed in the journal, so a
        //    block + QC from another SOS chain/testnet/fork cannot be replayed.
        if (chainId != expectedChainId) {
            revert ChainIdMismatch();
        }

        // 4. The proven validator set must be the one this contract tracks.
        if (provenValidatorSetHash != validatorSetHash) {
            revert ValidatorSetMismatch();
        }

        // 5. Block height must not regress (stale-batch ordering guard). EQUAL
        //    height IS allowed: the prover pipeline proves ONE lock per receipt,
        //    so two locks included in the SAME SOS block arrive as two batches
        //    with the same sosBlockHeight — under a strict `<=` the second lock
        //    of a block was permanently unprocessable. Replay of a batch is
        //    already impossible at equal height: every operation is guarded by
        //    per-lock processedLockIds below (and an empty batch is a no-op),
        //    so relaxing to `<` gives up no replay protection.
        if (sosBlockHeight < lastProcessedHeight) {
            revert InvalidBlockHeight();
        }
        lastProcessedHeight = sosBlockHeight;

        // 4b. Optional claim deadline. Beta deployments use claimWindowSecs == 0
        //     because SOS-side timeout refunds are disabled by consensus, leaving one
        //     final settlement path. A future deployment may enable both together once
        //     their exclusivity is represented by a sound shared time/height rule.
        _checkClaimDeadline(sosBlockHeight);
        _validateDepositBatch(operations);
        _processDepositOperations(operations, sosBlockHeight);
    }

    function _checkClaimDeadline(uint64 sosBlockHeight) internal view {
        if (claimWindowSecs == 0) return;

        uint256 lockTime = uint256(sosGenesisTimestamp) + uint256(sosBlockHeight) * uint256(sosBlockTimeSecs);
        if (block.timestamp > lockTime + uint256(claimWindowSecs)) {
            revert ClaimWindowExpired();
        }
    }

    function _validateDepositBatch(BridgeOperation[] calldata operations) internal view {
        // Validate the whole batch before marking any lock processed or minting.
        // Outstanding TVL is net minted wSOS; burns free capacity immediately.
        uint256 batchAmount;
        for (uint256 i = 0; i < operations.length; i++) {
            uint64 amount = operations[i].amount;
            if (amount == 0) revert ZeroAmount();
            if (amount > maxDepositSats) {
                revert DepositLimitExceeded(amount, maxDepositSats);
            }
            batchAmount += uint256(amount);
        }

        uint256 projectedTvl = totalMinted - totalBurned + batchAmount;
        if (projectedTvl > uint256(maxTvlSats)) {
            revert TvlLimitExceeded(projectedTvl, maxTvlSats);
        }
    }

    function _processDepositOperations(BridgeOperation[] calldata operations, uint64 sosBlockHeight) internal {
        for (uint256 i = 0; i < operations.length; i++) {
            BridgeOperation calldata op = operations[i];

            // Per-lock replay protection.
            if (processedLockIds[op.lockId]) {
                revert LockAlreadyProcessed(op.lockId);
            }
            processedLockIds[op.lockId] = true;

            // The relay fee cannot exceed the locked amount.
            if (op.relayFee > op.amount) {
                revert InvalidRelayFee();
            }

            // Mint wSOS to the ETH recipient and pay the relay fee to the submitter.
            uint64 mintAmount = op.amount - op.relayFee;
            wsos.mint(op.ethRecipient, mintAmount);
            if (op.relayFee > 0) {
                wsos.mint(msg.sender, op.relayFee);
            }

            totalMinted += op.amount;

            emit Deposit(op.lockId, op.ethRecipient, mintAmount, op.relayFee, sosBlockHeight);
        }
    }

    // ─── Withdrawal (Ethereum → SOS) ─────────────────────────────

    /**
     * @notice Burn wSOS to initiate a withdrawal back to SOS chain.
     *         The burn is recorded in storage so a STARK proof can be generated
     *         by the relayer and submitted to the SOS chain.
     * @param amount The amount of wSOS to burn (in sats).
     * @param sosRecipientHash The SHA-256 hash of the canonical destination SOS address.
     */
    function burnForWithdrawal(uint64 amount, bytes32 sosRecipientHash) external {
        if (amount == 0) revert ZeroAmount();
        if (wsos.balanceOf(msg.sender) < amount) revert InsufficientBalance();

        // Burn the wSOS
        wsos.burn(msg.sender, amount);
        totalBurned += amount;

        // Record the burn
        uint256 burnId = burnNonce++;
        burns[burnId] =
            BurnRecord({burner: msg.sender, amount: amount, sosRecipientHash: sosRecipientHash, processed: false});

        emit BurnForWithdrawal(burnId, msg.sender, amount, sosRecipientHash);
    }

    // ─── Validator Set Updates ────────────────────────────────────

    /**
     * @notice Update the trusted validator-set hash via a proven epoch transition (P5b).
     *
     * @dev OVERLAP-QUORUM transition. The valset-transition guest
     *      (`btp-proofs-guest-valset-transition`) proves that the OLD validator set —
     *      the one this contract currently trusts — AUTHORIZED a rotation to NEW, by
     *      showing an already-finalized new-epoch block whose `> 2/3` NEW-set quorum
     *      ALSO carries `> 2/3` of the OLD set's stake (the membership overlap). The
     *      full validator sets are the proof's WITNESS; only their hashes are exposed.
     *
     *      BINDING (same discipline as `processDeposits`): the contract RECONSTRUCTS the
     *      exact journal the guest committed (the ABI-encoding of its public outputs),
     *      derives its digest on-chain, and verifies the proof against THAT digest. So
     *      `oldValidatorSetHash`/`newValidatorSetHash`/`newEpoch`/`atSosHeight`/`chainId`
     *      cannot be supplied independently of the receipt that proved them. The argument
     *      order and types here are the journal layout and MUST match the guest
     *      (`btp_proofs_shared::valset_transition_abi_journal`).
     *
     * @param seal                  The Groth16 proof bytes.
     * @param oldValidatorSetHash   The set the transition is FROM (must equal the tracked one).
     * @param newValidatorSetHash   The set the transition advances TO.
     * @param newEpoch              The new epoch (must strictly advance `currentEpoch`).
     * @param atSosHeight           SOS height of the anchor block (audit/event only).
     * @param chainId               SOS chain id the proof is for.
     */
    function updateValidatorSet(
        bytes calldata seal,
        bytes32 oldValidatorSetHash,
        bytes32 newValidatorSetHash,
        uint32 newEpoch,
        uint64 atSosHeight,
        uint32 chainId
    ) external {
        // 1. The transition must be for THIS SOS chain (chainId is bound into
        //    block_hash_v4, which the QC signs, and committed in the journal).
        if (chainId != expectedChainId) {
            revert ChainIdMismatch();
        }

        // 2. It must rotate FROM the set this contract currently trusts.
        if (oldValidatorSetHash != validatorSetHash) {
            revert ValidatorSetMismatch();
        }

        // 3. The epoch must strictly advance — monotonic, so a transition cannot
        //    replay an old rotation or roll the tracked set back.
        if (newEpoch <= currentEpoch) {
            revert InvalidEpoch();
        }

        // 4. Reconstruct the guest journal, derive its digest, and verify the proof
        //    against the DERIVED digest (RISC Zero journals are SHA-256).
        bytes32 journalDigest =
            sha256(abi.encode(oldValidatorSetHash, newValidatorSetHash, newEpoch, atSosHeight, chainId));
        verifier.verify(seal, valsetTransitionImageId, journalDigest);

        // 5. Advance the tracked set + epoch.
        validatorSetHash = newValidatorSetHash;
        currentEpoch = newEpoch;

        emit ValidatorSetUpdated(oldValidatorSetHash, newValidatorSetHash, newEpoch, atSosHeight);
    }

    // ─── View Functions ──────────────────────────────────────────

    function getBurnRecord(uint256 burnId) external view returns (BurnRecord memory) {
        return burns[burnId];
    }

    function isLockProcessed(bytes32 lockId) external view returns (bool) {
        return processedLockIds[lockId];
    }

    function outstandingTvl() public view returns (uint256) {
        return totalMinted - totalBurned;
    }

    function bridgeLimits()
        external
        view
        returns (uint64 _maxTvlSats, uint64 _maxDepositSats, uint256 _outstandingTvl, uint256 _availableTvl)
    {
        uint256 outstanding = outstandingTvl();
        return (maxTvlSats, maxDepositSats, outstanding, uint256(maxTvlSats) - outstanding);
    }

    function bridgeStats()
        external
        view
        returns (uint256 _totalMinted, uint256 _totalBurned, uint256 _burnNonce, uint64 _lastHeight, uint32 _epoch)
    {
        return (totalMinted, totalBurned, burnNonce, lastProcessedHeight, currentEpoch);
    }
}

// ─── Interface for RISC Zero Verifier ────────────────────────────

interface IRiscZeroVerifier {
    /// @notice Verify a Groth16 proof generated by RISC Zero.
    /// @param seal The proof bytes.
    /// @param imageId The expected guest program image ID.
    /// @param journalDigest The hash of the public outputs.
    function verify(bytes calldata seal, bytes32 imageId, bytes32 journalDigest) external view;
}
