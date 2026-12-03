// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IV2Pair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IWeth {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @notice Test stand-in for the off-chain chosen executor of an aggregator route. It swaps ETH and USDG on the
/// real Uniswap v2 WETH/USDG pair. keepBps is the share of the output it keeps, to show what a dishonest route
/// can take within the floor.
contract V2TestExecutor {
    IV2Pair internal immutable PAIR;
    IWeth internal constant WETH = IWeth(0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73);
    IWeth internal constant USDG = IWeth(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
    uint256 public keepBps;

    constructor(address pair) {
        PAIR = IV2Pair(pair);
    }

    receive() external payable {}

    function setKeepBps(uint256 bps) external {
        keepBps = bps;
    }

    /// @dev 1inch AggregationRouterV6 executor: the router has already sent USDG to the pair (srcReceiver) or
    /// passes ETH as value. Pays the output to the router and returns the amount it paid.
    function execute(address) external payable returns (uint256 paid) {
        if (msg.value > 0) {
            WETH.deposit{value: msg.value}();
            WETH.transfer(address(PAIR), msg.value);
            paid = _swap(true, msg.value, msg.sender);
        } else {
            (, uint112 usdgReserve,) = PAIR.getReserves();
            paid = _swap(false, USDG.balanceOf(address(PAIR)) - usdgReserve, msg.sender);
        }
    }

    /// @dev Sushi RedSnwapper executor: the input already sits here, as ETH or USDG.
    function swapTo(address recipient) external payable {
        uint256 usdg = USDG.balanceOf(address(this));
        if (usdg > 0) {
            USDG.transfer(address(PAIR), usdg);
            _swap(false, usdg, recipient);
        } else {
            WETH.deposit{value: address(this).balance}();
            uint256 weth = WETH.balanceOf(address(this));
            WETH.transfer(address(PAIR), weth);
            _swap(true, weth, recipient);
        }
    }

    /// @dev WETH in pays USDG to `to`; USDG in pays ETH to `to`. The pair's token0 is WETH.
    function _swap(bool wethIn, uint256 amountIn, address to) internal returns (uint256 paid) {
        (uint112 r0, uint112 r1,) = PAIR.getReserves();
        (uint256 rIn, uint256 rOut) = wethIn ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 out = amountIn * 997 * rOut / (rIn * 1000 + amountIn * 997);
        paid = out - out * keepBps / 10_000;
        if (wethIn) {
            PAIR.swap(0, out, address(this), "");
            USDG.transfer(to, paid);
        } else {
            PAIR.swap(out, 0, address(this), "");
            WETH.withdraw(out);
            (bool ok,) = to.call{value: paid}("");
            require(ok, "eth");
        }
    }
}
