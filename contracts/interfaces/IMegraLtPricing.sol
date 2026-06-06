// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @notice Megra LT vault pricing (MegraVenusVault) for bonding-curve Chainlink fallback.
interface IMegraLtPricing {
    function getTargetPriceUsdt() external view returns (uint256);

    function isLong() external view returns (bool);

    function exchangeRate() external view returns (uint256);
}
