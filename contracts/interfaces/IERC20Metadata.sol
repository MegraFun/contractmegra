// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IERC20Metadata {
    function name() external view returns (string memory);

    function symbol() external view returns (string memory);
}
