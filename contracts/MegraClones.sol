// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @notice EIP-1167 minimal proxy clone (45 bytes). HyperEVM-compatible.
library MegraClones {
    error CloneFailed();

    /// @notice Deploy EIP-1167 minimal proxy (45-byte runtime) via CREATE. ~10–15k gas
    /// vs ~600k for a full contract. Init code layout (55 bytes total):
    ///   3d602d80600a3d3981f3        (10 b) — constructor: return 45-byte runtime
    ///   363d3d373d3d3d363d73<addr>  (30 b) — runtime preamble + impl addr
    ///   5af43d82803e903d91602b57fd5bf3 (15 b) — DELEGATECALL & return
    function clone(address impl) internal returns (address instance) {
        assembly {
            let ptr := mload(0x40)
            mstore(
                ptr,
                0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000000000000000000000
            )
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(
                add(ptr, 0x28),
                0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000
            )
            instance := create(0, ptr, 0x37)
        }
        if (instance == address(0)) revert CloneFailed();
    }
}
