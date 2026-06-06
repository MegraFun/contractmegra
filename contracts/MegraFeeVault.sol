// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IMegraFeeVault} from "./interfaces/IMegraFeeVault.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

interface IMegraMintRewardsRefill {
    function refillThresholdUsdt() external view returns (uint256);
    function isRefillEligible(address meme) external view returns (bool);
    function processRefill(address meme, uint256 usdtAmount) external;
}

interface IMegraMintRewardsTransfer {
    function onMemeBalanceTransfer(
        address meme,
        address from,
        address to,
        uint256 amount
    ) external;
}

/// @notice USDC trade fees: protocol + creator + holder (reward-per-share + debt on meme transfers).
contract MegraFeeVault is IMegraFeeVault, MegraBytecodeTagged {
    IERC20 public immutable usdc;

    /// @dev High precision so small holderPart / large eligible supply does not round accDelta to 0.
    uint256 public constant HOLDER_REWARD_PRECISION = 1e30;

    address public owner;
    address public manager;
    address public router;
    address public protocolTreasury;
    address public mintRewards;

    /// @dev Per-meme protocol fee bucket (18-dec USDT) waiting for $100 auto-refill to MintRewards.
    mapping(address => uint256) public protocolRefillPending;

    /// @dev Bps of each trade fee amount: protocol + holder + creator = 10_000 (e.g. 3334 + 3333 + 3333).
    uint256 public protocolFeeSplitBps;
    uint256 public holderFeeSplitBps;
    uint256 public creatorFeeSplitBps;

    /// @notice Cumulative USDC rewards per 1 meme token (scaled by HOLDER_REWARD_PRECISION), per meme.
    mapping(address => uint256) public accRewardPerShare;
    mapping(address => address) public creatorByToken;
    mapping(address => uint256) public pendingCreatorFees;
    mapping(address => address[]) private _creatorTokens;
    /// @dev Every registered meme (for `getHolderRewardsAll` scans).
    address[] private _allMemeTokens;
    mapping(address => bool) private _memeListedForHolderScan;

    /// @dev USDC 6 decimals — accumulated from sync, claimed via claimHolderFees*.
    mapping(address => mapping(address => uint256)) public holderRewardsPending;
    /// @dev `accRewardPerShare` snapshot at last holder sync (transfer / claim). Preview = pending + balance×(acc−paid)/PRECISION.
    mapping(address => mapping(address => uint256)) public holderLastAccPaid;
    /// @dev USDC (6 dec) waiting to accrue when a single trade is too small for one accDelta step.
    mapping(address => uint256) public holderPartCarry;

    mapping(address => address) public holderCurveByMeme;
    mapping(address => address) public holderPairByMeme;

    uint256 public pendingProtocolFees;

    event CreatorRegistered(address indexed memeToken, address indexed creator);
    event HolderCurveRegistered(address indexed memeToken, address indexed curve);
    event HolderPairUpdated(address indexed memeToken, address indexed pair);
    event AllCreatorFeesClaimed(
        address indexed creator,
        uint256 totalAmount,
        uint256 tokenCount
    );
    event TradeFeeRecorded(
        address indexed memeToken,
        uint256 usdcFee,
        uint256 protocolPart,
        uint256 holderPart,
        uint256 creatorPart
    );
    event CreatorFeesClaimed(
        address indexed memeToken,
        address indexed creator,
        uint256 amount
    );
    event HolderFeesClaimed(
        address indexed memeToken,
        address indexed holder,
        uint256 amount
    );
    /// @dev Emitted when `holderRewardsPreview(meme, holder) == 0` after sync or claim (BE drops dashboard row).
    event HolderRewardsPreviewZero(
        address indexed memeToken,
        address indexed holder
    );
    event HolderAccruedUpdated(
        address indexed memeToken,
        uint256 accRewardPerShare
    );
    /// @dev Holder share when supply==0: credited to pending (e.g. router sell with all meme on curve/manager).
    event HolderFallbackCredited(
        address indexed memeToken,
        address indexed account,
        uint256 holderPart
    );
    event ProtocolFeesClaimed(address indexed to, uint256 amount);
    event MintRewardsUpdated(address indexed previous, address indexed newMintRewards);
    event ProtocolRefillPushed(address indexed memeToken, uint256 usdtAmount);
    event FeeSplitBpsUpdated(
        uint256 protocolBps,
        uint256 holderBps,
        uint256 creatorBps
    );
    event ProtocolTreasuryUpdated(address indexed previous, address indexed newTreasury);
    event RouterUpdated(address indexed previous, address newRouter);
    event ManagerUpdated(address indexed previous, address newManager);
    /// @dev Owner-only escape hatch; see `ownerEmergencyWithdrawAllUsdc`.
    event EmergencyUsdcWithdrawn(address indexed to, uint256 amount);

    /// @dev Per-meme USDC pending (6 decimals) for holder dashboard views.
    struct TokenUsdcReward {
        address memeToken;
        uint256 pendingUsdc6;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "MegraFeeVault: FORBIDDEN");
        _;
    }

    modifier onlyManager() {
        require(msg.sender == manager, "MegraFeeVault: FORBIDDEN");
        _;
    }

    modifier onlyRouter() {
        require(msg.sender == router, "MegraFeeVault: FORBIDDEN");
        _;
    }

    constructor(
        address usdc_,
        address protocolTreasury_,
        uint256 protocolFeeSplitBps_,
        uint256 holderFeeSplitBps_,
        uint256 creatorFeeSplitBps_
    ) {
        require(usdc_ != address(0), "MegraFeeVault: ZERO_USDC");
        require(protocolTreasury_ != address(0), "MegraFeeVault: ZERO_TREASURY");
        require(
            protocolFeeSplitBps_ + holderFeeSplitBps_ + creatorFeeSplitBps_ ==
                10_000,
            "MegraFeeVault: BPS_SUM"
        );
        usdc = IERC20(usdc_);
        protocolTreasury = protocolTreasury_;
        protocolFeeSplitBps = protocolFeeSplitBps_;
        holderFeeSplitBps = holderFeeSplitBps_;
        creatorFeeSplitBps = creatorFeeSplitBps_;
        owner = msg.sender;
    }

    function setManager(address manager_) external onlyOwner {
        require(manager_ != address(0), "MegraFeeVault: ZERO");
        emit ManagerUpdated(manager, manager_);
        manager = manager_;
    }

    function setRouter(address router_) external onlyOwner {
        require(router_ != address(0), "MegraFeeVault: ZERO");
        emit RouterUpdated(router, router_);
        router = router_;
    }

    function setProtocolTreasury(address treasury_) external onlyOwner {
        require(treasury_ != address(0), "MegraFeeVault: ZERO");
        emit ProtocolTreasuryUpdated(protocolTreasury, treasury_);
        protocolTreasury = treasury_;
    }

    function setMintRewards(address mintRewards_) external onlyOwner {
        emit MintRewardsUpdated(mintRewards, mintRewards_);
        mintRewards = mintRewards_;
    }

    function setFeeSplitBps(
        uint256 protocolBps,
        uint256 holderBps,
        uint256 creatorBps
    ) external onlyOwner {
        require(protocolBps + holderBps + creatorBps == 10_000, "MegraFeeVault: BPS_SUM");
        protocolFeeSplitBps = protocolBps;
        holderFeeSplitBps = holderBps;
        creatorFeeSplitBps = creatorBps;
        emit FeeSplitBpsUpdated(protocolBps, holderBps, creatorBps);
    }

    /// @notice Backfill creator (then call setHolderCurveByOwner). onlyOwner.
    function registerCreatorByOwner(
        address memeToken,
        address creator
    ) external onlyOwner {
        _registerCreator(memeToken, creator);
    }

    /// @notice Backfill `_allMemeTokens` for memes launched before holder-scan list existed.
    function backfillMemeForHolderScanByOwner(
        address memeToken
    ) external onlyOwner {
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: UNKNOWN_MEME");
        _listMemeForHolderScan(memeToken);
    }

    function setHolderCurveByOwner(
        address memeToken,
        address curve
    ) external onlyOwner {
        require(curve != address(0), "MegraFeeVault: ZERO_CURVE");
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: NO_CREATOR");
        require(
            holderCurveByMeme[memeToken] == address(0),
            "MegraFeeVault: CURVE_SET"
        );
        holderCurveByMeme[memeToken] = curve;
        emit HolderCurveRegistered(memeToken, curve);
    }

    function registerCreator(
        address memeToken,
        address creator
    ) external onlyManager {
        _registerCreator(memeToken, creator);
    }

    /// @notice Single manager call at launch (saves gas vs registerCreator + setHolderCurve).
    function registerCreatorAndCurve(
        address memeToken,
        address creator,
        address curve
    ) external onlyManager {
        _registerCreator(memeToken, creator);
        require(curve != address(0), "MegraFeeVault: ZERO_CURVE");
        require(
            holderCurveByMeme[memeToken] == address(0),
            "MegraFeeVault: CURVE_SET"
        );
        holderCurveByMeme[memeToken] = curve;
        emit HolderCurveRegistered(memeToken, curve);
    }

    /// @notice One-time curve for holder supply denominator (after curve deployed). onlyManager.
    function setHolderCurve(
        address memeToken,
        address curve
    ) external onlyManager {
        require(curve != address(0), "MegraFeeVault: ZERO_CURVE");
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: NO_CREATOR");
        require(
            holderCurveByMeme[memeToken] == address(0),
            "MegraFeeVault: CURVE_SET"
        );
        holderCurveByMeme[memeToken] = curve;
        emit HolderCurveRegistered(memeToken, curve);
    }

    function setMemePair(address memeToken, address pair) external onlyManager {
        require(memeToken != address(0), "MegraFeeVault: ZERO");
        require(pair != address(0), "MegraFeeVault: ZERO_PAIR");
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: UNKNOWN_MEME");
        holderPairByMeme[memeToken] = pair;
        emit HolderPairUpdated(memeToken, pair);
    }

    function creatorTokenCount(address creator) external view returns (uint256) {
        return _creatorTokens[creator].length;
    }

    function creatorTokenAt(
        address creator,
        uint256 index
    ) external view returns (address) {
        return _creatorTokens[creator][index];
    }

    function allMemeTokenCount() external view returns (uint256) {
        return _allMemeTokens.length;
    }

    function allMemeTokenAt(uint256 index) external view returns (address) {
        return _allMemeTokens[index];
    }

    /// @notice All creator meme tokens + pending USDC (6 dec). Includes zero-pending tokens.
    function getCreatorRewardsAll(
        address creator
    )
        external
        view
        returns (TokenUsdcReward[] memory rewards, uint256 totalPendingUsdc6)
    {
        address[] storage list = _creatorTokens[creator];
        uint256 n = list.length;
        rewards = new TokenUsdcReward[](n);
        for (uint256 i = 0; i < n; i++) {
            address meme = list[i];
            uint256 pending = pendingCreatorFees[meme];
            rewards[i] = TokenUsdcReward({memeToken: meme, pendingUsdc6: pending});
            totalPendingUsdc6 += pending;
        }
    }

    /// @notice All memes where holder has claimable USDC preview > 0 (view, no sync).
    function getHolderRewardsAll(
        address holder
    )
        external
        view
        returns (TokenUsdcReward[] memory rewards, uint256 totalPendingUsdc6)
    {
        uint256 n = _allMemeTokens.length;
        uint256 count;
        for (uint256 i = 0; i < n; i++) {
            if (_holderRewardsPreview(_allMemeTokens[i], holder) > 0) {
                count++;
            }
        }
        rewards = new TokenUsdcReward[](count);
        uint256 j;
        for (uint256 i = 0; i < n; i++) {
            address meme = _allMemeTokens[i];
            uint256 pending = _holderRewardsPreview(meme, holder);
            if (pending == 0) continue;
            rewards[j] = TokenUsdcReward({memeToken: meme, pendingUsdc6: pending});
            totalPendingUsdc6 += pending;
            j++;
        }
    }

    function _registerCreator(address memeToken, address creator) internal {
        require(memeToken != address(0) && creator != address(0), "MegraFeeVault: ZERO");
        require(creatorByToken[memeToken] == address(0), "MegraFeeVault: CREATOR_SET");
        creatorByToken[memeToken] = creator;
        _creatorTokens[creator].push(memeToken);
        _listMemeForHolderScan(memeToken);
        emit CreatorRegistered(memeToken, creator);
    }

    function _listMemeForHolderScan(address memeToken) internal {
        if (_memeListedForHolderScan[memeToken]) return;
        _memeListedForHolderScan[memeToken] = true;
        _allMemeTokens.push(memeToken);
    }

    /// @dev Only the meme contract may call (msg.sender == memeToken).
    function beforeMemeTransfer(
        address memeToken,
        address from,
        address to,
        uint256 amount
    ) external {
        require(msg.sender == memeToken, "MegraFeeVault: NOT_MEME");
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: UNKNOWN_MEME");

        address mr = mintRewards;
        if (mr != address(0) && from != address(0) && amount > 0) {
            try IMegraMintRewardsTransfer(mr).onMemeBalanceTransfer(memeToken, from, to, amount) {} catch {}
        }

        /// No holder fees accrued yet at launch — skip expensive sync (~80k+ per transfer).
        if (accRewardPerShare[memeToken] == 0) return;
        if (from != address(0)) {
            _syncHolderRewards(memeToken, from);
            _emitHolderRewardsPreviewZeroIfNeeded(memeToken, from);
        }
        if (to != address(0)) {
            _syncHolderRewards(memeToken, to);
            _emitHolderRewardsPreviewZeroIfNeeded(memeToken, to);
        }
    }

    function _eligibleHolderSupply(address meme) internal view returns (uint256) {
        uint256 ts = IERC20(meme).totalSupply();
        uint256 excluded;
        address c = holderCurveByMeme[meme];
        if (c != address(0)) {
            excluded += IERC20(meme).balanceOf(c);
        }
        address p = holderPairByMeme[meme];
        if (p != address(0)) {
            excluded += IERC20(meme).balanceOf(p);
        }
        if (manager != address(0)) {
            excluded += IERC20(meme).balanceOf(manager);
        }
        if (router != address(0)) {
            excluded += IERC20(meme).balanceOf(router);
        }
        if (ts <= excluded) return 0;
        return ts - excluded;
    }

    /// @dev Unsynced holder USDC from global `accRewardPerShare` since `holderLastAccPaid`.
    function _holderAccruedSincePaid(
        address meme,
        address account
    ) internal view returns (uint256) {
        uint256 acc = accRewardPerShare[meme];
        uint256 paid = holderLastAccPaid[meme][account];
        if (acc <= paid) return 0;
        uint256 bal = IERC20(meme).balanceOf(account);
        if (bal == 0) return 0;
        unchecked {
            return (bal * (acc - paid)) / HOLDER_REWARD_PRECISION;
        }
    }

    function _syncHolderRewards(address meme, address account) internal {
        if (_holderSyncExcluded(meme, account)) return;

        uint256 accrued = _holderAccruedSincePaid(meme, account);
        if (accrued > 0) {
            holderRewardsPending[meme][account] += accrued;
        }
        holderLastAccPaid[meme][account] = accRewardPerShare[meme];
    }

    function _emitHolderRewardsPreviewZeroIfNeeded(
        address memeToken,
        address holder
    ) internal {
        if (_holderRewardsPreview(memeToken, holder) == 0) {
            emit HolderRewardsPreviewZero(memeToken, holder);
        }
    }

    function _holderSyncExcluded(address meme, address a) internal view returns (bool) {
        if (a == address(0)) return true;
        if (a == holderCurveByMeme[meme]) return true;
        address p = holderPairByMeme[meme];
        if (p != address(0) && a == p) return true;
        if (a == manager) return true;
        if (a == router) return true;
        return false;
    }

    /// @notice Preview unclaimed holder USDC (pending + live accrual since last sync; updates every trade).
    function holderRewardsPreview(
        address memeToken,
        address holder
    ) external view returns (uint256) {
        return _holderRewardsPreview(memeToken, holder);
    }

    function _holderRewardsPreview(
        address memeToken,
        address holder
    ) internal view returns (uint256) {
        if (creatorByToken[memeToken] == address(0)) return 0;
        if (_holderSyncExcluded(memeToken, holder)) {
            return holderRewardsPending[memeToken][holder];
        }
        unchecked {
            return
                holderRewardsPending[memeToken][holder] +
                _holderAccruedSincePaid(memeToken, holder);
        }
    }

    /// @dev Router must transfer `usdcFee` USDC to this contract before calling.
    function recordTradeFee(
        address memeToken,
        uint256 usdcFee,
        address holderFallback
    ) external onlyRouter {
        require(memeToken != address(0), "MegraFeeVault: ZERO_TOKEN");
        require(usdcFee > 0, "MegraFeeVault: ZERO_FEE");
        require(creatorByToken[memeToken] != address(0), "MegraFeeVault: NO_CREATOR");

        uint256 protocolPart = (usdcFee * protocolFeeSplitBps) / 10_000;
        uint256 holderPart = (usdcFee * holderFeeSplitBps) / 10_000;
        uint256 creatorPart = usdcFee - protocolPart - holderPart;

        if (protocolPart > 0) {
            if (
                mintRewards != address(0) &&
                IMegraMintRewardsRefill(mintRewards).isRefillEligible(memeToken)
            ) {
                protocolRefillPending[memeToken] += protocolPart;
                _pushRefillChunks(memeToken);
            } else {
                pendingProtocolFees += protocolPart;
            }
        }

        pendingCreatorFees[memeToken] += creatorPart;
        _distributeHolderPart(memeToken, holderPart, holderFallback);

        emit TradeFeeRecorded(
            memeToken,
            usdcFee,
            protocolPart,
            holderPart,
            creatorPart
        );
    }

    /// @dev Every refillThresholdUsdt: send USDT to MintRewards → swap → add to pool.
    function _pushRefillChunks(address memeToken) internal {
        address mr = mintRewards;
        if (mr == address(0)) return;

        uint256 threshold = IMegraMintRewardsRefill(mr).refillThresholdUsdt();
        if (threshold == 0) return;

        while (protocolRefillPending[memeToken] >= threshold) {
            protocolRefillPending[memeToken] -= threshold;
            require(usdc.transfer(mr, threshold), "MegraFeeVault: REFILL_TRANSFER");
            IMegraMintRewardsRefill(mr).processRefill(memeToken, threshold);
            emit ProtocolRefillPushed(memeToken, threshold);
        }
    }

    function _distributeHolderPart(
        address memeToken,
        uint256 holderPart,
        address holderFallback
    ) internal {
        if (holderPart == 0) return;
        uint256 supply = _eligibleHolderSupply(memeToken);
        if (supply == 0) {
            _creditHolderFallback(memeToken, holderPart, holderFallback);
            return;
        }

        uint256 total = holderPartCarry[memeToken] + holderPart;
        uint256 accDelta = (total * HOLDER_REWARD_PRECISION) / supply;
        if (accDelta == 0) {
            holderPartCarry[memeToken] = total;
            return;
        }

        uint256 distributed = (accDelta * supply) / HOLDER_REWARD_PRECISION;
        holderPartCarry[memeToken] = total - distributed;
        accRewardPerShare[memeToken] += accDelta;
        emit HolderAccruedUpdated(memeToken, accRewardPerShare[memeToken]);
    }

    function _creditHolderFallback(
        address memeToken,
        uint256 amount,
        address holderFallback
    ) internal {
        if (holderFallback != address(0)) {
            holderRewardsPending[memeToken][holderFallback] += amount;
            emit HolderFallbackCredited(memeToken, holderFallback, amount);
        } else {
            pendingProtocolFees += amount;
        }
    }

    function claimCreatorFees(address memeToken) external {
        uint256 amount = _claimOneCreator(memeToken, msg.sender);
        require(amount > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, amount), "MegraFeeVault: TRANSFER");
    }

    function claimCreatorFeesBatch(address[] calldata memeTokens) external {
        uint256 total = _claimManyCreator(memeTokens, msg.sender);
        require(total > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, total), "MegraFeeVault: TRANSFER");
    }

    function claimAllCreatorFees() external {
        address[] storage list = _creatorTokens[msg.sender];
        uint256 total;
        uint256 claimedCount;
        for (uint256 i = 0; i < list.length; i++) {
            uint256 amount = _claimOneCreator(list[i], msg.sender);
            if (amount == 0) continue;
            total += amount;
            claimedCount++;
        }
        require(total > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, total), "MegraFeeVault: TRANSFER");
        emit AllCreatorFeesClaimed(msg.sender, total, claimedCount);
    }

    function claimHolderFees(address memeToken) external {
        uint256 pay = _claimOneHolder(memeToken, msg.sender);
        require(pay > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, pay), "MegraFeeVault: TRANSFER");
        _emitHolderRewardsPreviewZeroIfNeeded(memeToken, msg.sender);
    }

    function claimHolderFeesBatch(address[] calldata memeTokens) external {
        uint256 total = _claimManyHolder(memeTokens, msg.sender);
        require(total > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, total), "MegraFeeVault: TRANSFER");
    }

    /// @notice Claim holder fees for every registered meme with pending > 0 (after sync).
    function claimAllHolderFees() external {
        uint256 n = _allMemeTokens.length;
        uint256 total;
        for (uint256 i = 0; i < n; i++) {
            address meme = _allMemeTokens[i];
            uint256 pay = _claimOneHolder(meme, msg.sender);
            if (pay == 0) continue;
            total += pay;
            _emitHolderRewardsPreviewZeroIfNeeded(meme, msg.sender);
        }
        require(total > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(msg.sender, total), "MegraFeeVault: TRANSFER");
    }

    function _claimManyHolder(
        address[] calldata memeTokens,
        address holder
    ) internal returns (uint256 total) {
        for (uint256 i = 0; i < memeTokens.length; i++) {
            address meme = memeTokens[i];
            uint256 pay = _claimOneHolder(meme, holder);
            if (pay == 0) continue;
            total += pay;
            _emitHolderRewardsPreviewZeroIfNeeded(meme, holder);
        }
    }

    function _claimOneHolder(
        address memeToken,
        address holder
    ) internal returns (uint256 pay) {
        if (creatorByToken[memeToken] == address(0)) return 0;
        _syncHolderRewards(memeToken, holder);
        pay = holderRewardsPending[memeToken][holder];
        if (pay == 0) return 0;
        holderRewardsPending[memeToken][holder] = 0;
        emit HolderFeesClaimed(memeToken, holder, pay);
    }

    function _claimManyCreator(
        address[] calldata memeTokens,
        address creator
    ) internal returns (uint256 total) {
        for (uint256 i = 0; i < memeTokens.length; i++) {
            total += _claimOneCreator(memeTokens[i], creator);
        }
    }

    function _claimOneCreator(
        address memeToken,
        address creator
    ) internal returns (uint256 amount) {
        require(creatorByToken[memeToken] == creator, "MegraFeeVault: NOT_CREATOR");
        amount = pendingCreatorFees[memeToken];
        if (amount == 0) return 0;
        pendingCreatorFees[memeToken] = 0;
        emit CreatorFeesClaimed(memeToken, creator, amount);
    }

    function claimProtocolFees() external onlyOwner {
        uint256 amount = pendingProtocolFees;
        require(amount > 0, "MegraFeeVault: NOTHING");
        pendingProtocolFees = 0;
        require(usdc.transfer(protocolTreasury, amount), "MegraFeeVault: TRANSFER");
        emit ProtocolFeesClaimed(protocolTreasury, amount);
    }

    /// @notice Pull **entire** USDC balance (including any "stuck" or not-yet-claimed amounts).
    /// @dev Does **not** update `pendingProtocolFees`, `pendingCreatorFees`, or `holderRewardsPending`.
    ///      Using this while users still have claimable balance will **rug** them vs on-chain accounting.
    ///      Intended for decommission, recovery after migration, or operator-controlled emergency only.
    function ownerEmergencyWithdrawAllUsdc(address to) external onlyOwner {
        require(to != address(0), "MegraFeeVault: ZERO");
        uint256 bal = usdc.balanceOf(address(this));
        require(bal > 0, "MegraFeeVault: NOTHING");
        require(usdc.transfer(to, bal), "MegraFeeVault: TRANSFER");
        emit EmergencyUsdcWithdrawn(to, bal);
    }

    function transferOwnership(address next) external onlyOwner {
        require(next != address(0), "MegraFeeVault: ZERO");
        owner = next;
    }
}
