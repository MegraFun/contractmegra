// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IMegraLaunchpadManager {
    function launchFor(
        address creator,
        string calldata name_,
        string calldata symbol_,
        address lt_,
        string calldata uri_
    ) external returns (address token, address curve);

    function curveByToken(address token) external view returns (address);
}
