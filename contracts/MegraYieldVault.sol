// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20, IVToken, IComptroller, IVenusOracle, IPancakeRouter} from "./interfaces/IVenus.sol";

/// @title MegraYieldVault
/// @notice Supply-only vault backed by Venus Protocol on BNB Chain.
///         Implements IBounceLeveragedToken interface so the bonding curve system works unchanged.
///         No leverage, no borrowing, no flash loans, no keeper needed.
///         Exchange rate only goes UP over time (from Venus supply APY + XVS rewards).
///
///         Use case: "Stable Meme" — meme tokens backed by yield-bearing stablecoin deposits.
///         Supported: any stablecoin with a Venus vToken (USDT, FDUSD, USDC, …).
contract MegraYieldVault {
    // ─── ERC-20 state (vault shares = "LT tokens") ───
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ─── Venus & token ───
    IERC20 public immutable baseToken;  // e.g. USDT, FDUSD, USDC
    IVToken public immutable vToken;    // e.g. vUSDT, vFDUSD, vUSDC
    IComptroller public immutable comptroller;
    IVenusOracle public immutable venusOracle;
    IPancakeRouter public immutable pancakeRouter;
    IERC20 public immutable xvsToken;
    address public immutable vXVS;      // vXVS for oracle price lookup
    uint8 public immutable baseDecimals;

    // ─── Config ───
    string public stableName; // e.g. "USDT", "FDUSD"
    address public owner;
    uint256 public constant MANTISSA = 1e18;
    uint256 public blocksPerYear = 71_000_000; // BSC current ~0.44s blocks

    bool private _locked;

    // ─── Events ───
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Mint(address indexed to, uint256 baseIn, uint256 ltMinted);
    event Redeem(address indexed to, uint256 ltBurned, uint256 baseOut);
    event XvsReinvested(uint256 xvsClaimed, uint256 usdtReceived);

    // ─── Errors ───
    error Forbidden();
    error ZeroAmount();
    error InsufficientOutput();
    error VenusError(uint256 errorCode);
    error Reentrancy();
    error TransferFailed();

    modifier onlyOwner() { if (msg.sender != owner) revert Forbidden(); _; }
    modifier nonReentrant() { if (_locked) revert Reentrancy(); _locked = true; _; _locked = false; }

    constructor(
        address baseToken_,
        address vToken_,
        address comptroller_,
        address pancakeRouter_,
        address xvsToken_,
        address vXVS_,
        string memory stableName_
    ) {
        baseToken = IERC20(baseToken_);
        vToken = IVToken(vToken_);
        comptroller = IComptroller(comptroller_);
        venusOracle = IVenusOracle(IComptroller(comptroller_).oracle());
        pancakeRouter = IPancakeRouter(pancakeRouter_);
        xvsToken = IERC20(xvsToken_);
        vXVS = vXVS_;
        baseDecimals = IERC20(baseToken_).decimals();
        stableName = stableName_;
        owner = msg.sender;

        name = string(abi.encodePacked("Megra Yield ", stableName_));
        symbol = string(abi.encodePacked("megraY", stableName_));

        IERC20(baseToken_).approve(vToken_, type(uint256).max);
        IERC20(xvsToken_).approve(pancakeRouter_, type(uint256).max);
    }

    // ══════════════════════════════════════════════════════
    //  IBounceLeveragedToken — interface the bonding curve expects
    // ══════════════════════════════════════════════════════

    function exchangeRate() external view returns (uint256) {
        if (totalSupply == 0) return MANTISSA;
        uint256 nav = _netAssetValue();
        if (nav == 0) return MANTISSA;
        return (nav * MANTISSA) / totalSupply;
    }

    function baseAssetBalance() external view returns (uint256) {
        uint256 vBal = vToken.balanceOf(address(this));
        uint256 rate = vToken.exchangeRateStored();
        uint256 underlying = (vBal * rate) / MANTISSA;
        return underlying + baseToken.balanceOf(address(this));
    }

    function ltToBaseAmount(uint256 ltAmount) external view returns (uint256) {
        if (totalSupply == 0) return ltAmount;
        uint256 nav = _netAssetValue();
        return (ltAmount * nav) / totalSupply;
    }

    function baseToLtAmount(uint256 baseAmount) external view returns (uint256) {
        if (totalSupply == 0) return baseAmount;
        uint256 nav = _netAssetValue();
        if (nav == 0) return 0;
        return (baseAmount * totalSupply) / nav;
    }

    /// @notice Mint vault shares by depositing stablecoin → supply to Venus.
    function mint(address to_, uint256 baseAmount_, uint256 minOut_) external nonReentrant {
        if (baseAmount_ == 0) revert ZeroAmount();

        uint256 ltBefore = totalSupply;
        uint256 navBefore = ltBefore == 0 ? 0 : _netAssetValue();

        if (!baseToken.transferFrom(msg.sender, address(this), baseAmount_)) revert TransferFailed();

        // Supply to Venus
        uint256 err = vToken.mint(baseAmount_);
        if (err != 0) revert VenusError(err);

        uint256 ltMinted;
        if (ltBefore == 0) {
            ltMinted = _normalize(baseAmount_);
        } else {
            uint256 navAfter = _netAssetValue();
            uint256 addedValue = navAfter > navBefore ? navAfter - navBefore : 0;
            ltMinted = (addedValue * ltBefore) / navBefore;
        }

        if (ltMinted < minOut_) revert InsufficientOutput();

        totalSupply += ltMinted;
        balanceOf[to_] += ltMinted;
        emit Transfer(address(0), to_, ltMinted);
        emit Mint(to_, baseAmount_, ltMinted);
    }

    /// @notice No-op for IBounceLeveragedToken compatibility.
    function prepareRedeem(uint256) external pure {}

    /// @notice Redeem vault shares for stablecoin — withdraw from Venus.
    function redeem(address to_, uint256 ltAmount_, uint256 minBaseAmount_) external nonReentrant {
        if (ltAmount_ == 0) revert ZeroAmount();

        uint256 nav = _netAssetValue();
        uint256 baseOut = (ltAmount_ * nav) / totalSupply;

        balanceOf[msg.sender] -= ltAmount_;
        totalSupply -= ltAmount_;
        emit Transfer(msg.sender, address(0), ltAmount_);

        // Withdraw from Venus
        uint256 err = vToken.redeemUnderlying(baseOut);
        if (err != 0) revert VenusError(err);

        uint256 actualOut = baseToken.balanceOf(address(this));
        if (actualOut > baseOut) actualOut = baseOut;
        if (actualOut < minBaseAmount_) revert InsufficientOutput();
        if (!baseToken.transfer(to_, actualOut)) revert TransferFailed();

        emit Redeem(to_, ltAmount_, actualOut);
    }

    // ══════════════════════════════════════════════════════
    //  View helpers
    // ══════════════════════════════════════════════════════

    /// @notice NAV = stablecoins in Venus + idle balance (normalized to 18 dec).
    function _netAssetValue() internal view returns (uint256) {
        uint256 vBal = vToken.balanceOf(address(this));
        uint256 rate = vToken.exchangeRateStored();
        uint256 underlying = (vBal * rate) / MANTISSA;
        uint256 idle = baseToken.balanceOf(address(this));
        return _normalize(underlying + idle);
    }

    function _normalize(uint256 raw) internal view returns (uint256) {
        if (baseDecimals >= 18) return raw;
        return raw * (10 ** (18 - baseDecimals));
    }

    /// @notice Venus supply rate per block (18-dec mantissa).
    function supplyRatePerBlock() external view returns (uint256) {
        return vToken.supplyRatePerBlock();
    }

    /// @notice Base supply APY (interest from borrowers only).
    function baseApyMantissa() public view returns (uint256) {
        return vToken.supplyRatePerBlock() * blocksPerYear;
    }

    /// @notice XVS distribution APY for this vToken market.
    function xvsApyMantissa() public view returns (uint256) {
        uint256 xvsSpeed = comptroller.venusSupplySpeeds(address(vToken));
        if (xvsSpeed == 0) return 0;

        uint256 xvsPrice = venusOracle.getUnderlyingPrice(vXVS);
        uint256 underlyingPrice = venusOracle.getUnderlyingPrice(address(vToken));
        if (underlyingPrice == 0) return 0;

        uint256 totalVTokens = vToken.totalSupply();
        uint256 rate = vToken.exchangeRateStored();
        uint256 totalUnderlyingUsd = (totalVTokens * rate * underlyingPrice) / (MANTISSA * MANTISSA);
        if (totalUnderlyingUsd == 0) return 0;

        uint256 xvsPerYear = xvsSpeed * blocksPerYear;
        return (xvsPerYear * xvsPrice) / totalUnderlyingUsd;
    }

    /// @notice Full APY = base supply + XVS distribution (18-dec mantissa).
    function fullApyMantissa() public view returns (uint256) {
        return baseApyMantissa() + xvsApyMantissa();
    }

    /// @notice Claim pending XVS rewards and reinvest → swap XVS→USDT→supply to Venus.
    function claimAndReinvestXVS() external nonReentrant {
        address[] memory vTokens = new address[](1);
        vTokens[0] = address(vToken);
        comptroller.claimVenus(address(this), vTokens);

        uint256 xvsBal = xvsToken.balanceOf(address(this));
        if (xvsBal == 0) return;

        address[] memory path = new address[](2);
        path[0] = address(xvsToken);
        path[1] = address(baseToken);
        pancakeRouter.swapExactTokensForTokens(xvsBal, 0, path, address(this), block.timestamp);

        uint256 usdtBal = baseToken.balanceOf(address(this));
        if (usdtBal > 0) {
            vToken.mint(usdtBal);
        }

        emit XvsReinvested(xvsBal, usdtBal);
    }

    /// @notice Pending XVS rewards (view).
    function pendingXvs() external view returns (uint256) {
        return comptroller.venusAccrued(address(this));
    }

    function setBlocksPerYear(uint256 bpy) external onlyOwner {
        blocksPerYear = bpy;
    }

    /// @notice Full market info for frontend.
    function marketInfo() external view returns (
        uint256 exchangeRate_,
        uint256 nav,
        uint256 suppliedBase,
        uint256 idleBase,
        uint256 venusExchangeRate
    ) {
        nav = _netAssetValue();
        exchangeRate_ = totalSupply == 0 ? MANTISSA : (nav * MANTISSA) / totalSupply;
        uint256 vBal = vToken.balanceOf(address(this));
        uint256 rate = vToken.exchangeRateStored();
        suppliedBase = (vBal * rate) / MANTISSA;
        idleBase = baseToken.balanceOf(address(this));
        venusExchangeRate = rate;
    }

    /// @notice Yield projection based on actual vault NAV (USDT in Venus).
    function projectedGrowth() external view returns (
        uint256 navUsdt,
        uint256 apyBps,
        uint256 dailyGrowthUsdt,
        uint256 monthlyGrowthUsdt,
        uint256 yearlyGrowthUsdt
    ) {
        navUsdt = _netAssetValue();
        uint256 apy = fullApyMantissa();
        apyBps = (apy * 10_000) / MANTISSA;
        yearlyGrowthUsdt = (navUsdt * apy) / MANTISSA;
        monthlyGrowthUsdt = yearlyGrowthUsdt / 12;
        dailyGrowthUsdt = yearlyGrowthUsdt / 365;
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

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }

    function emergencyWithdraw(address token, uint256 amount, address to) external onlyOwner {
        IERC20(token).transfer(to, amount);
    }
}
