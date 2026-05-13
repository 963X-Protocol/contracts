// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/**
 * @title PerpDEXSettlement
 * @notice MINIMAL on-chain contract for Hyperliquid-style architecture
 * @dev Core logic is OFF-CHAIN - this only handles settlements
 *
 * Architecture:
 * - Order matching = OFF-CHAIN (private matching engine)
 * - Risk management = OFF-CHAIN (private liquidation bot)
 * - This contract = Settlement only (cannot be cloned effectively)
 */
contract PerpDEXSettlement is Ownable, EIP712, ReentrancyGuard {
    using ECDSA for bytes32;
    using SafeERC20 for IERC20;

    // ============================================================
    // STORAGE
    // ============================================================

    IERC20 public immutable collateralToken;

    // User balances
    mapping(address => uint256) public balances;

    // Open positions: user => marketId => Position
    mapping(address => mapping(bytes32 => Position)) public positions;

    // Market configurations
    mapping(bytes32 => Market) public markets;
    bytes32[] public marketList;

    // Operator = off-chain engine (has permission to settle)
    address public operator;

    // Liquidator bots
    mapping(address => bool) public liquidators;

    // Nonces for order replay protection
    mapping(address => uint256) public nonces;

    // ============================================================
    // STRUCTS
    // ============================================================

    struct Position {
        int256 size; // Positive = long, negative = short
        uint256 margin; // Collateral locked
        uint256 entryPrice; // Average entry price (6 decimals)
        uint256 leverage; // Current leverage
        int256 unrealizedPnL; // Updated by operator
        uint256 lastUpdate; // Timestamp
    }

    struct Market {
        string symbol; // "BTC/USD"
        uint256 maxLeverage; // Max allowed leverage
        uint256 maxOpenInterest; // Max total OI
        uint256 currentOI; // Current open interest
        bool active;
    }

    struct Order {
        address trader;
        bytes32 marketId;
        bool isLong; // true = long, false = short
        uint256 size; // Position size (6 decimals)
        uint256 margin; // Collateral amount
        uint256 leverage; // Leverage
        uint256 triggerPrice; // 0 = market order, >0 = limit/stop
        uint256 deadline; // Order expiry
        uint256 nonce; // Replay protection
    }

    struct Trade {
        address trader;
        bytes32 marketId;
        bool isLong;
        uint256 size;
        uint256 price; // Execution price
        uint256 margin;
        uint256 leverage;
        int256 realizedPnL; // P&L from closing
    }

    // ============================================================
    // EVENTS
    // ============================================================

    event Deposited(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event OrdersSettled(uint256 tradeCount, uint256 gasUsed);
    event PositionUpdated(
        address indexed user,
        bytes32 indexed marketId,
        int256 newSize,
        uint256 margin
    );
    event PositionLiquidated(
        address indexed user,
        bytes32 indexed marketId,
        uint256 liquidationPrice
    );
    event MarketCreated(bytes32 indexed marketId, string symbol);
    event OperatorChanged(address indexed newOperator);

    // ============================================================
    // EIP-712 TYPEHASH
    // ============================================================

    bytes32 public constant ORDER_TYPEHASH =
        keccak256(
            "Order(address trader,bytes32 marketId,bool isLong,uint256 size,uint256 margin,uint256 leverage,uint256 triggerPrice,uint256 deadline,uint256 nonce)"
        );

    // ============================================================
    // CONSTRUCTOR
    // ============================================================

    constructor(
        address _collateralToken,
        address _operator
    ) EIP712("SunbitPerpDEX", "1") {
        _transferOwnership(msg.sender);
        collateralToken = IERC20(_collateralToken);
        operator = _operator;
    }

    // ============================================================
    // DEPOSIT / WITHDRAW (User Functions)
    // ============================================================

    function deposit(uint256 amount) external nonReentrant {
        require(amount > 0, "Zero amount");

        collateralToken.safeTransferFrom(msg.sender, address(this), amount);
        balances[msg.sender] += amount;

        emit Deposited(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        require(amount > 0, "Zero amount");
        require(balances[msg.sender] >= amount, "Insufficient balance");

        // Check no locked margin
        uint256 totalMargin = _getTotalMargin(msg.sender);
        require(balances[msg.sender] - totalMargin >= amount, "Margin locked");

        balances[msg.sender] -= amount;
        collateralToken.safeTransfer(msg.sender, amount);

        emit Withdrawn(msg.sender, amount);
    }

    // ============================================================
    // SETTLEMENT (Operator Only - Called by Off-Chain Engine)
    // ============================================================

    /**
     * @notice Settle matched orders from off-chain engine
     * @dev Only operator can call - this is the bridge between off/on chain
     * @param orders Array of signed orders
     * @param signatures EIP-712 signatures
     * @param trades Matched trades to execute
     */
    function settleOrders(
        Order[] calldata orders,
        bytes[] calldata signatures,
        Trade[] calldata trades
    ) external onlyOperator {
        uint256 gasStart = gasleft();

        require(orders.length == signatures.length, "Length mismatch");

        // 1. Verify all signatures
        for (uint256 i = 0; i < orders.length; i++) {
            require(
                _verifyOrder(orders[i], signatures[i]),
                "Invalid signature"
            );
            require(orders[i].deadline >= block.timestamp, "Order expired");
            require(
                nonces[orders[i].trader] == orders[i].nonce,
                "Invalid nonce"
            );
            nonces[orders[i].trader]++;
        }

        // 2. Execute all trades
        for (uint256 i = 0; i < trades.length; i++) {
            _executeTrade(trades[i]);
        }

        uint256 gasUsed = gasStart - gasleft();
        emit OrdersSettled(trades.length, gasUsed);
    }

    /**
     * @notice Update positions with unrealized P&L (called by operator)
     * @dev Off-chain engine calculates P&L, sends batch update
     */
    function updateUnrealizedPnL(
        address[] calldata users,
        bytes32[] calldata marketIds,
        int256[] calldata pnls
    ) external onlyOperator {
        require(
            users.length == marketIds.length && users.length == pnls.length,
            "Length mismatch"
        );

        for (uint256 i = 0; i < users.length; i++) {
            Position storage pos = positions[users[i]][marketIds[i]];
            if (pos.size != 0) {
                pos.unrealizedPnL = pnls[i];
                pos.lastUpdate = block.timestamp;
            }
        }
    }

    // ============================================================
    // LIQUIDATION (Liquidator Only)
    // ============================================================

    /**
     * @notice Liquidate underwater position
     * @dev Off-chain liquidation bot monitors positions, calls this when triggered
     */
    function liquidate(
        address user,
        bytes32 marketId,
        uint256 currentPrice
    ) external onlyLiquidator {
        Position storage pos = positions[user][marketId];
        require(pos.size != 0, "No position");

        // Check if liquidatable (margin ratio < maintenance margin)
        int256 pnl = _calculatePnL(pos, currentPrice);
        int256 equity = int256(pos.margin) + pnl;

        uint256 maintenanceMargin = (pos.margin * 5) / 100; // 5% maintenance
        require(equity < int256(maintenanceMargin), "Not liquidatable");

        // Close position
        markets[marketId].currentOI -= _abs(pos.size);

        // Liquidation penalty to insurance fund
        uint256 penalty = (pos.margin * 5) / 100; // 5% to insurance
        if (equity > 0) {
            balances[user] += uint256(equity) - penalty;
        }

        emit PositionLiquidated(user, marketId, currentPrice);

        // Clear position
        delete positions[user][marketId];
    }

    // ============================================================
    // INTERNAL FUNCTIONS
    // ============================================================

    function _executeTrade(Trade memory trade) internal {
        Position storage pos = positions[trade.trader][trade.marketId];
        Market storage market = markets[trade.marketId];

        require(market.active, "Market inactive");
        require(trade.leverage <= market.maxLeverage, "Leverage too high");

        // Check balance
        require(balances[trade.trader] >= trade.margin, "Insufficient balance");

        int256 sizeDelta = trade.isLong
            ? int256(trade.size)
            : -int256(trade.size);

        if (pos.size == 0) {
            // New position
            pos.size = sizeDelta;
            pos.margin = trade.margin;
            pos.entryPrice = trade.price;
            pos.leverage = trade.leverage;
            balances[trade.trader] -= trade.margin;

            // Update OI
            market.currentOI += trade.size;
            require(
                market.currentOI <= market.maxOpenInterest,
                "Max OI reached"
            );
        } else if ((pos.size > 0) == trade.isLong) {
            // Increase position
            uint256 newSize = _abs(pos.size) + trade.size;
            pos.entryPrice =
                (pos.entryPrice * _abs(pos.size) + trade.price * trade.size) /
                newSize;
            pos.size = trade.isLong ? int256(newSize) : -int256(newSize);
            pos.margin += trade.margin;
            balances[trade.trader] -= trade.margin;
            market.currentOI += trade.size;
        } else {
            // Reduce or flip position
            if (trade.size >= _abs(pos.size)) {
                // Close or flip
                int256 pnl = _calculatePnL(pos, trade.price);
                uint256 remainingMargin = pos.margin;

                if (pnl > 0) {
                    balances[trade.trader] += remainingMargin + uint256(pnl);
                } else {
                    uint256 loss = uint256(-pnl);
                    if (loss < remainingMargin) {
                        balances[trade.trader] += remainingMargin - loss;
                    }
                }

                market.currentOI -= _abs(pos.size);

                // If flip, create new position
                if (trade.size > _abs(pos.size)) {
                    uint256 flipSize = trade.size - _abs(pos.size);
                    pos.size = trade.isLong
                        ? int256(flipSize)
                        : -int256(flipSize);
                    pos.margin = trade.margin;
                    pos.entryPrice = trade.price;
                    pos.leverage = trade.leverage;
                    balances[trade.trader] -= trade.margin;
                    market.currentOI += flipSize;
                } else {
                    // Full close
                    delete positions[trade.trader][trade.marketId];
                }
            } else {
                // Partial close
                uint256 closeSize = trade.size;
                int256 pnl = _calculatePnL(pos, trade.price);
                int256 partialPnL = (pnl * int256(closeSize)) /
                    int256(_abs(pos.size));

                uint256 returnMargin = (pos.margin * closeSize) /
                    _abs(pos.size);

                if (partialPnL > 0) {
                    balances[trade.trader] +=
                        returnMargin +
                        uint256(partialPnL);
                } else {
                    uint256 loss = uint256(-partialPnL);
                    if (loss < returnMargin) {
                        balances[trade.trader] += returnMargin - loss;
                    }
                }

                pos.size = trade.isLong
                    ? pos.size + int256(closeSize)
                    : pos.size - int256(closeSize);
                pos.margin -= returnMargin;
                market.currentOI -= closeSize;
            }
        }

        pos.lastUpdate = block.timestamp;
        emit PositionUpdated(
            trade.trader,
            trade.marketId,
            pos.size,
            pos.margin
        );
    }

    function _calculatePnL(
        Position memory pos,
        uint256 currentPrice
    ) internal pure returns (int256) {
        if (pos.size == 0) return 0;

        int256 priceDelta = int256(currentPrice) - int256(pos.entryPrice);
        return (priceDelta * pos.size) / 1e6;
    }

    function _verifyOrder(
        Order calldata order,
        bytes calldata signature
    ) internal view returns (bool) {
        bytes32 structHash = keccak256(
            abi.encode(
                ORDER_TYPEHASH,
                order.trader,
                order.marketId,
                order.isLong,
                order.size,
                order.margin,
                order.leverage,
                order.triggerPrice,
                order.deadline,
                order.nonce
            )
        );

        bytes32 digest = _hashTypedDataV4(structHash);
        address signer = digest.recover(signature);

        return signer == order.trader;
    }

    function _getTotalMargin(
        address user
    ) internal view returns (uint256 total) {
        for (uint256 i = 0; i < marketList.length; i++) {
            total += positions[user][marketList[i]].margin;
        }
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x >= 0 ? uint256(x) : uint256(-x);
    }

    // ============================================================
    // ADMIN FUNCTIONS
    // ============================================================

    function createMarket(
        string calldata symbol,
        uint256 maxLeverage,
        uint256 maxOpenInterest
    ) external onlyOwner {
        bytes32 marketId = keccak256(abi.encodePacked(symbol));
        require(!markets[marketId].active, "Market exists");

        markets[marketId] = Market({
            symbol: symbol,
            maxLeverage: maxLeverage,
            maxOpenInterest: maxOpenInterest,
            currentOI: 0,
            active: true
        });

        marketList.push(marketId);
        emit MarketCreated(marketId, symbol);
    }

    function setOperator(address _operator) external onlyOwner {
        operator = _operator;
        emit OperatorChanged(_operator);
    }

    function setLiquidator(
        address _liquidator,
        bool _status
    ) external onlyOwner {
        liquidators[_liquidator] = _status;
    }

    // ============================================================
    // MODIFIERS
    // ============================================================

    modifier onlyOperator() {
        require(msg.sender == operator, "Not operator");
        _;
    }

    modifier onlyLiquidator() {
        require(liquidators[msg.sender], "Not liquidator");
        _;
    }

    // ============================================================
    // VIEW FUNCTIONS
    // ============================================================

    function getPosition(
        address user,
        bytes32 marketId
    ) external view returns (Position memory) {
        return positions[user][marketId];
    }

    function getMarketCount() external view returns (uint256) {
        return marketList.length;
    }

    function getUserNonce(address user) external view returns (uint256) {
        return nonces[user];
    }
}
