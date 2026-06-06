// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraBytecodeGen} from "./MegraBytecodeGen.sol";

/// @dev Mix-in so GENERATION is linked into deployed bytecode (scan fingerprint vs older deploys).
abstract contract MegraBytecodeTagged {
    function deploymentGeneration() external pure returns (bytes32) {
        return MegraBytecodeGen.GENERATION;
    }
}
