// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {MegraPair} from "./MegraPair.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @title MegraDexFactory
/// @notice UUPS — createPair only (public / explorer verify).
contract MegraDexFactory is MegraBytecodeTagged {
    // --- proxy storage (append-only; do not reorder) ---
    address public owner;
    mapping(address => mapping(address => address)) public getPair;
    address[] public allPairs;
    uint256[45] private __gap;

    // --- UUPS (not in proxy storage layout) ---
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint8 private _initializedVersion;

    event Upgraded(address indexed implementation);

    error MegraFactory__AlreadyInitialized();
    error MegraFactory__Forbidden();
    error MegraFactory__UpgradeFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert MegraFactory__Forbidden();
        _;
    }

    modifier initializer() {
        if (_initializedVersion != 0) revert MegraFactory__AlreadyInitialized();
        _initializedVersion = 1;
        _;
    }

    constructor() {
        _initializedVersion = type(uint8).max;
    }

    function implementation() external view returns (address impl) {
        assembly {
            impl := sload(IMPLEMENTATION_SLOT)
        }
    }

    function upgradeToAndCall(
        address newImplementation,
        bytes calldata data
    ) external payable onlyOwner {
        assembly {
            sstore(IMPLEMENTATION_SLOT, newImplementation)
        }
        emit Upgraded(newImplementation);
        if (data.length > 0) {
            (bool ok, bytes memory returndata) = newImplementation.delegatecall(data);
            if (!ok) {
                if (returndata.length > 0) {
                    assembly {
                        revert(add(returndata, 32), mload(returndata))
                    }
                }
                revert MegraFactory__UpgradeFailed();
            }
        }
    }

    // --- factory logic ---
    event PairCreated(
        address indexed token0,
        address indexed token1,
        address pair,
        uint256 pairCount
    );

    /// @notice One-time init on proxy (delegatecall). Implementation constructor locks itself.
    function initialize() external initializer {
        owner = msg.sender;
    }

    function transferOwnership(address next) external onlyOwner {
        require(next != address(0), "MegraFactory: ZERO");
        owner = next;
    }

    function allPairsLength() external view returns (uint256) {
        return allPairs.length;
    }

    function createPair(
        address tokenA,
        address tokenB
    ) external returns (address pair) {
        require(tokenA != tokenB, "MegraFactory: IDENTICAL");
        (address token0, address token1) = tokenA < tokenB
            ? (tokenA, tokenB)
            : (tokenB, tokenA);
        require(token0 != address(0), "MegraFactory: ZERO");
        require(getPair[token0][token1] == address(0), "MegraFactory: EXISTS");
        pair = address(new MegraPair(token0, token1));
        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
        allPairs.push(pair);
        emit PairCreated(token0, token1, pair, allPairs.length);
    }
}
