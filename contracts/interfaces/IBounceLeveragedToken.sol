// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @notice Minimal Bounce Leveraged Token surface (HyperEVM).
interface IBounceLeveragedToken {
    function exchangeRate() external view returns (uint256);

    function targetAsset() external view returns (string memory);

    function targetLeverage() external view returns (uint256);

    function isLong() external view returns (bool);

    function mint(address to_, uint256 baseAmount_, uint256 minOut_) external;

    function redeem(
        address to_,
        uint256 ltAmount_,
        uint256 minBaseAmount_
    ) external;

    function prepareRedeem(uint256 ltAmount_) external;

    function baseAssetBalance() external view returns (uint256);

    function ltToBaseAmount(uint256 ltAmount_) external view returns (uint256);

    function baseToLtAmount(uint256 baseAmount_) external view returns (uint256);
}
