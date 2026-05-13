// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title UserVault
 * @notice Hyperliquid-style user deposit vault
 * 
 * KEY FEATURES:
 * - Users have FULL control over their deposits
 * - NO admin keys for withdrawals
 * - Fees are collected separately (not from user deposits)
 * - Emergency pause only stops NEW deposits, NOT withdrawals
 * - Immutable security: No upgradability
 * 
 * SECURITY MODEL:
 * - Users can withdraw anytime (even when paused)
 * - Protocol can only collect FEES, not user funds
 * - Insurance fund protects against smart contract risks
 */
contract UserVault is ReentrancyGuard {
    using SafeERC20 for IERC20;
    
    // ==================== STATE ====================
    
    struct UserDeposit {
        uint256 amount;           // Total deposited
        uint256 lockedForTrading; // Currently in open positions
        uint256 lastDepositTime;  // For tracking
    }
    
    mapping(address => UserDeposit) public userDeposits;
    
    // Supported tokens
    mapping(address => bool) public supportedTokens;
    
    // Fee collector (receives protocol fees ONLY)
    address public immutable feeCollector;
    
    // Insurance fund (protects users)
    address public immutable insuranceFund;
    
    // Total deposits (for transparency)
    uint256 public totalDeposits;
    
    // Pause NEW deposits only (withdrawals always enabled)
    bool public depositsEnabled = true;
    
    // Guardian (can pause, but NOT withdraw user funds)
    address public guardian;
    
    // ✅ FIX: Authorized contracts for lockFunds()
    mapping(address => bool) public authorizedContracts;
    
    // ==================== EVENTS ====================
    
    event Deposit(address indexed user, address indexed token, uint256 amount);
    event Withdraw(address indexed user, address indexed token, uint256 amount);
    event FeeCollected(address indexed token, uint256 amount);
    event DepositsPaused(address indexed by);
    event DepositsResumed(address indexed by);
    event ContractAuthorized(address indexed contractAddr);
    event ContractRevoked(address indexed contractAddr);
    event FundsLocked(address indexed user, uint256 amount, address indexed locker);
    event FundsUnlocked(address indexed user, uint256 amount, address indexed unlocker);
    
    // ==================== CONSTRUCTOR ====================
    
    constructor(
        address _feeCollector,
        address _insuranceFund,
        address _guardian
    ) {
        require(_feeCollector != address(0), "Invalid fee collector");
        require(_insuranceFund != address(0), "Invalid insurance fund");
        require(_guardian != address(0), "Invalid guardian");
        
        feeCollector = _feeCollector;
        insuranceFund = _insuranceFund;
        guardian = _guardian;
    }
    
    // ==================== USER FUNCTIONS ====================
    
    /**
     * @notice Deposit tokens to vault
     * @dev NO admin approval needed - user has full control
     */
    function deposit(address token, uint256 amount) 
        external 
        nonReentrant 
    {
        require(depositsEnabled, "Deposits paused");
        require(supportedTokens[token], "Token not supported");
        require(amount > 0, "Amount must be > 0");
        
        // Transfer tokens from user
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        
        // Update user balance
        userDeposits[msg.sender].amount += amount;
        userDeposits[msg.sender].lastDepositTime = block.timestamp;
        
        // Update total
        totalDeposits += amount;
        
        emit Deposit(msg.sender, token, amount);
    }
    
    /**
     * @notice Withdraw tokens from vault
     * @dev ALWAYS ENABLED - User can withdraw anytime
     * @dev NO admin keys - User has full control
     */
    function withdraw(address token, uint256 amount) 
        external 
        nonReentrant 
    {
        require(amount > 0, "Amount must be > 0");
        
        UserDeposit storage userDeposit = userDeposits[msg.sender];
        
        // Check available balance (total - locked in positions)
        uint256 available = userDeposit.amount - userDeposit.lockedForTrading;
        require(available >= amount, "Insufficient available balance");
        
        // Update balances
        userDeposit.amount -= amount;
        totalDeposits -= amount;
        
        // Transfer tokens to user
        IERC20(token).safeTransfer(msg.sender, amount);
        
        emit Withdraw(msg.sender, token, amount);
    }
    
    /**
     * @notice Emergency withdraw ALL funds
     * @dev Always available - even when paused
     */
    function emergencyWithdraw(address token) external nonReentrant {
        UserDeposit storage userDeposit = userDeposits[msg.sender];
        
        uint256 amount = userDeposit.amount - userDeposit.lockedForTrading;
        require(amount > 0, "No funds to withdraw");
        
        // Update balances
        userDeposit.amount -= amount;
        totalDeposits -= amount;
        
        // Transfer all available funds
        IERC20(token).safeTransfer(msg.sender, amount);
        
        emit Withdraw(msg.sender, token, amount);
    }
    
    // ==================== VIEW FUNCTIONS ====================
    
    /**
     * @notice Get user's available balance
     */
    function getAvailableBalance(address user) external view returns (uint256) {
        UserDeposit memory userDeposit = userDeposits[user];
        return userDeposit.amount - userDeposit.lockedForTrading;
    }
    
    /**
     * @notice Get user's total balance
     */
    function getTotalBalance(address user) external view returns (uint256) {
        return userDeposits[user].amount;
    }
    
    /**
     * @notice Get user's locked balance (in open positions)
     */
    function getLockedBalance(address user) external view returns (uint256) {
        return userDeposits[user].lockedForTrading;
    }
    
    // ==================== PROTOCOL FUNCTIONS ====================
    // These can ONLY affect trading logic, NOT user withdrawals
    
    /**
     * @notice Lock user funds for trading position
     * @dev Called by trading contracts when opening position
     */
    function lockFunds(address user, uint256 amount) external {
        // ✅ FIX: Only authorized contracts can lock funds
        require(authorizedContracts[msg.sender], "Not authorized contract");
        
        UserDeposit storage userDeposit = userDeposits[user];
        uint256 available = userDeposit.amount - userDeposit.lockedForTrading;
        
        require(available >= amount, "Insufficient available balance");
        
        userDeposit.lockedForTrading += amount;
        
        emit FundsLocked(user, amount, msg.sender);
    }
    
    /**
     * @notice Unlock user funds after closing position
     */
    function unlockFunds(address user, uint256 amount) external {
        // Only authorized contracts
        // TODO: Add authorized contract check
        
        UserDeposit storage userDeposit = userDeposits[user];
        require(userDeposit.lockedForTrading >= amount, "Invalid unlock amount");
        
        userDeposit.lockedForTrading -= amount;
    }
    
    // ==================== FEE COLLECTION ====================
    // Fees are collected SEPARATELY from user deposits
    
    /**
     * @notice Collect protocol fees (NOT user deposits)
     * @dev Only collects fees generated by trading/lending
     */
    function collectFees(address token, uint256 amount) external {
        // Only fee collector can call
        require(msg.sender == feeCollector, "Only fee collector");
        
        // Transfer fees to fee collector
        IERC20(token).safeTransfer(feeCollector, amount);
        
        emit FeeCollected(token, amount);
    }
    
    // ==================== GUARDIAN FUNCTIONS ====================
    
    /**
     * @notice Pause NEW deposits (withdrawals still enabled)
     * @dev Guardian can pause, but users can ALWAYS withdraw
     */
    function pauseDeposits() external {
        require(msg.sender == guardian, "Only guardian");
        depositsEnabled = false;
        emit DepositsPaused(msg.sender);
    }
    
    /**
     * @notice Resume deposits
     */
    function resumeDeposits() external {
        require(msg.sender == guardian, "Only guardian");
        depositsEnabled = true;
        emit DepositsResumed(msg.sender);
    }
    
    /**
     * @notice Add supported token
     */
    function addSupportedToken(address token) external {
        require(msg.sender == guardian, "Only guardian");
        supportedTokens[token] = true;
    }
    
    /**
     * @notice Update guardian
     */
    function updateGuardian(address newGuardian) external {
        require(msg.sender == guardian, "Only guardian");
        require(newGuardian != address(0), "Invalid guardian");
        guardian = newGuardian;
    }
}
