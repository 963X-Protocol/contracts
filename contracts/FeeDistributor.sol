// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title FeeDistributor
 * @notice Automatically splits all protocol fees according to 60/30/10 rule
 * @dev Called by trading contracts when fees are collected
 *
 * Distribution:
 * - 60% → Treasury (operations, development, marketing)
 * - 30% → Insurance Fund (cover bad debt)
 * - 10% → Buyback Engine (X963 buyback & burn)
 */
contract FeeDistributor is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ========== CONSTANTS ==========

    uint256 public constant TREASURY_SHARE = 6000; // 60%
    uint256 public constant INSURANCE_SHARE = 3000; // 30%
    uint256 public constant BUYBACK_SHARE = 1000; // 10%
    uint256 public constant BASIS_POINTS = 10000; // 100%

    // ========== STATE VARIABLES ==========

    address public usdb; // USDB token
    address public treasuryVault; // Treasury address
    address public insuranceFund; // Insurance fund address
    address public buybackEngine; // Buyback engine address

    // Accumulated amounts per destination
    uint256 public treasuryAccumulated;
    uint256 public insuranceAccumulated;
    uint256 public buybackAccumulated;

    // Total distributed
    uint256 public totalDistributed;

    // Minimum amount to trigger distribution
    uint256 public minDistributionAmount = 1000e18; // 1000 USDB

    // ========== EVENTS ==========

    event FeesDistributed(
        uint256 totalAmount,
        uint256 toTreasury,
        uint256 toInsurance,
        uint256 toBuyback
    );

    event AddressUpdated(
        string indexed role,
        address oldAddress,
        address newAddress
    );

    // ========== CONSTRUCTOR ==========

    constructor(
        address _usdb,
        address _treasury,
        address _insurance,
        address _buyback
    ) {
        require(_usdb != address(0), "Invalid USDB");
        require(_treasury != address(0), "Invalid treasury");
        require(_insurance != address(0), "Invalid insurance");
        require(_buyback != address(0), "Invalid buyback");

        usdb = _usdb;
        treasuryVault = _treasury;
        insuranceFund = _insurance;
        buybackEngine = _buyback;
    }

    // ========== MAIN FUNCTION ==========

    /**
     * @notice Distribute fees according to 60/30/10 split
     * @param amount Total fee amount to distribute
     * @dev Called by trading contracts or manually
     */
    function distributeFees(uint256 amount) external nonReentrant {
        require(amount > 0, "Zero amount");

        // Calculate splits
        uint256 treasuryAmount = (amount * TREASURY_SHARE) / BASIS_POINTS;
        uint256 insuranceAmount = (amount * INSURANCE_SHARE) / BASIS_POINTS;
        uint256 buybackAmount = amount - treasuryAmount - insuranceAmount; // Remainder to avoid rounding issues

        // Transfer to each destination
        IERC20(usdb).safeTransfer(treasuryVault, treasuryAmount);
        IERC20(usdb).safeTransfer(insuranceFund, insuranceAmount);
        IERC20(usdb).safeTransfer(buybackEngine, buybackAmount);

        // Update tracking
        treasuryAccumulated += treasuryAmount;
        insuranceAccumulated += insuranceAmount;
        buybackAccumulated += buybackAmount;
        totalDistributed += amount;

        emit FeesDistributed(
            amount,
            treasuryAmount,
            insuranceAmount,
            buybackAmount
        );
    }

    /**
     * @notice Check if pending fees should be distributed
     */
    function shouldDistribute() external view returns (bool) {
        uint256 balance = IERC20(usdb).balanceOf(address(this));
        return balance >= minDistributionAmount;
    }

    /**
     * @notice Get pending fees waiting for distribution
     */
    function getPendingFees() external view returns (uint256) {
        return IERC20(usdb).balanceOf(address(this));
    }

    // ========== VIEW FUNCTIONS ==========

    /**
     * @notice Get distribution statistics
     */
    function getStats()
        external
        view
        returns (
            uint256 _totalDistributed,
            uint256 _treasuryTotal,
            uint256 _insuranceTotal,
            uint256 _buybackTotal,
            uint256 _pending
        )
    {
        return (
            totalDistributed,
            treasuryAccumulated,
            insuranceAccumulated,
            buybackAccumulated,
            IERC20(usdb).balanceOf(address(this))
        );
    }

    // ========== ADMIN FUNCTIONS ==========

    function updateTreasuryVault(address _treasury) external onlyOwner {
        require(_treasury != address(0), "Invalid address");
        address old = treasuryVault;
        treasuryVault = _treasury;
        emit AddressUpdated("treasury", old, _treasury);
    }

    function updateInsuranceFund(address _insurance) external onlyOwner {
        require(_insurance != address(0), "Invalid address");
        address old = insuranceFund;
        insuranceFund = _insurance;
        emit AddressUpdated("insurance", old, _insurance);
    }

    function updateBuybackEngine(address _buyback) external onlyOwner {
        require(_buyback != address(0), "Invalid address");
        address old = buybackEngine;
        buybackEngine = _buyback;
        emit AddressUpdated("buyback", old, _buyback);
    }

    function setMinDistributionAmount(uint256 _amount) external onlyOwner {
        minDistributionAmount = _amount;
    }
}
