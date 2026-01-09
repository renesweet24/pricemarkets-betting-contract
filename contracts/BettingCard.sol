// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./BettingCardResolution.sol";

/**
 * @title BettingCard
 * @notice Main betting card contract with multi-token support
 * @dev Inherits from BettingCardResolution which includes:
 *      - BettingCardCore: Card creation, betting, multi-token payouts
 *      - BettingCardResolution: Decentralized resolution system
 * 
 * Features:
 * - Multi-token support (USDT + USDC)
 * - "Original + Proportional Profit" payout model:
 *   Winners receive their original token back + profit split proportionally
 * - Binary and Multi-option cards
 * - Open-ended cards (no fixed deadline)
 * - Decentralized resolution with dispute/voting
 * - Creator fee share (10% of platform fees)
 */
contract BettingCard is BettingCardResolution {
    constructor() BettingCardResolution() {}
}
