// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20, IVToken, IComptroller, IVenusOracle, IAggregatorV3, IPancakeV3Pool, IPancakeV3FlashCallback, IPancakeRouter, IvBNB, IWBNB} from "./interfaces/IVenus.sol";

/// @title MegraVenusVault
/// @notice Leveraged Token vault backed by Venus Protocol on BNB Chain.
///         Supports both Long and Short via `isLong` flag:
///
///         LONG:  supply TARGET (BNB/ETH/BTC) → borrow USDT → buy more TARGET
///                BNB up → collateral up → NAV up → exchangeRate up ✓
///
///         SHORT: supply USDT → borrow TARGET → sell TARGET for USDT
///                BNB down → debt down → NAV up → exchangeRate up ✓
///
///         User always deposits/withdraws USDT. Vault handles swaps internally.
contract MegraVenusVault is IPancakeV3FlashCallback {
    // ─── ERC-20 state (vault shares = "LT tokens") ───
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ─── Venus & external contracts ───
    IERC20 public immutable usdt;
    IERC20 public immutable targetToken; // e.g. WBNB
    IVToken public immutable vUsdt;
    IVToken public immutable vTarget;
    IComptroller public immutable comptroller;
    IAggregatorV3 public immutable priceFeed;
    IPancakeRouter public immutable router;
    IPancakeV3Pool public immutable flashPool;

    bool public immutable isNativeTarget;
    address public immutable vTargetAddr;

    // ─── Config ───
    string public targetAsset;
    uint256 public targetLeverage;
    bool public isLong;
    address public owner;
    address public keeper;

    uint256 public constant MANTISSA = 1e18;
    uint256 public constant HEALTH_FACTOR_MIN = 1.15e18;
    uint256 public constant HEALTH_FACTOR_TARGET = 1.5e18;
    uint256 public constant MAX_LEVERAGE = 10;
    uint256 public constant BORROW_SAFETY_BPS = 9500;
    uint256 public constant SWAP_SLIPPAGE_BPS = 9900;

    uint256 public usdtDecimals;
    uint256 public initialExchangeRate;
    uint256 public lastExchangeRate;
    /// @dev Chainlink anchor when vault is empty (USDT per 1 target, 18-dec).
    uint256 public oracleBaselinePriceUsdt;
    /// @dev LT exchange rate at `oracleBaselinePriceUsdt` (18-dec).
    uint256 public oracleBaselineExchangeRate;
    uint256 public snapshotNetValue;

    uint8 private constant ACTION_LEVERAGE = 1;
    uint8 private constant ACTION_DELEVERAGE = 2;

    bool private _locked;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Mint(address indexed to, uint256 usdcIn, uint256 ltMinted);
    event Redeem(address indexed to, uint256 ltBurned, uint256 usdcOut);
    event Rebalance(uint256 healthFactor, uint256 newLeverage);
    event KeeperUpdated(address indexed newKeeper);

    error Forbidden();
    error ZeroAmount();
    error InsufficientOutput();
    error VenusError(uint256 errorCode);
    error FlashLoanCallbackForbidden();
    error ExceedsMaxLeverage();
    error Reentrancy();
    error TransferFailed();

    modifier onlyOwner() { if (msg.sender != owner) revert Forbidden(); _; }
    modifier onlyKeeper() { if (msg.sender != keeper && msg.sender != owner) revert Forbidden(); _; }
    modifier nonReentrant() { if (_locked) revert Reentrancy(); _locked = true; _; _locked = false; }

    constructor(
        address usdt_,
        address targetToken_,
        address vUsdt_,
        address vTarget_,
        address comptroller_,
        address priceFeed_,
        address router_,
        address flashPool_,
        string memory targetAsset_,
        uint256 targetLeverage_,
        bool isLong_,
        bool isNativeTarget_
    ) {
        require(targetLeverage_ >= 2 && targetLeverage_ <= MAX_LEVERAGE, "VV: BAD_LEV");

        usdt = IERC20(usdt_);
        targetToken = IERC20(targetToken_);
        vUsdt = IVToken(vUsdt_);
        vTarget = IVToken(vTarget_);
        comptroller = IComptroller(comptroller_);
        priceFeed = IAggregatorV3(priceFeed_);
        router = IPancakeRouter(router_);
        flashPool = IPancakeV3Pool(flashPool_);
        isNativeTarget = isNativeTarget_;
        vTargetAddr = vTarget_;

        targetAsset = targetAsset_;
        targetLeverage = targetLeverage_;
        isLong = isLong_;
        owner = msg.sender;
        keeper = msg.sender;

        name = string(abi.encodePacked("Megra ", targetAsset_, isLong_ ? " Long" : " Short", " x", _uint2str(targetLeverage_)));
        symbol = string(abi.encodePacked("ctrlf", targetAsset_, isLong_ ? "L" : "S", _uint2str(targetLeverage_)));

        usdtDecimals = IERC20(usdt_).decimals();
        initialExchangeRate = MANTISSA;
        lastExchangeRate = initialExchangeRate;
        uint256 seedPrice = getTargetPriceUsdt();
        if (seedPrice > 0) {
            oracleBaselinePriceUsdt = seedPrice;
            oracleBaselineExchangeRate = initialExchangeRate;
        }

        address[] memory markets = new address[](2);
        markets[0] = vUsdt_;
        markets[1] = vTarget_;
        uint256[] memory results = comptroller.enterMarkets(markets);
        require(results[0] == 0 && results[1] == 0, "VV: ENTER_MARKET");

        usdt.approve(vUsdt_, type(uint256).max);
        usdt.approve(router_, type(uint256).max);
        if (!isNativeTarget_) {
            targetToken.approve(vTarget_, type(uint256).max);
            targetToken.approve(router_, type(uint256).max);
        } else {
            targetToken.approve(router_, type(uint256).max);
        }
    }

    receive() external payable {}

    // ══════════════════════════════════════════════════════
    //  IBounceLeveragedToken interface
    // ══════════════════════════════════════════════════════

    function exchangeRate() external view returns (uint256) {
        uint256 nav = _netAssetValue();
        return _currentExchangeRateFromNav(nav);
    }

    function baseAssetBalance() external view returns (uint256) {
        return _netAssetValue();
    }

    function ltToBaseAmount(uint256 ltAmount) external view returns (uint256) {
        if (totalSupply == 0) return ltAmount;
        uint256 nav = _netAssetValue();
        if (nav == 0) {
            return (ltAmount * _syntheticExchangeRateFromOracle()) / MANTISSA;
        }
        return (ltAmount * nav) / totalSupply;
    }

    function baseToLtAmount(uint256 baseAmount) external view returns (uint256) {
        if (totalSupply == 0) return baseAmount;
        uint256 nav = _netAssetValue();
        if (nav == 0) {
            uint256 rate = _syntheticExchangeRateFromOracle();
            if (rate == 0) return 0;
            return (baseAmount * MANTISSA) / rate;
        }
        return (baseAmount * totalSupply) / nav;
    }

    function mint(address to_, uint256 baseAmount_, uint256 minOut_) external nonReentrant {
        if (baseAmount_ == 0) revert ZeroAmount();

        uint256 ltBefore = totalSupply;
        uint256 navBefore = ltBefore == 0 ? 0 : _netAssetValue();

        if (!usdt.transferFrom(msg.sender, address(this), baseAmount_)) revert TransferFailed();

        _leverageUp(baseAmount_);

        uint256 navAfter = _netAssetValue();
        uint256 ltMinted;

        if (ltBefore == 0 || navBefore == 0) {
            ltMinted = _normalizeUsdt(baseAmount_);
        } else {
            uint256 addedValue = navAfter > navBefore ? navAfter - navBefore : 0;
            if (addedValue == 0) {
                // NAV rounding / Venus ops: deposit did not register — use 1:1 so router swap is not dust.
                ltMinted = _normalizeUsdt(baseAmount_);
            } else {
                ltMinted = (addedValue * ltBefore) / navBefore;
                if (ltMinted == 0) {
                    ltMinted = _normalizeUsdt(baseAmount_);
                }
            }
        }

        if (ltMinted == 0) revert InsufficientOutput();
        if (ltMinted < minOut_) revert InsufficientOutput();

        totalSupply += ltMinted;
        balanceOf[to_] += ltMinted;
        _updateLastExchangeRate();
        emit Transfer(address(0), to_, ltMinted);
        emit Mint(to_, baseAmount_, ltMinted);
    }

    function prepareRedeem(uint256) external pure {}

    function redeem(address to_, uint256 ltAmount_, uint256 minBaseAmount_) external nonReentrant {
        if (ltAmount_ == 0) revert ZeroAmount();

        uint256 nav = _netAssetValue();
        uint256 usdcOut = (ltAmount_ * nav) / totalSupply;

        balanceOf[msg.sender] -= ltAmount_;
        totalSupply -= ltAmount_;
        emit Transfer(msg.sender, address(0), ltAmount_);

        _deleverageDown(usdcOut);

        uint256 actualOut = usdt.balanceOf(address(this));
        if (actualOut > usdcOut) actualOut = usdcOut;
        if (actualOut < minBaseAmount_) revert InsufficientOutput();
        if (!usdt.transfer(to_, actualOut)) revert TransferFailed();
        _updateLastExchangeRate();

        emit Redeem(to_, ltAmount_, actualOut);
    }

    // ══════════════════════════════════════════════════════
    //  Core leverage mechanics
    // ══════════════════════════════════════════════════════

    function _leverageUp(uint256 usdcAmount) internal {
        if (isLong) {
            _leverageUpLong(usdcAmount);
        } else {
            _leverageUpShort(usdcAmount);
        }
    }

    /// @dev SHORT: supply USDT → flash borrow TARGET → swap TARGET→USDT →
    ///      supply more USDT → borrow TARGET from Venus → repay flash.
    function _leverageUpShort(uint256 usdcAmount) internal {
        uint256 err = vUsdt.mint(usdcAmount);
        if (err != 0) revert VenusError(err);

        if (targetLeverage <= 1) return;

        uint256 targetFlash = _usdcToTarget(usdcAmount * (targetLeverage - 1));
        targetFlash = targetFlash * BORROW_SAFETY_BPS / 10000;
        _executeFlashLoan(targetFlash, ACTION_LEVERAGE);
    }

    /// @dev LONG: swap USDT→TARGET → supply TARGET to Venus →
    ///      flash borrow USDT → swap USDT→TARGET → supply → borrow USDT → repay flash.
    function _leverageUpLong(uint256 usdcAmount) internal {
        // 1. Swap initial USDT → TARGET and supply to Venus
        _swapUsdtToTargetAndSupply(usdcAmount);

        if (targetLeverage <= 1) return;

        // 2. Flash borrow USDT for additional leverage
        uint256 flashUsdt = usdcAmount * (targetLeverage - 1);
        flashUsdt = flashUsdt * BORROW_SAFETY_BPS / 10000;
        _executeFlashLoan(flashUsdt, ACTION_LEVERAGE);
    }

    function _deleverageDown(uint256 usdcToWithdraw) internal {
        if (isLong) {
            _deleverageDownLong(usdcToWithdraw);
        } else {
            _deleverageDownShort(usdcToWithdraw);
        }
    }

    /// @dev SHORT deleverage: flash USDT → swap→TARGET → repay TARGET borrow →
    ///      redeem USDT → repay flash.
    function _deleverageDownShort(uint256 usdcToWithdraw) internal {
        uint256 borrowBal = _borrowBalCurrentRaw();
        if (borrowBal == 0) {
            uint256 err = vUsdt.redeemUnderlying(usdcToWithdraw);
            if (err != 0) revert VenusError(err);
            return;
        }

        uint256 borrowUsdtValue = _targetToUsdt(borrowBal);
        uint256 nav = _netAssetValue();
        uint256 proportionalUsdt = nav > 0 ? (borrowUsdtValue * usdcToWithdraw) / nav : 0;
        proportionalUsdt += usdcToWithdraw;
        if (proportionalUsdt > 0) {
            _executeFlashLoan(proportionalUsdt, ACTION_DELEVERAGE);
        }

        uint256 bal = usdt.balanceOf(address(this));
        if (bal < usdcToWithdraw) {
            uint256 borrowAfter = _borrowBalStoredRaw();
            if (borrowAfter == 0) {
                uint256 vBal = vUsdt.balanceOf(address(this));
                if (vBal > 0) {
                    uint256 err = vUsdt.redeem(vBal);
                    if (err != 0) revert VenusError(err);
                }
            } else {
                uint256 needed = usdcToWithdraw - bal;
                uint256 err = vUsdt.redeemUnderlying(needed);
                if (err != 0) revert VenusError(err);
            }
        }
    }

    /// @dev LONG deleverage: flash USDT → repay USDT borrow → redeem TARGET →
    ///      swap TARGET→USDT → repay flash.
    function _deleverageDownLong(uint256 usdcToWithdraw) internal {
        uint256 borrowBal = _borrowBalCurrentRaw(); // USDT borrow
        if (borrowBal == 0) {
            // No leverage — just redeem TARGET and swap to USDT
            uint256 targetNeeded = _usdcToTarget(usdcToWithdraw);
            targetNeeded = targetNeeded * 105 / 100; // 5% buffer
            _redeemTarget(targetNeeded);
            _swapAllTargetToUsdt();
            return;
        }

        uint256 nav = _netAssetValue();
        uint256 proportionalUsdt = nav > 0 ? (borrowBal * usdcToWithdraw) / nav : 0;
        proportionalUsdt += usdcToWithdraw;
        if (proportionalUsdt > borrowBal + usdcToWithdraw) {
            proportionalUsdt = borrowBal + usdcToWithdraw;
        }
        if (proportionalUsdt > 0) {
            _executeFlashLoan(proportionalUsdt, ACTION_DELEVERAGE);
        }

        uint256 bal = usdt.balanceOf(address(this));
        if (bal < usdcToWithdraw) {
            uint256 borrowAfter = _borrowBalStoredRaw();
            if (borrowAfter == 0) {
                // Fully deleveraged — redeem all TARGET, swap to USDT
                uint256 vBal = isNativeTarget
                    ? IVToken(vTargetAddr).balanceOf(address(this))
                    : vTarget.balanceOf(address(this));
                if (vBal > 0) _redeemTargetVTokens(vBal);
                _swapAllTargetToUsdt();
            } else {
                uint256 needed = usdcToWithdraw - bal;
                uint256 targetNeeded = _usdcToTarget(needed) * 105 / 100;
                _redeemTarget(targetNeeded);
                _swapAllTargetToUsdt();
            }
        }
    }

    // ══════════════════════════════════════════════════════
    //  Flash loan execution & callbacks
    // ══════════════════════════════════════════════════════

    function _executeFlashLoan(uint256 amount, uint8 action) internal {
        address token0 = flashPool.token0();

        if (action == ACTION_LEVERAGE && !isLong) {
            // Short leverage: flash borrow TARGET
            bool targetIs0 = token0 == address(targetToken);
            flashPool.flash(
                address(this),
                targetIs0 ? amount : 0,
                targetIs0 ? 0 : amount,
                abi.encode(action, amount)
            );
        } else {
            // Long leverage, Long deleverage, Short deleverage: flash borrow USDT
            bool usdtIs0 = token0 == address(usdt);
            flashPool.flash(
                address(this),
                usdtIs0 ? amount : 0,
                usdtIs0 ? 0 : amount,
                abi.encode(action, amount)
            );
        }
    }

    function pancakeV3FlashCallback(uint256 fee0, uint256 fee1, bytes calldata data) external override {
        if (msg.sender != address(flashPool)) revert FlashLoanCallbackForbidden();

        (uint8 action, uint256 amount) = abi.decode(data, (uint8, uint256));
        uint256 fee = fee0 > 0 ? fee0 : fee1;

        if (action == ACTION_LEVERAGE) {
            if (isLong) _flashLeverageLongCallback(amount, fee);
            else _flashLeverageShortCallback(amount, fee);
        } else {
            if (isLong) _flashDeleverageLongCallback(amount, fee);
            else _flashDeleverageShortCallback(amount, fee);
        }
    }

    /// @dev SHORT leverage: received TARGET from flash.
    ///      Swap TARGET→USDT → supply USDT → borrow TARGET → repay flash.
    function _flashLeverageShortCallback(uint256 targetAmount, uint256 fee) internal {
        address[] memory path = new address[](2);
        path[0] = address(targetToken);
        path[1] = address(usdt);
        router.swapExactTokensForTokens(targetAmount, 0, path, address(this), block.timestamp);

        uint256 usdtBal = usdt.balanceOf(address(this));
        if (usdtBal > 0) {
            uint256 err = vUsdt.mint(usdtBal);
            if (err != 0) revert VenusError(err);
        }

        uint256 borrowNeeded = targetAmount + fee;
        if (isNativeTarget) {
            uint256 err = IvBNB(vTargetAddr).borrow(borrowNeeded);
            if (err != 0) revert VenusError(err);
            IWBNB(address(targetToken)).deposit{value: borrowNeeded}();
        } else {
            uint256 err = vTarget.borrow(borrowNeeded);
            if (err != 0) revert VenusError(err);
        }

        targetToken.transfer(address(flashPool), borrowNeeded);
    }

    /// @dev LONG leverage: received USDT from flash.
    ///      Swap USDT→TARGET → supply TARGET → borrow USDT → repay flash.
    function _flashLeverageLongCallback(uint256 usdtAmount, uint256 fee) internal {
        // 1. Swap USDT → TARGET and supply to Venus
        _swapUsdtToTargetAndSupply(usdtAmount);

        // 2. Borrow USDT from Venus to repay flash
        uint256 repayAmount = usdtAmount + fee;
        uint256 err = vUsdt.borrow(repayAmount);
        if (err != 0) revert VenusError(err);

        // 3. Repay flash
        usdt.transfer(address(flashPool), repayAmount);
    }

    /// @dev SHORT deleverage: received USDT from flash.
    ///      Swap USDT→TARGET → repay TARGET borrow → redeem USDT → repay flash.
    function _flashDeleverageShortCallback(uint256 usdtAmount, uint256 fee) internal {
        address[] memory path = new address[](2);
        path[0] = address(usdt);
        path[1] = address(targetToken);

        if (isNativeTarget) {
            uint256[] memory amounts = router.swapExactTokensForETH(
                usdtAmount, 0, path, address(this), block.timestamp
            );
            uint256 debt = IvBNB(vTargetAddr).borrowBalanceCurrent(address(this));
            uint256 repay = amounts[1] > debt ? debt : amounts[1];
            if (repay > 0) {
                IvBNB(vTargetAddr).repayBorrow{value: repay}();
            }
            uint256 leftover = address(this).balance;
            if (leftover > 0) {
                IWBNB(address(targetToken)).deposit{value: leftover}();
                address[] memory p2 = new address[](2);
                p2[0] = address(targetToken);
                p2[1] = address(usdt);
                router.swapExactTokensForTokens(leftover, 0, p2, address(this), block.timestamp);
            }
        } else {
            uint256[] memory amounts = router.swapExactTokensForTokens(
                usdtAmount, 0, path, address(this), block.timestamp
            );
            uint256 debt = vTarget.borrowBalanceCurrent(address(this));
            uint256 repay = amounts[1] > debt ? debt : amounts[1];
            if (repay > 0) {
                uint256 err = vTarget.repayBorrow(repay);
                if (err != 0) revert VenusError(err);
            }
            uint256 leftover = targetToken.balanceOf(address(this));
            if (leftover > 0) {
                address[] memory p2 = new address[](2);
                p2[0] = address(targetToken);
                p2[1] = address(usdt);
                router.swapExactTokensForTokens(leftover, 0, p2, address(this), block.timestamp);
            }
        }

        uint256 redeemAmt = usdtAmount + fee;
        uint256 idleUsdt = usdt.balanceOf(address(this));
        if (idleUsdt < redeemAmt) {
            uint256 need = redeemAmt - idleUsdt;
            uint256 err2 = vUsdt.redeemUnderlying(need);
            if (err2 != 0) revert VenusError(err2);
        }

        usdt.transfer(address(flashPool), redeemAmt);
    }

    /// @dev LONG deleverage: received USDT from flash.
    ///      Repay USDT borrow → redeem TARGET → swap TARGET→USDT → repay flash.
    function _flashDeleverageLongCallback(uint256 usdtAmount, uint256 fee) internal {
        // 1. Repay USDT borrow on Venus
        uint256 debt = vUsdt.borrowBalanceCurrent(address(this));
        uint256 repay = usdtAmount > debt ? debt : usdtAmount;
        if (repay > 0) {
            uint256 err = vUsdt.repayBorrow(repay);
            if (err != 0) revert VenusError(err);
        }

        // 2. Redeem TARGET from Venus (freed by reduced debt)
        uint256 repayFlash = usdtAmount + fee;
        uint256 haveUsdt = usdt.balanceOf(address(this));
        if (haveUsdt < repayFlash) {
            uint256 needUsdt = repayFlash - haveUsdt;
            uint256 targetNeeded = _usdcToTarget(needUsdt) * 110 / 100; // 10% buffer for slippage
            _redeemTarget(targetNeeded);

            // 3. Swap TARGET → USDT
            _swapAllTargetToUsdt();
        }

        // 4. Repay flash
        usdt.transfer(address(flashPool), repayFlash);
    }

    // ══════════════════════════════════════════════════════
    //  TARGET supply/redeem helpers (Long)
    // ══════════════════════════════════════════════════════

    function _swapUsdtToTargetAndSupply(uint256 usdtAmount) internal {
        address[] memory path = new address[](2);
        path[0] = address(usdt);
        path[1] = address(targetToken);

        if (isNativeTarget) {
            uint256[] memory amounts = router.swapExactTokensForETH(
                usdtAmount, 0, path, address(this), block.timestamp
            );
            IvBNB(vTargetAddr).mint{value: amounts[1]}();
        } else {
            uint256[] memory amounts = router.swapExactTokensForTokens(
                usdtAmount, 0, path, address(this), block.timestamp
            );
            uint256 err = vTarget.mint(amounts[1]);
            if (err != 0) revert VenusError(err);
        }
    }

    function _redeemTarget(uint256 targetAmount) internal {
        if (isNativeTarget) {
            uint256 err = IvBNB(vTargetAddr).redeemUnderlying(targetAmount);
            if (err != 0) revert VenusError(err);
            IWBNB(address(targetToken)).deposit{value: targetAmount}();
        } else {
            uint256 err = vTarget.redeemUnderlying(targetAmount);
            if (err != 0) revert VenusError(err);
        }
    }

    function _redeemTargetVTokens(uint256 vTokenAmount) internal {
        if (isNativeTarget) {
            uint256 err = IvBNB(vTargetAddr).redeem(vTokenAmount);
            if (err != 0) revert VenusError(err);
            uint256 nativeBal = address(this).balance;
            if (nativeBal > 0) {
                IWBNB(address(targetToken)).deposit{value: nativeBal}();
            }
        } else {
            uint256 err = vTarget.redeem(vTokenAmount);
            if (err != 0) revert VenusError(err);
        }
    }

    function _swapAllTargetToUsdt() internal {
        uint256 targetBal = targetToken.balanceOf(address(this));
        if (targetBal == 0) return;
        address[] memory path = new address[](2);
        path[0] = address(targetToken);
        path[1] = address(usdt);
        router.swapExactTokensForTokens(targetBal, 0, path, address(this), block.timestamp);
    }

    // ══════════════════════════════════════════════════════
    //  Keeper: auto-deleverage to prevent liquidation
    // ══════════════════════════════════════════════════════

    function keeperDeleverage() external onlyKeeper {
        uint256 hf = healthFactor();
        require(hf < HEALTH_FACTOR_MIN, "VV: HEALTHY");

        uint256 borrowUsdtVal = _borrowInUsdtTerms();
        uint256 targetBorrow = (borrowUsdtVal * hf) / HEALTH_FACTOR_TARGET;
        uint256 repayUsdtVal = borrowUsdtVal - targetBorrow;

        if (repayUsdtVal > 0) {
            _executeFlashLoan(repayUsdtVal, ACTION_DELEVERAGE);
        }

        _updateLastExchangeRate();
        emit Rebalance(healthFactor(), _currentLeverage());
    }

    // ══════════════════════════════════════════════════════
    //  View helpers
    // ══════════════════════════════════════════════════════

    /// @notice Net asset value in USDT (normalized to 18 decimals).
    function _netAssetValue() internal view returns (uint256) {
        uint256 idle = usdt.balanceOf(address(this));

        if (isLong) {
            // LONG: collateral = TARGET on Venus, borrow = USDT
            uint256 collateralTarget = _vTokenUnderlyingBal(
                isNativeTarget ? IVToken(vTargetAddr) : vTarget
            );
            uint256 collateralUsdt = _targetToUsdt(collateralTarget);
            uint256 borrowUsdt = vUsdt.borrowBalanceStored(address(this));

            uint256 totalAssets = _normalizeUsdt(collateralUsdt + idle);
            uint256 totalDebt = _normalizeUsdt(borrowUsdt);
            return totalAssets > totalDebt ? totalAssets - totalDebt : 0;
        } else {
            // SHORT: collateral = USDT on Venus, borrow = TARGET
            uint256 collateral = _vTokenUnderlyingBal(vUsdt);
            uint256 borrowTarget = _borrowBalStoredRaw();
            uint256 borrowUsdt = _targetToUsdt(borrowTarget);

            uint256 totalAssets = _normalizeUsdt(collateral + idle);
            uint256 totalDebt = _normalizeUsdt(borrowUsdt);
            return totalAssets > totalDebt ? totalAssets - totalDebt : 0;
        }
    }

    /// @notice Health factor (18 decimals). < 1e18 = liquidatable.
    function healthFactor() public view returns (uint256) {
        if (isLong) {
            uint256 borrowUsdt = vUsdt.borrowBalanceStored(address(this));
            if (borrowUsdt == 0) return type(uint256).max;

            uint256 collateralTarget = _vTokenUnderlyingBal(
                isNativeTarget ? IVToken(vTargetAddr) : vTarget
            );
            uint256 collateralUsdt = _targetToUsdt(collateralTarget);
            (, uint256 cfMantissa,) = comptroller.markets(vTargetAddr);
            uint256 maxBorrow = (collateralUsdt * cfMantissa) / MANTISSA;
            return (maxBorrow * MANTISSA) / borrowUsdt;
        } else {
            uint256 borrowTarget = _borrowBalStoredRaw();
            if (borrowTarget == 0) return type(uint256).max;

            uint256 collateral = _vTokenUnderlyingBal(vUsdt);
            (, uint256 cfMantissa,) = comptroller.markets(address(vUsdt));
            uint256 maxBorrow = (collateral * cfMantissa) / MANTISSA;
            uint256 borrowUsdt = _targetToUsdt(borrowTarget);
            if (borrowUsdt == 0) return type(uint256).max;
            return (maxBorrow * MANTISSA) / borrowUsdt;
        }
    }

    /// @notice Borrow in USDT terms (for keeper/view).
    function _borrowInUsdtTerms() internal view returns (uint256) {
        if (isLong) {
            return vUsdt.borrowBalanceStored(address(this));
        } else {
            return _targetToUsdt(_borrowBalStoredRaw());
        }
    }

    /// @notice Raw borrow balance in borrow-asset units (TARGET for Short, USDT for Long).
    function _borrowBalStoredRaw() internal view returns (uint256) {
        if (isLong) {
            return vUsdt.borrowBalanceStored(address(this));
        }
        return isNativeTarget
            ? IvBNB(vTargetAddr).borrowBalanceStored(address(this))
            : vTarget.borrowBalanceStored(address(this));
    }

    function _borrowBalCurrentRaw() internal returns (uint256) {
        if (isLong) {
            return vUsdt.borrowBalanceCurrent(address(this));
        }
        return isNativeTarget
            ? IvBNB(vTargetAddr).borrowBalanceCurrent(address(this))
            : vTarget.borrowBalanceCurrent(address(this));
    }

    function _currentLeverage() internal view returns (uint256) {
        uint256 nav = _netAssetValue();
        if (nav == 0) return 0;

        if (isLong) {
            uint256 collateralTarget = _vTokenUnderlyingBal(
                isNativeTarget ? IVToken(vTargetAddr) : vTarget
            );
            uint256 collateralUsdt = _normalizeUsdt(_targetToUsdt(collateralTarget));
            return (collateralUsdt * MANTISSA) / nav;
        } else {
            uint256 collateral = _normalizeUsdt(_vTokenUnderlyingBal(vUsdt));
            return (collateral * MANTISSA) / nav;
        }
    }

    function getTargetPriceUsdt() public view returns (uint256) {
        (, int256 price,,,) = priceFeed.latestRoundData();
        uint8 feedDec = priceFeed.decimals();
        return (uint256(price) * (10 ** usdtDecimals)) / (10 ** feedDec);
    }

    function _targetToUsdt(uint256 targetAmount) internal view returns (uint256) {
        uint256 priceUsdt = getTargetPriceUsdt();
        uint8 targetDec = IERC20(address(targetToken)).decimals();
        return (targetAmount * priceUsdt) / (10 ** targetDec);
    }

    function _usdcToTarget(uint256 usdtAmount) internal view returns (uint256) {
        uint256 priceUsdt = getTargetPriceUsdt();
        if (priceUsdt == 0) return 0;
        uint8 targetDec = IERC20(address(targetToken)).decimals();
        return (usdtAmount * (10 ** targetDec)) / priceUsdt;
    }

    function _vTokenUnderlyingBal(IVToken vToken) internal view returns (uint256) {
        uint256 vBal = vToken.balanceOf(address(this));
        uint256 rate = vToken.exchangeRateStored();
        return (vBal * rate) / MANTISSA;
    }

    function _normalizeUsdt(uint256 usdtRaw) internal view returns (uint256) {
        return usdtRaw * (10 ** (18 - usdtDecimals));
    }

    // ══════════════════════════════════════════════════════
    //  Market snapshot (bonding curve + UI)
    // ══════════════════════════════════════════════════════

    function marketInfo() external view returns (
        uint256 exchangeRate_,
        uint256 nav,
        uint256 hf,
        uint256 leverage,
        uint256 collateralUsdt,
        uint256 borrowUsdt,
        uint256 idleUsdt,
        uint256 targetPrice
    ) {
        nav = _netAssetValue();
        exchangeRate_ = _currentExchangeRateFromNav(nav);
        hf = healthFactor();
        leverage = _currentLeverage();
        idleUsdt = usdt.balanceOf(address(this));
        targetPrice = getTargetPriceUsdt();

        if (isLong) {
            uint256 collateralTarget = _vTokenUnderlyingBal(
                isNativeTarget ? IVToken(vTargetAddr) : vTarget
            );
            collateralUsdt = _normalizeUsdt(_targetToUsdt(collateralTarget));
            borrowUsdt = _normalizeUsdt(vUsdt.borrowBalanceStored(address(this)));
        } else {
            collateralUsdt = _normalizeUsdt(_vTokenUnderlyingBal(vUsdt));
            borrowUsdt = _normalizeUsdt(_targetToUsdt(_borrowBalStoredRaw()));
        }
    }

    /// @notice When empty, LT rate tracks Chainlink target/USD from the last in-vault anchor.
    function _syntheticExchangeRateFromOracle() internal view returns (uint256) {
        uint256 priceUsdt = getTargetPriceUsdt();
        if (oracleBaselinePriceUsdt == 0 || priceUsdt == 0) {
            return lastExchangeRate > 0 ? lastExchangeRate : initialExchangeRate;
        }
        if (isLong) {
            return (oracleBaselineExchangeRate * priceUsdt) /
                oracleBaselinePriceUsdt;
        }
        return (oracleBaselineExchangeRate * oracleBaselinePriceUsdt) /
            priceUsdt;
    }

    function _syncOracleBaseline(uint256 rate) internal {
        uint256 priceUsdt = getTargetPriceUsdt();
        if (priceUsdt > 0 && rate > 0) {
            oracleBaselinePriceUsdt = priceUsdt;
            oracleBaselineExchangeRate = rate;
        }
    }

    function _currentExchangeRateFromNav(uint256 nav) internal view returns (uint256) {
        if (totalSupply == 0 || nav == 0) {
            return _syntheticExchangeRateFromOracle();
        }
        return (nav * MANTISSA) / totalSupply;
    }

    function _updateLastExchangeRate() internal {
        uint256 nav = _netAssetValue();
        uint256 supply = totalSupply;
        if (supply > 0 && nav > 0) {
            uint256 rate = (nav * MANTISSA) / supply;
            if (rate > 0) {
                lastExchangeRate = rate;
                _syncOracleBaseline(rate);
            }
            return;
        }
        if (lastExchangeRate > 0) {
            _syncOracleBaseline(lastExchangeRate);
        }
    }

    // ══════════════════════════════════════════════════════
    //  ERC-20 minimal
    // ══════════════════════════════════════════════════════

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) {
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }

    // ══════════════════════════════════════════════════════
    //  Admin
    // ══════════════════════════════════════════════════════

    function setKeeper(address newKeeper) external onlyOwner {
        keeper = newKeeper;
        emit KeeperUpdated(newKeeper);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }

    function emergencyWithdraw(address token, uint256 amount, address to) external onlyOwner {
        IERC20(token).transfer(to, amount);
    }

    // ══════════════════════════════════════════════════════
    //  Internal utils
    // ══════════════════════════════════════════════════════

    function _uint2str(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 temp = v;
        uint256 digits;
        while (temp != 0) { digits++; temp /= 10; }
        bytes memory buffer = new bytes(digits);
        while (v != 0) {
            digits--;
            buffer[digits] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(buffer);
    }
}
