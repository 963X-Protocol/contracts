// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/IPriceOracle.sol";

/**
 * @title FeeCollector
 * @notice Automated fee collection system - Hyperliquid style
 * 
 * ARCHITECTURE:
 * - Collects fees from ALL protocols (PerpDEX, Lending, Staking, etc.)
 * - Auto-transfers to Treasury (Gnosis Safe) when threshold reached
 * - Daily spending limit for security
 * - All fees flow to single Treasury address
 * 
 * SECURITY:
 * - Only collects FEES, never user deposits
 * - Daily limit: $10,000 (configurable)
 * - Automated via Gelato/Chainlink
 * - Guardian can pause in emergency
 */
contract FeeCollector is ReentrancyGuard {
    using SafeERC20 for IERC20;
    
    // ==================== STATE ====================
    
    // Treasury address (Gnosis Safe 3/4)
    address public immutable treasury;
    
    // ✅ FIX: Price oracle for USD valuation
    IPriceOracle public priceOracle;
    
    // Fee sources (protocols that generate fees)
    mapping(address => bool) public authorizedSources;
    
    // Collected fees per token
    mapping(address => uint256) public collectedFees;
    
    // Daily transfer limit (in USD equivalent)
    uint256 public dailyLimit = 10_000 * 1e6; // $10k (6 decimals)
    
    // Daily tracking (in USD, 6 decimals)
    uint256 public dailyTransferredUSD;
    uint256 public lastResetTime;
    
    // Auto-transfer threshold
    uint256 public autoTransferThreshold = 1_000 ether; // $1k
    
    // Guardian (can pause/emergency)
    address public guardian;
    
    // Pause state
    bool public paused;
    
    // ==================== EVENTS ====================
    
    event FeeCollected(
        address indexed source,
        address indexed token,
        uint256 amount,
        string description
    );
    
    event FeeTransferred(
        address indexed token,
        uint256 amount,
        address indexed treasury
    );
    
    event AutoTransferExecuted(
        address indexed token,
        uint256 amount
    );
    
    event DailyLimitUpdated(uint256 newLimit);
    event AutoTransferThresholdUpdated(uint256 newThreshold);
    event Paused(address indexed by);
    event Unpaused(address indexed by);
    
    // ==================== CONSTRUCTOR ====================
    
    constructor(
        address _treasury,
        address _guardian,
        address _priceOracle
    ) {
        require(_treasury != address(0), "Invalid treasury");
        require(_guardian != address(0), "Invalid guardian");
        
        treasury = _treasury;
        guardian = _guardian;
        priceOracle = IPriceOracle(_priceOracle);
        lastResetTime = block.timestamp;
    }
    
    // ==================== FEE COLLECTION ====================
    
    /**
     * @notice Collect fees from authorized sources
     * @dev Called by PerpDEX, Lending, Staking, etc.
     */
    function collectFee(
        address token,
        uint256 amount,
        string memory description
    ) external nonReentrant whenNotPaused {
        require(authorizedSources[msg.sender], "Not authorized source");
        require(amount > 0, "Amount must be > 0");
        
        // Transfer fees from source to this contract
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        
        // Track collected fees
        collectedFees[token] += amount;
        
        emit FeeCollected(msg.sender, token, amount, description);
        
        // Auto-transfer if threshold reached
        if (collectedFees[token] >= autoTransferThreshold) {
            _autoTransfer(token);
        }
    }
    
    /**
     * @notice Auto-transfer fees to treasury
     * @dev Triggered when threshold reached
     */
    function _autoTransfer(address token) internal {
        uint256 amount = collectedFees[token];
        
        // Reset daily limit if needed
        _resetDailyLimitIfNeeded();
        
        // ✅ FIX: Get USD value from oracle
        uint256 tokenPrice = priceOracle.getTokenPrice(token);
        uint256 tokenDecimals = IERC20Metadata(token).decimals();
        uint256 usdValue = (amount * tokenPrice) / (10 ** tokenDecimals);
        
        // Check daily limit in USD
        require(
            dailyTransferredUSD + usdValue <= dailyLimit,
            "Exceeds daily USD limit"
        );
        
        // Update tracking
        collectedFees[token] = 0;
        dailyTransferredUSD += usdValue;
        
        // Transfer to treasury
        IERC20(token).safeTransfer(treasury, amount);
        
        emit AutoTransferExecuted(token, amount);
        emit FeeTransferred(token, amount, treasury);
    }
    
    // ==================== MANUAL OPERATIONS ====================
    
    /**
     * @notice Manually transfer collected fees to treasury
     * @dev Can be called by guardian or automated keeper
     */
    function transferToTreasury(address token) 
        external 
        nonReentrant 
        whenNotPaused 
    {
        uint256 amount = collectedFees[token];
        require(amount > 0, "No fees to transfer");
        
        // Reset daily limit if needed
        _resetDailyLimitIfNeeded();
        
        // Get USD value
        uint256 tokenPrice = priceOracle.getTokenPrice(token);
        uint256 tokenDecimals = IERC20Metadata(token).decimals();
        uint256 usdValue = (amount * tokenPrice) / (10 ** tokenDecimals);
        
        // Check daily limit in USD
        require(
            dailyTransferredUSD + usdValue <= dailyLimit,
            "Exceeds daily USD limit"
        );
        
        // Update tracking
        collectedFees[token] = 0;
        dailyTransferredUSD += usdValue;
        
        // Transfer to treasury
        IERC20(token).safeTransfer(treasury, amount);
        
        emit FeeTransferred(token, amount, treasury);
    }
    
    /**
     * @notice Transfer multiple tokens to treasury (batch)
     */
    function batchTransferToTreasury(address[] memory tokens) 
        external 
        nonReentrant 
        whenNotPaused 
    {
        _resetDailyLimitIfNeeded();
        
        uint256 totalUSD = 0;
        
        for (uint256 i = 0; i < tokens.length; i++) {
            address token = tokens[i];
            uint256 amount = collectedFees[token];
            
            if (amount > 0) {
                // Calculate USD value
                uint256 tokenPrice = priceOracle.getTokenPrice(token);
                uint256 tokenDecimals = IERC20Metadata(token).decimals();
                uint256 usdValue = (amount * tokenPrice) / (10 ** tokenDecimals);
                
                totalUSD += usdValue;
                
                // Check daily limit
                require(
                    dailyTransferredUSD + totalUSD <= dailyLimit,
                    "Exceeds daily USD limit"
                );
                
                // Update tracking
                collectedFees[token] = 0;
                
                // Transfer to treasury
                IERC20(token).safeTransfer(treasury, amount);
                
                emit FeeTransferred(token, amount, treasury);
            }
        }
        
        dailyTransferredUSD += totalUSD;
    }
    
    // ==================== INTERNAL ====================
    
    function _resetDailyLimitIfNeeded() internal {
        if (block.timestamp >= lastResetTime + 1 days) {
            dailyTransferredUSD = 0;
            lastResetTime = block.timestamp;
        }
    }
    
    // ==================== VIEW FUNCTIONS ====================
    
    /**
     * @notice Get remaining daily limit
     */
    function getRemainingDailyLimit() external view returns (uint256) {
        if (block.timestamp >= lastResetTime + 1 days) {
            return dailyLimit;
        }
        return dailyLimit - dailyTransferredUSD;
    }
    
    /**
     * @notice Get collected fees for token
     */
    function getCollectedFees(address token) external view returns (uint256) {
        return collectedFees[token];
    }
    
    // ==================== GUARDIAN FUNCTIONS ====================
    
    /**
     * @notice Add authorized fee source
     */
    function addFeeSource(address source) external {
        require(msg.sender == guardian, "Only guardian");
        authorizedSources[source] = true;
    }
    
    /**
     * @notice Remove authorized fee source
     */
    function removeFeeSource(address source) external {
        require(msg.sender == guardian, "Only guardian");
        authorizedSources[source] = false;
    }
    
    /**
     * @notice Update daily limit
     */
    function updateDailyLimit(uint256 newLimit) external {
        require(msg.sender == guardian, "Only guardian");
        dailyLimit = newLimit;
        emit DailyLimitUpdated(newLimit);
    }
    
    /**
     * @notice Update auto-transfer threshold
     */
    function updateAutoTransferThreshold(uint256 newThreshold) external {
        require(msg.sender == guardian, "Only guardian");
        autoTransferThreshold = newThreshold;
        emit AutoTransferThresholdUpdated(newThreshold);
    }
    
    /**
     * @notice Emergency pause
     */
    function pause() external {
        require(msg.sender == guardian, "Only guardian");
        paused = true;
        emit Paused(msg.sender);
    }
    
    /**
     * @notice Unpause (requires guardian)
     */
    function unpause() external {
        require(msg.sender == guardian, "Only guardian");
        paused = false;
        emit Unpaused(msg.sender);
    }
    
    /**
     * @notice Update guardian
     */
    function updateGuardian(address newGuardian) external {
        require(msg.sender == guardian, "Only guardian");
        require(newGuardian != address(0), "Invalid guardian");
        guardian = newGuardian;
    }
    
    // ==================== MODIFIERS ====================
    
    modifier whenNotPaused() {
        require(!paused, "FeeCollector: Paused");
        _;
    }
}
