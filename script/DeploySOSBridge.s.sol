// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/SOSBridge.sol";

/**
 * @title DeploySOSBridge — explicit, TVL-limited SOSBridge deployment
 *
 * @notice Re-deploys SOSBridge because every prior Sepolia deploy (0xABac75C9…,
 *         0xA15D11c6…, 0xEd721750…) was constructed with expectedChainId = 4346192
 *         ("BQP", the pre-rebrand chain). The LIVE genesis-v2 chain uses
 *         CHAIN_ID = 5459795 ("SOS", 0x534F53) — bound into block_hash_v4 and
 *         committed in the batch journal — so genesis-v2 deposit proofs revert
 *         (ChainIdMismatch) on all old deploys.
 *
 *         wSOS is NOT deployed separately: the SOSBridge constructor deploys WrappedSOS
 *         with itself as the sole minter/burner (immutable, no admin).
 *
 * @dev Every constant below is sourced + cross-checked:
 *   VERIFIER            — RiscZeroGroth16Verifier (risc0-zkvm 5.0.0-rc.1 control IDs),
 *                         image-id-agnostic + reusable (contracts/deployments/sepolia.json).
 *                         On-chain SELECTOR() == 0xef6cb709 == our receipts' selector.
 *   BATCH_GUEST_IMAGE_ID — bytes32 of CANONICAL bridge-batch id
 *                         [2178347599,3404198163,3469044516,733109598,
 *                          738021243,3767981608,1508793009,4217183350]
 *                         (canonical source pin from crates/sos-proofs; rerun
 *                         scripts/build-release.sh --verify-only before broadcast).
 *                         bytes32 = the 8 u32 words serialized LITTLE-ENDIAN in order
 *                         (risc0 Digest), e.g. word0 2178347599 = 0x81d6f24f ->
 *                         LE bytes 4f f2 d6 81.
 *   VALSET_TRANSITION_IMAGE_ID — bytes32 of CANONICAL_VALSET_TRANSITION_IMAGE_ID
 *                         [798921177,3496229183,1305437719,3440582937,
 *                          116538318,1038365227,3539864393,3954269510]
 *                         (crates/btp-proofs-shared/src/lib.rs).
 *   SOS_VALIDATOR_SET_HASH — required deployment input, independently recomputed from
 *                         the validator set frozen at SOS_VALIDATOR_EPOCH.
 *   SOS_VALIDATOR_EPOCH — required deployment input. updateValidatorSet only accepts
 *                         rotations to later epochs.
 *   SOS_CHAIN_ID        — 5459795 (0x534F53 = "SOS"): the genesis-v2 wire chain id
 *                         (sos-primitives CHAIN_ID), confirmed live via sos_nodeInfo
 *                         and in the consensus witness (.chainId 5459795).
 *
 * Run (WSL; never substitute a raw private key):
 *   export PATH=$HOME/.foundry/bin:$PATH
 *   cd /mnt/c/Users/shuta/Source/repos/pqBTCp/contracts
 *   export SOS_VALIDATOR_SET_HASH=0x...
 *   export SOS_VALIDATOR_EPOCH=...
 *   forge script script/DeploySOSBridge.s.sol:DeploySOSBridge \
 *     --rpc-url "$ETH_RPC" \
 *     --keystore "$HOME/.sos/eth-keystore/sos-deployer" \
 *     --password-file "$HOME/.sos/eth-keystore/.password" --broadcast -vvv
 */
