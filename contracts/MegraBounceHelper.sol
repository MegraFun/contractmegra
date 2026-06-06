// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IBounceLeveragedToken} from "./interfaces/IBounceLeveragedToken.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @notice Bounce LT mint/redeem (split from router to fit HyperEVM deploy gas limit).
contract MegraBounceHelper is MegraBytecodeTagged {
    IERC20 public immutable usdc;

    /// @dev Large sells (100% bag) may need many Venus chunks — 12 was too low for full redeem in 1 tx.
    uint256 private constant MAX_REDEEM_ROUNDS = 64;
    uint256 private constant MIN_REDEEM_USDC = 0; // Venus has no minimum

    error MegraBounce__RedeemIncomplete(uint256 ltLeft);

    constructor(address usdc_) {
        require(usdc_ != address(0), "MegraBounce: ZERO_USDC");
        usdc = IERC20(usdc_);
    }

    function mintLtFromUsdc(
        address lt,
        address recipient,
        uint256 usdcAmount
    ) external returns (uint256 ltMinted) {
        require(
            usdc.transferFrom(msg.sender, address(this), usdcAmount),
            "MegraBounce: USDC_IN"
        );
        require(usdc.approve(lt, usdcAmount), "MegraBounce: USDC_APPROVE");
        uint256 ltBefore = IERC20(lt).balanceOf(recipient);
        IBounceLeveragedToken(lt).mint(recipient, usdcAmount, 0);
        ltMinted = IERC20(lt).balanceOf(recipient) - ltBefore;
    }

    function redeemLtTo(
        address lt,
        address recipient,
        uint256 ltAmount
    ) external returns (uint256 usdcOut) {
        if (ltAmount == 0) return 0;

        uint256 usdcBefore = usdc.balanceOf(recipient);
        uint256 left = ltAmount;
        uint256 rounds;

        while (left > 0 && rounds < MAX_REDEEM_ROUNDS) {
            rounds++;
            uint256 idle = IBounceLeveragedToken(lt).baseAssetBalance();
            if (idle == 0) revert MegraBounce__RedeemIncomplete(left);

            uint256 chunk = _maxAtomicRedeemLt(lt, idle, left);
            if (chunk == 0) revert MegraBounce__RedeemIncomplete(left);

            /// Bounce min redeem ($10) is enforced on `ltToBaseAmount`, not `(LT * exchangeRate) / 1e18`.
            uint256 minLt = IBounceLeveragedToken(lt).baseToLtAmount(
                (MIN_REDEEM_USDC * 110) / 100
            );
            if (minLt == 0) minLt = 1;
            if (chunk < minLt) {
                chunk = left < minLt ? left : minLt;
            }
            uint256 basePreview = IBounceLeveragedToken(lt).ltToBaseAmount(chunk);
            if (chunk == 0 || basePreview < MIN_REDEEM_USDC) {
                revert MegraBounce__RedeemIncomplete(left);
            }

            require(
                IERC20(lt).transferFrom(msg.sender, address(this), chunk),
                "MegraBounce: LT_IN"
            );
            require(IERC20(lt).approve(lt, chunk), "MegraBounce: LT_APPROVE");
            IBounceLeveragedToken(lt).redeem(recipient, chunk, 0);
            left = IERC20(lt).balanceOf(msg.sender);
        }

        if (left > 0) revert MegraBounce__RedeemIncomplete(left);
        usdcOut = usdc.balanceOf(recipient) - usdcBefore;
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
}
