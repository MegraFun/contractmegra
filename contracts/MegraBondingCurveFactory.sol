// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraBondingCurve} from "./MegraBondingCurve.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @notice Deploy bonding curves separately so LaunchpadManager bytecode stays under block gas limit.
contract MegraBondingCurveFactory is MegraBytecodeTagged {
    function createCurve(
        address memeToken,
        address ltToken,
        address manager,
        address tradingRouter,
        uint256 virtualToken,
        uint256 virtualLt,
        uint256 curveTokenAllocation,
        uint256 graduationUsdThreshold,
        bool graduateSupplyOnly
    ) external returns (address curve) {
        curve = address(
            new MegraBondingCurve(
                memeToken,
                ltToken,
                manager,
                tradingRouter,
                virtualToken,
                virtualLt,
                curveTokenAllocation,
                graduationUsdThreshold,
                graduateSupplyOnly
            )
        );
    }
}
