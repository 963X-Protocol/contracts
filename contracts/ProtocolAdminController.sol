// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/Pausable.sol";

/**
 * @title ProtocolAdminController
 * @notice Central admin controller for ALL products in 963X ecosystem
 * @dev Manages operations WITHOUT interfering with automated financial systems
 */
contract ProtocolAdminController is AccessControl, Pausable {
    bytes32 public constant SUPER_ADMIN = keccak256("SUPER_ADMIN");
    bytes32 public constant PRODUCT_ADMIN = keccak256("PRODUCT_ADMIN");
    bytes32 public constant EMERGENCY_ADMIN = keccak256("EMERGENCY_ADMIN");
    bytes32 public constant FINANCIAL_VIEWER = keccak256("FINANCIAL_VIEWER");
    
    // Product registry
    struct ProductInfo {
        address productAddress;
        string productName;
        string productType; // "PerpDEX", "Lending", "Staking", "Vault", "AMM"
        bool isActive;
        uint256 totalValueLocked; // Updated by products
        uint256 totalRevenue; // Updated by products
        uint256 registeredAt;
    }
    
    mapping(bytes32 => ProductInfo) public products; // productId => ProductInfo
    bytes32[] public productIds;
    
    // Emergency controls (does NOT affect financial automation)
    mapping(bytes32 => bool) public productPaused; // productId => paused
    
    // Financial snapshot (READ-ONLY for admin)
    struct FinancialSnapshot {
        uint256 timestamp;
        uint256 totalTVL;
        uint256 totalRevenue;
        uint256 totalUsers;
        mapping(bytes32 => uint256) productTVL;
        mapping(bytes32 => uint256) productRevenue;
    }
    
    mapping(uint256 => FinancialSnapshot) public snapshots; // snapshotId => snapshot
    uint256 public snapshotCount;
    
    // Events
    event ProductRegistered(bytes32 indexed productId, address productAddress, string productName, string productType);
    event ProductUpdated(bytes32 indexed productId, bool isActive);
    event ProductPaused(bytes32 indexed productId, string reason);
    event ProductUnpaused(bytes32 indexed productId);
    event FinancialSnapshotTaken(uint256 indexed snapshotId, uint256 totalTVL, uint256 totalRevenue);
    event EmergencyActionExecuted(bytes32 indexed productId, string action, address executor);
    
    constructor() {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(SUPER_ADMIN, msg.sender);
        _grantRole(EMERGENCY_ADMIN, msg.sender);
    }
    
    // ========== PRODUCT MANAGEMENT ==========
    
    /**
     * @notice Register a new product in the ecosystem
     * @param _productId Unique identifier for the product
     * @param _productAddress Contract address of the product
     * @param _productName Human-readable name
     * @param _productType Type of product
     */
    function registerProduct(
        bytes32 _productId,
        address _productAddress,
        string memory _productName,
        string memory _productType
    ) external onlyRole(SUPER_ADMIN) {
        require(_productAddress != address(0), "Invalid address");
        require(products[_productId].productAddress == address(0), "Product already registered");
        
        products[_productId] = ProductInfo({
            productAddress: _productAddress,
            productName: _productName,
            productType: _productType,
            isActive: true,
            totalValueLocked: 0,
            totalRevenue: 0,
            registeredAt: block.timestamp
        });
        
        productIds.push(_productId);
        
        emit ProductRegistered(_productId, _productAddress, _productName, _productType);
    }
    
    /**
     * @notice Update product status (active/inactive)
     * @dev Does NOT affect financial operations, only admin visibility
     */
    function setProductActive(bytes32 _productId, bool _isActive) external onlyRole(PRODUCT_ADMIN) {
        require(products[_productId].productAddress != address(0), "Product not found");
        products[_productId].isActive = _isActive;
        emit ProductUpdated(_productId, _isActive);
    }
    
    /**
     * @notice Update product financial data (called by products themselves)
     * @dev Products call this to report their TVL/revenue
     */
    function updateProductFinancials(
        bytes32 _productId,
        uint256 _tvl,
        uint256 _revenue
    ) external {
        require(msg.sender == products[_productId].productAddress, "Only product can update");
        products[_productId].totalValueLocked = _tvl;
        products[_productId].totalRevenue = _revenue;
    }
    
    // ========== EMERGENCY CONTROLS ==========
    
    /**
     * @notice Pause a product in emergency (does NOT stop financial automation)
     * @dev Only stops NEW user interactions, existing positions continue
     */
    function pauseProduct(bytes32 _productId, string memory _reason) external onlyRole(EMERGENCY_ADMIN) {
        require(products[_productId].productAddress != address(0), "Product not found");
        productPaused[_productId] = true;
        emit ProductPaused(_productId, _reason);
    }
    
    /**
     * @notice Unpause a product
     */
    function unpauseProduct(bytes32 _productId) external onlyRole(EMERGENCY_ADMIN) {
        productPaused[_productId] = false;
        emit ProductUnpaused(_productId);
    }
    
    /**
     * @notice Emergency pause entire protocol
     */
    function pauseProtocol() external onlyRole(EMERGENCY_ADMIN) {
        _pause();
    }
    
    /**
     * @notice Unpause entire protocol
     */
    function unpauseProtocol() external onlyRole(EMERGENCY_ADMIN) {
        _unpause();
    }
    
    // ========== FINANCIAL DASHBOARD (READ-ONLY) ==========
    
    /**
     * @notice Take a snapshot of all financial data
     * @dev Aggregates data from all registered products
     */
    function takeFinancialSnapshot() external onlyRole(FINANCIAL_VIEWER) returns (uint256 snapshotId) {
        snapshotId = snapshotCount++;
        FinancialSnapshot storage snapshot = snapshots[snapshotId];
        
        snapshot.timestamp = block.timestamp;
        
        uint256 totalTVL = 0;
        uint256 totalRevenue = 0;
        
        for (uint256 i = 0; i < productIds.length; i++) {
            bytes32 productId = productIds[i];
            ProductInfo memory product = products[productId];
            
            if (product.isActive) {
                totalTVL += product.totalValueLocked;
                totalRevenue += product.totalRevenue;
                
                snapshot.productTVL[productId] = product.totalValueLocked;
                snapshot.productRevenue[productId] = product.totalRevenue;
            }
        }
        
        snapshot.totalTVL = totalTVL;
        snapshot.totalRevenue = totalRevenue;
        
        emit FinancialSnapshotTaken(snapshotId, totalTVL, totalRevenue);
    }
    
    /**
     * @notice Get aggregated financial metrics across all products
     */
    function getAggregatedFinancials() external view returns (
        uint256 totalTVL,
        uint256 totalRevenue,
        uint256 activeProducts
    ) {
        for (uint256 i = 0; i < productIds.length; i++) {
            bytes32 productId = productIds[i];
            ProductInfo memory product = products[productId];
            
            if (product.isActive) {
                totalTVL += product.totalValueLocked;
                totalRevenue += product.totalRevenue;
                activeProducts++;
            }
        }
    }
    
    /**
     * @notice Get product list
     */
    function getProductIds() external view returns (bytes32[] memory) {
        return productIds;
    }
    
    /**
     * @notice Get product details
     */
    function getProductInfo(bytes32 _productId) external view returns (ProductInfo memory) {
        return products[_productId];
    }
    
    /**
     * @notice Check if product is paused
     */
    function isProductPaused(bytes32 _productId) external view returns (bool) {
        return productPaused[_productId];
    }
    
    /**
     * @notice Get snapshot TVL for a product
     */
    function getSnapshotProductTVL(uint256 _snapshotId, bytes32 _productId) external view returns (uint256) {
        return snapshots[_snapshotId].productTVL[_productId];
    }
    
    /**
     * @notice Get snapshot revenue for a product
     */
    function getSnapshotProductRevenue(uint256 _snapshotId, bytes32 _productId) external view returns (uint256) {
        return snapshots[_snapshotId].productRevenue[_productId];
    }
}
