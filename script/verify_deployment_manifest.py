#!/usr/bin/env python3
"""Fail closed on inconsistent public deployment metadata."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path


ADDRESS = re.compile(r"^0x[0-9a-fA-F]{40}$")
BYTES32 = re.compile(r"^0x[0-9a-fA-F]{64}$")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"deployment manifest invalid: {message}")


def main() -> None:
    path = Path(sys.argv[1] if len(sys.argv) > 1 else "deployments/sepolia.json")
    data = json.loads(path.read_text(encoding="utf-8"))

    require(data["network"] == "sepolia", "network must be sepolia")
    require(data["ethChainId"] == 11155111, "unexpected Ethereum chain ID")
    require(data["bridgeProtocolVersion"] == 2, "unexpected bridge protocol version")
    for field in ("deployer", "SOSBridge", "WrappedSOS"):
        require(bool(ADDRESS.fullmatch(data[field])), f"{field} is not an address")
    for field in ("bridgeDomain", "deployTx"):
        require(bool(BYTES32.fullmatch(data[field])), f"{field} is not bytes32")

    args = data["constructorArgs"]
    images = data["imageIds_u32le"]
    require(args["batchGuestImageId"] == images["bridge_batch_bytes32"], "bridge image ID drift")
    require(
        args["valsetTransitionImageId"] == images["valset_transition_bytes32"],
        "validator-transition image ID drift",
    )
    require(0 < args["maxDepositSats"] <= args["maxTvlSats"], "invalid TVL limits")

    current = data["currentValidatorSet"]
    transition = data["validatorSetTransitionV032"]
    require(current["sosAndContractMatch"] is True, "validator sets are not reconciled")
    require(current["validatorSetHash"] == transition["newValidatorSetHash"], "validator hash drift")
    require(current["currentEpoch"] == transition["newEpoch"], "validator epoch drift")
    require(transition["exactReplay"] == "rejected", "transition replay was not rejected")

    canary = data["releaseCanaryV032"]
    final = canary["finalObservedState"]
    require(canary["status"] == "passed", "release canary did not pass")
    require(canary["sosToEthereum"]["exactReplay"] == "LockAlreadyProcessed", "deposit replay gate failed")
    require(canary["ethereumToSos"]["exactReplay"] == "already-finalized", "release replay gate failed")
    require(
        final["contractTotalMintedSats"] - final["contractTotalBurnedSats"]
        == final["outstandingTvlSats"]
        == final["wSosTotalSupplySats"],
        "bridge supply accounting does not reconcile",
    )
    require(final["supplyReconciled"] is True, "supply reconciliation is not asserted")
    require(data["operationsEnabled"] == final["operationsEnabled"], "operational status drift")
    require(
        data["status"].startswith("active-") == data["operationsEnabled"],
        "status and operationsEnabled disagree",
    )

    print(f"deployment manifest verified: {path}")


if __name__ == "__main__":
    main()
