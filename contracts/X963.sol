// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title X963 Token
 * @notice 963X Protocol governance token with burn mechanism
 * @dev Renamed from SBIT to X963 for rebrand
 */
contract X963 is ERC20, ERC20Burnable, Ownable {
    uint256 public constant MAX_SUPPLY = 1_000_000_000 ether; // 1 billion tokens

    // Track minting for max supply enforcement
    uint256 public totalMinted;

    // Events
    event TokensMinted(address indexed to, uint256 amount);
    event TokensBurned(address indexed from, uint256 amount);

    constructor() ERC20("963X Token", "963X") {
        // NOTE: Do NOT mint here. Tokens are distributed via vesting/sale contracts.
        // Minting in constructor = rug risk. Owner calls mint() with vesting schedule.
        totalMinted = 0;
    }

    /**
     * @notice Mint new tokens (only owner)
     * @dev Cannot exceed MAX_SUPPLY
     */
    function mint(address to, uint256 amount) external onlyOwner {
        require(totalMinted + amount <= MAX_SUPPLY, "X963: exceeds max supply");
        totalMinted += amount;
        _mint(to, amount);
        emit TokensMinted(to, amount);
    }

    /**
     * @notice Burn tokens from sender
     */
    function burn(uint256 amount) public override {
        super.burn(amount);
        emit TokensBurned(msg.sender, amount);
    }

    /**
     * @notice Burn tokens from account with allowance
     */
    function burnFrom(address account, uint256 amount) public override {
        super.burnFrom(account, amount);
        emit TokensBurned(account, amount);
    }
}
