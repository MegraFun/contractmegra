// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraVenusVault} from "./MegraVenusVault.sol";

/// @title MegraVenusVaultFactory
/// @notice Deploys MegraVenusVault instances per market/leverage configuration.
contract MegraVenusVaultFactory {
    address public owner;

    // ─── BNB Chain defaults (set at construction, updatable) ───
    address public usdt;
    address public vUsdt;
    address public comptroller;
    address public router;

    struct MarketConfig {
        address targetToken;
        address vTarget;
        address priceFeed;
        address flashPool;
        bool isNativeTarget; // true for BNB (vBNB uses native BNB)
    }

    // targetAsset hash → MarketConfig
    mapping(bytes32 => MarketConfig) public marketConfigs;
    string[] public registeredAssets;

    // All deployed vaults
    address[] public allVaults;
    // targetAsset hash → leverage → vault
    mapping(bytes32 => mapping(uint256 => address)) public vaults;

    event VaultCreated(
        address indexed vault,
        string targetAsset,
        uint256 targetLeverage,
        bool isLong
    );
    event MarketRegistered(string targetAsset, address targetToken, address vTarget, address priceFeed);

    error Forbidden();
    error MarketNotRegistered();
    error VaultExists();
    error BadLeverage();

    modifier onlyOwner() { if (msg.sender != owner) revert Forbidden(); _; }

    constructor(
        address usdt_,
        address vUsdt_,
        address comptroller_,
        address router_
    ) {
        owner = msg.sender;
        usdt = usdt_;
        vUsdt = vUsdt_;
        comptroller = comptroller_;
        router = router_;
    }

    /// @notice Register a new market (e.g., "ETH", "BNB").
    /// @param isNativeTarget true for BNB (vBNB uses native BNB payable interface)
    function registerMarket(
        string calldata targetAsset,
        address targetToken,
        address vTarget,
        address priceFeed,
        address flashPool,
        bool isNativeTarget
    ) external onlyOwner {
        bytes32 key = keccak256(bytes(targetAsset));
        marketConfigs[key] = MarketConfig(targetToken, vTarget, priceFeed, flashPool, isNativeTarget);
        registeredAssets.push(targetAsset);
        emit MarketRegistered(targetAsset, targetToken, vTarget, priceFeed);
    }

    /// @notice Deploy a new vault for a given asset + leverage + direction.
    function createVault(
        string calldata targetAsset,
        uint256 targetLeverage,
        bool isLong
    ) external onlyOwner returns (address vault) {
        if (targetLeverage < 2 || targetLeverage > 10) revert BadLeverage();
        bytes32 key = keccak256(bytes(targetAsset));
        MarketConfig memory mc = marketConfigs[key];
        if (mc.targetToken == address(0)) revert MarketNotRegistered();

        uint256 levKey = _packLevKey(targetLeverage, isLong);
        if (vaults[key][levKey] != address(0)) revert VaultExists();

        vault = _deployVault(mc, targetAsset, targetLeverage, isLong);
        vaults[key][levKey] = vault;
        allVaults.push(vault);

        emit VaultCreated(vault, targetAsset, targetLeverage, isLong);
    }

    function _deployVault(
        MarketConfig memory mc,
        string calldata targetAsset,
        uint256 targetLeverage,
        bool isLong
    ) internal returns (address) {
        MegraVenusVault v = new MegraVenusVault(
            usdt,
            mc.targetToken,
            vUsdt,
            mc.vTarget,
            comptroller,
            mc.priceFeed,
            router,
            mc.flashPool,
            targetAsset,
            targetLeverage,
            isLong,
            mc.isNativeTarget
        );
        return address(v);
    }

    function getVault(string calldata targetAsset, uint256 targetLeverage, bool isLong) external view returns (address) {
        bytes32 key = keccak256(bytes(targetAsset));
        return vaults[key][_packLevKey(targetLeverage, isLong)];
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }

    function _packLevKey(uint256 lev, bool long) internal pure returns (uint256) {
        return long ? lev : lev + 100;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }
}
