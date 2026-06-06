// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IMegraFeeVault {
    /// @param holderFallback When eligible holder supply is 0 (typical sell path), holder fee slice
    ///        is credited to this address's pending USDC; use `address(0)` for normal accrual-only path (buy).
    function recordTradeFee(
        address memeToken,
        uint256 usdcFee,
        address holderFallback
    ) external;

    function registerCreator(address memeToken, address creator) external;

    function registerCreatorAndCurve(
        address memeToken,
        address creator,
        address curve
    ) external;

    function setHolderCurve(address memeToken, address curve) external;

    function setMemePair(address memeToken, address pair) external;

    function beforeMemeTransfer(
        address memeToken,
        address from,
        address to,
        uint256 amount
    ) external;
}
