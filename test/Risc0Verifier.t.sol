// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {RiscZeroGroth16Verifier} from "risc0/groth16/RiscZeroGroth16Verifier.sol";

/// FEASIBILITY for Gap B: the risc0-ethereum verifier LOGIC (VERSION 5.0.0-rc.1) is right,
/// but its bundled ControlID does NOT match our prover (its selector 0xc27d1bc0 vs our
/// receipt's 0xef6cb709). So deploy the verifier with OUR risc0-zkvm-5.0.0-rc.1 control
/// IDs and confirm (a) SELECTOR()==0xef6cb709, (b) it verifies a REAL local Groth16 seal.
contract Risc0VerifierTest is Test {
    // risc0-zkvm 5.0.0-rc.1 control IDs (extracted from Groth16ReceiptVerifierParameters).
    bytes32 constant CR = 0x4ec911509d6e5607f3bc083c61a2274824c71536ecffa208d02a472ffbde5b04;
    bytes32 constant CR_REV = 0x045bdebf2f472ad008a2ffec3615c724482761a23c08bcf307566e9d5011c94e;
    // bn254: our as_bytes 0xc07a6514…; the contract wants the reversed (ControlID) form.
    bytes32 constant BN254 = 0x04446e66d300eb7fb45c9726bb53c793dda407a62e9601618bb43c5c14657ac0;

    bytes constant SEAL =
        hex"ef6cb7091def3b1e86e0864c3f87c1b1deaa4a5393a6f975b7baeeb16c8cf445a351789a1c099bfaefe4da328a3de0286139c3b78b48be32d4ebadbcd08b0f400fb2a133020f8e1abb758d7f0b1f7e6d6bdba856d9ff637a6e6b85a46cc0fcbf5cc0f26c2b1c2e602190ae98fe98c6545d1f1f38463d8cdc7dff26b0366087a3de9a551d07bae1b5b14123958f07d91ebf427a664e5e94ced007efbcb2c4d046a98a6f1a1ab6d3f76bf30c27ae4b24a5edb6e9cd93a0b70863a1096b72c7553e59469f6a0135847b3ee8d88ba28efd0f5c16dd8105c65b3674c5ef9d72e0615e40f68b602996415bed3d61866a5ad86f61855885c571897e37628e5ba26bd1d3d34284e3";
    bytes32 constant IMAGE_ID = 0x5acb0ee0bd18862e4fc0e48665496bf94d047ab30201ed95fd3c96274bad72f5;
    bytes32 constant JOURNAL_DIGEST = 0xd059f1aeaec88c501c49d735229ee70dab359b69ee2f2074400757345239569b;

    function _sel(bytes32 cr, bytes32 bn) internal returns (bytes4) {
        RiscZeroGroth16Verifier v = new RiscZeroGroth16Verifier(cr, bn);
        bytes4 s = v.SELECTOR();
        emit log_named_bytes32("selector", bytes32(s));
        return s;
    }

    function test_find_selector() public {
        emit log_string("--- control_root as-is ---");
        _sel(CR, BN254);
        emit log_string("--- control_root reversed ---");
        _sel(CR_REV, BN254);
    }

    function test_verify_with_our_control_ids() public {
        // pick the control_root orientation whose SELECTOR == our receipt's 0xef6cb709.
        bytes32 cr = (_sel(CR, BN254) == bytes4(0xef6cb709)) ? CR : CR_REV;
        RiscZeroGroth16Verifier v = new RiscZeroGroth16Verifier(cr, BN254);
        require(v.SELECTOR() == bytes4(0xef6cb709), "no orientation matched our selector");
        v.verify(SEAL, IMAGE_ID, JOURNAL_DIGEST); // reverts on failure; passing = FEASIBLE
    }
}
