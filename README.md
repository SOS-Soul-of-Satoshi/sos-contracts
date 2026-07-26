<p align="center">
  <img src="assets/banner.png" alt="Soul of Satoshi — Post-Quantum Layer 1" width="820">
</p>

<p align="center">
  <a href="#"><img alt="Network" src="https://img.shields.io/badge/network-Sepolia%20testnet-FF6600?style=flat-square"></a>
  <a href="#"><img alt="Solidity" src="https://img.shields.io/badge/solidity-%5E0.8.20-38BDF8?style=flat-square"></a>
  <a href="#"><img alt="Verifier" src="https://img.shields.io/badge/proofs-RISC%20Zero%20Groth16-A78BFA?style=flat-square"></a>
  <a href="#license"><img alt="License" src="https://img.shields.io/badge/license-MIT-3FCF6E?style=flat-square"></a>
</p>

<p align="center"><b>The Ethereum-side contracts for the Soul of Satoshi bridge</b> — proof-authorized, capped Sepolia beta, no project-controlled multisig.</p>

---

> **Operational status (2026-07-19): active capped testnet beta.** Route 2 is
> reconciled to the live four-validator SOS set. A proven validator-set
> transition, real transfers in both directions, exact replay rejection and
> controlled fail-closed recovery passed before node and wallet intake reopened.

## Overview

The SOS bridge moves value between the **Soul of Satoshi** L1 and Ethereum without a custodian or project-controlled signing committee. Every mint is gated by a **STARK proof of a real SOS event**, wrapped as Groth16 and **verified on-chain** by the RISC Zero verifier. The verifier, guest image IDs, SOS validator-set history, Ethereum sync-committee roots and weak-subjectivity anchors remain explicit security assumptions.

| Contract | Role |
|----------|------|
| **`SOSBridge`** | Verifies deposit / withdrawal / validator-set-transition proofs and mints or releases accordingly. Tracks the trusted SOS validator-set hash and follows its rotations via proven overlap-quorum transitions. |
| **`WrappedSOS`** (wSOS) | The ERC-20 representation of SOS on Ethereum, minted 1:1 against SOS locked on the L1, burned to withdraw. |

**How it works**

1. **SOS → ETH:** lock SOS on the L1 → a relayer proves the lock (consensus + inclusion STARK → Groth16) → `processDeposits` verifies the proof and mints wSOS.
2. **ETH → SOS:** burn wSOS via `burnForWithdrawal` → a relayer proves the burn (finality-aware eth-burn STARK) → the SOS node verifies it and releases SOS.

The proof is produced off-chain (a STARK cannot be generated on-chain); the contract only ever **verifies** a seal. This is the production shape: *relayer proves, contract verifies.*

## Deployment controls

- Maximum outstanding bridge TVL: **10,000 SOS** (`1,000,000,000,000` sats).
- Maximum individual deposit: **1,000 SOS** (`100,000,000,000` sats).
- Validator-set changes require a proof of the old and new overlap quorums.
- Deposit and validator-transition replays are rejected on chain.
- SOS timeout refunds remain disabled until cross-chain claim/refund exclusivity is proven.
- The V2 deployment uses a fresh-cutover policy; retired contracts are historical and do not share intake with the current relayer.

These contracts are unaudited testnet software. The caps limit exposure; they do not replace an independent audit or an economic-security review.

The Solidity contract has no project-admin pause key. Operational admission is
fail-closed at the SOS nodes, wallet and relayer: unhealthy validator, proof,
RPC or accounting checks disable new intake. The on-chain caps remain the final
exposure bounds even when admission is enabled.

## Deployed addresses

Current **Sepolia testnet** deployment:

| Component | Address / value |
|---|---|
| Status | `active-capped-public-testnet-beta` |
| `SOSBridge` | `0xB8863C0c094DE2f3f0C50EF96101b53B7374F0C9` |
| `WrappedSOS` | `0x131267484Bec89371dA22fe9Ebc8B0C8476Af679` |
| RISC Zero verifier | `0x7c19C9FEEA4530409404E38249eF30a6AcA2ed23` |
| Bridge domain | `0xb706d5afab98a2371bc5593e86be8ee1262f94dff4c1577741e1f506dd1a27ea` |
| Validator-set epoch / hash | `1113` / `0xd29319e07d34c7c180d2c557e3543fbacf96a7d929095fb47819bad7656459ae` |
| SOS chain ID | `5459795` (`SOS`) |

See [`deployments/sepolia.json`](deployments/sepolia.json) for canonical image
IDs, transaction hashes, caps, migration evidence and the dated operational
status. Addresses may rotate during testnet.

## Build & verify

```bash
# Foundry
git submodule update --init --recursive
forge build
forge test
```

To verify the on-chain bytecode matches this source, compile with the settings in `foundry.toml` and compare against the deployed addresses above (e.g. on Etherscan / Sourcify).

Release tags use the SOS Ed25519 release key. Configure the allowlist committed
in this repository before verifying a tag:

```bash
git config gpg.ssh.allowedSignersFile "$PWD/RELEASE_SIGNERS"
git tag -v v0.3.2-testnet.1
```

The active signing-key fingerprint is
`SHA256:c9hqz7F4dn6rWUF7ABbG8pLxJ9R45vEA95buNaVjuNE`. The retired v1 key remains
in `RELEASE_SIGNERS` only so the historical `v0.2.0-testnet` and superseded
`v0.3.2-testnet` signatures remain independently verifiable.

## Links

- 🌐 Website — **[soulofsatoshi.com](https://soulofsatoshi.com)**
- 🖥️ Node — **[sos-node](https://github.com/SOS-Soul-of-Satoshi/sos-node)**
- 🏛️ Organization — **[SOS-Soul-of-Satoshi](https://github.com/SOS-Soul-of-Satoshi)**

- Whitepaper V2 - **[interactive specification](https://soulofsatoshi.com/wp/)**
- Bridge security model - **[proof-based Ethereum bridge](https://soulofsatoshi.com/ethereum-bridge)**
- Public testnet - **[join and test](https://soulofsatoshi.com/testnet)**

## License

MIT — see [`LICENSE`](LICENSE). Published for transparency and on-chain verification.

<p align="center"><sub>© Soul of Satoshi. Testnet contracts — not audited, no warranty, tokens have no monetary value.</sub></p>
