// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @notice Public dex factory API — createPair and pair lookups.
interface IMegraDexFactory {
    function owner() external view returns (address);

    function getPair(address tokenA, address tokenB) external view returns (address);

    function allPairsLength() external view returns (uint256);

    function allPairs(uint256 index) external view returns (address);

    function createPair(
        address tokenA,
        address tokenB
    ) external returns (address pair);
}
