// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraYieldVault} from "./MegraYieldVault.sol";

/// @title MegraYieldVaultFactory
/// @notice Deploys MegraYieldVault instances per stablecoin.
///         Each stablecoin (USDT, FDUSD, USDC, …) gets one vault.
contract MegraYieldVaultFactory {
    address public owner;
    address public comptroller;
    address public pancakeRouter;
    address public xvsToken;
    address public vXVS;

    struct StableConfig {
        address baseToken; // e.g. USDT address
        address vToken;    // e.g. vUSDT address
    }

    // stableName hash → StableConfig
    mapping(bytes32 => StableConfig) public stableConfigs;
    string[] public registeredStables;

    // All deployed vaults
    address[] public allVaults;
    // stableName hash → vault address
    mapping(bytes32 => address) public vaults;

    event VaultCreated(address indexed vault, string stableName);
    event StableRegistered(string stableName, address baseToken, address vToken);

    error Forbidden();
    error StableNotRegistered();
    error VaultExists();

    modifier onlyOwner() { if (msg.sender != owner) revert Forbidden(); _; }

    constructor(
        address comptroller_,
        address pancakeRouter_,
        address xvsToken_,
        address vXVS_
    ) {
        owner = msg.sender;
        comptroller = comptroller_;
        pancakeRouter = pancakeRouter_;
        xvsToken = xvsToken_;
        vXVS = vXVS_;
    }

    /// @notice Register a stablecoin market (e.g. "USDT", "FDUSD", "USDC").
    function registerStable(
        string calldata stableName,
        address baseToken,
        address vToken
    ) external onlyOwner {
        bytes32 key = keccak256(bytes(stableName));
        stableConfigs[key] = StableConfig(baseToken, vToken);
        registeredStables.push(stableName);
        emit StableRegistered(stableName, baseToken, vToken);
    }

    /// @notice Deploy a yield vault for a registered stablecoin.
    function createVault(string calldata stableName) external onlyOwner returns (address vault) {
        bytes32 key = keccak256(bytes(stableName));
        StableConfig memory sc = stableConfigs[key];
        if (sc.baseToken == address(0)) revert StableNotRegistered();
        if (vaults[key] != address(0)) revert VaultExists();

        MegraYieldVault v = new MegraYieldVault(
            sc.baseToken, sc.vToken, comptroller, pancakeRouter, xvsToken, vXVS, stableName
        );
        vault = address(v);

        vaults[key] = vault;
        allVaults.push(vault);
        emit VaultCreated(vault, stableName);
    }

    function getVault(string calldata stableName) external view returns (address) {
        return vaults[keccak256(bytes(stableName))];
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }
}
