// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IMegraLtPricing} from "./interfaces/IMegraLtPricing.sol";
import {IMegraPair} from "./interfaces/IMegraPair.sol";

interface IMegraFeeVaultLookup {
    function holderCurveByMeme(address meme) external view returns (address);
    function holderPairByMeme(address meme) external view returns (address);
}

interface IMegraBondingCurveLite {
    function graduated() external view returns (bool);
}

/// @dev Bonding curve spot: USDT (18 dec) per 1e18 meme.
interface IMegraBondingCurveSpot {
    function spotPriceUsdcPerToken() external view returns (uint256);
}

interface IMegraTradingRouterBuy {
    function buy(address curve, uint256 usdcIn, uint256 minMemeOut) external returns (uint256 memeOut);
    function buyGraduated(
        address pair,
        address meme,
        uint256 usdcIn,
        uint256 minMemeOut
    ) external returns (uint256 memeOut);
}

/// @title MegraMintRewards
/// @notice **Net buy** farming: cumulative USDT bought via router minus sells and transfer-outs.
///         Active slots = buySlots + timeBonus while farming:
///           buySlots  = floor(holdUsdt / threshold);
///           timeBonus = 1 after first holdDurationSec, then +buySlots each next period
///             (buySlots=2: t+60s→+1 time, t+120s→+2 more, t+180s→+2 more …).
///         Tier buy/sell (buySlots = sellSlots = floor(hold/threshold)):
///           onBuy:  holdUsdt += usdtAmount × N
///           onSell: auto-claim ready rewards, then holdUsdt -= bagSold% × hold × N
///                   (100% sell → hold = 0); usdtAmount path only when memeAmount = 0.
///                   Transfer-out uses the same bag% × N debit.
///         Tier up: keep existing slots + add BUY slots · tier down: keep slots · new post-sell period.
///         `holdQualifiedAt` set only on first qualify / farm lost (hold < threshold).
///         Each slot waits holdDurationSec from its createdAt before claim.
///         `needMoreUsdt*` fields are UI hints only (suggested extra net buy for next $ tier).
///         User must still hold meme balance > 0 to claim.
contract MegraMintRewards {
    /// @dev Gas cap per claimMint.
    uint256 internal constant MAX_CLAIMS_PER_TX = 200;
    /// @dev Bounce LT peg when `exchangeRate()` is zero (matches MegraTradingRouter).
    uint256 internal constant LT_RATE_FALLBACK = 1e18;

    struct PoolInfo {
        uint256 poolBalance;
        uint256 mintRateBps;        // 2 = 0.02% of pool per mint
        uint256 holdThresholdUsdt;  // 100e18 = $100 per slot
        uint256 holdDurationSec;    // 30 = 30 sec per slot
        uint256 totalMintedOut;
        bool active;
    }

    /// @dev One position = one $threshold net-buy slot; ready when `now - createdAt >= holdDurationSec`.
    struct Position {
        uint64 createdAt;
        bool claimed;
    }

    struct HoldInfo {
        uint256 holdUsdt;           // net buy USDT (18 dec): router buys − sells − transfer-out
        uint256 head;               // FIFO: first active index in positions[]
        Position[] positions;
        /// @dev Legacy / unused (value slots pushed on buy sync). Kept for storage layout.
        uint64 lastSlotAccruedAt;
    }

    IERC20 public immutable usdt;
    address public owner;
    address public router;
    address public feeVault;
    address public launchpadManager;

    mapping(address => PoolInfo) public pools;
    mapping(address => mapping(address => HoldInfo)) public holds;
    /// @dev First time hold crossed threshold (UI "farming since").
    mapping(address => mapping(address => uint64)) public holdQualifiedAt;
    /// @dev Buy slots at anchor (unchanged on tier up while keeping slots).
    mapping(address => mapping(address => uint256)) public anchorBuySlots;
    /// @dev Extra buy slots added on tier up (existing slots kept).
    mapping(address => mapping(address => uint256)) public tierUpExtraBuySlots;
    /// @dev Timestamp of tier up (time-bonus rate changes from here).
    mapping(address => mapping(address => uint64)) public tierRateChangeAt;
    /// @dev buySlots rate for time bonus after tier up.
    mapping(address => mapping(address => uint256)) public timeBonusBuySlots;
    /// @dev Tier down: second time-bonus rate change (keep slots, no wipe).
    mapping(address => mapping(address => uint64)) public tierRateChangeAt2;
    mapping(address => mapping(address => uint256)) public timeBonusBuySlots2;
    /// @dev Last successful claim timestamp.
    mapping(address => mapping(address => uint64)) public lastClaimAt;
    /// @dev Timeline slots [0..n) already claimed — uiHoldStatus skips these.
    mapping(address => mapping(address => uint256)) public slotsClaimedCount;
    mapping(address => uint256) public pendingRefillUsdt;

    uint256 public refillThresholdUsdt;
    address[] public allMemes;
    uint256 public defaultMintRateBps;
    uint256 public defaultHoldThresholdUsdt;
    uint256 public defaultHoldDurationSec;

    event PoolInitialized(address indexed meme, uint256 amount, uint256 mintRateBps, uint256 threshold, uint256 duration);
    event MintClaimed(address indexed meme, address indexed user, uint256 totalTokens, uint256 claimCount);
    event PoolRefilled(address indexed meme, uint256 usdtSpent, uint256 tokensAdded);
    event PoolToppedUp(address indexed meme, uint256 amount);
    event HoldSynced(address indexed meme, address indexed user, uint256 holdUsdt);
    event RefillReceived(address indexed meme, uint256 usdtAmount);
    event PositionCreated(address indexed meme, address indexed user, uint256 indexed positionId, uint256 holdUsdt);
    event PositionRemoved(address indexed meme, address indexed user, uint256 indexed positionId, uint256 elapsedSec, bool wiped);
    event PositionMinted(address indexed meme, address indexed user, uint256 indexed positionId, uint256 tokens);
    event LaunchSeeded(address indexed meme, uint256 amount);
    error Forbidden();
    error PoolNotActive();
    error NothingToClaim();
    error BelowThreshold();
    error ZeroAmount();
    error PoolExists();
    error CooldownNotElapsed(uint256 remainingSec);
    modifier onlyOwner() { if (msg.sender != owner) revert Forbidden(); _; }
    modifier onlyRouter() { if (msg.sender != router) revert Forbidden(); _; }
    modifier onlyLaunchpadManager() { if (msg.sender != launchpadManager) revert Forbidden(); _; }
    modifier onlyFeeVault() { if (msg.sender != feeVault) revert Forbidden(); _; }

    constructor(address usdt_, address router_) {
        usdt = IERC20(usdt_);
        router = router_;
        owner = msg.sender;
        refillThresholdUsdt = 100e18;
        defaultMintRateBps = 2;
        defaultHoldThresholdUsdt = 100e18;
        defaultHoldDurationSec = 1800;

        IERC20(usdt_).approve(router_, type(uint256).max);
    }

    // ══════════════════════════════════════════════════════
    //  Pool management (owner)
    // ══════════════════════════════════════════════════════

    function initPool(
        address meme,
        uint256 tokenAmount,
        uint256 mintRateBps_,
        uint256 holdThresholdUsdt_,
        uint256 holdDurationSec_
    ) external onlyOwner {
        if (pools[meme].active) revert PoolExists();

        IERC20(meme).transferFrom(msg.sender, address(this), tokenAmount);

        pools[meme] = PoolInfo({
            poolBalance: tokenAmount,
            mintRateBps: mintRateBps_,
            holdThresholdUsdt: holdThresholdUsdt_,
            holdDurationSec: holdDurationSec_,
            totalMintedOut: 0,
            active: true
        });

        allMemes.push(meme);
        emit PoolInitialized(meme, tokenAmount, mintRateBps_, holdThresholdUsdt_, holdDurationSec_);
    }

    function addToPool(address meme, uint256 amount) external onlyOwner {
        if (!pools[meme].active) revert PoolNotActive();
        IERC20(meme).transferFrom(msg.sender, address(this), amount);
        pools[meme].poolBalance += amount;
        emit PoolToppedUp(meme, amount);
    }

    function setMintRateBps(address meme, uint256 bps) external onlyOwner {
        pools[meme].mintRateBps = bps;
    }

    function setHoldThreshold(address meme, uint256 threshold) external onlyOwner {
        pools[meme].holdThresholdUsdt = threshold;
    }

    function setHoldDuration(address meme, uint256 duration) external onlyOwner {
        pools[meme].holdDurationSec = duration;
    }

    function setRefillThreshold(uint256 threshold) external onlyOwner {
        refillThresholdUsdt = threshold;
    }

    function setRouter(address router_) external onlyOwner {
        router = router_;
    }

    function setFeeVault(address feeVault_) external onlyOwner {
        feeVault = feeVault_;
    }

    function setLaunchpadManager(address manager_) external onlyOwner {
        launchpadManager = manager_;
    }

    function setDefaultPoolParams(
        uint256 mintRateBps_,
        uint256 holdThresholdUsdt_,
        uint256 holdDurationSec_
    ) external onlyOwner {
        defaultMintRateBps = mintRateBps_;
        defaultHoldThresholdUsdt = holdThresholdUsdt_;
        defaultHoldDurationSec = holdDurationSec_;
    }

    /// @notice Seed meme pool directly from launch flow (manager transfers token first).
    /// @dev Auto-creates pool using default params if not active yet.
    function seedPoolFromLaunch(address meme, uint256 amount) external onlyLaunchpadManager {
        if (amount == 0) revert ZeroAmount();
        PoolInfo storage p = pools[meme];
        if (!p.active) {
            pools[meme] = PoolInfo({
                poolBalance: amount,
                mintRateBps: defaultMintRateBps,
                holdThresholdUsdt: defaultHoldThresholdUsdt,
                holdDurationSec: defaultHoldDurationSec,
                totalMintedOut: 0,
                active: true
            });
            allMemes.push(meme);
            emit PoolInitialized(
                meme,
                amount,
                defaultMintRateBps,
                defaultHoldThresholdUsdt,
                defaultHoldDurationSec
            );
        } else {
            p.poolBalance += amount;
            emit PoolToppedUp(meme, amount);
        }
        emit LaunchSeeded(meme, amount);
    }

    /// @notice True when protocol fees can auto-refill (pre-grad curve or post-grad pair).
    function isRefillEligible(address meme) external view returns (bool) {
        return _isRefillEligible(meme);
    }

    function _isRefillEligible(address meme) internal view returns (bool) {
        if (!pools[meme].active || feeVault == address(0)) return false;
        address curve = _curveOf(meme);
        if (curve != address(0) && !IMegraBondingCurveLite(curve).graduated()) return true;
        return _pairOf(meme) != address(0);
    }

    function _curveOf(address meme) internal view returns (address) {
        return IMegraFeeVaultLookup(feeVault).holderCurveByMeme(meme);
    }

    function _pairOf(address meme) internal view returns (address) {
        return IMegraFeeVaultLookup(feeVault).holderPairByMeme(meme);
    }

    function _isMintTransferExempt(
        address meme,
        address from,
        address to
    ) internal view returns (bool) {
        if (from == address(0)) return true;
        if (from == router || to == router) return true;
        if (from == feeVault || to == feeVault) return true;
        if (from == launchpadManager || to == launchpadManager) return true;
        if (from == address(this) || to == address(this)) return true;

        address curve = _curveOf(meme);
        if (curve != address(0) && (from == curve || to == curve)) return true;
        address pair = _pairOf(meme);
        if (pair != address(0) && (from == pair || to == pair)) return true;
        return false;
    }

    // ══════════════════════════════════════════════════════
    //  Net buy tracking (Router + FeeVault transfer hook)
    // ══════════════════════════════════════════════════════

    /// @notice Router: add net USDT spent on buy (post-fee trade notional).
    /// @dev Credited hold = `usdtAmount × max(1, floor(oldHold/threshold))` — tier N doubles/triples… hold jump.
    function onBuy(address meme, address user, uint256 usdtAmount) external onlyRouter {
        if (!pools[meme].active || user == address(this) || usdtAmount == 0) return;
        _applyNetBuyDelta(holds[meme][user], meme, user, usdtAmount, true);
    }

    /// @notice Router: reduce net buy after sell (bag-proportional × tier).
    /// @dev Auto-claims ready slots first. Debit = `(memeSold / bagBefore) × holdUsdt × sellSlots`.
    ///      Router calls this after `transferFrom` — `bagBefore = memeAmount + balance still held`.
    ///      100% sell → bagBefore = memeAmount → hold resets to 0 (no USDT-notional dust).
    /// @param memeAmount Meme sold (18 dec).
    /// @param usdtAmount USDT net from router (fallback when `memeAmount` = 0 only).
    function onSell(
        address meme,
        address user,
        uint256 memeAmount,
        uint256 usdtAmount
    ) external onlyRouter {
        if (!pools[meme].active || user == address(this)) return;
        if (memeAmount == 0 && usdtAmount == 0) return;

        HoldInfo storage h = holds[meme][user];
        uint256 bagBefore = memeAmount + IERC20(meme).balanceOf(user);

        _autoClaimPendingOnSell(h, meme, user);

        if (memeAmount > 0 && bagBefore > 0) {
            _deductNetBuyProportional(h, meme, user, memeAmount, bagBefore);
        } else if (usdtAmount > 0) {
            _applyNetBuySellByUsdt(h, meme, user, usdtAmount);
        }
    }

    /// @notice FeeVault hook on meme transfer (before balances update).
    /// @dev Transfer-out reduces sender net buy proportionally; recipient gets no credit.
    function onMemeBalanceTransfer(
        address meme,
        address from,
        address to,
        uint256 amount
    ) external onlyFeeVault {
        if (!pools[meme].active || amount == 0) return;

        if (from != address(0) && !_isMintTransferExempt(meme, from, to)) {
            uint256 balBefore = IERC20(meme).balanceOf(from);
            _deductNetBuyProportional(holds[meme][from], meme, from, amount, balBefore);
        }
    }

    /// @notice Stored net buy USDT for user (router volume − sells − transfer-outs).
    function quotedHoldUsdt(address meme, address user) external view returns (uint256) {
        return holds[meme][user].holdUsdt;
    }

    /// @notice Alias for FE — same as `quotedHoldUsdt`.
    function quotedNetBuyUsdt(address meme, address user) external view returns (uint256) {
        return holds[meme][user].holdUsdt;
    }

    /// @notice Tier slots from hold (`buySlots` / `sellSlots` — same value).
    function quotedSellSlots(address meme, address user) external view returns (uint256) {
        return _buySlotCount(
            holds[meme][user].holdUsdt,
            pools[meme].holdThresholdUsdt
        );
    }

    /// @notice Spot USDT (18 dec) per 1 whole meme token (1e18 wei).
    function usdtPerMemeToken(address meme) external view returns (uint256) {
        return _usdtPerMemeToken(meme);
    }

    // ══════════════════════════════════════════════════════
    //  Claim mint (user)
    // ══════════════════════════════════════════════════════

    /// @notice Materialize time/buy slots on-chain (anyone; free view accuracy before claim).
    function syncHold(address meme, address user) external {
        if (!pools[meme].active) return;
        HoldInfo storage h = holds[meme][user];
        uint256 threshold = pools[meme].holdThresholdUsdt;
        uint256 hold = h.holdUsdt;
        _syncPositionsToHold(h, meme, user, threshold, hold, hold);
    }

    /// @notice Claim every ready position in one tx (compound mintRateBps per position).
    /// @dev Syncs timeline slots into storage first — claim count matches uiHoldStatus.readySlotCount.
    function claimMint(address meme) external {
        if (!pools[meme].active) revert PoolNotActive();

        HoldInfo storage h = holds[meme][msg.sender];
        PoolInfo storage p = pools[meme];
        uint256 threshold = p.holdThresholdUsdt;

        if (IERC20(meme).balanceOf(msg.sender) == 0) revert BelowThreshold();
        if (h.holdUsdt < threshold) revert BelowThreshold();

        uint256 hold = h.holdUsdt;
        _syncPositionsToHold(h, meme, msg.sender, threshold, hold, hold);
        _trimPositionsToTarget(h, meme, msg.sender, threshold, hold);

        (uint256 totalTokens, uint256 claimedCount) = _claimReadyPositions(
            h,
            meme,
            msg.sender,
            p
        );

        if (claimedCount == 0) {
            (, , uint256 shortestRem) = _slotMetrics(
                meme,
                msg.sender,
                h,
                p.holdDurationSec,
                h.holdUsdt,
                threshold
            );
            revert CooldownNotElapsed(shortestRem);
        }

        IERC20(meme).transfer(msg.sender, totalTokens);
        emit MintClaimed(meme, msg.sender, totalTokens, claimedCount);
    }

    // ══════════════════════════════════════════════════════
    //  Auto-refill from protocol fees
    // ══════════════════════════════════════════════════════

    /// @notice Manual / keeper USDT top-up; auto-swaps every refillThresholdUsdt chunk.
    function receiveRefillUsdt(address meme, uint256 amount) external {
        if (!pools[meme].active) revert PoolNotActive();
        usdt.transferFrom(msg.sender, address(this), amount);
        pendingRefillUsdt[meme] += amount;
        emit RefillReceived(meme, amount);
        _refillPendingChunks(meme);
    }

    /// @notice Swap pending manual USDT in $100 (threshold) chunks into the pool.
    function refillPool(address meme) external {
        if (!pools[meme].active) revert PoolNotActive();
        if (pendingRefillUsdt[meme] == 0) revert ZeroAmount();
        _refillPendingChunks(meme);
    }

    /// @notice Called by FeeVault after it transfers USDT — swaps into active meme pool.
    function processRefill(address meme, uint256 usdtAmount) external {
        if (msg.sender != feeVault) revert Forbidden();
        if (!_isRefillEligible(meme)) revert PoolNotActive();
        if (usdtAmount == 0) revert ZeroAmount();
        _acquireMemeForPool(meme, usdtAmount);
    }

    // ══════════════════════════════════════════════════════
    //  View helpers
    // ══════════════════════════════════════════════════════

    /// @notice Summary for UI header.
    function holdSummary(address meme, address user) external view returns (
        uint256 holdUsdt_,
        uint256 remainderUsdt,
        uint256 activePositions,
        uint256 readyToClaim,
        uint256 holdDurationSec
    ) {
        HoldInfo storage h = holds[meme][user];
        PoolInfo storage p = pools[meme];
        uint256 threshold = p.holdThresholdUsdt;

        holdUsdt_ = h.holdUsdt;
        holdDurationSec = p.holdDurationSec;

        if (!_isFarming(meme, user, holdUsdt_, threshold, p.active)) {
            return (holdUsdt_, 0, 0, 0, holdDurationSec);
        }

        remainderUsdt = holdUsdt_ % threshold;
        (activePositions, readyToClaim, ) = _slotMetrics(meme, user, h, p.holdDurationSec, holdUsdt_, threshold);
    }

    /// @notice How many mints user can claim right now + preview amount.
    /// @dev If none ready, `mintAmountPreview` = compound preview for all active slots (UI countdown).
    function pendingMints(address meme, address user) external view returns (
        uint256 canClaim,
        uint256 mintAmountPreview,
        uint256 shortestRemainingSec,
        uint256 activePositions,
        uint256 holdUsdt_
    ) {
        HoldInfo storage h = holds[meme][user];
        PoolInfo storage p = pools[meme];

        holdUsdt_ = h.holdUsdt;
        uint256 threshold = p.holdThresholdUsdt;
        if (!_isFarming(meme, user, holdUsdt_, threshold, p.active)) {
            return (0, 0, 0, 0, holdUsdt_);
        }

        (activePositions, canClaim, shortestRemainingSec) = _slotMetrics(
            meme, user, h, p.holdDurationSec, holdUsdt_, threshold
        );
        if (canClaim > 0) {
            mintAmountPreview = _simulateMintTotal(p, canClaim);
        } else if (activePositions > 0) {
            mintAmountPreview = _simulateMintTotal(p, activePositions);
        }
    }

    /// @notice Single call for PendingMintStatusCard — FE reads scalars only.
    function uiHoldStatus(address meme, address user) external view returns (
        bool farmingActive,
        uint256 holdUsdt_,
        uint256 thresholdUsdt_,
        uint256 remainderUsdt_,
        uint256 holdDurationSec_,
        uint256 activeSlotCount,
        uint256 readySlotCount,
        uint256 waitingSlotCount,
        uint256 mintAmountReady,
        uint256 mintAmountAllActive,
        uint256 shortestRemainingSec_,
        uint256 needMoreUsdtForNextSlot,
        uint256 needMoreUsdtToFarm,
        uint256 nextSlotNumber
    ) {
        HoldInfo storage h = holds[meme][user];
        PoolInfo storage p = pools[meme];
        uint256 threshold = p.holdThresholdUsdt;

        holdUsdt_ = h.holdUsdt;
        thresholdUsdt_ = threshold;
        holdDurationSec_ = p.holdDurationSec;

        if (!p.active || threshold == 0) {
            return (
                false, holdUsdt_, threshold, 0, holdDurationSec_,
                0, 0, 0, 0, 0, type(uint256).max, 0, threshold, 1
            );
        }

        /// @dev UI hint only — suggested net USDT buy to reach the next +buySlots tier (tier-scaled credit).
        ///      e.g. threshold=$1: hold $2.18 → ~$0.91 net (×2 credit → hold ≥$4).
        needMoreUsdtToFarm = _needMoreUsdtToReachNextSlot(holdUsdt_, threshold);

        if (!_isFarming(meme, user, holdUsdt_, threshold, p.active)) {
            needMoreUsdtForNextSlot = 0;
            nextSlotNumber = 1;
            return (
                false, holdUsdt_, threshold, 0, holdDurationSec_,
                0, 0, 0, 0, 0, type(uint256).max, needMoreUsdtForNextSlot, needMoreUsdtToFarm, 1
            );
        }

        farmingActive = true;
        needMoreUsdtForNextSlot = needMoreUsdtToFarm;
        remainderUsdt_ = holdUsdt_ % threshold;
        uint256 shortestRem;
        uint256 totalSlotCount;
        (totalSlotCount, readySlotCount, shortestRem) = _slotMetrics(
            meme, user, h, p.holdDurationSec, holdUsdt_, threshold
        );
        activeSlotCount = readySlotCount;
        waitingSlotCount = totalSlotCount > readySlotCount
            ? totalSlotCount - readySlotCount
            : 0;
        nextSlotNumber = _slotTimelineCount(
            meme,
            user,
            holdUsdt_,
            threshold,
            p.holdDurationSec,
            p.active
        ) + 1;
        shortestRemainingSec_ = shortestRem;

        if (readySlotCount > 0) {
            mintAmountReady = _simulateMintTotal(p, readySlotCount);
        }
        if (totalSlotCount > 0) {
            mintAmountAllActive = _simulateMintTotal(p, totalSlotCount);
        }
    }

    /// @notice Paginated slot list for UI — full timeline (virtual + materialized), same order as uiHoldStatus.
    /// @param offset Timeline slot index (0 = oldest).
    function getUserPositions(
        address meme,
        address user,
        uint256 offset,
        uint256 limit
    ) external view returns (
        uint256[] memory positionIds,
        uint64[] memory createdAt,
        uint256[] memory elapsedSec,
        uint256[] memory remainingSec,
        bool[] memory canClaim,
        bool[] memory claimed
    ) {
        HoldInfo storage h = holds[meme][user];
        PoolInfo storage p = pools[meme];
        uint256 duration = p.holdDurationSec;
        uint256 threshold = p.holdThresholdUsdt;
        uint256 claimedThrough = slotsClaimedCount[meme][user];
        uint256 totalEntitled = _slotTimelineCount(
            meme,
            user,
            h.holdUsdt,
            threshold,
            duration,
            p.active
        );

        if (claimedThrough >= totalEntitled || limit == 0 || totalEntitled == 0 || duration == 0) {
            return (positionIds, createdAt, elapsedSec, remainingSec, canClaim, claimed);
        }

        uint256 total = totalEntitled - claimedThrough;

        if (offset >= total) {
            return (positionIds, createdAt, elapsedSec, remainingSec, canClaim, claimed);
        }

        uint256 end = offset + limit;
        if (end > total) end = total;
        uint256 n = end - offset;

        positionIds = new uint256[](n);
        createdAt = new uint64[](n);
        elapsedSec = new uint256[](n);
        remainingSec = new uint256[](n);
        canClaim = new bool[](n);
        claimed = new bool[](n);

        for (uint256 outIdx = 0; outIdx < n; outIdx++) {
            (
                positionIds[outIdx],
                createdAt[outIdx],
                elapsedSec[outIdx],
                remainingSec[outIdx],
                canClaim[outIdx],
                claimed[outIdx]
            ) = _timelineSlotViewAt(h, meme, user, duration, claimedThrough + offset + outIdx);
        }
    }

    /// @notice Single slot by timeline index (0 = oldest) — always returns createdAt when entitled.
    function getUserSlot(
        address meme,
        address user,
        uint256 slot
    ) external view returns (
        uint256[] memory positionIds,
        uint64[] memory createdAt,
        uint256[] memory elapsedSec,
        uint256[] memory remainingSec,
        bool[] memory canClaim,
        bool[] memory claimed
    ) {
        HoldInfo storage h = holds[meme][user];
        PoolInfo storage p = pools[meme];
        uint256 duration = p.holdDurationSec;
        uint256 threshold = p.holdThresholdUsdt;
        uint256 claimedThrough = slotsClaimedCount[meme][user];
        uint256 totalEntitled = _slotTimelineCount(
            meme,
            user,
            h.holdUsdt,
            threshold,
            duration,
            p.active
        );

        if (claimedThrough >= totalEntitled || duration == 0) {
            return (positionIds, createdAt, elapsedSec, remainingSec, canClaim, claimed);
        }

        uint256 total = totalEntitled - claimedThrough;

        if (slot >= total) {
            return (positionIds, createdAt, elapsedSec, remainingSec, canClaim, claimed);
        }

        positionIds = new uint256[](1);
        createdAt = new uint64[](1);
        elapsedSec = new uint256[](1);
        remainingSec = new uint256[](1);
        canClaim = new bool[](1);
        claimed = new bool[](1);

        (
            positionIds[0],
            createdAt[0],
            elapsedSec[0],
            remainingSec[0],
            canClaim[0],
            claimed[0]
        ) = _timelineSlotViewAt(h, meme, user, duration, claimedThrough + slot);
    }

    function poolInfo(address meme) external view returns (
        uint256 poolBalance,
        uint256 totalMintedOut,
        uint256 mintRateBps,
        uint256 holdThresholdUsdt,
        uint256 holdDurationSec,
        uint256 pendingRefill,
        uint256 nextMintAmount
    ) {
        PoolInfo storage p = pools[meme];
        poolBalance = p.poolBalance;
        totalMintedOut = p.totalMintedOut;
        mintRateBps = p.mintRateBps;
        holdThresholdUsdt = p.holdThresholdUsdt;
        holdDurationSec = p.holdDurationSec;
        pendingRefill = pendingRefillUsdt[meme];
        nextMintAmount = (p.poolBalance * p.mintRateBps) / 10_000;
    }

    function allMemesLength() external view returns (uint256) {
        return allMemes.length;
    }

    // ══════════════════════════════════════════════════════
    //  Internal
    // ══════════════════════════════════════════════════════

    /// @dev UI hint: USDT net buy to spend for the next tier-scaled slot jump (+buySlots milestones).
    ///      Below threshold: `threshold - hold`. At tier N: `ceil((2N×threshold - hold) / N)` in router USDT.
    function _needMoreUsdtToReachNextSlot(
        uint256 holdUsdt,
        uint256 threshold
    ) internal pure returns (uint256) {
        if (threshold == 0) return 0;
        if (holdUsdt < threshold) {
            return threshold - holdUsdt;
        }
        uint256 buySlots = holdUsdt / threshold;
        uint256 nextTarget = (buySlots + buySlots) * threshold;
        if (nextTarget <= holdUsdt) return 0;
        uint256 gap = nextTarget - holdUsdt;
        return (gap + buySlots - 1) / buySlots;
    }

    /// @dev Tier multiplier for buy credit / sell debit: 1 below first slot, else buySlots (= sellSlots).
    function _tierSlotMultiplier(
        uint256 holdUsdt,
        uint256 threshold
    ) internal pure returns (uint256) {
        uint256 slots = _buySlotCount(holdUsdt, threshold);
        return slots == 0 ? 1 : slots;
    }

    /// @dev Pre-grad: curve spot. Post-grad: (reserveLt / reserveMeme) × LT exchangeRate (18-dec USDT/meme).
    function _usdtPerMemeToken(address meme) internal view returns (uint256) {
        address curve = _curveOf(meme);
        if (curve != address(0) && !IMegraBondingCurveLite(curve).graduated()) {
            return IMegraBondingCurveSpot(curve).spotPriceUsdcPerToken();
        }

        address pair = _pairOf(meme);
        if (pair != address(0)) {
            return _pairSpotUsdtPerMeme(pair, meme);
        }

        return 0;
    }

    /// @dev Mirrors `computeGraduatedMarketCapUsd` / `altAmmSpotPriceUsd` (pair meme/LT reserves only).
    function _pairSpotUsdtPerMeme(address pair, address meme) internal view returns (uint256) {
        address t0 = IMegraPair(pair).token0();
        address t1 = IMegraPair(pair).token1();
        bool memeIs0 = meme == t0;
        if (!memeIs0 && meme != t1) return 0;

        address lt = memeIs0 ? t1 : t0;
        (uint112 r0, uint112 r1, ) = IMegraPair(pair).getReserves();
        uint256 reserveMeme = memeIs0 ? uint256(r0) : uint256(r1);
        uint256 reserveLt = memeIs0 ? uint256(r1) : uint256(r0);
        if (reserveMeme == 0 || reserveLt == 0) return 0;

        uint256 ltPrice = IMegraLtPricing(lt).exchangeRate();
        if (ltPrice == 0) ltPrice = LT_RATE_FALLBACK;

        return (reserveLt * ltPrice) / reserveMeme;
    }

    /// @dev holdUsdt = memeBalance × usdtPerMeme / 1e18 (linear mark-to-market).
    function _quoteMemeToUsdt(address meme, uint256 memeAmount) internal view returns (uint256) {
        if (memeAmount == 0) return 0;
        uint256 price = _usdtPerMemeToken(meme);
        if (price == 0) return 0;
        return (memeAmount * price) / 1e18;
    }

    function _applyNetBuyDelta(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 usdtAmount,
        bool isAdd
    ) internal {
        uint256 threshold = pools[meme].holdThresholdUsdt;
        uint256 oldBuy = h.holdUsdt;
        uint256 newBuy;
        if (isAdd) {
            uint256 mult = _tierSlotMultiplier(oldBuy, threshold);
            newBuy = oldBuy + usdtAmount * mult;
        } else {
            newBuy = usdtAmount >= oldBuy ? 0 : oldBuy - usdtAmount;
        }
        h.holdUsdt = newBuy;
        _syncPositionsToHold(h, meme, user, threshold, oldBuy, newBuy);
        emit HoldSynced(meme, user, newBuy);
    }

    /// @dev Router sell with USDT notional — mirror `onBuy`: `hold -= usdtAmount × sellSlots`.
    function _applyNetBuySellByUsdt(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 usdtAmount
    ) internal {
        uint256 threshold = pools[meme].holdThresholdUsdt;
        uint256 oldBuy = h.holdUsdt;
        if (oldBuy == 0 || usdtAmount == 0) return;

        uint256 mult = _tierSlotMultiplier(oldBuy, threshold);
        uint256 deduct = usdtAmount * mult;
        if (deduct > oldBuy) deduct = oldBuy;
        uint256 newBuy = oldBuy - deduct;
        h.holdUsdt = newBuy;
        _syncPositionsToHold(h, meme, user, threshold, oldBuy, newBuy);
        _trimPositionsToTarget(h, meme, user, threshold, newBuy);
        emit HoldSynced(meme, user, newBuy);
    }

    /// @dev Transfer-out / sell w/o USDT: proportional bag × sellSlots tier debit.
    function _deductNetBuyProportional(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 amount,
        uint256 balBefore
    ) internal {
        if (balBefore == 0 || amount == 0) return;

        uint256 threshold = pools[meme].holdThresholdUsdt;
        uint256 oldBuy = h.holdUsdt;
        if (oldBuy == 0) return;

        uint256 mult = _tierSlotMultiplier(oldBuy, threshold);
        uint256 baseDeduct = (oldBuy * amount) / balBefore;
        uint256 deduct = baseDeduct * mult;
        if (deduct > oldBuy) deduct = oldBuy;
        uint256 newBuy = oldBuy - deduct;
        h.holdUsdt = newBuy;
        _syncPositionsToHold(h, meme, user, threshold, oldBuy, newBuy);
        _trimPositionsToTarget(h, meme, user, threshold, newBuy);
        emit HoldSynced(meme, user, newBuy);
    }

    /// @dev Router sell hook: pay ready slots at pre-sell hold, before hold debit + slot reset.
    function _autoClaimPendingOnSell(
        HoldInfo storage h,
        address meme,
        address user
    ) internal {
        PoolInfo storage p = pools[meme];
        uint256 threshold = p.holdThresholdUsdt;
        if (threshold == 0 || h.holdUsdt == 0) return;

        uint256 hold = h.holdUsdt;
        _syncPositionsToHold(h, meme, user, threshold, hold, hold, true);
        _trimPositionsToTarget(h, meme, user, threshold, hold, true);

        (uint256 totalTokens, uint256 claimedCount) = _claimReadyPositions(
            h,
            meme,
            user,
            p
        );
        if (claimedCount == 0) return;

        IERC20(meme).transfer(user, totalTokens);
        emit MintClaimed(meme, user, totalTokens, claimedCount);
    }

    /// @dev Mint every materialized position past cooldown; updates slotsClaimedCount.
    function _claimReadyPositions(
        HoldInfo storage h,
        address meme,
        address user,
        PoolInfo storage p
    ) internal returns (uint256 totalTokens, uint256 claimedCount) {
        uint256 duration = p.holdDurationSec;
        for (
            uint256 i = h.head;
            i < h.positions.length && claimedCount < MAX_CLAIMS_PER_TX;
            i++
        ) {
            Position storage pos = h.positions[i];
            if (pos.claimed) continue;
            if (block.timestamp - pos.createdAt < duration) continue;

            uint256 amt = _mintOne(p);
            if (amt == 0) break;

            pos.claimed = true;
            totalTokens += amt;
            claimedCount++;
            emit PositionMinted(meme, user, i, amt);
        }

        if (claimedCount == 0) return (0, 0);

        lastClaimAt[meme][user] = uint64(block.timestamp);
        slotsClaimedCount[meme][user] += claimedCount;
        _compactPositions(h);
    }

    function _refillPendingChunks(address meme) internal {
        uint256 threshold = refillThresholdUsdt;
        if (threshold == 0) return;

        while (pendingRefillUsdt[meme] >= threshold) {
            pendingRefillUsdt[meme] -= threshold;
            _acquireMemeForPool(meme, threshold);
        }
    }

    /// @dev Pre-grad: Router.buy(curve). Post-grad: Router.buyGraduated(pair). Curve/pair from FeeVault (set at launch/graduate).
    function _acquireMemeForPool(address meme, uint256 usdtAmount) internal {
        address curve = _curveOf(meme);
        if (curve != address(0) && !IMegraBondingCurveLite(curve).graduated()) {
            _buyOnCurve(meme, curve, usdtAmount);
            return;
        }
        _buyOnPair(meme, usdtAmount);
    }

    function _buyOnCurve(address meme, address curve, uint256 usdtAmount) internal {
        uint256 balBefore = IERC20(meme).balanceOf(address(this));
        IMegraTradingRouterBuy(router).buy(curve, usdtAmount, 0);
        uint256 tokensReceived = IERC20(meme).balanceOf(address(this)) - balBefore;
        if (tokensReceived == 0) revert ZeroAmount();
        pools[meme].poolBalance += tokensReceived;
        emit PoolRefilled(meme, usdtAmount, tokensReceived);
    }

    function _buyOnPair(address meme, uint256 usdtAmount) internal {
        if (!pools[meme].active) revert PoolNotActive();
        address pair = _pairOf(meme);
        require(pair != address(0), "MR: NO_PAIR");

        uint256 balBefore = IERC20(meme).balanceOf(address(this));
        IMegraTradingRouterBuy(router).buyGraduated(pair, meme, usdtAmount, 0);
        uint256 tokensReceived = IERC20(meme).balanceOf(address(this)) - balBefore;
        if (tokensReceived == 0) revert ZeroAmount();

        pools[meme].poolBalance += tokensReceived;
        emit PoolRefilled(meme, usdtAmount, tokensReceived);
    }

    function _isFarming(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        bool poolActive
    ) internal view returns (bool) {
        return _isFarming(meme, user, holdUsdt_, threshold, poolActive, false);
    }

    /// @param ignoreMemeBalance Router calls `onSell` after meme transfer — pre-claim sync must not require bag > 0.
    function _isFarming(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        bool poolActive,
        bool ignoreMemeBalance
    ) internal view returns (bool) {
        return poolActive &&
            threshold > 0 &&
            holdUsdt_ >= threshold &&
            (ignoreMemeBalance || IERC20(meme).balanceOf(user) > 0);
    }

    function _buySlotCount(uint256 holdUsdt_, uint256 threshold) internal pure returns (uint256) {
        if (threshold == 0) return 0;
        return holdUsdt_ / threshold;
    }

    /// @dev First period after anchor: +1 time slot; each later period: +buySlots time slots.
    function _timeBonusSlots(
        uint64 qualifiedAt,
        uint256 duration,
        uint256 buySlots
    ) internal view returns (uint256) {
        if (qualifiedAt == 0 || duration == 0 || buySlots == 0) return 0;
        uint256 elapsed = block.timestamp - qualifiedAt;
        if (elapsed < duration) return 0;
        uint256 afterFirst = (elapsed - duration) / duration;
        return 1 + afterFirst * buySlots;
    }

    /// @dev slots = anchorBuy + tierUpExtra + splitTimeBonus
    function _targetSlotCount(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        uint256 duration,
        bool poolActive
    ) internal view returns (uint256) {
        return _slotTimelineCount(meme, user, holdUsdt_, threshold, duration, poolActive, false);
    }

    function _slotTimelineCount(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        uint256 duration,
        bool poolActive
    ) internal view returns (uint256) {
        return _slotTimelineCount(
            meme, user, holdUsdt_, threshold, duration, poolActive, false
        );
    }

    function _slotTimelineCount(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        uint256 duration,
        bool poolActive,
        bool ignoreMemeBalance
    ) internal view returns (uint256) {
        if (
            !_isFarming(meme, user, holdUsdt_, threshold, poolActive, ignoreMemeBalance) ||
            duration == 0
        ) {
            return 0;
        }
        uint64 qa = holdQualifiedAt[meme][user];
        if (qa == 0) {
            return _buySlotCount(holdUsdt_, threshold);
        }
        uint256 ab = anchorBuySlots[meme][user];
        if (ab == 0) {
            ab = _buySlotCount(holdUsdt_, threshold);
        }
        uint256 te = tierUpExtraBuySlots[meme][user];
        uint256 rateAfter = timeBonusBuySlots[meme][user];
        if (rateAfter == 0) {
            rateAfter = ab;
        }
        uint64 tc2 = tierRateChangeAt2[meme][user];
        uint256 rateAfter2 = timeBonusBuySlots2[meme][user];
        return ab + te + _splitTimeBonusCount(
            qa,
            tierRateChangeAt[meme][user],
            ab,
            rateAfter,
            tc2,
            rateAfter2,
            duration
        );
    }

    function _periodTimeRate(
        uint64 spawnAt,
        uint64 tierChangeAt,
        uint256 rateBefore,
        uint256 rateAfter,
        uint64 tierChangeAt2,
        uint256 rateAfter2
    ) internal pure returns (uint256) {
        if (tierChangeAt2 != 0 && spawnAt >= tierChangeAt2) {
            return rateAfter2;
        }
        if (tierChangeAt != 0 && spawnAt >= tierChangeAt) {
            return rateAfter;
        }
        return rateBefore;
    }

    /// @dev Period 1: +1; period k≥2 at anchor+k×duration: +rate (changes after tier up).
    ///      After tier down (tc2): global grid stops · new period from tc2 (+2 slots in first minute).
    function _splitTimeBonusCount(
        uint64 qualifiedAt,
        uint64 tierChangeAt,
        uint256 rateBefore,
        uint256 rateAfter,
        uint64 tierChangeAt2,
        uint256 rateAfter2,
        uint256 duration
    ) internal view returns (uint256) {
        rateAfter2;
        if (qualifiedAt == 0 || duration == 0) {
            return 0;
        }
        if (block.timestamp < qualifiedAt + duration) {
            return 0;
        }
        uint256 total = 1;
        for (uint256 p = 2; ; p++) {
            uint64 spawnAt = qualifiedAt + uint64(p * duration);
            if (spawnAt > block.timestamp) {
                break;
            }
            if (tierChangeAt2 != 0 && spawnAt > tierChangeAt2) {
                break;
            }
            total += _periodTimeRate(
                spawnAt,
                tierChangeAt,
                rateBefore,
                rateAfter,
                0,
                0
            );
        }
        if (tierChangeAt2 != 0 && block.timestamp >= tierChangeAt2 + duration) {
            total += 1 + (block.timestamp - tierChangeAt2) / duration;
        }
        return total;
    }

    /// @dev Post tier down: slot j spawns at tc2+j×duration (j=0 matures after first minute).
    function _postTierDownTimeSlotCount(uint64 tierChangeAt2, uint256 duration) internal view returns (uint256) {
        if (tierChangeAt2 == 0 || duration == 0) {
            return 0;
        }
        if (block.timestamp < tierChangeAt2 + duration) {
            return 0;
        }
        return 1 + (block.timestamp - tierChangeAt2) / duration;
    }

    function _postTierDownTimeCreatedAt(uint64 tierChangeAt2, uint256 duration, uint256 postIdx) internal pure returns (uint64) {
        return tierChangeAt2 + uint64(postIdx * duration);
    }

    /// @dev Chronological slot #n: anchor BUY → TIME periods → tier BUY @ tierRateChangeAt.
    function _createdAtForSlotIndex(
        address meme,
        address user,
        uint256 slotIdx,
        uint256 duration
    ) internal view returns (uint64) {
        uint64 qa = holdQualifiedAt[meme][user];
        uint256 ab = anchorBuySlots[meme][user];
        if (ab == 0) {
            ab = 1;
        }
        uint256 te = tierUpExtraBuySlots[meme][user];
        uint64 tc = tierRateChangeAt[meme][user];
        uint64 tc2 = tierRateChangeAt2[meme][user];
        uint256 rateAfter = timeBonusBuySlots[meme][user];
        uint256 rateAfter2 = timeBonusBuySlots2[meme][user];
        rateAfter2;
        if (rateAfter == 0) {
            rateAfter = ab;
        }

        if (slotIdx < ab) {
            return qa;
        }
        uint256 idx = ab;

        bool tierEmitted = te == 0;

        for (uint256 p = 1; ; p++) {
            uint64 spawnAt = qa + uint64(p * duration);
            if (tc2 != 0 && spawnAt > tc2) {
                break;
            }
            if (spawnAt > block.timestamp && tierEmitted) {
                break;
            }

            if (!tierEmitted && tc > 0 && tc <= spawnAt) {
                if (slotIdx < idx + te) {
                    return tc;
                }
                idx += te;
                tierEmitted = true;
            }

            if (spawnAt > block.timestamp) {
                break;
            }

            uint256 count = p == 1
                ? 1
                : _periodTimeRate(spawnAt, tc, ab, rateAfter, 0, 0);
            if (slotIdx < idx + count) {
                return spawnAt;
            }
            idx += count;
        }

        if (!tierEmitted && tc > 0 && (tc2 == 0 || tc <= tc2)) {
            if (slotIdx < idx + te) {
                return tc;
            }
            idx += te;
        }

        if (tc2 != 0) {
            uint256 postCount = _postTierDownTimeSlotCount(tc2, duration);
            if (postCount > 0 && slotIdx < idx + postCount) {
                return _postTierDownTimeCreatedAt(tc2, duration, slotIdx - idx);
            }
        }
        return qa;
    }

    function _clearSlotMeta(address meme, address user) internal {
        anchorBuySlots[meme][user] = 0;
        tierUpExtraBuySlots[meme][user] = 0;
        tierRateChangeAt[meme][user] = 0;
        timeBonusBuySlots[meme][user] = 0;
        tierRateChangeAt2[meme][user] = 0;
        timeBonusBuySlots2[meme][user] = 0;
        slotsClaimedCount[meme][user] = 0;
    }

    function _initSlotMeta(address meme, address user, uint256 buySlots) internal {
        anchorBuySlots[meme][user] = buySlots;
        tierUpExtraBuySlots[meme][user] = 0;
        tierRateChangeAt[meme][user] = 0;
        timeBonusBuySlots[meme][user] = buySlots;
        tierRateChangeAt2[meme][user] = 0;
        timeBonusBuySlots2[meme][user] = 0;
    }

    /// @dev Slot timeline after anchor reset:
    /// - first `buySlots` slots share createdAt = anchor;
    /// - period 1 (+duration): 1 time slot; period k≥2: `buySlots` time slots at anchor + k×duration.
    function _resolveCreatedAtForSlot(
        uint64 qualifiedAt,
        uint256 duration,
        uint256 slotIndex,
        uint256 buySlots,
        uint64
    ) internal pure returns (uint64) {
        if (slotIndex < buySlots) return qualifiedAt;
        uint256 timeOrder = slotIndex - buySlots;
        uint256 period = 1;
        if (timeOrder > 0) {
            period = 2 + (timeOrder - 1) / buySlots;
        }
        return qualifiedAt + uint64(period * duration);
    }

    function _slotView(
        address meme,
        address user,
        HoldInfo storage h,
        uint256 duration,
        uint256 holdUsdt_,
        uint256 threshold,
        uint256 slotIndex
    ) internal view returns (
        uint256 positionId,
        uint64 createdAt_,
        uint256 elapsedSec,
        uint256 remainingSec,
        bool canClaim,
        bool claimed
    ) {
        uint64 qualifiedAt = holdQualifiedAt[meme][user];
        uint256 buySlots = holdUsdt_ / threshold;
        createdAt_ = _resolveCreatedAtForSlot(
            qualifiedAt,
            duration,
            slotIndex,
            buySlots,
            uint64(block.timestamp)
        );

        uint256 storageIdx = h.head + slotIndex;
        if (storageIdx < h.positions.length) {
            Position storage pos = h.positions[storageIdx];
            if (!pos.claimed) {
                positionId = storageIdx;
                createdAt_ = pos.createdAt;
                claimed = false;
            } else {
                claimed = true;
                positionId = storageIdx;
            }
        } else {
            positionId = type(uint256).max;
            claimed = false;
        }

        elapsedSec = block.timestamp - createdAt_;
        if (claimed) {
            remainingSec = 0;
            canClaim = false;
        } else if (elapsedSec >= duration) {
            remainingSec = 0;
            canClaim = true;
        } else {
            remainingSec = duration - elapsedSec;
            canClaim = false;
        }
    }

    /// @dev Claim path: drop excess materialized slots only (never push new ones mid-claim).
    function _trimPositionsToTarget(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 threshold,
        uint256 holdUsdt_
    ) internal {
        _trimPositionsToTarget(h, meme, user, threshold, holdUsdt_, false);
    }

    function _trimPositionsToTarget(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 threshold,
        uint256 holdUsdt_,
        bool ignoreMemeBalance
    ) internal {
        if (threshold == 0) return;
        uint256 duration = pools[meme].holdDurationSec;
        uint256 target = _slotTimelineCount(
            meme, user, holdUsdt_, threshold, duration, true, ignoreMemeBalance
        );
        uint256 active = _countUnclaimedPositions(h);
        if (active > target) {
            _fifoRemove(h, meme, user, active - target);
            _compactPositions(h);
        }
    }

    /// @dev Materialize slots up to buySlots + timeBonus (onBuy / syncHold / sell-sync).
    function _syncPositionsToHold(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 threshold,
        uint256 oldHold,
        uint256 newHold
    ) internal {
        _syncPositionsToHold(h, meme, user, threshold, oldHold, newHold, false);
    }

    function _syncPositionsToHold(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 threshold,
        uint256 oldHold,
        uint256 newHold,
        bool ignoreMemeBalance
    ) internal {
        if (threshold == 0) return;

        if (newHold < threshold) {
            if (oldHold >= threshold) {
                holdQualifiedAt[meme][user] = 0;
                lastClaimAt[meme][user] = 0;
            }
            _clearSlotMeta(meme, user);
            _wipeAllPositions(h, meme, user);
            return;
        }

        uint256 oldBuySlots = _buySlotCount(oldHold, threshold);
        uint256 newBuySlots = _buySlotCount(newHold, threshold);

        if (oldHold < threshold) {
            holdQualifiedAt[meme][user] = uint64(block.timestamp);
            _wipeAllPositions(h, meme, user);
            _initSlotMeta(meme, user, newBuySlots);
        } else if (newBuySlots > oldBuySlots) {
            uint256 delta = newBuySlots - oldBuySlots;
            uint256 storedBefore = _countUnclaimedPositions(h);
            uint256 extraBuy = storedBefore > oldBuySlots ? newBuySlots : delta;
            uint64 nowTs = uint64(block.timestamp);
            tierUpExtraBuySlots[meme][user] += extraBuy;
            if (tierRateChangeAt2[meme][user] != 0) {
                timeBonusBuySlots2[meme][user] = newBuySlots;
            } else {
                tierRateChangeAt[meme][user] = nowTs;
                timeBonusBuySlots[meme][user] = newBuySlots;
            }
            for (uint256 i = 0; i < extraBuy; i++) {
                uint256 id = h.positions.length;
                h.positions.push(Position({
                    createdAt: nowTs,
                    claimed: false
                }));
                emit PositionCreated(meme, user, id, newHold);
            }
        } else if (newBuySlots < oldBuySlots) {
            tierRateChangeAt2[meme][user] = uint64(block.timestamp);
            timeBonusBuySlots2[meme][user] = newBuySlots;
        }

        _compactPositions(h);

        uint256 duration = pools[meme].holdDurationSec;
        uint256 target = _slotTimelineCount(
            meme, user, newHold, threshold, duration, true, ignoreMemeBalance
        );
        uint256 active = _countUnclaimedPositions(h);

        if (active > target) {
            _fifoRemove(h, meme, user, active - target);
            _compactPositions(h);
            active = _countUnclaimedPositions(h);
        }

        if (active < target) {
            for (uint256 slotIdx = active; slotIdx < target; slotIdx++) {
                uint256 id = h.positions.length;
                uint64 createdAt_ = _createdAtForSlotIndex(meme, user, slotIdx, duration);
                h.positions.push(Position({
                    createdAt: createdAt_,
                    claimed: false
                }));
                emit PositionCreated(meme, user, id, newHold);
            }
        }
    }

    /// @dev Slot metrics from full entitlement timeline (`target = buySlots + timeBonus`).
    ///      Works whether or not positions are materialized in storage — holder with no extra buys
    ///      still sees `active`/`wait` grow each period (60s).
    function _slotMetrics(
        address meme,
        address user,
        HoldInfo storage,
        uint256 duration,
        uint256 holdUsdt_,
        uint256 threshold
    ) internal view returns (
        uint256 activePositions,
        uint256 readyToClaim,
        uint256 shortestRemainingSec
    ) {
        if (duration == 0) {
            return (0, 0, type(uint256).max);
        }
        return _timelineSlotMetrics(meme, user, holdUsdt_, threshold, duration);
    }

    /// @dev Walk slots `0..target-1` on anchor timeline — buy slots + time bonus periods.
    function _timelineSlotMetrics(
        address meme,
        address user,
        uint256 holdUsdt_,
        uint256 threshold,
        uint256 duration
    ) internal view returns (
        uint256 active,
        uint256 ready,
        uint256 shortestRem
    ) {
        uint256 totalTimeline = _slotTimelineCount(meme, user, holdUsdt_, threshold, duration, true);
        uint256 claimedThrough = slotsClaimedCount[meme][user];
        if (totalTimeline == 0 || duration == 0 || claimedThrough >= totalTimeline) {
            return (0, 0, type(uint256).max);
        }

        active = totalTimeline - claimedThrough;

        uint64 qualifiedAt = holdQualifiedAt[meme][user];
        if (qualifiedAt == 0) {
            return (active, 0, type(uint256).max);
        }

        ready = 0;
        shortestRem = type(uint256).max;

        for (uint256 slotIdx = claimedThrough; slotIdx < totalTimeline; slotIdx++) {
            uint64 createdAt_ = _createdAtForSlotIndex(meme, user, slotIdx, duration);
            uint256 elapsed = block.timestamp - createdAt_;
            if (elapsed >= duration) {
                ready++;
            } else {
                uint256 rem = duration - elapsed;
                if (rem < shortestRem) {
                    shortestRem = rem;
                }
            }
        }

        if (ready == active) {
            shortestRem = 0;
        }
        return (active, ready, shortestRem);
    }

    /// @dev Timeline slot #n: createdAt from anchor math; overlay storage id when materialized.
    function _timelineSlotViewAt(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 duration,
        uint256 slotIdx
    ) internal view returns (
        uint256 positionId,
        uint64 createdAt_,
        uint256 elapsedSec,
        uint256 remainingSec,
        bool canClaim,
        bool claimed
    ) {
        createdAt_ = _createdAtForSlotIndex(meme, user, slotIdx, duration);
        elapsedSec = block.timestamp - createdAt_;
        claimed = false;
        positionId = slotIdx;

        uint256 seen;
        for (uint256 i = h.head; i < h.positions.length; i++) {
            Position storage pos = h.positions[i];
            if (pos.claimed) continue;
            if (seen == slotIdx) {
                positionId = i;
                if (pos.createdAt != 0) {
                    createdAt_ = pos.createdAt;
                    elapsedSec = block.timestamp - createdAt_;
                }
                break;
            }
            seen++;
        }

        if (elapsedSec >= duration) {
            remainingSec = 0;
            canClaim = true;
        } else {
            remainingSec = duration - elapsedSec;
            canClaim = false;
        }
    }

    function _storagePositionView(
        Position storage pos,
        uint256 duration,
        uint256 positionId
    ) internal view returns (
        uint256 positionIdOut,
        uint64 createdAt_,
        uint256 elapsedSec,
        uint256 remainingSec,
        bool canClaim,
        bool claimed
    ) {
        positionIdOut = positionId;
        createdAt_ = pos.createdAt;
        claimed = pos.claimed;
        elapsedSec = block.timestamp - pos.createdAt;
        if (claimed || duration == 0) {
            remainingSec = 0;
            canClaim = false;
        } else if (elapsedSec >= duration) {
            remainingSec = 0;
            canClaim = true;
        } else {
            remainingSec = duration - elapsedSec;
            canClaim = false;
        }
    }

    function _countUnclaimedPositions(HoldInfo storage h) internal view returns (uint256 n) {
        for (uint256 i = h.head; i < h.positions.length; i++) {
            if (!h.positions[i].claimed) {
                n++;
            }
        }
    }

    function _activePositionCount(HoldInfo storage h) internal view returns (uint256) {
        return _countUnclaimedPositions(h);
    }

    function _countReadyPositions(
        HoldInfo storage h,
        uint256 duration
    ) internal view returns (uint256 ready) {
        if (duration == 0) return 0;
        for (uint256 i = h.head; i < h.positions.length; i++) {
            Position storage pos = h.positions[i];
            if (pos.claimed) continue;
            if (block.timestamp - pos.createdAt >= duration) {
                ready++;
            }
        }
    }

    function _shortestRemaining(
        HoldInfo storage h,
        uint256 duration
    ) internal view returns (uint256 shortest) {
        shortest = type(uint256).max;
        if (duration == 0) return shortest;

        for (uint256 i = h.head; i < h.positions.length; i++) {
            Position storage pos = h.positions[i];
            if (pos.claimed) continue;
            uint256 elapsed = block.timestamp - pos.createdAt;
            if (elapsed >= duration) return 0;
            uint256 rem = duration - elapsed;
            if (rem < shortest) shortest = rem;
        }
    }

    /// @dev One slot: mintRateBps of current pool balance.
    function _mintOne(PoolInfo storage p) internal returns (uint256 amt) {
        if (p.poolBalance == 0) return 0;
        amt = (p.poolBalance * p.mintRateBps) / 10_000;
        if (amt == 0) return 0;
        if (amt > p.poolBalance) amt = p.poolBalance;
        p.poolBalance -= amt;
        p.totalMintedOut += amt;
    }

    /// @dev Sum of `count` sequential mints on a copy of pool balance (view).
    function _simulateMintTotal(
        PoolInfo storage p,
        uint256 count
    ) internal view returns (uint256 total) {
        uint256 sim = p.poolBalance;
        uint256 rate = p.mintRateBps;
        for (uint256 i = 0; i < count; i++) {
            if (sim == 0) break;
            uint256 amt = (sim * rate) / 10_000;
            if (amt == 0) break;
            total += amt;
            sim -= amt;
        }
    }

    /// @dev FIFO: advance head, emit removal for unclaimed positions.
    function _fifoRemove(
        HoldInfo storage h,
        address meme,
        address user,
        uint256 count
    ) internal {
        uint256 removed;
        while (removed < count && h.head < h.positions.length) {
            Position storage pos = h.positions[h.head];
            if (!pos.claimed) {
                uint256 elapsed = block.timestamp - pos.createdAt;
                emit PositionRemoved(meme, user, h.head, elapsed, false);
            }
            h.head++;
            removed++;
        }
    }

    /// @dev holdUsdt dropped below threshold — wipe all positions.
    function _wipeAllPositions(HoldInfo storage h, address meme, address user) internal {
        for (uint256 i = h.head; i < h.positions.length; i++) {
            if (!h.positions[i].claimed) {
                uint256 elapsed = block.timestamp - h.positions[i].createdAt;
                emit PositionRemoved(meme, user, i, elapsed, true);
            }
        }
        delete h.positions;
        h.head = 0;
        h.lastSlotAccruedAt = 0;
    }

    /// @dev Drop claimed positions from the front to bound future loop cost.
    function _compactPositions(HoldInfo storage h) internal {
        uint256 len = h.positions.length;
        if (len == 0) return;

        uint256 write = h.head;
        for (uint256 read = h.head; read < len; read++) {
            if (!h.positions[read].claimed) {
                if (write != read) {
                    h.positions[write] = h.positions[read];
                }
                write++;
            }
        }

        while (h.positions.length > write) {
            h.positions.pop();
        }
        h.head = 0;
    }

    // ══════════════════════════════════════════════════════
    //  Admin
    // ══════════════════════════════════════════════════════

    function transferOwnership(address next) external onlyOwner {
        owner = next;
    }

    function emergencyWithdraw(address token, uint256 amount, address to) external onlyOwner {
        IERC20(token).transfer(to, amount);
    }
}
