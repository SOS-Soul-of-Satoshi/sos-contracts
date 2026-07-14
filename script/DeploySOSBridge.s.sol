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
 *                         [4190364192,2545998775,1505742440,1993265241,
 *                          1706377457,1950196243,2996793630,872274131]
 *                         (canonical source pin from crates/sos-proofs; rerun
 *                         scripts/build-release.sh --verify-only before broadcast).
 *                         bytes32 = the 8 u32 words serialized LITTLE-ENDIAN in order
 *                         (risc0 Digest).
 *   VALSET_TRANSITION_IMAGE_ID — bytes32 of CANONICAL_VALSET_TRANSITION_IMAGE_ID
 *                         [3295450064,2021548311,3086802011,2869179284,
 *                          3684765466,1112374473,765874574,540551583]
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
    bytes32 internal constant BATCH_GUEST_IMAGE_ID = 0x20e2c3f9b7dbc09768cebf5959d0ce76f140b56513a23d741e719fb2d3d8fd33;

    // CANONICAL_VALSET_TRANSITION_IMAGE_ID.
    bytes32 internal constant VALSET_TRANSITION_IMAGE_ID =
        0xd0936cc417617e785bdcfcb7943304ab1a0fa1dbc97c4d428e51a62d9f293820;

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
        uint256 maxDepositRaw = vm.envOr("SOS_MAX_DEPOSIT_SATS", uint256(DEFAULT_MAX_DEPOSIT_SATS));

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
        console2.logBytes32(bridge.bridgeDomain());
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
