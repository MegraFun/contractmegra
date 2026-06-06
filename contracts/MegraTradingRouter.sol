// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IBounceLeveragedToken} from "./interfaces/IBounceLeveragedToken.sol";
import {IMegraBondingCurve} from "./interfaces/IMegraBondingCurve.sol";
import {IMegraPair} from "./interfaces/IMegraPair.sol";
import {IMegraFeeVault} from "./interfaces/IMegraFeeVault.sol";
import {IMegraLaunchpadManager} from "./interfaces/IMegraLaunchpadManager.sol";
import {IMegraBounceHelper} from "./interfaces/IMegraBounceHelper.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

interface IMegraMintRewards {
    function onBuy(address meme, address user, uint256 usdtAmount) external;
    function onSell(address meme, address user, uint256 memeAmount, uint256 usdtAmount) external;
}

/// @title MegraTradingRouter
/// @notice UUPS implementation: trade only. `treasury` slot reserved (zero).
/// @dev Deploy behind MegraERC1967Proxy; users approve the proxy address (fixed across upgrades).
contract MegraTradingRouter is MegraBytecodeTagged {
    // --- proxy storage (append-only; do not reorder) ---
    IERC20 public usdt;
    IMegraFeeVault public feeVault;
    IMegraLaunchpadManager public launchpadManager;
    IMegraBounceHelper public bounceHelper;
    address public owner;
    /// @dev Reserved slot (address(0)).
    address public treasury;
    uint256 public tradeFeeBps;
    address public mintRewards;
    uint256[47] private __gap;

    // --- UUPS (not in proxy storage layout) ---
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint8 private _initializedVersion;

    event Upgraded(address indexed implementation);

    error MegraRouter__AlreadyInitialized();
    error MegraRouter__NotInitialized();
    error MegraRouter__Forbidden();
    error MegraRouter__UpgradeFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert MegraRouter__Forbidden();
        _;
    }

    modifier initializer() {
        if (_initializedVersion != 0) revert MegraRouter__AlreadyInitialized();
        _initializedVersion = 1;
        _;
    }

    constructor() {
        _initializedVersion = type(uint8).max;
    }

    function implementation() external view returns (address impl) {
        assembly {
            impl := sload(IMPLEMENTATION_SLOT)
        }
    }

    function upgradeToAndCall(
        address newImplementation,
        bytes calldata data
    ) external payable onlyOwner {
        _authorizeUpgrade(newImplementation);
        assembly {
            sstore(IMPLEMENTATION_SLOT, newImplementation)
        }
        emit Upgraded(newImplementation);
        if (data.length > 0) {
            (bool ok, bytes memory returndata) = newImplementation.delegatecall(data);
            if (!ok) {
                if (returndata.length > 0) {
                    assembly {
                        revert(add(returndata, 32), mload(returndata))
                    }
                }
                revert MegraRouter__UpgradeFailed();
            }
        }
    }

    function _authorizeUpgrade(address) internal view onlyOwner {}

    function _getInitializedVersion() internal view returns (uint8) {
        return _initializedVersion;
    }

    // --- router logic ---
    /// @dev Must match MegraBondingCurve.FEE_BPS (0 — curve CP has no fee).
    uint256 private constant CURVE_FEE_BPS = 0;

    /// @dev Must match MegraBondingCurve.SUPPLY_DUST_WEI (750M curve sold out).
    uint256 private constant CURVE_SUPPLY_DUST_WEI = 1 ether;

    /// @dev Bonding sell: max meme per swap before virtual-LT cap; router loops to drain 100% bag.
    uint256 private constant MAX_BONDING_SELL_ROUNDS = 48;

    /// @dev LT→USDT redeem chunks (Venus idle cap); 12 was too low for 100% bag sells.
    uint256 private constant MAX_LT_REDEEM_ROUNDS = 64;

    /// @dev Recommended `minUsdcOut` buffer on `quoteSellByMeme` / `quoteSellGraduatedByMeme` (1%).
    uint256 private constant SELL_QUOTE_MIN_OUT_BPS = 100;

    /// @dev Bounce LT minimum mint size in USDT (18 decimals). Mints below this revert in Bounce.
    uint256 public constant BOUNCE_MIN_MINT_USDT = 0; // Venus has no minimum

    /// @dev Peg when LT vault `exchangeRate()==0` or NAV mint quote is zero (preview only).
    uint256 private constant LT_RATE_FALLBACK = 1e18;

    /// @dev BSC USDT / stable amounts: inputs, outputs, fees, quotes (18-decimal wei).
    uint256 internal constant USD_UNIT = 1e18;

    /// @dev Max trade fee (basis points). Owner cannot set 100% rug fee.
    uint256 public constant MAX_TRADE_FEE_BPS = 1000; // 10%

    event Buy(
        address indexed trader,
        address indexed curve,
        uint256 usdcIn,
        uint256 ltMinted,
        uint256 memeOut
    );

    event Sell(
        address indexed trader,
        address indexed curve,
        uint256 memeIn,
        uint256 ltFromCurve,
        uint256 usdcOut
    );
    event BuyGraduated(
        address indexed trader,
        address indexed pair,
        address indexed meme,
        uint256 usdcIn,
        uint256 ltMinted,
        uint256 memeOut
    );

    event SellGraduated(
        address indexed trader,
        address indexed pair,
        address indexed meme,
        uint256 memeIn,
        uint256 ltOut,
        uint256 usdcOut
    );

    error MegraRouter__Graduated();
    error MegraRouter__Locked();
    error MegraRouter__SupplyExhausted();
    error MegraRouter__ZeroAmount();
    error MegraRouter__Slippage();
    error MegraRouter__RedeemIncomplete(uint256 ltLeft);
    error MegraRouter__SellIncomplete(uint256 memeLeft);
    error MegraRouter__NoPairSwap();
    /// @dev LT vault returned zero LT for USDT (e.g. stale NAV quote) and mint did not run.
    error MegraRouter__ZeroLtMinted();
    error MegraRouter__ZeroMemeOut();
    /// @notice Need at least `minUsdcIn` (USDT 18-dec) so Bounce can mint the required $10 LT chunk.
    error MegraRouter__UsdcBelowBounceMin(uint256 minUsdcIn);

    event OwnershipTransferred(
        address indexed previousOwner,
        address indexed newOwner
    );
    event TradeFeeCollected(
        address indexed memeToken,
        address indexed trader,
        uint256 usdcFee,
        bool isBuy
    );
    event TradeFeeBpsUpdated(uint256 previousBps, uint256 newBps);
    event LaunchAndBuy(
        address indexed creator,
        address indexed token,
        address indexed curve,
        uint256 usdcIn,
        uint256 ltMinted,
        uint256 memeOut,
        string uri
    );
    event BuyUsdcRefunded(
        address indexed trader,
        address indexed curve,
        uint256 usdcRefunded,
        uint256 ltNotUsed
    );

    /// @dev All `usdc*` fields are USDT 18-decimal wei (`USD_UNIT`). `meme*` / `lt*` are 18-dec token wei.
    struct BuyQuote {
        uint256 usdcIn;
        uint256 usdcGrossUsed;
        uint256 usdcRefundEstimated;
        uint256 usdcNetForMint;
        uint256 fee;
        uint256 ltEstimatedFull;
        uint256 ltEstimatedMinted;
        uint256 ltForBuy;
        uint256 ltRefundEstimated;
        uint256 memeOutEstimated;
        uint256 minGrossRequired;
        bool belowBounceMin;
    }

    /// @dev USDT amounts 18-dec wei; meme/LT 18-dec wei.
    struct BuyGraduatedQuote {
        uint256 usdcIn;
        uint256 usdcTrade;
        uint256 fee;
        uint256 ltMintedEstimated;
        uint256 memeOutEstimated;
    }

    /// @dev `memeIn` / LT 18-dec wei; USDT out fields 18-dec wei.
    struct SellQuote {
        uint256 memeIn;
        uint256 ltOutEstimated;
        uint256 usdcGrossEstimated;
        uint256 fee;
        uint256 usdcOutEstimated;
        /// @dev Safe `sell(..., minUsdcOut)` — matches chunked sell/redeem with slippage buffer.
        uint256 minUsdcOut;
    }

    /// @notice One-time init on proxy (delegatecall). Implementation constructor locks itself.
    function initialize(
        address usdt_,
        address feeVault_,
        address launchpadManager_,
        address bounceHelper_,
        uint256 tradeFeeBps_
    ) external initializer {
        require(usdt_ != address(0), "MegraRouter: ZERO_USDT");
        require(feeVault_ != address(0), "MegraRouter: ZERO_FEE_VAULT");
        require(launchpadManager_ != address(0), "MegraRouter: ZERO_MGR");
        require(bounceHelper_ != address(0), "MegraRouter: ZERO_BOUNCE");
        require(tradeFeeBps_ <= 10_000, "MegraRouter: BPS");
        usdt = IERC20(usdt_);
        feeVault = IMegraFeeVault(feeVault_);
        launchpadManager = IMegraLaunchpadManager(launchpadManager_);
        bounceHelper = IMegraBounceHelper(bounceHelper_);
        tradeFeeBps = tradeFeeBps_;
        owner = msg.sender;
    }

    /// @notice Launch meme + creator first buy in one tx.
    /// @dev `usdcIn` / refunds: USDT 18-decimal wei. If `usdcIn` exceeds LT needed for remaining curve meme,
    ///      only `usdcGrossUsed` is taken; surplus USDT is returned in the same tx (`BuyUsdcRefunded`).
    /// @param usdcIn Gross USDT from user (`parseUnits(amount, 18)` on BSC).
    function launchAndBuy(
        string calldata name_,
        string calldata symbol_,
        address lt_,
        string calldata uri_,
        uint256 usdcIn,
        uint256 minMemeOut
    ) external returns (address token, address curve, uint256 memeOut) {
        if (usdcIn == 0) revert MegraRouter__ZeroAmount();

        (token, curve) = launchpadManager.launchFor(
            msg.sender,
            name_,
            symbol_,
            lt_,
            uri_
        );

        require(usdt.transferFrom(msg.sender, address(this), usdcIn), "MegraRouter: USDC_IN");

        uint256 ltUsed;
        uint256 usdcGrossUsed;
        uint256 fee;
        (memeOut, ltUsed, usdcGrossUsed, fee) = _buyOnCurve(
            curve,
            lt_,
            token,
            usdcIn,
            minMemeOut,
            msg.sender
        );

        uint256 refund = usdcIn - usdcGrossUsed;
        if (refund > 0) {
            require(usdt.transfer(msg.sender, refund), "MegraRouter: USDC_REFUND");
            emit BuyUsdcRefunded(msg.sender, curve, refund, 0);
        }
        _forwardTradeFee(token, fee, true, address(0));
        _notifyMintRewards(token, msg.sender, usdcGrossUsed - fee, true);

        // Same Buy log as `buy()` so trade indexers can persist to `trades`.
        emit Buy(msg.sender, curve, usdcGrossUsed - fee, ltUsed, memeOut);

        emit LaunchAndBuy(
            msg.sender,
            token,
            curve,
            usdcGrossUsed - fee,
            ltUsed,
            memeOut,
            uri_
        );
    }

    function setTradeFeeBps(uint256 bps) external onlyOwner {
        require(bps <= MAX_TRADE_FEE_BPS, "MegraRouter: FEE_CAP");
        emit TradeFeeBpsUpdated(tradeFeeBps, bps);
        tradeFeeBps = bps;
    }

    function setMintRewards(address mintRewards_) external onlyOwner {
        mintRewards = mintRewards_;
    }

    /// @notice Mint LT from USDT, then buy meme on bonding curve (single tx).
    /// @dev `usdcIn` USDT 18-dec wei. Surplus over bonding need is refunded.
    /// @param usdcIn Gross USDT 18-decimal wei.
    function buy(
        address curve,
        uint256 usdcIn,
        uint256 minMemeOut
    ) external returns (uint256 memeOut) {
        if (usdcIn == 0) revert MegraRouter__ZeroAmount();
        _requireBondingTradeActive(curve);

        address lt = IMegraBondingCurve(curve).ltToken();
        address meme = IMegraBondingCurve(curve).memeToken();

        require(usdt.transferFrom(msg.sender, address(this), usdcIn), "MegraRouter: USDC_IN");

        uint256 ltUsed;
        uint256 usdcGrossUsed;
        uint256 fee;
        (memeOut, ltUsed, usdcGrossUsed, fee) = _buyOnCurve(
            curve,
            lt,
            meme,
            usdcIn,
            minMemeOut,
            msg.sender
        );

        uint256 refund = usdcIn - usdcGrossUsed;
        if (refund > 0) {
            require(usdt.transfer(msg.sender, refund), "MegraRouter: USDC_REFUND");
            emit BuyUsdcRefunded(msg.sender, curve, refund, 0);
        }
        _forwardTradeFee(meme, fee, true, address(0));
        _notifyMintRewards(meme, msg.sender, usdcGrossUsed - fee, true);

        emit Buy(msg.sender, curve, usdcGrossUsed - fee, ltUsed, memeOut);
    }

    /// @notice Bonding preview: USDT in → meme out (router fee + LT peg + curve CP AMM).
    /// @dev All returned USDT fields use 18-decimal wei (`USD_UNIT`). `memeOutEstimated` = meme 18-dec wei.
    /// @param usdcIn Gross USDT 18-decimal wei.
    function quoteBuyByUsdc(
        address curve,
        uint256 usdcIn
    ) external view returns (BuyQuote memory q) {
        q.usdcIn = usdcIn;
        if (usdcIn == 0) return q;
        if (_isCurveLocked(curve)) {
            return q;
        }

        address lt = IMegraBondingCurve(curve).ltToken();
        uint256 feeBps = tradeFeeBps;
        uint256 denom = 10_000 - feeBps;

        uint256 usdcNetFull = (usdcIn * denom) / 10_000;
        // Keep quote path aligned with runtime buy path to reduce optimistic drift.
        q.ltEstimatedFull = _effectiveLtFromUsdc(lt, usdcNetFull);
        uint256 safeLt = _capLtForCurve(curve, q.ltEstimatedFull, usdcIn);
        safeLt = _capLtIfExceedsMemeSupply(curve, safeLt);
        if (safeLt == 0) return q;

        q.minGrossRequired = (BOUNCE_MIN_MINT_USDT * 10_000 + denom - 1) / denom;
        q.usdcGrossUsed = usdcIn;
        if (q.usdcGrossUsed > 0 && q.usdcGrossUsed < q.minGrossRequired) {
            if (usdcIn < q.minGrossRequired) {
                q.belowBounceMin = true;
                return q;
            }
        }

        q.fee = (q.usdcGrossUsed * feeBps) / 10_000;
        q.usdcNetForMint = q.usdcGrossUsed - q.fee;
        q.ltEstimatedMinted = _effectiveLtFromUsdc(lt, q.usdcNetForMint);
        q.ltForBuy = q.ltEstimatedMinted < safeLt
            ? q.ltEstimatedMinted
            : safeLt;
        q.ltRefundEstimated = q.ltEstimatedMinted > q.ltForBuy
            ? q.ltEstimatedMinted - q.ltForBuy
            : 0;
        q.memeOutEstimated = _quoteBuyCurve(curve, q.ltForBuy);
        q.usdcRefundEstimated = 0;
    }

    /// @notice Bonding preview: meme in → USDT out.
    /// @dev `usdcOutEstimated` / `fee` / `usdcGrossEstimated`: USDT 18-dec wei. `memeIn`: 18-dec wei.
    function quoteSellByMeme(
        address curve,
        uint256 memeIn
    ) external view returns (SellQuote memory q) {
        q.memeIn = memeIn;
        if (memeIn == 0 || _isCurveLocked(curve)) {
            return q;
        }

        address lt = IMegraBondingCurve(curve).ltToken();
        q.ltOutEstimated = _quoteSellBondingLtTotal(curve, memeIn);
        q.usdcGrossEstimated = _quoteRedeemUsdcFromLt(lt, q.ltOutEstimated);
        (q.usdcOutEstimated, q.fee) = _splitUsdcFee(q.usdcGrossEstimated);
        q.minUsdcOut = _sellMinUsdcOut(q.usdcOutEstimated);
    }

    /// @notice Sell meme on curve, then atomic-redeem LT → USDT to caller.
    /// @param minUsdcOut Minimum USDT received (18-decimal wei).
    function sell(
        address curve,
        uint256 memeIn,
        uint256 minUsdcOut
    ) external returns (uint256 usdcOut) {
        if (memeIn == 0) revert MegraRouter__ZeroAmount();
        _requireBondingTradeActive(curve);

        address lt = IMegraBondingCurve(curve).ltToken();
        address meme = IMegraBondingCurve(curve).memeToken();

        require(
            IERC20(meme).transferFrom(msg.sender, address(this), memeIn),
            "MegraRouter: MEME_IN"
        );

        uint256 ltFromCurve = _swapSellBondingChunks(curve, memeIn);

        uint256 usdcGross = _redeemLtTo(lt, address(this), ltFromCurve);
        (uint256 usdcNet, uint256 fee) = _splitUsdcFee(usdcGross);
        if (usdcNet < minUsdcOut) revert MegraRouter__Slippage();
        _forwardTradeFee(meme, fee, false, msg.sender);
        _notifyMintRewardsSell(meme, msg.sender, memeIn, usdcNet);
        require(usdt.transfer(msg.sender, usdcNet), "MegraRouter: USDC_OUT");
        usdcOut = usdcNet;

        emit Sell(msg.sender, curve, memeIn, ltFromCurve, usdcOut);
    }

    /// @notice Post-graduation: mint LT from USDT, swap LT → meme on pair (1 tx).
    /// @param usdcIn Gross USDT 18-decimal wei.
    function buyGraduated(
        address pair,
        address meme,
        uint256 usdcIn,
        uint256 minMemeOut
    ) external returns (uint256 memeOut) {
        if (usdcIn == 0) revert MegraRouter__ZeroAmount();

        address t0 = IMegraPair(pair).token0();
        address t1 = IMegraPair(pair).token1();
        bool memeIs0 = meme == t0;
        require(memeIs0 || meme == t1, "MegraRouter: MEME_NOT_IN_PAIR");

        address lt = memeIs0 ? t1 : t0;

        (uint256 usdcTrade, uint256 fee) = _splitUsdcFee(usdcIn);
        require(usdt.transferFrom(msg.sender, address(this), usdcIn), "MegraRouter: USDC_IN");

        require(usdt.approve(lt, usdcTrade), "MegraRouter: USDC_APPROVE");

        uint256 ltBefore = IERC20(lt).balanceOf(address(this));
        IBounceLeveragedToken(lt).mint(address(this), usdcTrade, 0);
        uint256 ltMinted = IERC20(lt).balanceOf(address(this)) - ltBefore;
        require(ltMinted > 0, "MegraRouter: ZERO_LT_MINTED");

        (uint112 r0, uint112 r1, ) = IMegraPair(pair).getReserves();
        uint256 reserveLt = memeIs0 ? r1 : r0;
        uint256 reserveMeme = memeIs0 ? r0 : r1;
        memeOut = _getAmountOutPair(ltMinted, reserveLt, reserveMeme);
        require(memeOut >= minMemeOut, "MegraRouter: SLIPPAGE_MEME");
        require(memeOut > 0, "MegraRouter: ZERO_MEME_OUT");

        require(IERC20(lt).transfer(pair, ltMinted), "MegraRouter: LT_TO_PAIR");

        uint256 memeBefore = IERC20(meme).balanceOf(address(this));
        if (memeIs0) {
            IMegraPair(pair).swap(memeOut, 0, address(this), "");
        } else {
            IMegraPair(pair).swap(0, memeOut, address(this), "");
        }
        memeOut = IERC20(meme).balanceOf(address(this)) - memeBefore;
        require(memeOut >= minMemeOut, "MegraRouter: SLIPPAGE_MEME");
        require(IERC20(meme).transfer(msg.sender, memeOut), "MegraRouter: MEME_OUT");
        _forwardTradeFee(meme, fee, true, address(0));
        _notifyMintRewards(meme, msg.sender, usdcTrade, true);

        emit BuyGraduated(msg.sender, pair, meme, usdcTrade, ltMinted, memeOut);
    }

    /// @notice Post-graduation: swap meme → LT on pair, then redeem LT → USDT (1 tx).
    /// @param minUsdcOut Minimum USDT out (18-decimal wei).
    function sellGraduated(
        address pair,
        address meme,
        uint256 memeIn,
        uint256 minUsdcOut
    ) external returns (uint256 usdcOut) {
        if (memeIn == 0) revert MegraRouter__ZeroAmount();

        address t0 = IMegraPair(pair).token0();
        address t1 = IMegraPair(pair).token1();
        bool memeIs0 = meme == t0;
        require(memeIs0 || meme == t1, "MegraRouter: MEME_NOT_IN_PAIR");

        address lt = memeIs0 ? t1 : t0;

        require(
            IERC20(meme).transferFrom(msg.sender, address(this), memeIn),
            "MegraRouter: MEME_IN"
        );
        require(IERC20(meme).transfer(pair, memeIn), "MegraRouter: MEME_TO_PAIR");

        (uint112 r0, uint112 r1, ) = IMegraPair(pair).getReserves();
        uint256 reserveIn = memeIs0 ? r0 : r1;
        uint256 reserveOut = memeIs0 ? r1 : r0;
        uint256 ltOut = _getAmountOutPair(memeIn, reserveIn, reserveOut);
        require(ltOut > 0, "MegraRouter: ZERO_LT_OUT");

        uint256 ltBefore = IERC20(lt).balanceOf(address(this));
        if (memeIs0) {
            IMegraPair(pair).swap(0, ltOut, address(this), "");
        } else {
            IMegraPair(pair).swap(ltOut, 0, address(this), "");
        }
        uint256 ltReceived = IERC20(lt).balanceOf(address(this)) - ltBefore;

        uint256 usdcGross = _redeemLtTo(lt, address(this), ltReceived);
        (uint256 usdcNet, uint256 fee) = _splitUsdcFee(usdcGross);
        if (usdcNet < minUsdcOut) revert MegraRouter__Slippage();
        _forwardTradeFee(meme, fee, false, msg.sender);
        _notifyMintRewardsSell(meme, msg.sender, memeIn, usdcNet);
        require(usdt.transfer(msg.sender, usdcNet), "MegraRouter: USDC_OUT");
        usdcOut = usdcNet;

        emit SellGraduated(msg.sender, pair, meme, memeIn, ltReceived, usdcOut);
    }

    /// @notice Graduated preview: meme in → USDT out (V2 pair 0.3% + LT peg).
    /// @dev USDT fields 18-dec wei; `memeIn` 18-dec wei.
    function quoteSellGraduatedByMeme(
        address pair,
        address meme,
        uint256 memeIn
    ) external view returns (SellQuote memory q) {
        q.memeIn = memeIn;
        if (memeIn == 0) return q;

        address t0 = IMegraPair(pair).token0();
        address t1 = IMegraPair(pair).token1();
        bool memeIs0 = meme == t0;
        require(memeIs0 || meme == t1, "MegraRouter: MEME_NOT_IN_PAIR");

        address lt = memeIs0 ? t1 : t0;
        (uint112 r0, uint112 r1, ) = IMegraPair(pair).getReserves();
        uint256 reserveIn = memeIs0 ? r0 : r1;
        uint256 reserveOut = memeIs0 ? r1 : r0;
        q.ltOutEstimated = _getAmountOutPair(memeIn, reserveIn, reserveOut);
        q.usdcGrossEstimated = _quoteRedeemUsdcFromLt(lt, q.ltOutEstimated);
        (q.usdcOutEstimated, q.fee) = _splitUsdcFee(q.usdcGrossEstimated);
        q.minUsdcOut = _sellMinUsdcOut(q.usdcOutEstimated);
    }

    /// @notice Graduated preview: USDT in → meme out (V2 pair 0.3% + LT peg).
    /// @dev All USDT fields 18-dec wei; `memeOutEstimated` 18-dec wei.
    /// @param usdcIn Gross USDT 18-decimal wei.
    function quoteBuyGraduatedByUsdc(
        address pair,
        address meme,
        uint256 usdcIn
    ) external view returns (BuyGraduatedQuote memory q) {
        q.usdcIn = usdcIn;
        if (usdcIn == 0) return q;

        address t0 = IMegraPair(pair).token0();
        address t1 = IMegraPair(pair).token1();
        bool memeIs0 = meme == t0;
        require(memeIs0 || meme == t1, "MegraRouter: MEME_NOT_IN_PAIR");

        address lt = memeIs0 ? t1 : t0;
        (q.usdcTrade, q.fee) = _splitUsdcFee(usdcIn);
        q.ltMintedEstimated = _effectiveLtFromUsdc(lt, q.usdcTrade);
        if (q.ltMintedEstimated == 0) return q;

        (uint112 r0, uint112 r1, ) = IMegraPair(pair).getReserves();
        uint256 reserveLt = memeIs0 ? r1 : r0;
        uint256 reserveMeme = memeIs0 ? r0 : r1;
        q.memeOutEstimated = _getAmountOutPair(
            q.ltMintedEstimated,
            reserveLt,
            reserveMeme
        );
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "MegraRouter: ZERO_ADDRESS");
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// @dev Take only as much USDT 18-dec wei (gross, incl fee) as needed for capped LT (750M supply max on fresh curve).
    ///      Never uses full `usdcIn` solely because it reaches `graduationUsdThreshold`.
    ///      Caller refunds `usdcIn - usdcGrossUsed`; unused LT is sent to `recipient`.
    function _buyOnCurve(
        address curve,
        address lt,
        address meme,
        uint256 usdcIn,
        uint256 minMemeOut,
        address recipient
    )
        internal
        returns (
            uint256 memeOut,
            uint256 ltUsed,
            uint256 usdcGrossUsed,
            uint256 fee
        )
    {
        _requireBondingTradeActive(curve);
        uint256 feeBps = tradeFeeBps;
        uint256 denom = 10_000 - feeBps;

        uint256 usdcNetFull = (usdcIn * denom) / 10_000;
        uint256 ltEstFull = _effectiveLtFromUsdc(lt, usdcNetFull);

        uint256 safeLt = _capLtForCurve(curve, ltEstFull, usdcIn);
        safeLt = _capLtIfExceedsMemeSupply(curve, safeLt);

        if (safeLt == 0) {
            if (minMemeOut > 0) revert MegraRouter__Slippage();
            revert MegraRouter__ZeroLtMinted();
        }

        // Bounce LT min-mint guard: ceil($10 / (1 - fee)) so usdcToMint ≥ $10.
        // This path always mints LT from full user input (gross), then refunds unused LT.
        uint256 minGross = (BOUNCE_MIN_MINT_USDT * 10_000 + denom - 1) / denom;
        usdcGrossUsed = usdcIn;
        if (usdcGrossUsed > 0 && usdcGrossUsed < minGross) {
            if (usdcIn < minGross) {
                revert MegraRouter__UsdcBelowBounceMin(minGross);
            }
        }

        fee = (usdcGrossUsed * feeBps) / 10_000;
        uint256 usdcToMint = usdcGrossUsed - fee;

        uint256 ltMinted = _mintLtFromUsdc(lt, usdcToMint);
        if (ltMinted == 0) revert MegraRouter__ZeroLtMinted();

        uint256 ltForBuy = ltMinted < safeLt ? ltMinted : safeLt;
        if (ltMinted > ltForBuy) {
            require(
                IERC20(lt).transfer(recipient, ltMinted - ltForBuy),
                "MegraRouter: LT_REFUND"
            );
        }

        if (_quoteBuyCurve(curve, ltForBuy) == 0) revert MegraRouter__ZeroMemeOut();

        require(IERC20(lt).approve(curve, ltForBuy), "MegraRouter: LT_APPROVE");
        uint256 memeBefore = IERC20(meme).balanceOf(recipient);
        IMegraBondingCurve(curve).swapBuy(
            ltForBuy,
            minMemeOut,
            address(this),
            recipient
        );
        memeOut = IERC20(meme).balanceOf(recipient) - memeBefore;
        if (memeOut == 0) revert MegraRouter__ZeroMemeOut();
        if (memeOut < minMemeOut) revert MegraRouter__Slippage();
        ltUsed = ltForBuy;
    }

    /// @dev Minimum USDT (18-dec wei) to mint at least `targetLt`.
    function _usdcForLt(
        address lt,
        uint256 targetLt,
        uint256 usdcCap
    ) internal view returns (uint256) {
        if (targetLt == 0) return 0;
        if (_effectiveLtFromUsdc(lt, usdcCap) < targetLt) {
            return usdcCap;
        }

        uint256 lo;
        uint256 hi = usdcCap;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_effectiveLtFromUsdc(lt, mid) >= targetLt) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return lo;
    }

    function _netUsdcAfterFee(
        uint256 usdcGross
    ) internal view returns (uint256) {
        if (usdcGross == 0) return 0;
        uint256 feeBps = tradeFeeBps;
        if (feeBps == 0) return usdcGross;
        uint256 fee = (usdcGross * feeBps) / 10_000;
        return usdcGross - fee;
    }

    /// @dev Minimum gross USDT (18-dec wei) whose net-after-fee mints at least target LT (runtime path).
    function _usdcGrossForLt(
        address lt,
        uint256 targetLt,
        uint256 usdcGrossCap
    ) internal view returns (uint256) {
        if (targetLt == 0) return 0;
        if (_effectiveLtFromUsdc(lt, _netUsdcAfterFee(usdcGrossCap)) < targetLt) {
            return usdcGrossCap;
        }

        uint256 lo;
        uint256 hi = usdcGrossCap;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_effectiveLtFromUsdc(lt, _netUsdcAfterFee(mid)) >= targetLt) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return lo;
    }

    function _isCurveSupplyExhausted(address curve) internal view returns (bool) {
        (,, uint256 rToken, ) = IMegraBondingCurve(curve).getReserves();
        return rToken <= CURVE_SUPPLY_DUST_WEI;
    }

    function _isCurveLocked(address curve) internal view returns (bool) {
        IMegraBondingCurve c = IMegraBondingCurve(curve);
        try c.isLocked() returns (bool v) {
            return v;
        } catch {
            return c.graduated() || _isCurveSupplyExhausted(curve);
        }
    }

    function _requireBondingTradeActive(address curve) internal view {
        if (_isCurveLocked(curve)) {
            if (IMegraBondingCurve(curve).graduated()) {
                revert MegraRouter__Graduated();
            }
            revert MegraRouter__Locked();
        }
    }

    function _mintLtFromUsdc(
        address lt,
        uint256 usdcAmount
    ) internal returns (uint256 ltMinted) {
        if (usdt.allowance(address(this), address(bounceHelper)) < usdcAmount) {
            require(
                usdt.approve(address(bounceHelper), type(uint256).max),
                "MegraRouter: USDC_APPROVE"
            );
        }
        ltMinted = bounceHelper.mintLtFromUsdc(lt, address(this), usdcAmount);
    }

    /// @dev Cap LT in: always prioritize draining remaining curve meme (bySupply) before grad USD cap.
    ///      This guarantees: if user inputs enough USDT, one buy can clear current `memeRemaining`,
    ///      and surplus USDT is refunded by caller (`usdcIn - usdcGrossUsed`).
    function _capLtForCurve(
        address curve,
        uint256 ltMinted,
        uint256 /* usdcGrossIn */
    ) internal view returns (uint256) {
        if (IMegraBondingCurve(curve).graduateSupplyOnly()) {
            return _maxLtInForSupply(curve, type(uint256).max);
        }
        uint256 bySupply = _maxLtInForSupply(curve, ltMinted);
        if (bySupply > 0) return bySupply;
        return _maxLtInForGraduation(curve, ltMinted);
    }

    /// @dev Same as `_capLtForCurve` but uses peg LT conversion for view quotes.
    function _capLtForCurveQuote(
        address curve,
        uint256 ltMinted,
        uint256 /* usdcGrossIn */
    ) internal view returns (uint256) {
        if (IMegraBondingCurve(curve).graduateSupplyOnly()) {
            return _maxLtInForSupply(curve, type(uint256).max);
        }
        uint256 bySupply = _maxLtInForSupply(curve, ltMinted);
        if (bySupply > 0) return bySupply;
        return _maxLtInForGraduationQuote(curve, ltMinted);
    }

    /// @dev ceil(a*b/c); returns 0 if c==0.
    function _ceilMulDiv(
        uint256 a,
        uint256 b,
        uint256 c
    ) private pure returns (uint256) {
        if (c == 0) return 0;
        if (a > type(uint256).max / b) {
            uint256 q = a / c;
            uint256 r = a % c;
            return q * b + (r * b + c - 1) / c;
        }
        uint256 p = a * b;
        return p / c + (p % c == 0 ? 0 : 1);
    }

    /// @dev LT in to buy all `rToken` on curve (CP with virtual reserves, curve fee = 0).
    function _ltToDrainCurveTokens(
        address curve
    ) internal view returns (uint256) {
        (uint256 vT, uint256 vLt, uint256 rT, uint256 rLt) = IMegraBondingCurve(
            curve
        ).getReserves();
        if (rT == 0) return 0;
        uint256 reserveIn = rLt + vLt;
        if (reserveIn == 0) return 0;
        if (vT == 0) return 0;
        return _ceilMulDiv(rT, reserveIn, vT);
    }

    function _maxLtInForSupply(
        address curve,
        uint256 ltCap
    ) internal view returns (uint256) {
        IMegraBondingCurve c = IMegraBondingCurve(curve);
        (,, uint256 rToken, ) = c.getReserves();
        if (rToken == 0 || ltCap == 0) return 0;

        uint256 required = _ltToDrainCurveTokens(curve);
        if (required == 0) return 0;
        return required > ltCap ? ltCap : required;
    }

    /// @dev CP meme out uncapped (virtual pool can exceed 750M rToken).
    function _quoteBuyCurveRaw(
        address curve,
        uint256 ltIn
    ) internal view returns (uint256 memeOut) {
        (uint256 vT, uint256 vLt, uint256 rT, uint256 rLt) = IMegraBondingCurve(
            curve
        ).getReserves();
        return _curveAmountOut(ltIn, rLt + vLt, rT + vT);
    }

    /// @dev UI / slippage preview: never above curve allocation (750M).
    function _quoteBuyCurve(
        address curve,
        uint256 ltIn
    ) internal view returns (uint256 memeOut) {
        (,, uint256 rT, ) = IMegraBondingCurve(curve).getReserves();
        memeOut = _quoteBuyCurveRaw(curve, ltIn);
        if (memeOut > rT) memeOut = rT;
    }

    /// @dev Legacy curves revert ExceedsSupply when CP > rToken; cap LT to drain amount.
    function _capLtIfExceedsMemeSupply(
        address curve,
        uint256 ltIn
    ) internal view returns (uint256) {
        if (ltIn == 0) return 0;
        (,, uint256 rT, ) = IMegraBondingCurve(curve).getReserves();
        if (rT == 0) return ltIn;
        if (_quoteBuyCurveRaw(curve, ltIn) <= rT) return ltIn;
        uint256 capped = _maxLtInForSupply(curve, ltIn);
        return capped < ltIn ? capped : ltIn;
    }

    function _curveAmountOut(
        uint256 amountIn,
        uint256 reserveIn,
        uint256 reserveOut
    ) internal pure returns (uint256) {
        if (amountIn == 0 || reserveIn == 0 || reserveOut == 0) return 0;
        uint256 amountInWithFee = amountIn * (10_000 - CURVE_FEE_BPS);
        uint256 num = amountInWithFee * reserveOut;
        uint256 den = reserveIn * 10_000 + amountInWithFee;
        return num / den;
    }

    /// @dev Max meme per bonding `swapSell` before curve caps LT to `realLtReserve` (virtual reserve skew).
    function _maxMemeSellChunk(address curve) internal view returns (uint256) {
        (uint256 vT, uint256 vLt, uint256 rT, uint256 rLt) = IMegraBondingCurve(curve)
            .getReserves();
        return _maxMemeSellChunkFromReserves(rT, vT, rLt, vLt);
    }

    function _maxMemeSellChunkFromReserves(
        uint256 rT,
        uint256 vT,
        uint256 rLt,
        uint256 vLt
    ) internal pure returns (uint256) {
        if (rLt == 0) return 0;
        if (vLt == 0) return type(uint256).max;
        return (rLt * (rT + vT)) / vLt;
    }

    /// @dev View path mirroring `_swapSellBondingChunks` reserve updates (100% bag safe).
    function _quoteSellBondingLtTotal(
        address curve,
        uint256 memeIn
    ) internal view returns (uint256 ltTotal) {
        (uint256 vT, uint256 vLt, uint256 rT, uint256 rLt) = IMegraBondingCurve(curve)
            .getReserves();
        uint256 remaining = memeIn;
        uint256 rounds;

        while (remaining > 0 && rounds < MAX_BONDING_SELL_ROUNDS) {
            rounds++;
            if (rLt == 0) break;

            uint256 chunk = _maxMemeSellChunkFromReserves(rT, vT, rLt, vLt);
            if (chunk == 0) break;
            if (chunk > remaining) chunk = remaining;

            uint256 ltOut = _curveAmountOut(chunk, rT + vT, rLt + vLt);
            if (ltOut > rLt) ltOut = rLt;

            ltTotal += ltOut;
            rT += chunk;
            rLt -= ltOut;
            remaining -= chunk;
        }
    }

    /// @dev View path mirroring `_redeemLtTo` chunking (idle vault cap).
    function _quoteRedeemUsdcFromLt(
        address lt,
        uint256 ltAmount
    ) internal view returns (uint256 usdcOut) {
        if (ltAmount == 0) return 0;

        uint256 left = ltAmount;
        uint256 rounds;

        while (left > 0 && rounds < MAX_LT_REDEEM_ROUNDS) {
            rounds++;
            uint256 idle = IBounceLeveragedToken(lt).baseAssetBalance();
            if (idle == 0) break;

            uint256 chunk = _maxAtomicRedeemLt(lt, idle, left);
            if (chunk == 0) break;

            uint256 minLt = IBounceLeveragedToken(lt).baseToLtAmount(0);
            if (minLt == 0) minLt = 1;
            if (chunk < minLt) {
                chunk = left < minLt ? left : minLt;
            }
            if (chunk == 0 || _effectiveUsdcFromLt(lt, chunk) < BOUNCE_MIN_MINT_USDT) {
                break;
            }

            usdcOut += _effectiveUsdcFromLt(lt, chunk);
            left -= chunk;
        }
    }

    function _sellMinUsdcOut(uint256 usdcNet) internal pure returns (uint256) {
        if (usdcNet == 0) return 0;
        return (usdcNet * (10_000 - SELL_QUOTE_MIN_OUT_BPS)) / 10_000;
    }

    /// @dev Drain full `memeIn` via repeated curve sells (100% bag safe).
    function _swapSellBondingChunks(
        address curve,
        uint256 memeIn
    ) internal returns (uint256 ltTotal) {
        uint256 remaining = memeIn;
        uint256 rounds;

        while (remaining > 0) {
            if (rounds >= MAX_BONDING_SELL_ROUNDS) {
                revert MegraRouter__SellIncomplete(remaining);
            }
            rounds++;

            uint256 chunk = _maxMemeSellChunk(curve);
            if (chunk == 0) revert MegraRouter__ZeroMemeOut();
            if (chunk > remaining) chunk = remaining;

            require(IERC20(IMegraBondingCurve(curve).memeToken()).approve(curve, chunk), "MegraRouter: MEME_APPROVE");

            address lt = IMegraBondingCurve(curve).ltToken();
            uint256 ltBefore = IERC20(lt).balanceOf(address(this));
            IMegraBondingCurve(curve).swapSell(
                chunk,
                0,
                address(this),
                address(this)
            );
            ltTotal += IERC20(lt).balanceOf(address(this)) - ltBefore;
            remaining -= chunk;
        }
    }

    function _maxLtInForGraduation(
        address curve,
        uint256 ltCap
    ) internal view returns (uint256) {
        IMegraBondingCurve c = IMegraBondingCurve(curve);
        uint256 currentUsdc = c.ltReserveUsdc();
        uint256 threshold = c.graduationUsdThreshold();
        if (currentUsdc >= threshold || ltCap == 0) {
            return ltCap;
        }

        uint256 usdcNeeded = threshold - currentUsdc;
        address lt = c.ltToken();
        uint256 ltForGrad = _effectiveLtFromUsdc(lt, usdcNeeded);
        return ltForGrad > ltCap ? ltCap : ltForGrad;
    }

    function _maxLtInForGraduationQuote(
        address curve,
        uint256 ltCap
    ) internal view returns (uint256) {
        IMegraBondingCurve c = IMegraBondingCurve(curve);
        uint256 currentUsdc = c.ltReserveUsdc();
        uint256 threshold = c.graduationUsdThreshold();
        if (currentUsdc >= threshold || ltCap == 0) {
            return ltCap;
        }

        uint256 usdcNeeded = threshold - currentUsdc;
        address lt = c.ltToken();
        uint256 ltForGrad = _quoteBaseToLt(lt, usdcNeeded);
        return ltForGrad > ltCap ? ltCap : ltForGrad;
    }

    /// @dev LT↔USDT peg (matches bonding curve `_ltExchangeRate`; `exchangeRate()==0` → 1e18).
    function _ltExchangeRate(address lt) internal view returns (uint256) {
        uint256 rate = IBounceLeveragedToken(lt).exchangeRate();
        return rate > 0 ? rate : LT_RATE_FALLBACK;
    }

    /// @dev USDT → LT for buy path: vault `baseToLtAmount`, or peg when NAV preview is zero (first buy opens Venus position).
    function _effectiveLtFromUsdc(
        address lt,
        uint256 usdcAmount
    ) internal view returns (uint256) {
        if (usdcAmount == 0) return 0;
        uint256 onVault = IBounceLeveragedToken(lt).baseToLtAmount(usdcAmount);
        if (onVault > 0) return onVault;
        return _quoteBaseToLt(lt, usdcAmount);
    }

    /// @dev LT → USDT for quote path: vault `ltToBaseAmount`, or peg fallback when NAV preview is zero.
    function _effectiveUsdcFromLt(
        address lt,
        uint256 ltAmount
    ) internal view returns (uint256) {
        if (ltAmount == 0) return 0;
        uint256 onVault = IBounceLeveragedToken(lt).ltToBaseAmount(ltAmount);
        if (onVault > 0) return onVault;
        return _quoteLtToBase(lt, ltAmount);
    }

    /// @dev USDT (18-dec wei) → LT wei via peg: `lt = usdc * USD_UNIT / rate`.
    function _quoteBaseToLt(
        address lt,
        uint256 baseAmount
    ) internal view returns (uint256) {
        if (baseAmount == 0) return 0;
        uint256 rate = _ltExchangeRate(lt);
        return (baseAmount * USD_UNIT) / rate;
    }

    /// @dev LT wei → USDT 18-dec wei via peg: `usdc = lt * rate / USD_UNIT`.
    function _quoteLtToBase(
        address lt,
        uint256 ltAmount
    ) internal view returns (uint256) {
        if (ltAmount == 0) return 0;
        uint256 rate = _ltExchangeRate(lt);
        return (ltAmount * rate) / USD_UNIT;
    }

    function _usdcForLtQuote(
        address lt,
        uint256 targetLt,
        uint256 usdcCap
    ) internal view returns (uint256) {
        if (targetLt == 0) return 0;
        if (_quoteBaseToLt(lt, usdcCap) < targetLt) {
            return usdcCap;
        }

        uint256 lo;
        uint256 hi = usdcCap;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_quoteBaseToLt(lt, mid) >= targetLt) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return lo;
    }

    /// @dev Minimum gross USDT (18-dec wei) whose net-after-fee quotes at least target LT (view path for FE).
    function _usdcGrossForLtQuote(
        address lt,
        uint256 targetLt,
        uint256 usdcGrossCap
    ) internal view returns (uint256) {
        if (targetLt == 0) return 0;
        if (_quoteBaseToLt(lt, _netUsdcAfterFee(usdcGrossCap)) < targetLt) {
            return usdcGrossCap;
        }

        uint256 lo;
        uint256 hi = usdcGrossCap;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_quoteBaseToLt(lt, _netUsdcAfterFee(mid)) >= targetLt) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return lo;
    }

    function _splitUsdcFee(
        uint256 usdcAmount
    ) internal view returns (uint256 usdcNet, uint256 fee) {
        if (tradeFeeBps == 0) {
            return (usdcAmount, 0);
        }
        fee = (usdcAmount * tradeFeeBps) / 10_000;
        usdcNet = usdcAmount - fee;
    }

    function _forwardTradeFee(
        address memeToken,
        uint256 fee,
        bool isBuy,
        address holderFallback
    ) internal {
        if (fee == 0) return;
        require(usdt.transfer(address(feeVault), fee), "MegraRouter: FEE_TRANSFER");
        feeVault.recordTradeFee(memeToken, fee, holderFallback);
        emit TradeFeeCollected(memeToken, msg.sender, fee, isBuy);
    }

    function _getAmountOutPair(
        uint256 amountIn,
        uint256 reserveIn,
        uint256 reserveOut
    ) internal pure returns (uint256 amountOut) {
        if (amountIn == 0 || reserveIn == 0 || reserveOut == 0) return 0;
        uint256 amountInWithFee = amountIn * 997;
        uint256 num = amountInWithFee * reserveOut;
        uint256 den = reserveIn * 1000 + amountInWithFee;
        amountOut = num / den;
    }

    function _redeemLtTo(
        address lt,
        address recipient,
        uint256 ltAmount
    ) internal returns (uint256 usdcOut) {
        if (ltAmount == 0) return 0;

        uint256 usdcBefore = usdt.balanceOf(recipient);
        uint256 left = ltAmount;
        uint256 rounds;

        while (left > 0 && rounds < MAX_LT_REDEEM_ROUNDS) {
            rounds++;
            uint256 idle = IBounceLeveragedToken(lt).baseAssetBalance();
            if (idle == 0) revert MegraRouter__RedeemIncomplete(left);

            uint256 chunk = _maxAtomicRedeemLt(lt, idle, left);
            if (chunk == 0) revert MegraRouter__RedeemIncomplete(left);

            uint256 minLt = IBounceLeveragedToken(lt).baseToLtAmount(0);
            if (minLt == 0) minLt = 1;
            if (chunk < minLt) {
                chunk = left < minLt ? left : minLt;
            }
            if (
                chunk == 0 ||
                IBounceLeveragedToken(lt).ltToBaseAmount(chunk) < BOUNCE_MIN_MINT_USDT
            ) {
                revert MegraRouter__RedeemIncomplete(left);
            }

            require(IERC20(lt).approve(lt, chunk), "MegraRouter: LT_APPROVE");
            IBounceLeveragedToken(lt).redeem(recipient, chunk, 0);
            left = IERC20(lt).balanceOf(address(this));
        }

        if (left > 0) revert MegraRouter__RedeemIncomplete(left);
        usdcOut = usdt.balanceOf(recipient) - usdcBefore;
    }

    function _maxAtomicRedeemLt(
        address lt,
        uint256 idleUsdc,
        uint256 ltBal
    ) internal view returns (uint256) {
        if (ltBal == 0 || idleUsdc == 0) return 0;
        uint256 baseAll = IBounceLeveragedToken(lt).ltToBaseAmount(ltBal);
        if (baseAll <= idleUsdc) return ltBal;

        uint256 lo;
        uint256 hi = ltBal;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            uint256 baseMid = IBounceLeveragedToken(lt).ltToBaseAmount(mid);
            if (baseMid <= idleUsdc) lo = mid;
            else hi = mid - 1;
        }
        return lo;
    }

    function _notifyMintRewards(address meme, address user, uint256 usdtAmount, bool isBuy) internal {
        address mr = mintRewards;
        if (mr == address(0) || !isBuy) return;
        try IMegraMintRewards(mr).onBuy(meme, user, usdtAmount) {} catch {}
    }

    function _notifyMintRewardsSell(
        address meme,
        address user,
        uint256 memeAmount,
        uint256 usdtAmount
    ) internal {
        address mr = mintRewards;
        if (mr == address(0)) return;
        try IMegraMintRewards(mr).onSell(meme, user, memeAmount, usdtAmount) {} catch {}
    }
}