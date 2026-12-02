// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

/**
 * @title BittyV1PremiumFee
 * @notice For the paths the vault does not drive itself - a CoW order checked at settlement, a yield fee
 *         collected by anyone, the views - which have to ask the vault whether it is premium. The vault
 *         tells the adapter on every path it drives ({IBittyV1PremiumYield}, {IBittyV1PremiumBridge},
 *         the swap `data`), so those pay for no call back.
 */
library BittyV1PremiumFee {
    /**
     * @dev Asked without reverting: a vault from before premium has no `isPremium`, and it must still
     *      be able to trade, so it pays the normal fee.
     */
    function isPremium(address vault) internal view returns (bool) {
        (bool ok, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("isPremium()"));
        return ok && ret.length >= 32 && abi.decode(ret, (bool));
    }

    function premiumPeriod(address vault) internal view returns (uint64 since, uint64 until) {
        (bool ok, bytes memory ret) = vault.staticcall(abi.encodeWithSignature("premiumPeriod()"));
        if (ok && ret.length >= 64) (since, until) = abi.decode(ret, (uint64, uint64));
    }
}
