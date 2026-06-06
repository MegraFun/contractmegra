// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IMegraFeeVault} from "./interfaces/IMegraFeeVault.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @notice ERC20 meme token for Megra launchpad. EIP-1167 minimal proxy:
/// deploy impl once; each launch clones a 45-byte proxy + `initialize()`.
contract MegraMemeToken is IERC20, MegraBytecodeTagged {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /// @dev Cannot be immutable (proxy skips constructor). Set once in initialize.
    address public minter;
    /// @dev Zero = no holder hooks. Set once in initialize.
    address public feeVaultHook;

    error Forbidden();
    error AlreadyInitialized();
    error AlreadyMinted();
    error InsufficientAllowance();
    error InsufficientBalance();

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    /// @dev Lock implementation contract so it cannot be initialized.
    constructor() {
        minter = address(0xdead);
    }

    /// @notice One-time init on clone proxy. Mints full supply in one step.
    function initialize(
        string memory name_,
        string memory symbol_,
        address minter_,
        address feeVaultHook_,
        address mintTo_,
        uint256 mintAmount_
    ) external {
        if (minter != address(0)) revert AlreadyInitialized();
        name = name_;
        symbol = symbol_;
        minter = minter_;
        feeVaultHook = feeVaultHook_;
        if (feeVaultHook_ != address(0)) {
            IMegraFeeVault(feeVaultHook_).beforeMemeTransfer(
                address(this),
                address(0),
                mintTo_,
                mintAmount_
            );
        }
        totalSupply = mintAmount_;
        balanceOf[mintTo_] = mintAmount_;
        emit Transfer(address(0), mintTo_, mintAmount_);
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function transferFrom(
        address from,
        address to,
        uint256 value
    ) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < value) revert InsufficientAllowance();
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - value;
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        if (balanceOf[from] < value) revert InsufficientBalance();
        address hook = feeVaultHook;
        if (hook != address(0)) {
            IMegraFeeVault(hook).beforeMemeTransfer(address(this), from, to, value);
        }
        unchecked {
            balanceOf[from] -= value;
            balanceOf[to] += value;
        }
        emit Transfer(from, to, value);
    }
}
