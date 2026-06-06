// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IMegraBounceHelper {
    function mintLtFromUsdc(
        address lt,
        address recipient,
        uint256 usdcAmount
    ) external returns (uint256 ltMinted);

    function redeemLtTo(
        address lt,
        address recipient,
        uint256 ltAmount
    ) external returns (uint256 usdcOut);
}
