// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

/**
 * The vault asks this once, when it clones or upgrades an adapter, and keeps the answer: it then calls
 * the premium functions below only on an adapter that has them, and pays nothing per call to know.
 */
interface IBittyV1PremiumAware {
    function supportsPremium() external view returns (bool);
}

interface IBittyV1PremiumYield {
    /**
     * @notice {IBittyV1Yield-withdraw} for a vault that has bought premium: the premium yield fee on the
     *         share of the gain earned between `premiumSince` and `premiumUntil`, the normal fee on the rest.
     */
    function premiumWithdraw(address asset, uint256 amount, address recipient, uint64 premiumSince, uint64 premiumUntil)
        external
        returns (uint256 delivered);
}

interface IBittyV1PremiumBridge {
    /// @notice {IBittyV1BridgeProtocol-bridge} held to the premium fee ceiling.
    function premiumBridge(address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        payable
        returns (uint256 received);

    /// @notice {IBittyV1BridgeProtocol-bridgeTo} held to the premium fee ceiling.
    function premiumBridgeTo(
        address token,
        uint256 amount,
        uint256 fee,
        uint256 destinationChainId,
        bytes32 recipient,
        bytes calldata data
    ) external returns (uint256 received);
}
