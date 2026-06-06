// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IComptroller, IVenusOracle} from "./interfaces/IVenus.sol";

/// @title MegraVenusPriceAdapter
/// @notice Chainlink-compatible feed backed by Venus comptroller oracle (18-dec USD per 1 underlying).
///         Use when Chainlink has no BSC feed (XRP, CAKE, XVS, …).
contract MegraVenusPriceAdapter {
    IVenusOracle public immutable oracle;
    address public immutable vToken;

    constructor(address comptroller_, address vToken_) {
        oracle = IVenusOracle(IComptroller(comptroller_).oracle());
        vToken = vToken_;
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        uint256 p = oracle.getUnderlyingPrice(vToken);
        return (0, int256(p), block.timestamp, block.timestamp, 0);
    }
}
