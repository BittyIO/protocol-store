// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {DeployProtocols} from "./DeployProtocols.sol";

/**
 * @title DeployRobinhood
 * @notice Robinhood Chain (Arbitrum Orbit L2, id 4663).
 *
 * @dev Uniswap is the chain's public AMM. CoW Swap is the intent venue since CoW launched here
 *      (December 2026): its settlement and vault relayer sit at the same addresses as on every other
 *      chain, and its order book is api.cow.fi/robinhood. UniswapX was withdrawn — its orders fill at
 *      the signed price, so they need an oracle floor, and the tokens it was meant for are the ones
 *      with no Chainlink feed here. There is no Aave
 *      (Morpho is the lending venue, and no adapter exists for it yet), nor Lido or Sky. Add the others
 *      as adapters and venues appear.
 *
 *      Run:  forge script script/DeployRobinhood.s.sol:DeployRobinhood --rpc-url robinhood --broadcast -vvvv
 */
contract DeployRobinhood is DeployProtocols {
    function deploy() public override {
        _deployUniswapUniversal();
        _deployCoWSwap();
        _deployAcrossBridge();
    }
}
