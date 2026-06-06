// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraMemeToken} from "./MegraMemeToken.sol";
import {MegraBondingCurve} from "./MegraBondingCurve.sol";
import {MegraBondingCurveFactory} from "./MegraBondingCurveFactory.sol";
import {IMegraDexFactory} from "./interfaces/IMegraDexFactory.sol";
import {MegraPair} from "./MegraPair.sol";
import {MegraClones} from "./MegraClones.sol";
import {IERC20} from "./interfaces/IERC20.sol";
import {IBounceLeveragedToken} from "./interfaces/IBounceLeveragedToken.sol";
import {IMegraFeeVault} from "./interfaces/IMegraFeeVault.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

interface IMegraMintRewardsSeed {
    function seedPoolFromLaunch(address meme, uint256 amount) external;
}

interface IMegraFeeVaultMintRewards {
    function mintRewards() external view returns (address);
}

/// @title MegraLaunchpadManager
/// @notice UUPS behind ERC-1967 proxy — fixed manager address for curves/router/feeVault.
contract MegraLaunchpadManager is MegraBytecodeTagged {
    // --- proxy storage (append-only; do not reorder) ---
    address public owner;
    address public feeVault;
    address public tradingRouter;
    address public dexFactory;
    address public curveFactory;
    address public memeImpl;
    uint256 public usdSeedMicro;
    uint256 public usdSeedMinMicro;
    uint256 public graduationUsdThreshold;
    bool public graduateSupplyOnly;
    mapping(address => address) public creatorByToken;
    mapping(address => bool) public allowedLt;
    mapping(address => address) public curveByToken;
    mapping(address => address) public tokenByCurve;
    mapping(address => uint256) public lpReserveByToken;
    address[] internal _deployedCurves;
    uint256[40] private __gap;

    // --- UUPS (not in proxy storage layout) ---
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint8 private _initializedVersion;

    event Upgraded(address indexed implementation);

    error MegraMgr__AlreadyInitialized();
    error MegraMgr__Forbidden();
    error MegraMgr__UpgradeFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert MegraMgr__Forbidden();
        _;
    }

    modifier initializer() {
        if (_initializedVersion != 0) revert MegraMgr__AlreadyInitialized();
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
                revert MegraMgr__UpgradeFailed();
            }
        }
    }

    // --- launchpad logic ---
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether;
    uint256 public constant CURVE_BPS = 7500;
    uint256 public constant LP_BPS = 2500;
    /// @dev Bonding cost to buy all curve meme ≈ (CURVE_BPS / LP_BPS) × seed USD = 3 × seed when virtualToken uses LP_BPS.
    uint256 public constant MINT_POOL_SEED_BPS = 625; // 62.5M / 1B
    address private constant BURN = 0x000000000000000000000000000000000000dEaD;

    event MegraTokenLaunched(
        address indexed token,
        address indexed curve,
        address indexed lt,
        uint256 virtualLt,
        uint256 virtualToken,
        uint256 curveAllocation,
        uint256 lpReserve,
        string uri
    );
    event MegraGraduated(
        address indexed token,
        address indexed curve,
        address indexed pair,
        uint256 lpBurned
    );
    event MegraLpSurplusBurned(address indexed token, uint256 amount);
    event MegraMintPoolSeeded(address indexed token, uint256 amount);

    struct LaunchAndBuyQuote {
        uint256 usdcIn;
        uint256 usdcGrossUsed;
        uint256 usdcRefundEstimated;
        uint256 usdcNet;
        uint256 fee;
        uint256 ltEstimated;
        uint256 ltForBuy;
        uint256 ltRefundEstimated;
        uint256 memeOutEstimated;
        uint256 virtualLt;
        uint256 virtualToken;
        uint256 curveAllocation;
        uint256 lpReserve;
    }

    /// @notice One-time init on proxy (delegatecall). Implementation constructor locks itself.
    /// @param usdSeedMicro_ Virtual seed USD as USDT wei (18 decimals; legacy field name).
    /// @param usdSeedMinMicro_ Min seed USD as USDT wei (18 decimals).
    /// @param graduationUsdThreshold_ Graduation LT reserve threshold as USDT wei (18 decimals).
    function initialize(
        uint256 usdSeedMicro_,
        uint256 usdSeedMinMicro_,
        uint256 graduationUsdThreshold_,
        bool graduateSupplyOnly_,
        address dexFactory_,
        address curveFactory_,
        address memeImpl_
    ) external initializer {
        require(
            dexFactory_ != address(0) &&
                curveFactory_ != address(0) &&
                memeImpl_ != address(0),
            "MegraMgr: ZERO"
        );
        owner = msg.sender;
        usdSeedMicro = usdSeedMicro_;
        usdSeedMinMicro = usdSeedMinMicro_;
        graduationUsdThreshold = graduationUsdThreshold_;
        graduateSupplyOnly = graduateSupplyOnly_;
        dexFactory = dexFactory_;
        curveFactory = curveFactory_;
        memeImpl = memeImpl_;
    }

    function setFeeVault(address feeVault_) external onlyOwner {
        require(feeVault_ != address(0), "MegraMgr: ZERO");
        feeVault = feeVault_;
    }

    function setTradingRouter(address router_) external onlyOwner {
        require(router_ != address(0), "MegraMgr: ZERO");
        tradingRouter = router_;
    }

    function setAllowedLt(address lt, bool allowed) external onlyOwner {
        allowedLt[lt] = allowed;
    }

    /// @dev Peg used when LT.exchangeRate() is 0 (zombie vault / empty NAV). Same as vault initialExchangeRate.
    uint256 internal constant LT_RATE_FALLBACK = 1e18;
    /// @dev BSC USDT / stable amounts in quotes, seed, graduation threshold (18-decimal wei).
    uint256 internal constant USD_UNIT = 1e18;

    function _ltExchangeRate(address lt_) internal view returns (uint256) {
        uint256 rate = IBounceLeveragedToken(lt_).exchangeRate();
        return rate > 0 ? rate : LT_RATE_FALLBACK;
    }

    function setCurveFactory(address factory_) external onlyOwner {
        require(factory_ != address(0), "MegraMgr: ZERO");
        curveFactory = factory_;
    }

    function setUsdSeedMicro(uint256 v) external onlyOwner {
        usdSeedMicro = v;
    }

    function setUsdSeedMinMicro(uint256 v) external onlyOwner {
        usdSeedMinMicro = v;
    }

    function setGraduationThreshold(uint256 v) external onlyOwner {
        graduationUsdThreshold = v;
    }

    function setGraduateSupplyOnly(bool v) external onlyOwner {
        graduateSupplyOnly = v;
    }

    function transferOwnership(address next) external onlyOwner {
        require(next != address(0), "MegraMgr: ZERO");
        owner = next;
    }

    /// @notice Quote launch-and-buy before a curve exists: USDT -> LT -> meme on initial reserves.
    /// @dev This is an estimate for FE previews. Real execution still depends on router checks/slippage.
    ///      All USDT fields in `LaunchAndBuyQuote` use 18 decimals (BSC USDT wei), same as `MegraTradingRouter`.
    /// @param lt_ Bounce LT token used for launch.
    /// @param usdcIn Gross USDT amount user enters (18 decimals).
    /// @param tradeFeeBps_ Router trade fee in basis points (e.g. 60 = 0.6%).
    function quoteLaunchAndBuyInitialByUsdc(
        address lt_,
        uint256 usdcIn,
        uint256 tradeFeeBps_
    ) external view returns (LaunchAndBuyQuote memory q) {
        require(tradeFeeBps_ <= 10_000, "MegraMgr: BPS");
        require(allowedLt[lt_], "MegraMgr: LT_NOT_ALLOWED");

        q.usdcIn = usdcIn;
        q.curveAllocation = (TOTAL_SUPPLY * CURVE_BPS) / 10_000;
        q.virtualToken = (q.curveAllocation * LP_BPS) / CURVE_BPS;
        q.lpReserve = TOTAL_SUPPLY - q.curveAllocation;

        uint256 rate = _ltExchangeRate(lt_);
        uint256 effectiveSeed = usdSeedMicro > usdSeedMinMicro
            ? usdSeedMicro
            : usdSeedMinMicro;
        q.virtualLt = (effectiveSeed * USD_UNIT) / rate;

        // Mirror MegraTradingRouter._buyOnCurve: full gross in, refund unused LT (not USDC).
        q.usdcGrossUsed = usdcIn;
        q.fee = (q.usdcGrossUsed * tradeFeeBps_) / 10_000;
        q.usdcNet = q.usdcGrossUsed - q.fee;
        q.usdcRefundEstimated = 0;

        q.ltEstimated = IBounceLeveragedToken(lt_).baseToLtAmount(q.usdcNet);
        if (q.ltEstimated == 0 && q.usdcNet > 0) {
            q.ltEstimated = (q.usdcNet * USD_UNIT) / rate;
        }
        if (q.ltEstimated == 0 || q.virtualLt == 0) {
            return q;
        }

        // Initial curve cap by remaining supply (virtualToken = curveAlloc × LP_BPS / CURVE_BPS → slope 3× seed USD).
        uint256 ltCapBySupply = (q.curveAllocation * q.virtualLt) / q.virtualToken;
        uint256 safeLt = q.ltEstimated > ltCapBySupply
            ? ltCapBySupply
            : q.ltEstimated;

        q.ltForBuy = safeLt;
        if (safeLt == 0) return q;

        q.ltRefundEstimated = q.ltEstimated > safeLt ? q.ltEstimated - safeLt : 0;

        // CP out at launch (rLt=0, rToken=curveAllocation, curve fee=0).
        uint256 reserveOut = q.curveAllocation + q.virtualToken;
        uint256 reserveIn = q.virtualLt;
        uint256 memeOut = (safeLt * reserveOut) / (reserveIn + safeLt);
        if (memeOut > q.curveAllocation) memeOut = q.curveAllocation;
        q.memeOutEstimated = memeOut;
    }

    function launch(
        string memory name_,
        string memory symbol_,
        address lt_,
        string memory uri_
    ) external returns (address token, address curve) {
        return _launch(msg.sender, name_, symbol_, lt_, uri_);
    }

    function launchFor(
        address creator,
        string calldata name_,
        string calldata symbol_,
        address lt_,
        string calldata uri_
    ) external returns (address token, address curve) {
        require(msg.sender == tradingRouter, "MegraMgr: FORBIDDEN");
        require(creator != address(0), "MegraMgr: ZERO");
        return _launch(creator, name_, symbol_, lt_, uri_);
    }

    function _launch(
        address creator,
        string memory name_,
        string memory symbol_,
        address lt_,
        string memory uri_
    ) internal returns (address token, address curve) {
        require(allowedLt[lt_], "MegraMgr: LT_NOT_ALLOWED");
        require(tradingRouter != address(0), "MegraMgr: ROUTER_NOT_SET");
        uint256 rate = _ltExchangeRate(lt_);

        token = MegraClones.clone(memeImpl);
        if (feeVault != address(0)) {
            IMegraFeeVault(feeVault).registerCreator(token, creator);
        }
        MegraMemeToken(token).initialize(
            name_,
            symbol_,
            address(this),
            feeVault,
            address(this),
            TOTAL_SUPPLY
        );

        uint256 curveAlloc = (TOTAL_SUPPLY * CURVE_BPS) / 10000;
        uint256 seedAmount = (TOTAL_SUPPLY * MINT_POOL_SEED_BPS) / 10_000;
        uint256 lpReserve = TOTAL_SUPPLY - curveAlloc - seedAmount;
        lpReserveByToken[token] = lpReserve;

        // virtual 25% / curve 75% → USDT to drain curve ≈ 3 × usdSeedMicro (not 4×).
        uint256 virtualToken = (curveAlloc * LP_BPS) / CURVE_BPS;
        uint256 effectiveSeed = usdSeedMicro > usdSeedMinMicro
            ? usdSeedMicro
            : usdSeedMinMicro;
        uint256 virtualLt = (effectiveSeed * USD_UNIT) / rate;

        curve = MegraBondingCurveFactory(curveFactory).createCurve(
            token,
            lt_,
            address(this),
            tradingRouter,
            virtualToken,
            virtualLt,
            curveAlloc,
            graduationUsdThreshold,
            graduateSupplyOnly
        );

        curveByToken[token] = curve;
        tokenByCurve[curve] = token;
        _deployedCurves.push(curve);
        creatorByToken[token] = creator;
        if (feeVault != address(0)) {
            IMegraFeeVault(feeVault).setHolderCurve(token, curve);
        }

        require(IERC20(token).transfer(curve, curveAlloc), "MegraMgr: CURVE_FUND");
        _seedMintPool(token, seedAmount);

        emit MegraTokenLaunched(
            token,
            curve,
            lt_,
            virtualLt,
            virtualToken,
            curveAlloc,
            lpReserveByToken[token],
            uri_
        );
    }

    function deployedCurveCount() external view returns (uint256) {
        return _deployedCurves.length;
    }

    function deployedCurveAt(uint256 index) external view returns (address) {
        return _deployedCurves[index];
    }

    function graduate(address curve) external returns (address pair) {
        address token = tokenByCurve[curve];
        require(token != address(0), "MegraMgr: UNKNOWN_CURVE");
        address lt = address(MegraBondingCurve(curve).ltToken());
        MegraBondingCurve curveContract = MegraBondingCurve(curve);

        uint256 v0 = curveContract.virtualTokenReserve();
        uint256 v1 = curveContract.virtualLtReserve();
        uint256 ell = curveContract.realLtReserve();
        uint256 memeForPair = (ell == 0 || v1 == 0) ? 0 : (ell * v0) / (ell + v1);

        (, bool bySupply) = curveContract.canGraduate();
        require(bySupply, "MegraMgr: NOT_ELIGIBLE");

        (uint256 ltAmt, uint256 memeOnCurve) = curveContract
            .managerWithdrawForGraduation(address(this));

        uint256 lpReserve = lpReserveByToken[token];
        lpReserveByToken[token] = 0;

        // lpReserve (187.5M) < virtualToken (250M): heavy bonding can need more meme than reserved.
        uint256 ltForPair = ltAmt;
        if (memeForPair > lpReserve) {
            memeForPair = lpReserve;
            if (v0 > 0) {
                ltForPair = (memeForPair * (ell + v1)) / v0;
                if (ltForPair > ltAmt) ltForPair = ltAmt;
            }
        }

        pair = IMegraDexFactory(dexFactory).createPair(token, lt);
        require(IERC20(token).transfer(pair, memeForPair), "MegraMgr: TOKEN_PAIR");
        require(IERC20(lt).transfer(pair, ltForPair), "MegraMgr: LT_PAIR");

        uint256 liquidity = MegraPair(pair).mint(BURN);

        uint256 lpSurplus = lpReserve - memeForPair;
        if (lpSurplus > 0) {
            require(IERC20(token).transfer(BURN, lpSurplus), "MegraMgr: BURN_LP");
            emit MegraLpSurplusBurned(token, lpSurplus);
        }
        if (ltAmt > ltForPair) {
            require(IERC20(lt).transfer(BURN, ltAmt - ltForPair), "MegraMgr: BURN_LT");
        }
        if (memeOnCurve > 0) {
            require(IERC20(token).transfer(BURN, memeOnCurve), "MegraMgr: BURN_CURVE");
            emit MegraLpSurplusBurned(token, memeOnCurve);
        }

        if (feeVault != address(0)) {
            IMegraFeeVault(feeVault).setMemePair(token, pair);
        }

        emit MegraGraduated(token, curve, pair, liquidity);
    }

    /// @dev Mint pool is funded once at launch (`MINT_POOL_SEED_BPS`); graduate burns surplus only.
    function _seedMintPool(address token, uint256 amount) internal {
        if (amount == 0 || feeVault == address(0)) return;
        address mr = IMegraFeeVaultMintRewards(feeVault).mintRewards();
        require(mr != address(0), "MegraMgr: MR_NOT_SET");
        require(IERC20(token).transfer(mr, amount), "MegraMgr: MR_FUND");
        IMegraMintRewardsSeed(mr).seedPoolFromLaunch(token, amount);
        emit MegraMintPoolSeeded(token, amount);
    }
}
