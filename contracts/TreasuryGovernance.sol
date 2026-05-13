// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title TreasuryGovernance
 * @notice Multi-tier treasury system như các protocol lớn (Uniswap, Aave, Compound)
 *
 * ARCHITECTURE:
 * ============
 *
 * Layer 1: OPERATIONAL (Hot Wallet - Automated)
 * - Automated operations: Fee collection, rewards distribution
 * - Daily spending limit: $10,000
 * - NO multisig required
 * - Instant execution
 *
 * Layer 2: TREASURY MANAGER (Warm Wallet)
 * - Medium operations: Rebalancing, yield farming
 * - Spending limit: $100,000/week
 * - Single approval from manager
 * - 1 hour timelock
 *
 * Layer 3: GOVERNANCE (Cold Wallet - Multisig)
 * - Critical operations: Protocol upgrades, large transfers
 * - No spending limit
 * - Requires 2/3 multisig approval
 * - 24-48 hour timelock
 *
 * EXAMPLES FROM REAL PROTOCOLS:
 * =============================
 *
 * Uniswap:
 * - Operational: Automated via Gelato (fee collection)
 * - Medium: Treasury Committee (single signer, $500k limit)
 * - Large: 2/4 multisig + 2 day timelock
 *
 * Aave:
 * - Operational: Guardian (instant, limited)
 * - Medium: Short Executor (1 day timelock)
 * - Large: Long Executor (7 day timelock + multisig)
 *
 * Compound:
 * - Operational: Automated keepers
 * - Medium: Timelock Controller
 * - Large: Governor Bravo (voting + 2 day delay)
 */