contract DeploySOSBridge is Script {
    // RiscZeroGroth16Verifier (Sepolia) — reused from the prior deploy; image-id-agnostic.
    address internal constant VERIFIER = 0x7c19C9FEEA4530409404E38249eF30a6AcA2ed23;

    // CURRENT docker-canonical bridge-batch guest id (see header for provenance).
    bytes32 internal constant BATCH_GUEST_IMAGE_ID =
        0x4ff2d68113f1e7ca246bc5ce5e5db22b7b4ffd2b28d696e0b15aee59761c5dfb;

    // CANONICAL_VALSET_TRANSITION_IMAGE_ID.
    bytes32 internal constant VALSET_TRANSITION_IMAGE_ID =
        0xd9919e2f3f3964d01766cf4d192113cdce3bf2062b32e43d490bfed2465db1eb;

    // genesis-v2 SOS chain id ("SOS" = 0x534F53), bound into block_hash_v4.
    uint32 internal constant SOS_CHAIN_ID = 5459795;

    // Beta lifecycle policy: locks are final and SOS-side timeout refunds are rejected by
    // RPC, mempool, proposal validation and committed-state application. With no competing
    // refund path, Ethereum claims do not expire. claimWindowSecs == 0 is the contract's
    // explicit no-expiry mode; the two clock fields are unused in that mode.
    uint64 internal constant SOS_GENESIS_TIMESTAMP = 0;
    uint32 internal constant SOS_BLOCK_TIME_SECS = 0;
    uint32 internal constant CLAIM_WINDOW_SECS = 0;

    // Immutable beta risk limits. Must match the SOS consensus constants.
    uint64 internal constant DEFAULT_MAX_TVL_SATS = 10_000 * 100_000_000;
    uint64 internal constant DEFAULT_MAX_DEPOSIT_SATS = 1_000 * 100_000_000;

    function run() external {
        bytes32 validatorSetHash = vm.envBytes32("SOS_VALIDATOR_SET_HASH");
        uint256 epochRaw = vm.envUint("SOS_VALIDATOR_EPOCH");
        uint256 maxTvlRaw = vm.envOr("SOS_MAX_TVL_SATS", uint256(DEFAULT_MAX_TVL_SATS));
        uint256 maxDepositRaw =
            vm.envOr("SOS_MAX_DEPOSIT_SATS", uint256(DEFAULT_MAX_DEPOSIT_SATS));

        require(validatorSetHash != bytes32(0), "SOS validator-set hash is zero");
        require(epochRaw <= type(uint32).max, "SOS validator epoch overflows uint32");
        require(maxTvlRaw <= type(uint64).max, "SOS TVL cap overflows uint64");
        require(maxDepositRaw <= type(uint64).max, "SOS deposit cap overflows uint64");

        uint32 validatorEpoch = uint32(epochRaw);
        uint64 maxTvlSats = uint64(maxTvlRaw);
        uint64 maxDepositSats = uint64(maxDepositRaw);

        vm.startBroadcast();
        SOSBridge bridge = new SOSBridge(
            VERIFIER,
            BATCH_GUEST_IMAGE_ID,
            VALSET_TRANSITION_IMAGE_ID,
            validatorSetHash,
            validatorEpoch,
            SOS_CHAIN_ID,
            SOS_GENESIS_TIMESTAMP,
            SOS_BLOCK_TIME_SECS,
            CLAIM_WINDOW_SECS,
            maxTvlSats,
            maxDepositSats
        );
        vm.stopBroadcast();

        console2.log("SOSBridge :", address(bridge));
        console2.log("WrappedSOS:", address(bridge.wsos()));
        console2.log("verifier  :", address(bridge.verifier()));
        console2.logBytes32(bridge.batchGuestImageId());
        console2.logBytes32(bridge.valsetTransitionImageId());
        console2.logBytes32(bridge.validatorSetHash());
        console2.log("epoch     :", bridge.currentEpoch());
        console2.log("chainId   :", bridge.expectedChainId());
        console2.log("genesisTs :", bridge.sosGenesisTimestamp());
        console2.log("blockTime :", bridge.sosBlockTimeSecs());
        console2.log("claimWin  :", bridge.claimWindowSecs());
        console2.log("maxTVL    :", bridge.maxTvlSats());
        console2.log("maxDeposit:", bridge.maxDepositSats());
    }
}
