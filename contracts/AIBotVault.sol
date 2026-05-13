// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";

/**
 * @title AIBotVault
 * @notice Manages user deposits for AI trading bots with performance tracking
 * @dev Off-chain bots execute trades, this contract handles fund custody and accounting
 */
contract AIBotVault is Ownable, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    // Supported strategy types
    enum Strategy {
        DCA,                // 0
        GRID,               // 1
        CONDITIONAL,        // 2
        ARBITRAGE,          // 3
        YIELD,              // 4
        REBALANCING,        // 5
        MOMENTUM,           // 6
        MEAN_REVERSION,     // 7
        DELTA_NEUTRAL       // 8
    }

    struct BotConfig {
        Strategy strategy;
        uint256 depositAmount;
        uint256 activatedAt;
        uint256 lastUpdateAt;
        uint256 totalProfit;
        uint256 totalLoss;
        bool active;
    }

    struct StrategyStats {
        uint256 totalDeposits;
        uint256 totalProfit;
        uint256 activeUsers;
        uint256 totalTrades;
    }

    // User address => Bot ID => Config
    mapping(address => mapping(uint256 => BotConfig)) public userBots;
    
    // User address => Bot ID counter
    mapping(address => uint256) public userBotCount;
    
    // Strategy => Stats
    mapping(Strategy => StrategyStats) public strategyStats;

    // Supported tokens
    mapping(address => bool) public supportedTokens;
    address public usdToken;

    // Minimum deposits per strategy (in USD)
    mapping(Strategy => uint256) public minDeposit;

    // Bot operator (backend service)
    address public botOperator;

    // Events
    event BotActivated(address indexed user, uint256 indexed botId, Strategy strategy, uint256 amount);
    event BotDeactivated(address indexed user, uint256 indexed botId);
    event ProfitRecorded(address indexed user, uint256 indexed botId, uint256 profit);
    event LossRecorded(address indexed user, uint256 indexed botId, uint256 loss);
    event Withdrawn(address indexed user, uint256 amount);

    constructor(address _usdToken, address _botOperator) {
        require(_usdToken != address(0), "Invalid USD token");
        require(_botOperator != address(0), "Invalid operator");
        
        usdToken = _usdToken;
        botOperator = _botOperator;
        supportedTokens[_usdToken] = true;

        // Set minimum deposits (18 decimals)
        minDeposit[Strategy.DCA] = 50e18;                // $50
        minDeposit[Strategy.GRID] = 75e18;               // $75
        minDeposit[Strategy.CONDITIONAL] = 75e18;        // $75
        minDeposit[Strategy.ARBITRAGE] = 100e18;         // $100
        minDeposit[Strategy.YIELD] = 75e18;              // $75
        minDeposit[Strategy.REBALANCING] = 50e18;        // $50
        minDeposit[Strategy.MOMENTUM] = 100e18;          // $100
        minDeposit[Strategy.MEAN_REVERSION] = 75e18;     // $75
        minDeposit[Strategy.DELTA_NEUTRAL] = 100e18;     // $100
    }

    /**
     * @notice Activate a new trading bot
     * @param strategy The trading strategy to use
     * @param amount The amount to deposit
     * @param token The token to deposit (must be supported)
     */
    function activateBot(
        Strategy strategy,
        uint256 amount,
        address token
    ) external nonReentrant whenNotPaused {
        require(supportedTokens[token], "Token not supported");
        require(amount >= minDeposit[strategy], "Below minimum deposit");
        
        // Transfer tokens to vault
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        uint256 botId = userBotCount[msg.sender]++;
        
        userBots[msg.sender][botId] = BotConfig({
            strategy: strategy,
            depositAmount: amount,
            activatedAt: block.timestamp,
            lastUpdateAt: block.timestamp,
            totalProfit: 0,
            totalLoss: 0,
            active: true
        });

        strategyStats[strategy].totalDeposits += amount;
        strategyStats[strategy].activeUsers++;

        emit BotActivated(msg.sender, botId, strategy, amount);
    }

    /**
     * @notice Deactivate a bot and withdraw funds
     * @param botId The bot ID to deactivate
     */
    function deactivateBot(uint256 botId) external nonReentrant {
        BotConfig storage bot = userBots[msg.sender][botId];
        require(bot.active, "Bot not active");

        bot.active = false;
        bot.lastUpdateAt = block.timestamp;

        strategyStats[bot.strategy].activeUsers--;

        // Calculate final amount (deposit + profit - loss)
        uint256 finalAmount = bot.depositAmount + bot.totalProfit;
        if (bot.totalLoss < finalAmount) {
            finalAmount -= bot.totalLoss;
        } else {
            finalAmount = 0;
        }

        if (finalAmount > 0) {
            IERC20(usdToken).safeTransfer(msg.sender, finalAmount);
            emit Withdrawn(msg.sender, finalAmount);
        }

        emit BotDeactivated(msg.sender, botId);
    }

    /**
     * @notice Record profit from bot trading (called by operator)
     * @param user The user address
     * @param botId The bot ID
     * @param profit The profit amount
     */
    function recordProfit(
        address user,
        uint256 botId,
        uint256 profit
    ) external onlyOperator {
        BotConfig storage bot = userBots[user][botId];
        require(bot.active, "Bot not active");

        bot.totalProfit += profit;
        bot.lastUpdateAt = block.timestamp;

        strategyStats[bot.strategy].totalProfit += profit;
        strategyStats[bot.strategy].totalTrades++;

        emit ProfitRecorded(user, botId, profit);
    }

    /**
     * @notice Record loss from bot trading (called by operator)
     * @param user The user address
     * @param botId The bot ID
     * @param loss The loss amount
     */
    function recordLoss(
        address user,
        uint256 botId,
        uint256 loss
    ) external onlyOperator {
        BotConfig storage bot = userBots[user][botId];
        require(bot.active, "Bot not active");

        bot.totalLoss += loss;
        bot.lastUpdateAt = block.timestamp;

        strategyStats[bot.strategy].totalTrades++;

        emit LossRecorded(user, botId, loss);
    }

    /**
     * @notice Get user's bot configuration
     */
    function getUserBot(address user, uint256 botId) 
        external 
        view 
        returns (BotConfig memory) 
    {
        return userBots[user][botId];
    }

    /**
     * @notice Get all active bots for a user
     */
    function getUserActiveBots(address user) 
        external 
        view 
        returns (uint256[] memory) 
    {
        uint256 count = userBotCount[user];
        uint256[] memory activeBots = new uint256[](count);
        uint256 activeCount = 0;

        for (uint256 i = 0; i < count; i++) {
            if (userBots[user][i].active) {
                activeBots[activeCount] = i;
                activeCount++;
            }
        }

        // Resize array to actual count
        uint256[] memory result = new uint256[](activeCount);
        for (uint256 i = 0; i < activeCount; i++) {
            result[i] = activeBots[i];
        }

        return result;
    }

    /**
     * @notice Get strategy statistics
     */
    function getStrategyStats(Strategy strategy) 
        external 
        view 
        returns (StrategyStats memory) 
    {
        return strategyStats[strategy];
    }

    // Admin functions
    function setBotOperator(address newOperator) external onlyOwner {
        require(newOperator != address(0), "Invalid operator");
        botOperator = newOperator;
    }

    function addSupportedToken(address token) external onlyOwner {
        require(token != address(0), "Invalid token");
        supportedTokens[token] = true;
    }

    function removeSupportedToken(address token) external onlyOwner {
        supportedTokens[token] = false;
    }

    function updateMinDeposit(Strategy strategy, uint256 amount) external onlyOwner {
        minDeposit[strategy] = amount;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // Emergency withdraw
    function emergencyWithdraw(address token, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(owner(), amount);
    }

    modifier onlyOperator() {
        require(msg.sender == botOperator, "Not operator");
        _;
    }
}
