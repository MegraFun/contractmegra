// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IBounceLeveragedToken} from "./interfaces/IBounceLeveragedToken.sol";
import {IMegraLtPricing} from "./interfaces/IMegraLtPricing.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @title MegraBondingCurve
/// @notice Per-token constant-product bonding curve.
contract MegraBondingCurve is MegraBytecodeTagged {
    IERC20 public immutable memeToken;
    IERC20 public immutable ltToken;
    address public immutable manager;
    address public immutable tradingRouter;

    uint256 public virtualTokenReserve;
    uint256 public virtualLtReserve;
    uint256 public realTokenReserve;
    uint256 public realLtReserve;

    /// @dev No swap fee on curve — protocol trade fee is 0.6% USDT on the router.
    uint256 public constant FEE_BPS = 0;

    /// @dev USDT threshold (18-decimal wei) to graduate when !graduateSupplyOnly.
    uint256 public graduationUsdThreshold;

    /// @dev Supply-only graduation: wait until 750M meme sold out.
    bool public immutable graduateSupplyOnly;

    /// @dev Graduate when curve meme dust ≤ this (full 750M sellout).
    uint256 public constant SUPPLY_DUST_WEI = 1 ether;


    uint256 public immutable initialCurveTokenReserve;

    bool public graduated;

    /// @dev Bonding frozen (750M sold or manager closed). No buy/sell until graduate() seeds pair.
    bool public locked;

    /// @dev Meme USD price when curve locked / supply exhausted (18-dec USDT per token).
    uint256 public priceAnchorUsdcPerToken;
    /// @dev Chainlink target/USD at anchor time (from LT vault feed).
    uint256 public oracleAnchorPriceUsdt;

    error Forbidden();
    error AlreadyGraduated();
    error CurveLocked();
    error ZeroAddress();
    error ExceedsSupply();
    error Slippage();
    error NotEligible();
    error SupplyExhausted();
    error TransferFailed();

    event MegraTrade(
        address indexed trader,
        bool indexed isBuy,
        uint256 amountIn,
        uint256 amountOut
    );
    event MegraReservesUpdated(
        address indexed token,
        uint256 virtualToken,
        uint256 virtualLt,
        uint256 realToken,
        uint256 realLt
    );

    /// @notice Bonding frozen — 750M sold (bySupplySellout=true) or manager closed curve.
    event MegraCurveLocked(
        address indexed token,
        bool bySupplySellout,
        uint256 memeSoldWei,
        uint256 ltInCurveWei
    );

    constructor(
        address memeToken_,
        address ltToken_,
        address manager_,
        address tradingRouter_,
        uint256 virtualToken_,
        uint256 virtualLt_,
        uint256 curveTokenAllocation_,
        uint256 graduationUsdThreshold_,
        bool graduateSupplyOnly_
    ) {
        if (tradingRouter_ == address(0)) revert ZeroAddress();
        memeToken = IERC20(memeToken_);
        ltToken = IERC20(ltToken_);
        manager = manager_;
        tradingRouter = tradingRouter_;
        virtualTokenReserve = virtualToken_;
        virtualLtReserve = virtualLt_;
        realTokenReserve = curveTokenAllocation_;
        initialCurveTokenReserve = curveTokenAllocation_;
        graduationUsdThreshold = graduationUsdThreshold_;
        graduateSupplyOnly = graduateSupplyOnly_;
    }

    uint256 internal constant LT_RATE_FALLBACK = 1e18;
    uint256 internal constant USDT_UNIT = 1e18;

    function _ltExchangeRate() internal view returns (uint256) {
        uint256 rate = IMegraLtPricing(address(ltToken)).exchangeRate();
        return rate > 0 ? rate : LT_RATE_FALLBACK;
    }

    function _chainlinkPriceUsdt() internal view returns (uint256) {
        try IMegraLtPricing(address(ltToken)).getTargetPriceUsdt() returns (
            uint256 p
        ) {
            return p;
        } catch {
            return 0;
        }
    }

    function _isLongLt() internal view returns (bool) {
        try IMegraLtPricing(address(ltToken)).isLong() returns (bool v) {
            return v;
        } catch {
            return true;
        }
    }

    /// @dev Reserve-based spot (bonding active).
    function _spotFromReserves() internal view returns (uint256) {
        uint256 rToken = realTokenReserve + virtualTokenReserve;
        if (rToken == 0) return 0;
        uint256 rLt = realLtReserve + virtualLtReserve;
        if (rLt == 0) return 0;
        return (rLt * _ltExchangeRate()) / rToken;
    }

    /// @dev Scale last liquid reserve price with LT vault Chainlink (BNB/USD) feed.
    function _spotFromOracleAnchor() internal view returns (uint256) {
        uint256 anchor = priceAnchorUsdcPerToken;
        uint256 o0 = oracleAnchorPriceUsdt;
        uint256 o1 = _chainlinkPriceUsdt();
        if (anchor == 0 || o0 == 0 || o1 == 0) return 0;
        if (_isLongLt()) {
            return (anchor * o1) / o0;
        }
        return (anchor * o0) / o1;
    }

    /// @dev Chainlink path when reserves no longer track BNB (sell-back drained LT, or 750M sold).
    function _usesChainlinkSpot() internal view returns (bool) {
        if (priceAnchorUsdcPerToken == 0 || oracleAnchorPriceUsdt == 0) {
            return false;
        }
        if (locked || isSupplyExhausted()) return true;
        // Bonding sell-back only (not fresh launch): oracle anchor when LT drained.
        return _isSellBackLtDust();
    }

    /// @dev Sell-back only (rLt≈0 after prior sells): vault `exchangeRate` is dust — peg virtual LT 1:1 USDT.
    /// Not used at fresh launch (memeSold=0): launch spot must match post-buy `_spotFromReserves()` × vault rate.
    function _spotFromVirtualSeed() internal view returns (uint256) {
        uint256 rToken = realTokenReserve + virtualTokenReserve;
        if (virtualLtReserve == 0 || rToken == 0) return 0;
        return (virtualLtReserve * LT_RATE_FALLBACK) / rToken;
    }

    /// @dev True when curve LT was sold back to dust (not fresh launch).
    function _isSellBackLtDust() internal view returns (bool) {
        return realLtReserve <= SUPPLY_DUST_WEI && _memeSoldWei() > 0;
    }

    function _spotPriceForSnapshot() internal view returns (uint256) {
        if (!locked && !isSupplyExhausted()) {
            // Fresh launch (memeSold=0, rLt=0): reserve spot with virtualLt × exchangeRate — same as after first buy.
            if (_isSellBackLtDust()) {
                uint256 virtualSpot = _spotFromVirtualSeed();
                if (virtualSpot > 0) return virtualSpot;
            }
            uint256 reserveSpot = _spotFromReserves();
            if (reserveSpot > 0) return reserveSpot;
        }
        if (_usesChainlinkSpot()) {
            uint256 oracleSpot = _spotFromOracleAnchor();
            if (oracleSpot > 0) return oracleSpot;
        }
        return _spotFromReserves();
    }

    /// @dev Snapshot reserve price + Chainlink while curve still has real LT (before sell-out / lock).
    function _syncPriceAnchorIfLiquid() internal {
        if (realLtReserve <= SUPPLY_DUST_WEI) return;
        uint256 spot = _spotFromReserves();
        if (spot == 0) return;
        priceAnchorUsdcPerToken = spot;
        uint256 o = _chainlinkPriceUsdt();
        if (o > 0) oracleAnchorPriceUsdt = o;
    }

    /// @notice USD value of LT in curve (USDT 18-decimal wei). Router uses when !graduateSupplyOnly.
    function ltReserveUsdc() public view returns (uint256) {
        if (realLtReserve == 0) return 0;
        return (realLtReserve * _ltExchangeRate()) / USDT_UNIT;
    }

    function getReserves()
        external
        view
        returns (uint256 vToken, uint256 vLt, uint256 rToken, uint256 rLt)
    {
        return (virtualTokenReserve, virtualLtReserve, realTokenReserve, realLtReserve);
    }

    /// @notice True when all curve allocation (750M) has been bought — must graduate, no bonding sells.
    function isSupplyExhausted() public view returns (bool) {
        return realTokenReserve <= SUPPLY_DUST_WEI;
    }

    /// @notice Bonding trade locked (750M sold out or curve closed). Use before buy/sell on curve.
    function isLocked() public view returns (bool) {
        return locked;
    }

    /// @notice Meme tokens sold from this curve allocation (18-dec wei).
    function memeSoldWei() public view returns (uint256) {
        return _memeSoldWei();
    }

    /// @notice Meme tokens still on the bonding curve (18-dec wei).
    function memeRemainingWei() public view returns (uint256) {
        return realTokenReserve;
    }

    /// @notice Bonding progress in basis points (0 = 0%, 10_000 = 100%).
    function bondingProgressBps() public view returns (uint256) {
        return _bondingProgressBps();
    }

    /// @notice Bonding progress percent with 2 decimals (e.g. 4567 = 45.67%).
    function bondingProgressPercent() public view returns (uint256) {
        return _bondingProgressBps() / 100;
    }

    function canGraduate() external view returns (bool byUsd, bool bySupply) {
        bySupply = isSupplyExhausted();
        byUsd = false;
    }

    /// @notice Spot price USD (18 decimals) per 1 whole meme token.
    function spotPriceUsdcPerToken() public view returns (uint256) {
        return _spotPriceForSnapshot();
    }

    function quoteBuy(uint256 ltIn) external view returns (uint256) {
        return _getAmountOut(
            ltIn,
            realLtReserve + virtualLtReserve,
            realTokenReserve + virtualTokenReserve
        );
    }

    /// @notice Preserve-price AMM seed: tToken = ℓ × v0 / (ℓ + v1).
    function previewAmmSeedMeme(uint256 realLtWei) public view returns (uint256) {
        return _previewAmmSeedMeme(realLtWei);
    }

    function _previewAmmSeedMeme(uint256 realLtWei) internal view returns (uint256) {
        if (realLtWei == 0 || virtualLtReserve == 0) return 0;
        return (realLtWei * virtualTokenReserve) / (realLtWei + virtualLtReserve);
    }

    /// @notice Pre-graduate liquidity snapshot (swap depth + real LT + projected AMM seed).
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
        )
    {
        graduatedFlag = graduated;
        isLockedFlag = locked;
        realMemeWei = realTokenReserve;
        realLtWei = realLtReserve;
        swapReserveMemeWei = realMemeWei + virtualTokenReserve;
        swapReserveLtWei = realLtWei + virtualLtReserve;
        swapConstantProductK = swapReserveMemeWei * swapReserveLtWei;
        ltReserveUsdcOut = ltReserveUsdc();
        projectedLtInPairWei = realLtWei;
        projectedMemeInPairWei = _previewAmmSeedMeme(realLtWei);
        projectedLpLiquidity = _sqrt(
            projectedMemeInPairWei * projectedLtInPairWei
        );
    }

    /// @notice Single-call market snapshot for backend/UI. Returns 18-dec USD values.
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
        )
    {
        uint256 initialCurve = initialCurveTokenReserve;

        priceUsdcPerToken = _spotPriceForSnapshot();
        if (priceUsdcPerToken > 0) {
            mcFdvUsdc = (priceUsdcPerToken * memeToken.totalSupply()) / 1e18;
            mcCurveUsdc = (priceUsdcPerToken * initialCurve) / 1e18;
        }
        ltReserveUsdcOut = ltReserveUsdc();
        memeRemaining = realTokenReserve;
        memeSold = _memeSoldWei();
        supplySoldBps = _bondingProgressBps();
        graduatedFlag = graduated;
        isLockedFlag = locked;
        canGraduateBySupply = isSupplyExhausted();
        canGraduateByUsd = false;
    }

    function swapBuy(
        uint256 ltIn,
        uint256 minMemeOut,
        address ltPayer,
        address memeRecipient
    ) external returns (uint256 memeOut) {
        if (msg.sender != tradingRouter) revert Forbidden();
        if (locked) revert CurveLocked();
        if (graduated) revert AlreadyGraduated();
        if (isSupplyExhausted()) revert SupplyExhausted();
        memeOut = _buy(ltIn, minMemeOut, ltPayer, memeRecipient);
    }

    function _buy(
        uint256 ltIn,
        uint256 minMemeOut,
        address ltPayer,
        address memeRecipient
    ) internal returns (uint256 memeOut) {
        memeOut = _getAmountOut(
            ltIn,
            realLtReserve + virtualLtReserve,
            realTokenReserve + virtualTokenReserve
        );
        // Cap at curve allocation (750M); excess virtual CP output is not sold.
        if (memeOut > realTokenReserve) memeOut = realTokenReserve;
        if (memeOut < minMemeOut) revert Slippage();
        realLtReserve += ltIn;
        realTokenReserve -= memeOut;
        if (!ltToken.transferFrom(ltPayer, address(this), ltIn)) revert TransferFailed();
        if (!memeToken.transfer(memeRecipient, memeOut)) revert TransferFailed();
        emit MegraTrade(memeRecipient, true, ltIn, memeOut);
        _emitReserves();
        _syncPriceAnchorIfLiquid();
        if (isSupplyExhausted()) {
            _lockCurve(true);
        }
    }

    function swapSell(
        uint256 memeIn,
        uint256 minLtOut,
        address memePayer,
        address ltRecipient
    ) external {
        if (msg.sender != tradingRouter) revert Forbidden();
        if (locked) revert CurveLocked();
        if (graduated) revert AlreadyGraduated();
        if (isSupplyExhausted()) revert SupplyExhausted();

        uint256 reserveIn = realTokenReserve + virtualTokenReserve;
        uint256 reserveOut = realLtReserve + virtualLtReserve;
        if (reserveIn == 0 || reserveOut == 0) revert Slippage();

        uint256 memeUsed = memeIn;
        uint256 ltOut = _getAmountOut(memeIn, reserveIn, reserveOut);

        /// @dev Quote uses virtual+real LT; only `realLtReserve` can leave the curve.
        if (ltOut > realLtReserve) {
            if (realLtReserve == 0) revert Slippage();
            ltOut = realLtReserve;
            memeUsed = _getAmountIn(ltOut, reserveOut, reserveIn);
            if (memeUsed == 0 || memeUsed > memeIn) revert Slippage();
        }

        if (ltOut < minLtOut) revert Slippage();
        realTokenReserve += memeUsed;
        realLtReserve -= ltOut;
        if (!memeToken.transferFrom(memePayer, address(this), memeUsed))
            revert TransferFailed();
        if (!ltToken.transfer(ltRecipient, ltOut)) revert TransferFailed();
        emit MegraTrade(ltRecipient, false, memeUsed, ltOut);
        _emitReserves();
        _syncPriceAnchorIfLiquid();
    }

    /// @notice Manager graduation path: withdraw LT + meme only when `canGraduate`.
    function managerWithdrawForGraduation(
        address to
    ) external returns (uint256 ltOut, uint256 memeOut) {
        if (msg.sender != manager) revert Forbidden();
        if (to == address(0)) revert ZeroAddress();
        if (!graduated) {
            (, bool bySupply) = this.canGraduate();
            if (!bySupply) revert NotEligible();
            _closeForGraduation();
        }
        return _transferAllBalances(to);
    }

    function _closeForGraduation() internal {
        _lockCurve(false);
        realLtReserve = 0;
        realTokenReserve = 0;
        graduated = true;
        _emitReserves();
    }

    function _transferAllBalances(
        address to
    ) internal returns (uint256 ltOut, uint256 memeOut) {
        ltOut = ltToken.balanceOf(address(this));
        memeOut = memeToken.balanceOf(address(this));
        if (ltOut > 0 && !ltToken.transfer(to, ltOut)) revert TransferFailed();
        if (memeOut > 0 && !memeToken.transfer(to, memeOut)) revert TransferFailed();
    }

    function _memeSoldWei() internal view returns (uint256) {
        uint256 initialCurve = initialCurveTokenReserve;
        uint256 remaining = realTokenReserve;
        return initialCurve > remaining ? initialCurve - remaining : 0;
    }

    function _bondingProgressBps() internal view returns (uint256) {
        uint256 initialCurve = initialCurveTokenReserve;
        if (initialCurve == 0) return 0;
        return (_memeSoldWei() * 10_000) / initialCurve;
    }

    function _lockCurve(bool bySupplySellout) internal {
        if (locked) return;
        _syncPriceAnchorIfLiquid();
        uint256 sold = _memeSoldWei();
        locked = true;
        emit MegraCurveLocked(
            address(memeToken),
            bySupplySellout,
            sold,
            realLtReserve
        );
    }

    function _emitReserves() private {
        emit MegraReservesUpdated(
            address(memeToken),
            virtualTokenReserve,
            virtualLtReserve,
            realTokenReserve,
            realLtReserve
        );
    }

    function _getAmountOut(
        uint256 amountIn,
        uint256 reserveIn,
        uint256 reserveOut
    ) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * (10000 - FEE_BPS);
        return (amountInWithFee * reserveOut) / (reserveIn * 10000 + amountInWithFee);
    }

    /// @dev Inverse CP (FEE_BPS=0): `amountIn` for exact `amountOut` (< reserveOut).
    function _getAmountIn(
        uint256 amountOut,
        uint256 reserveOut,
        uint256 reserveIn
    ) internal pure returns (uint256) {
        if (amountOut == 0 || amountOut >= reserveOut || reserveIn == 0) return 0;
        return (amountOut * reserveIn) / (reserveOut - amountOut);
    }

    function _sqrt(uint256 y) private pure returns (uint256 z) {
        if (y == 0) return 0;
        z = y;
        uint256 x = (y / 2) + 1;
        while (x < z) {
            z = x;
            x = (y / x + x) / 2;
        }
    }
}
