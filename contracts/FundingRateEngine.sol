// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IMatchingEngine {
    function getOpenInterest(bytes32 marketId) external view returns (uint256 longOI, uint256 shortOI);
    function getMarketPrice(bytes32 marketId) external view returns (uint256);
    function getAllMarkets() external view returns (bytes32[] memory);
}

/**
 * @title FundingRateEngine
 * @notice Calculates and applies funding rates for perpetual markets
 * @dev Balances long/short positions by charging funding payments
 * 
 * How Funding Works:
 * - If more longs than shorts: Longs pay shorts
 * - If more shorts than longs: Shorts pay longs
 * - Applied every 8 hours automatically
 * - Rate based on price deviation: (Mark - Index) / Index
 * - Capped at ±0.05% per interval to prevent extreme rates
 */
contract FundingRateEngine is Ownable {
    
    // ========== STRUCTS ==========
    
    struct MarketFunding {
        int256 currentRate;         // Current funding rate (in bps, can be negative)
        uint256 lastFundingTime;    // Last time funding was applied
        uint256 cumulativeLongFunding;  // Total funding paid by longs
        uint256 cumulativeShortFunding; // Total funding paid by shorts
    }
    
    // ========== STATE VARIABLES ==========
    
    IMatchingEngine public matchingEngine;
    address public perpVault;               // Where funding payments go
    
    // Market ID => Funding data
    mapping(bytes32 => MarketFunding) public marketFunding;
    
    // Registered markets
    bytes32[] public markets;
    mapping(bytes32 => bool) public isMarketRegistered;
    
    // Constants
    uint256 public constant FUNDING_INTERVAL = 8 hours;
    uint256 public constant BASIS_POINTS = 10000;
    int256 public constant MAX_FUNDING_RATE = 50; // 0.5% per interval (±50 bps)
    int256 public constant INTEREST_RATE = 1;     // 0.01% base rate
    
    // ========== EVENTS ==========
    
    event FundingApplied(
        bytes32 indexed marketId,
        int256 fundingRate,
        uint256 longOI,
        uint256 shortOI,
        uint256 timestamp
    );
    
    event MarketRegistered(bytes32 indexed marketId);
    
    // ========== CONSTRUCTOR ==========
    
    constructor(address _matchingEngine, address _perpVault) {
        require(_matchingEngine != address(0), "Invalid engine");
        require(_perpVault != address(0), "Invalid vault");
        
        matchingEngine = IMatchingEngine(_matchingEngine);
        perpVault = _perpVault;
    }
    
    // ========== MAIN FUNCTIONS ==========
    
    /**
     * @notice Register a new market for funding rate tracking
     */
    function registerMarket(bytes32 marketId) external onlyOwner {
        require(!isMarketRegistered[marketId], "Already registered");
        
        markets.push(marketId);
        isMarketRegistered[marketId] = true;
        
        marketFunding[marketId].lastFundingTime = block.timestamp;
        
        emit MarketRegistered(marketId);
    }
    
    /**
     * @notice Calculate funding rate for a market
     * @param marketId Market identifier
     * @return fundingRate Funding rate in basis points (can be negative)
     * 
     * Formula: fundingRate = (markPrice - indexPrice) / indexPrice + interestRate
     * - If positive: Longs pay shorts
     * - If negative: Shorts pay longs
     */
    function calculateFundingRate(bytes32 marketId) public view returns (int256 fundingRate) {
        (uint256 longOI, uint256 shortOI) = matchingEngine.getOpenInterest(marketId);
        
        if (longOI == 0 && shortOI == 0) {
            return 0;
        }
        
        // Calculate OI imbalance premium
        // If longOI > shortOI: Premium positive (longs pay shorts)
        // If shortOI > longOI: Premium negative (shorts pay longs)
        int256 premium;
        if (longOI > shortOI) {
            uint256 imbalance = longOI - shortOI;
            uint256 totalOI = longOI + shortOI;
            premium = int256((imbalance * 10000) / totalOI); // In bps
        } else if (shortOI > longOI) {
            uint256 imbalance = shortOI - longOI;
            uint256 totalOI = longOI + shortOI;
            premium = -int256((imbalance * 10000) / totalOI); // Negative
        }
        
        // Add interest rate component
        fundingRate = premium + INTEREST_RATE;
        
        // Cap at max funding rate
        if (fundingRate > MAX_FUNDING_RATE) {
            fundingRate = MAX_FUNDING_RATE;
        } else if (fundingRate < -MAX_FUNDING_RATE) {
            fundingRate = -MAX_FUNDING_RATE;
        }
        
        return fundingRate;
    }
    
    /**
     * @notice Apply funding rate to a market (called by keeper bot)
     * @param marketId Market to apply funding for
     */
    function applyFunding(bytes32 marketId) external {
        require(isMarketRegistered[marketId], "Market not registered");
        require(shouldApplyFunding(marketId), "Funding not due");
        
        // Calculate current funding rate
        int256 fundingRate = calculateFundingRate(marketId);
        
        // Get open interest
        (uint256 longOI, uint256 shortOI) = matchingEngine.getOpenInterest(marketId);
        
        // Update market funding data
        MarketFunding storage funding = marketFunding[marketId];
        funding.currentRate = fundingRate;
        funding.lastFundingTime = block.timestamp;
        
        // Track cumulative funding
        if (fundingRate > 0) {
            // Longs pay shorts
            uint256 fundingAmount = (longOI * uint256(fundingRate)) / BASIS_POINTS;
            funding.cumulativeLongFunding += fundingAmount;
        } else if (fundingRate < 0) {
            // Shorts pay longs
            uint256 fundingAmount = (shortOI * uint256(-fundingRate)) / BASIS_POINTS;
            funding.cumulativeShortFunding += fundingAmount;
        }
        
        // Note: Actual payment is handled in the MatchingEngine
        // when it calls getFundingPayment() for each position
        
        emit FundingApplied(marketId, fundingRate, longOI, shortOI, block.timestamp);
    }
    
    /**
     * @notice Check if funding should be applied for a market
     */
    function shouldApplyFunding(bytes32 marketId) public view returns (bool) {
        uint256 timeSinceLastFunding = block.timestamp - marketFunding[marketId].lastFundingTime;
        return timeSinceLastFunding >= FUNDING_INTERVAL;
    }
    
    /**
     * @notice Calculate funding payment for a position
     * @param marketId Market identifier
     * @param positionSize Position size (positive for long, negative for short)
     * @return payment Amount to pay (positive) or receive (negative)
     */
    function getFundingPayment(
        bytes32 marketId,
        int256 positionSize
    ) external view returns (int256 payment) {
        if (positionSize == 0) return 0;
        
        int256 fundingRate = marketFunding[marketId].currentRate;
        
        // Calculate payment
        // If long position (positionSize > 0) and fundingRate > 0: Pay
        // If short position (positionSize < 0) and fundingRate < 0: Pay
        payment = (positionSize * fundingRate) / int256(BASIS_POINTS);
        
        return payment;
    }
    
    // ========== VIEW FUNCTIONS ==========
    
    /**
     * @notice Get all registered markets
     */
    function getAllMarkets() external view returns (bytes32[] memory) {
        return markets;
    }
    
    /**
     * @notice Get funding data for a market
     */
    function getMarketFunding(bytes32 marketId) external view returns (
        int256 currentRate,
        uint256 lastFundingTime,
        uint256 timeUntilNext,
        uint256 cumulativeLongFunding,
        uint256 cumulativeShortFunding
    ) {
        MarketFunding storage funding = marketFunding[marketId];
        
        uint256 timeSinceLastFunding = block.timestamp - funding.lastFundingTime;
        uint256 timeRemaining = timeSinceLastFunding >= FUNDING_INTERVAL 
            ? 0 
            : FUNDING_INTERVAL - timeSinceLastFunding;
        
        return (
            funding.currentRate,
            funding.lastFundingTime,
            timeRemaining,
            funding.cumulativeLongFunding,
            funding.cumulativeShortFunding
        );
    }
    
    /**
     * @notice Estimate annualized funding rate
     * @param marketId Market identifier
     * @return annualizedRate Annual funding rate in basis points
     */
    function getAnnualizedFundingRate(bytes32 marketId) external view returns (int256 annualizedRate) {
        int256 rate = marketFunding[marketId].currentRate;
        
        // Rate is per 8 hours, so multiply by 3 to get daily, then by 365
        annualizedRate = rate * 3 * 365;
        
        return annualizedRate;
    }
    
    // ========== ADMIN FUNCTIONS ==========
    
    function setMatchingEngine(address _engine) external onlyOwner {
        require(_engine != address(0), "Invalid engine");
        matchingEngine = IMatchingEngine(_engine);
    }
    
    function setPerpVault(address _vault) external onlyOwner {
        require(_vault != address(0), "Invalid vault");
        perpVault = _vault;
    }
}
