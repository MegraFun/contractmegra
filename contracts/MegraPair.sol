// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {IERC20} from "./interfaces/IERC20.sol";
import {IERC20Metadata} from "./interfaces/IERC20Metadata.sol";
import {MegraBytecodeTagged} from "./MegraBytecodeTagged.sol";

/// @notice Constant-product AMM pair (meme + Bounce LT) with swap for post-graduation trading.
contract MegraPair is MegraBytecodeTagged {
    address public immutable token0;
    address public immutable token1;
    address public immutable factory;

    uint112 private reserve0;
    uint112 private reserve1;
    uint32 private blockTimestampLast;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(
        address indexed owner,
        address indexed spender,
        uint256 value
    );
    event Sync(uint112 reserve0, uint112 reserve1);
    event Mint(address indexed sender, uint256 amount0, uint256 amount1);
    event Burn(
        address indexed sender,
        uint256 amount0,
        uint256 amount1,
        address indexed to
    );
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );

    modifier onlyFactory() {
        require(msg.sender == factory, "MegraPair: FORBIDDEN");
        _;
    }

    constructor(address token0_, address token1_) {
        require(token0_ != token1_, "MegraPair: IDENTICAL");
        require(token0_ != address(0) && token1_ != address(0), "MegraPair: ZERO");
        factory = msg.sender;
        token0 = token0_;
        token1 = token1_;
    }

    /// @notice LP token metadata for explorers (dynamic per meme + LT pair).
    function name() external view returns (string memory) {
        address t0 = token0;
        address t1 = token1;
        if (t0 == address(0) || t1 == address(0)) {
            return "Megra Liquidity";
        }
        return
            string(
                abi.encodePacked(
                    "Megra ",
                    _symbol(t0),
                    "-",
                    _symbol(t1),
                    " LP"
                )
            );
    }

    function symbol() external view returns (string memory) {
        address t0 = token0;
        address t1 = token1;
        if (t0 == address(0) || t1 == address(0)) {
            return "cFLP";
        }
        return string(abi.encodePacked("cF-", _symbol(t0), "-", _symbol(t1)));
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function getReserves()
        external
        view
        returns (uint112 _reserve0, uint112 _reserve1, uint32 _blockTimestampLast)
    {
        _reserve0 = reserve0;
        _reserve1 = reserve1;
        _blockTimestampLast = blockTimestampLast;
    }

    function _mint(address to, uint256 value) private {
        totalSupply += value;
        balanceOf[to] += value;
        emit Transfer(address(0), to, value);
    }

    function mint(address to) external returns (uint256 liquidity) {
        uint256 bal0 = IERC20(token0).balanceOf(address(this));
        uint256 bal1 = IERC20(token1).balanceOf(address(this));
        uint256 amount0 = bal0 - reserve0;
        uint256 amount1 = bal1 - reserve1;
        require(amount0 > 0 || amount1 > 0, "MegraPair: INSUFFICIENT");
        uint256 _totalSupply = totalSupply;
        if (_totalSupply == 0) {
            liquidity = _sqrt(amount0 * amount1);
            require(liquidity > 0, "MegraPair: LIQUIDITY");
        } else {
            liquidity = _min(
                (amount0 * _totalSupply) / reserve0,
                (amount1 * _totalSupply) / reserve1
            );
        }
        require(liquidity > 0, "MegraPair: LIQUIDITY_MINTED");
        _mint(to, liquidity);
        _update(bal0, bal1);
        emit Mint(msg.sender, amount0, amount1);
    }

    /// @notice Swap tokens (0.3% fee). Send input tokens to pair before calling.
    function swap(
        uint256 amount0Out,
        uint256 amount1Out,
        address to,
        bytes calldata
    ) external {
        require(amount0Out > 0 || amount1Out > 0, "MegraPair: INSUFFICIENT_OUTPUT");
        require(
            amount0Out < reserve0 && amount1Out < reserve1,
            "MegraPair: INSUFFICIENT_LIQUIDITY"
        );

        address _token0 = token0;
        address _token1 = token1;
        require(to != _token0 && to != _token1, "MegraPair: INVALID_TO");

        if (amount0Out > 0) {
            require(IERC20(_token0).transfer(to, amount0Out), "MegraPair: TRANSFER0");
        }
        if (amount1Out > 0) {
            require(IERC20(_token1).transfer(to, amount1Out), "MegraPair: TRANSFER1");
        }

        uint256 balance0 = IERC20(_token0).balanceOf(address(this));
        uint256 balance1 = IERC20(_token1).balanceOf(address(this));

        uint256 amount0In = balance0 > reserve0 - amount0Out
            ? balance0 - (reserve0 - amount0Out)
            : 0;
        uint256 amount1In = balance1 > reserve1 - amount1Out
            ? balance1 - (reserve1 - amount1Out)
            : 0;
        require(amount0In > 0 || amount1In > 0, "MegraPair: INSUFFICIENT_INPUT");

        uint256 balance0Adjusted = balance0 * 1000 - amount0In * 3;
        uint256 balance1Adjusted = balance1 * 1000 - amount1In * 3;
        require(
            balance0Adjusted * balance1Adjusted >=
                uint256(reserve0) * uint256(reserve1) * (1000 ** 2),
            "MegraPair: K"
        );

        _update(balance0, balance1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    /// @notice Burn LP held by pair; underlying meme + LT sent to `to`.
    function burn(address to) external returns (uint256 amount0, uint256 amount1) {
        uint256 liquidity = balanceOf[address(this)];
        require(liquidity > 0, "MegraPair: NO_LP");
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));
        uint256 _totalSupply = totalSupply;
        amount0 = (liquidity * balance0) / _totalSupply;
        amount1 = (liquidity * balance1) / _totalSupply;
        require(amount0 > 0 || amount1 > 0, "MegraPair: INSUFFICIENT_BURN");
        balanceOf[address(this)] -= liquidity;
        totalSupply -= liquidity;
        emit Transfer(address(this), address(0), liquidity);
        if (amount0 > 0) {
            require(IERC20(token0).transfer(to, amount0), "MegraPair: BURN0");
        }
        if (amount1 > 0) {
            require(IERC20(token1).transfer(to, amount1), "MegraPair: BURN1");
        }
        _update(
            IERC20(token0).balanceOf(address(this)),
            IERC20(token1).balanceOf(address(this))
        );
        emit Burn(msg.sender, amount0, amount1, to);
    }

    /// @notice Recover stray ERC20 on pair (not LP). Callable only by factory.
    function recoverWrongTokens(address token, address to) external {
        require(msg.sender == factory, "MegraPair: FORBIDDEN");
        require(token != address(this), "MegraPair: LP_TOKEN");
        uint256 balance = IERC20(token).balanceOf(address(this));
        require(balance > 0, "MegraPair: ZERO");
        require(IERC20(token).transfer(to, balance), "MegraPair: RECOVER");
    }

    function sync() external {
        _update(
            IERC20(token0).balanceOf(address(this)),
            IERC20(token1).balanceOf(address(this))
        );
    }

    function _update(uint256 balance0, uint256 balance1) private {
        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);
        blockTimestampLast = uint32(block.timestamp);
        emit Sync(reserve0, reserve1);
    }

    function _sqrt(uint256 y) private pure returns (uint256 z) {
        if (y == 0) return 0;
        z = y;
        uint256 x = (y / 2) + 1;
        while (x < z) {
            z = x;
            x = (y / x + x) / 2;
        }
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _symbol(address token) private view returns (string memory) {
        try IERC20Metadata(token).symbol() returns (string memory s) {
            if (bytes(s).length > 0) return s;
        } catch {}
        return "?";
    }
}
