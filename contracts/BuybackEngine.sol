// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external returns (uint[] memory amounts);

    function getAmountsOut(
        uint amountIn,
        address[] calldata path
    ) external view returns (uint[] memory amounts);
}

/**
 * @title BuybackEngine
 * @notice Automated X963 buyback & burn mechanism
 * @dev Receives 10% of protocol fees, executes daily buybacks
 *
 * How it works:
 * 1. Accumulate USDB from FeeDistributor (10% of all fees)
 * 2. Every 24 hours, swap USDB → X963 on Uniswap
 * 3. Burn X963 by sending to 0xdead address
 * 4. Result: X963 supply decreases, price pressure increases
 */
contract BuybackEngine is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ========== STATE VARIABLES ==========

    address public usdb; // USDB token (payment)
    address public x963Token; // X963 token (to buy & burn)
    IUniswapV2Router public dexRouter; // Uniswap V2 router

    uint256 public buybackPool; // Accumulated USDB for buyback
    uint256 public totalX963Burned; // Total X963 burned to date
    uint256 public totalUSDSpent; // Total USD spent on buybacks
    uint256 public buybackCount; // Number of buybacks executed

    uint256 public lastBuybackTime; // Last buyback timestamp
    uint256 public constant BUYBACK_INTERVAL = 1 days; // Execute daily
    uint256 public constant MIN_BUYBACK_AMOUNT = 1000e18; // Min 1000 USDB

    address public constant BURN_ADDRESS =
        0x000000000000000000000000000000000000dEaD;

    // Slippage protection (1% max)
    uint256 public maxSlippageBps = 100; // 1%
    uint256 public constant BASIS_POINTS = 10000;

    // ========== EVENTS ==========

    event BuybackExecuted(
        uint256 usdSpent,
        uint256 x963Bought,
        uint256 x963Burned,
        uint256 timestamp
    );

    event BuybackPoolFunded(uint256 amount, uint256 newTotal);

    // ========== CONSTRUCTOR ==========

    constructor(address _usdb, address _x963Token, address _dexRouter) {
        require(_usdb != address(0), "Invalid USDB");
        require(_x963Token != address(0), "Invalid X963");
        require(_dexRouter != address(0), "Invalid router");

        usdb = _usdb;
        x963Token = _x963Token;
        dexRouter = IUniswapV2Router(_dexRouter);

        lastBuybackTime = block.timestamp;
    }

    // ========== MAIN FUNCTIONS ==========

    /**
     * @notice Execute buyback & burn (called by keeper bot)
     * @dev Swaps all accumulated USDB for X963 and burns it
     * @return x963Bought Amount of X963 bought and burned
     */
    function executeBuyback()
        external
        nonReentrant
        returns (uint256 x963Bought)
    {
        require(canExecuteBuyback(), "Buyback not ready");

        uint256 usdBalance = IERC20(usdb).balanceOf(address(this));
        require(usdBalance >= MIN_BUYBACK_AMOUNT, "Insufficient funds");

        // Build swap path: USDB → X963
        address[] memory path = new address[](2);
        path[0] = usdb;
        path[1] = x963Token;

        // Calculate minimum output (with slippage protection)
        uint256[] memory amountsOut = dexRouter.getAmountsOut(usdBalance, path);
        uint256 minX963Out = (amountsOut[1] * (BASIS_POINTS - maxSlippageBps)) /
            BASIS_POINTS;

        // Approve router to spend USDB (reset first to handle non-zero allowance edge cases)
        IERC20(usdb).safeApprove(address(dexRouter), 0);
        IERC20(usdb).safeApprove(address(dexRouter), usdBalance);

        // Execute swap
        uint256[] memory amounts = dexRouter.swapExactTokensForTokens(
            usdBalance,
            minX963Out,
            path,
            address(this),
            block.timestamp + 300 // 5 minute deadline
        );

        x963Bought = amounts[1];

        // Burn X963 by sending to dead address
        IERC20(x963Token).safeTransfer(BURN_ADDRESS, x963Bought);

        // Update stats
        totalUSDSpent += usdBalance;
        totalX963Burned += x963Bought;
        buybackCount++;
        lastBuybackTime = block.timestamp;
        buybackPool = 0; // reset accumulator; real balance now 0 after swap

        emit BuybackExecuted(
            usdBalance,
            x963Bought,
            x963Bought,
            block.timestamp
        );

        return x963Bought;
    }

    /**
     * @notice Check if buyback can be executed
     * @return ready True if conditions are met
     */
    function canExecuteBuyback() public view returns (bool ready) {
        uint256 timeSinceLastBuyback = block.timestamp - lastBuybackTime;
        uint256 balance = IERC20(usdb).balanceOf(address(this));

        return (timeSinceLastBuyback >= BUYBACK_INTERVAL &&
            balance >= MIN_BUYBACK_AMOUNT);
    }

    /**
     * @notice Receive funds from FeeDistributor
     * @dev Anyone can fund the buyback pool
     */
    function fundBuybackPool(uint256 amount) external {
        require(amount > 0, "Zero amount");

        IERC20(usdb).safeTransferFrom(msg.sender, address(this), amount);

        buybackPool += amount;

        emit BuybackPoolFunded(amount, buybackPool);
    }

    // ========== VIEW FUNCTIONS ==========

    /**
     * @notice Calculate annual burn rate based on current rate
     * @return burnRateBps Annual deflation rate in basis points
     */
    function getBurnRate() external view returns (uint256 burnRateBps) {
        if (totalX963Burned == 0) return 0;

        uint256 daysSinceStart = (block.timestamp -
            (block.timestamp - buybackCount * BUYBACK_INTERVAL)) / 1 days;
        if (daysSinceStart == 0) return 0;

        // Estimate annual burn
        uint256 dailyBurn = totalX963Burned / daysSinceStart;
        uint256 annualBurn = dailyBurn * 365;

        // Calculate as percentage of total supply
        uint256 totalSupply = IERC20(x963Token).totalSupply();
        if (totalSupply == 0) return 0;
        burnRateBps = (annualBurn * BASIS_POINTS) / totalSupply;

        return burnRateBps;
    }

    /**
     * @notice Get time until next buyback
     */
    function getTimeUntilNextBuyback()
        external
        view
        returns (uint256 secondsRemaining)
    {
        uint256 timeSinceLastBuyback = block.timestamp - lastBuybackTime;

        if (timeSinceLastBuyback >= BUYBACK_INTERVAL) {
            return 0;
        }

        return BUYBACK_INTERVAL - timeSinceLastBuyback;
    }

    /**
     * @notice Get buyback statistics
     */
    function getStats()
        external
        view
        returns (
            uint256 _totalX963Burned,
            uint256 _totalUSDSpent,
            uint256 _buybackCount,
            uint256 _avgX963PerBuyback,
            uint256 _avgUSDPerBuyback,
            uint256 _currentPool
        )
    {
        uint256 avgX963 = buybackCount > 0 ? totalX963Burned / buybackCount : 0;
        uint256 avgUSD = buybackCount > 0 ? totalUSDSpent / buybackCount : 0;

        return (
            totalX963Burned,
            totalUSDSpent,
            buybackCount,
            avgX963,
            avgUSD,
            IERC20(usdb).balanceOf(address(this))
        );
    }

    // ========== ADMIN FUNCTIONS ==========

    function setMaxSlippage(uint256 _bps) external onlyOwner {
        require(_bps <= 500, "Slippage too high"); // Max 5%
        maxSlippageBps = _bps;
    }

    function setDexRouter(address _router) external onlyOwner {
        require(_router != address(0), "Invalid router");
        dexRouter = IUniswapV2Router(_router);
    }

    /// @notice Update target token (e.g. when production 963X is deployed to replace mock)
    function setX963Token(address _token) external onlyOwner {
        require(_token != address(0), "Invalid token");
        x963Token = _token;
    }

    /**
     * @notice Emergency withdraw (use only if DEX fails)
     */
    function emergencyWithdraw(
        address token,
        uint256 amount
    ) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }
}
