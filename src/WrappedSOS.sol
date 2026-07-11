// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title WrappedSOS (wSOS)
 * @notice ERC-20 representation of SOS on Ethereum, backed 1:1 by locked SOS on the SOS chain.
 * @dev Only the bridge contract can mint and burn. No admin functions.
 *      Deployed immutably — the bridge address is set at construction and cannot change.
 */
contract WrappedSOS is ERC20 {
    /// @notice The bridge contract that controls minting and burning.
    address public immutable bridge;

    error OnlyBridge();

    modifier onlyBridge() {
        if (msg.sender != bridge) revert OnlyBridge();
        _;
    }

    constructor(address _bridge) ERC20("Wrapped SOS", "wSOS") {
        require(_bridge != address(0), "Bridge cannot be zero address");
        bridge = _bridge;
    }

    /**
     * @notice Mint wSOS to a recipient. Only callable by the bridge contract.
     * @param to The recipient address.
     * @param amount The amount to mint (in SOS sats, 8 decimals).
     */
    function mint(address to, uint256 amount) external onlyBridge {
        _mint(to, amount);
    }

    /**
     * @notice Burn wSOS from a holder. Called when user wants to bridge back to SOS chain.
     * @param from The address to burn from (must have approved bridge).
     * @param amount The amount to burn.
     */
    function burn(address from, uint256 amount) external onlyBridge {
        _burn(from, amount);
    }

    /**
     * @notice 8 decimals to match SOS chain (1 SOS = 100,000,000 sats).
     */
    function decimals() public pure override returns (uint8) {
        return 8;
    }
}