contract TreasuryGovernance is AccessControl, ReentrancyGuard {
    // ==================== ROLES ====================

    bytes32 public constant OPERATIONAL_ROLE = keccak256("OPERATIONAL_ROLE");
    bytes32 public constant TREASURY_MANAGER_ROLE =
        keccak256("TREASURY_MANAGER_ROLE");
    bytes32 public constant EMERGENCY_ROLE = keccak256("EMERGENCY_ROLE");
    // ADMIN_ROLE = DEFAULT_ADMIN_ROLE (Gnosis Safe multisig)

    // ==================== STRUCTS ====================

    struct SpendingLimit {
        uint256 dailyLimit; // Operational limit
        uint256 weeklyLimit; // Manager limit
        uint256 dailySpent; // Tracked
        uint256 weeklySpent; // Tracked
        uint256 lastDayReset; // Timestamp
        uint256 lastWeekReset; // Timestamp
    }

    struct PendingTransaction {
        address to;
        uint256 amount;
        bytes data;
        uint256 scheduledTime;
        bool executed;
        uint256 approvals;
        mapping(address => bool) hasApproved;
    }

    // ==================== STATE ====================

    SpendingLimit public spendingLimit;
    mapping(uint256 => PendingTransaction) public pendingTxs;
    uint256 public pendingTxCount;

    uint256 public constant OPERATIONAL_DAILY_LIMIT = 10_000 ether; // $10k in stables
    uint256 public constant MANAGER_WEEKLY_LIMIT = 100_000 ether; // $100k in stables
    uint256 public constant TIMELOCK_DURATION = 1 hours; // Manager timelock
    uint256 public constant GOVERNANCE_TIMELOCK = 24 hours; // Multisig timelock

    // Operational wallet (Hot) - Gelato/Bot
    address public operationalWallet;
    // Treasury manager (Warm) - Single trusted party
    address public treasuryManager;
    // Gnosis Safe (Cold) - Multisig 2/3
    address public gnosisSafe;

    bool public paused;

    // ==================== EVENTS ====================

    event OperationalTransfer(
        address indexed to,
        uint256 amount,
        string reason
    );
    event ManagerTransferScheduled(
        uint256 indexed txId,
        address to,
        uint256 amount
    );
    event ManagerTransferExecuted(uint256 indexed txId);
    event GovernanceTransferScheduled(
        uint256 indexed txId,
        address to,
        uint256 amount
    );
    event GovernanceTransferApproved(uint256 indexed txId, address approver);
    event GovernanceTransferExecuted(uint256 indexed txId);
    event EmergencyPause(address indexed by);
    event EmergencyUnpause(address indexed by);

    // ==================== CONSTRUCTOR ====================

    constructor(
        address _operationalWallet,
        address _treasuryManager,
        address _gnosisSafe
    ) {
        operationalWallet = _operationalWallet;
        treasuryManager = _treasuryManager;
        gnosisSafe = _gnosisSafe;

        // Setup roles
        _grantRole(DEFAULT_ADMIN_ROLE, _gnosisSafe);
        _grantRole(OPERATIONAL_ROLE, _operationalWallet);
        _grantRole(TREASURY_MANAGER_ROLE, _treasuryManager);
        _grantRole(EMERGENCY_ROLE, _gnosisSafe);

        // Initialize spending limits
        spendingLimit.dailyLimit = OPERATIONAL_DAILY_LIMIT;
        spendingLimit.weeklyLimit = MANAGER_WEEKLY_LIMIT;
        spendingLimit.lastDayReset = block.timestamp;
        spendingLimit.lastWeekReset = block.timestamp;
    }

    // ==================== LAYER 1: OPERATIONAL (INSTANT) ====================

    /**
     * @notice Instant transfer for automated operations
     * @dev Used by Gelato/bots for:
     *      - Fee collection every 1 hour
     *      - Rewards distribution every 24 hours
     *      - Auto-compounding every 12 hours
     *
     * NO MULTISIG NEEDED - Under daily limit
     */
    function operationalTransfer(
        address to,
        uint256 amount,
        string memory reason
    ) external onlyRole(OPERATIONAL_ROLE) nonReentrant whenNotPaused {
        _resetLimitsIfNeeded();

        require(
            spendingLimit.dailySpent + amount <= spendingLimit.dailyLimit,
            "TreasuryGovernance: Exceeds daily operational limit"
        );

        spendingLimit.dailySpent += amount;

        (bool success, ) = to.call{value: amount}("");
        require(success, "TreasuryGovernance: Transfer failed");

        emit OperationalTransfer(to, amount, reason);
    }

    /**
     * @notice Transfer ERC20 tokens (operational)
     */
    function operationalTransferToken(
        address token,
        address to,
        uint256 amount,
        string memory reason
    ) external onlyRole(OPERATIONAL_ROLE) nonReentrant whenNotPaused {
        _resetLimitsIfNeeded();

        // Assume stablecoin = 1:1 USD for limit calculation
        require(
            spendingLimit.dailySpent + amount <= spendingLimit.dailyLimit,
            "TreasuryGovernance: Exceeds daily operational limit"
        );

        spendingLimit.dailySpent += amount;

        // ✅ STRIX FIX: Check external call return value
        require(
            IERC20(token).transfer(to, amount),
            "Operational transfer failed"
        );

        emit OperationalTransfer(to, amount, reason);
    }

    // ==================== LAYER 2: TREASURY MANAGER (TIMELOCK) ====================

    /**
     * @notice Schedule medium-sized transfer (under weekly limit)
     * @dev Used for:
     *      - Rebalancing assets
     *      - Yield farming deposits
     *      - Protocol integrations
     *
     * SINGLE APPROVAL + 1 HOUR TIMELOCK
     */
    function scheduleManagerTransfer(
        address to,
        uint256 amount,
        bytes memory data
    ) external onlyRole(TREASURY_MANAGER_ROLE) whenNotPaused returns (uint256) {
        _resetLimitsIfNeeded();

        require(
            spendingLimit.weeklySpent + amount <= spendingLimit.weeklyLimit,
            "TreasuryGovernance: Exceeds weekly manager limit"
        );

        uint256 txId = pendingTxCount++;
        PendingTransaction storage tx = pendingTxs[txId];

        tx.to = to;
        tx.amount = amount;
        tx.data = data;
        tx.scheduledTime = block.timestamp + TIMELOCK_DURATION;
        tx.executed = false;
        tx.approvals = 0;

        emit ManagerTransferScheduled(txId, to, amount);

        return txId;
    }

    /**
     * @notice Execute scheduled manager transfer (after timelock)
     */
    function executeManagerTransfer(
        uint256 txId
    ) external onlyRole(TREASURY_MANAGER_ROLE) nonReentrant whenNotPaused {
        PendingTransaction storage tx = pendingTxs[txId];

        require(!tx.executed, "TreasuryGovernance: Already executed");
        require(
            block.timestamp >= tx.scheduledTime,
            "TreasuryGovernance: Timelock not expired"
        );

        _resetLimitsIfNeeded();
        spendingLimit.weeklySpent += tx.amount;

        tx.executed = true;

        (bool success, ) = tx.to.call{value: tx.amount}(tx.data);
        require(success, "TreasuryGovernance: Execution failed");

        emit ManagerTransferExecuted(txId);
    }

    // ==================== LAYER 3: GOVERNANCE (MULTISIG + LONG TIMELOCK) ====================

    /**
     * @notice Schedule large transfer (requires multisig)
     * @dev Used for:
     *      - Protocol upgrades
     *      - Large treasury movements (> $100k)
     *      - Emergency fund allocation
     *
     * REQUIRES 2/3 GNOSIS SAFE + 24 HOUR TIMELOCK
     */
    function scheduleGovernanceTransfer(
        address to,
        uint256 amount,
        bytes memory data
    ) external onlyRole(DEFAULT_ADMIN_ROLE) whenNotPaused returns (uint256) {
        uint256 txId = pendingTxCount++;
        PendingTransaction storage tx = pendingTxs[txId];

        tx.to = to;
        tx.amount = amount;
        tx.data = data;
        tx.scheduledTime = block.timestamp + GOVERNANCE_TIMELOCK;
        tx.executed = false;
        tx.approvals = 0;

        emit GovernanceTransferScheduled(txId, to, amount);

        return txId;
    }

    /**
     * @notice Approve governance transfer (multisig)
     */
    function approveGovernanceTransfer(
        uint256 txId
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        PendingTransaction storage tx = pendingTxs[txId];

        require(!tx.executed, "TreasuryGovernance: Already executed");
        require(
            !tx.hasApproved[msg.sender],
            "TreasuryGovernance: Already approved"
        );

        tx.hasApproved[msg.sender] = true;
        tx.approvals++;

        emit GovernanceTransferApproved(txId, msg.sender);
    }

    /**
     * @notice Execute governance transfer (after approvals + timelock)
     */
    function executeGovernanceTransfer(
        uint256 txId
    ) external onlyRole(DEFAULT_ADMIN_ROLE) nonReentrant {
        PendingTransaction storage tx = pendingTxs[txId];

        require(!tx.executed, "TreasuryGovernance: Already executed");
        require(tx.approvals >= 2, "TreasuryGovernance: Needs 2/3 approvals");
        require(
            block.timestamp >= tx.scheduledTime,
            "TreasuryGovernance: Timelock not expired"
        );

        tx.executed = true;

        (bool success, ) = tx.to.call{value: tx.amount}(tx.data);
        require(success, "TreasuryGovernance: Execution failed");

        emit GovernanceTransferExecuted(txId);
    }

    // ==================== EMERGENCY ====================

    /**
     * @notice Emergency pause (instant)
     */
    function pause() external onlyRole(EMERGENCY_ROLE) {
        paused = true;
        emit EmergencyPause(msg.sender);
    }

    /**
     * @notice Unpause (requires multisig)
     */
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        paused = false;
        emit EmergencyUnpause(msg.sender);
    }

    // ==================== INTERNAL ====================

    function _resetLimitsIfNeeded() internal {
        // Reset daily limit
        if (block.timestamp >= spendingLimit.lastDayReset + 1 days) {
            spendingLimit.dailySpent = 0;
            spendingLimit.lastDayReset = block.timestamp;
        }

        // Reset weekly limit
        if (block.timestamp >= spendingLimit.lastWeekReset + 7 days) {
            spendingLimit.weeklySpent = 0;
            spendingLimit.lastWeekReset = block.timestamp;
        }
    }

    // ==================== MODIFIERS ====================

    modifier whenNotPaused() {
        require(!paused, "TreasuryGovernance: Paused");
        _;
    }

    // ==================== RECEIVE ====================

    receive() external payable {}
}
