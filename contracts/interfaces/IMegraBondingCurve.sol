// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IMegraBondingCurve {
    function memeToken() external view returns (address);

    function ltToken() external view returns (address);

    function graduated() external view returns (bool);

    function graduationUsdThreshold() external view returns (uint256);

    function graduateSupplyOnly() external view returns (bool);

    function ltReserveUsdc() external view returns (uint256);

    function virtualTokenReserve() external view returns (uint256);

    function virtualLtReserve() external view returns (uint256);

    function realTokenReserve() external view returns (uint256);

    function realLtReserve() external view returns (uint256);

    function getReserves()
        external
        view
        returns (uint256 vToken, uint256 vLt, uint256 rToken, uint256 rLt);

    function isSupplyExhausted() external view returns (bool);

    function isLocked() external view returns (bool);

    function locked() external view returns (bool);

    function initialCurveTokenReserve() external view returns (uint256);

    function memeSoldWei() external view returns (uint256);

    function memeRemainingWei() external view returns (uint256);

    function bondingProgressBps() external view returns (uint256);

    function bondingProgressPercent() external view returns (uint256);

    function canGraduate() external view returns (bool byUsd, bool bySupply);

    function spotPriceUsdcPerToken() external view returns (uint256);

    function quoteBuy(uint256 ltIn) external view returns (uint256);

    function previewAmmSeedMeme(uint256 realLtWei) external view returns (uint256);

    function checkBondingLiquidity()
        external
        view
        returns (
            bool graduatedFlag,
            bool isLockedFlag,
            uint256 swapReserveMemeWei,
            uint256 swapReserveLtWei,
            uint256 swapConstantProductK,
            uint256 realMemeWei,
            uint256 realLtWei,
            uint256 ltReserveUsdcOut,
            uint256 projectedMemeInPairWei,
            uint256 projectedLtInPairWei,
            uint256 projectedLpLiquidity
        );

    function marketSnapshot()
        external
        view
        returns (
            uint256 priceUsdcPerToken,
            uint256 mcFdvUsdc,
            uint256 mcCurveUsdc,
            uint256 ltReserveUsdcOut,
            uint256 memeSold,
            uint256 memeRemaining,
            uint256 supplySoldBps,
            bool graduatedFlag,
            bool isLockedFlag,
            bool canGraduateBySupply,
            bool canGraduateByUsd
        );

    function swapBuy(
        uint256 ltIn,
        uint256 minMemeOut,
        address ltPayer,
        address memeRecipient
    ) external returns (uint256 memeOut);

    function swapSell(
        uint256 memeIn,
        uint256 minLtOut,
        address memePayer,
        address ltRecipient
    ) external;

    function managerWithdrawForGraduation(
        address to
    ) external returns (uint256 ltOut, uint256 memeOut);
}
