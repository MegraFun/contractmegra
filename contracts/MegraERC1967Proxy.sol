// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @notice ERC-1967 transparent proxy — user-facing router address stays fixed across upgrades.
contract MegraERC1967Proxy is MegraBytecodeTagged {
  bytes32 private constant IMPLEMENTATION_SLOT =
    0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

  constructor(address implementation, bytes memory data) payable {
    require(implementation != address(0), "MegraProxy: ZERO_IMPL");
    assembly {
      sstore(IMPLEMENTATION_SLOT, implementation)
    }
    if (data.length > 0) {
      (bool ok, bytes memory returndata) = implementation.delegatecall(data);
      if (!ok) {
        if (returndata.length > 0) {
          assembly {
            revert(add(returndata, 32), mload(returndata))
          }
        }
        revert("MegraProxy: INIT_FAILED");
      }
    }
  }

  fallback() external payable {
    address impl;
    assembly {
      impl := sload(IMPLEMENTATION_SLOT)
    }
    require(impl != address(0), "MegraProxy: NO_IMPL");
    assembly {
      calldatacopy(0, 0, calldatasize())
      let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
      returndatacopy(0, 0, returndatasize())
      switch result
      case 0 {
        revert(0, returndatasize())
      }
      default {
        return(0, returndatasize())
      }
    }
  }

  receive() external payable {}
}