// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "./BettingCardCore.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title BettingCardResolution
 * @notice Decentralized resolution system for betting cards
 * @dev Extends BettingCardCore with propose/dispute/vote/finalize resolution
 * @dev Fixed version with proper binary semantics and immutable token references
 */
contract BettingCardResolution is BettingCardCore {
    using SafeERC20 for IERC20;
    
    // ============ Resolution Errors ============
    error ResolutionAlreadyProposed();
    error NoProposalExists();
    error DisputePeriodActive();
    error DisputePeriodEnded();
    error AlreadyDisputed();
    error AlreadyVoted();
    error VotingNotActive();
    error VotingPeriodNotEnded();
    error NotParticipant();
    error SameAsProposal();
    error EmergencyTimeoutNotReached();
    error InvalidBinaryOutcome();

    // ============ Resolution Constants ============
    uint256 public resolutionBond = 100 * 10**TOKEN_DECIMALS; // $100
    uint256 public challengerMultiplier = 150; // 1.5x (150%)
    uint256 public minBondPercentage = 100; // 1% of liquidity (100 bps)
    uint256 public disputePeriod = 24 hours;
    uint256 public votingPeriod = 24 hours;
    uint256 public emergencyTimeout = 14 days;

    // ============ Resolution Structs ============
    struct Proposal {
        address proposer;
        uint256 proposedValue;     // For Binary: 0=NO wins, 1=YES wins, INVALID_MARKET=invalid
                                    // For Multi: option index or INVALID_MARKET
        uint256 bondAmount;
        address bondToken;
        uint256 proposalTime;
        bool disputed;
        address challenger;
        uint256 challengerBond;
        address challengerToken;
        uint256 challengerValue;
        uint256 yesVotes;          // Support proposer
        uint256 noVotes;           // Support challenger
        uint256 votingStartTime;   // When voting started (dispute time)
    }

    // ============ Resolution Storage ============
    mapping(uint256 => Proposal) public proposals;
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    // ============ Resolution Events ============
    event ResolutionProposed(uint256 indexed cardId, address indexed proposer, uint256 value, uint256 bond);
    event ResolutionDisputed(uint256 indexed cardId, address indexed challenger, uint256 value, uint256 bond);
    event VoteCast(uint256 indexed cardId, address indexed voter, bool supportsProposer, uint256 weight);
    event ResolutionFinalized(uint256 indexed cardId, bool proposerWon, address winner, uint256 proposerBond, uint256 challengerBond);
    event MarketInvalidated(uint256 indexed cardId);
    event EmergencyResolved(uint256 indexed cardId, uint256 outcome);

    // ============ Resolution Functions ============
    
    /**
     * @notice Propose a resolution for a card
     * @param _cardId Card to resolve
     * @param _value Proposed outcome:
     *               - Binary: 0 = NO wins, 1 = YES wins, INVALID_MARKET = invalid
     *               - Multi: option index or INVALID_MARKET for invalid
     * @param _token Token to pay bond with (USDT or USDC)
     * @param _bondAmount Bond amount
     */
    function proposeResolution(
        uint256 _cardId,
        uint256 _value,
        address _token,
        uint256 _bondAmount
    ) external nonReentrant whenNotPaused {
        if (!cardExists[_cardId]) revert CardNotFound();
        if (!tokensConfigured) revert TokensNotConfigured();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        
        Card storage card = cards[_cardId];
        if (card.resolved) revert CardAlreadyResolved();
        if (!canProposeResolution(_cardId)) revert ResolutionNotTriggered();
        if (proposals[_cardId].proposer != address(0)) revert ResolutionAlreadyProposed();
        
        // Validate value based on card type
        if (card.cardType == CardType.Binary) {
            // Binary: 0 (NO), 1 (YES), or INVALID_MARKET
            if (_value != 0 && _value != 1 && _value != INVALID_MARKET) {
                revert InvalidBinaryOutcome();
            }
        } else {
            // Multi: option index or INVALID_MARKET
            if (_value != INVALID_MARKET && _value >= card.optionNames.length) {
                revert InvalidOption();
            }
        }
        
        // Calculate required bond
        uint256 requiredBond = _getRequiredBond(_cardId);
        if (_bondAmount < requiredBond) revert InsufficientBond();
        
        // Receive bond
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _bondAmount);
        
        proposals[_cardId] = Proposal({
            proposer: msg.sender,
            proposedValue: _value,
            bondAmount: _bondAmount,
            bondToken: _token,
            proposalTime: block.timestamp,
            disputed: false,
            challenger: address(0),
            challengerBond: 0,
            challengerToken: address(0),
            challengerValue: 0,
            yesVotes: 0,
            noVotes: 0,
            votingStartTime: 0
        });
        
        emit ResolutionProposed(_cardId, msg.sender, _value, _bondAmount);
    }
    
    /**
     * @notice Dispute a proposed resolution
     * @param _cardId Card to dispute
     * @param _alternativeValue Alternative outcome (must be different from proposal)
     * @param _token Token to pay bond with
     * @param _bondAmount Bond amount (must be >= 1.5x proposer's bond)
     */
    function disputeResolution(
        uint256 _cardId,
        uint256 _alternativeValue,
        address _token,
        uint256 _bondAmount
    ) external nonReentrant whenNotPaused {
        if (!cardExists[_cardId]) revert CardNotFound();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        
        Proposal storage proposal = proposals[_cardId];
        if (proposal.proposer == address(0)) revert NoProposalExists();
        if (proposal.disputed) revert AlreadyDisputed();
        if (block.timestamp >= proposal.proposalTime + disputePeriod) revert DisputePeriodEnded();
        
        // Must propose different value
        if (_alternativeValue == proposal.proposedValue) revert SameAsProposal();
        
        // Validate value
        Card storage card = cards[_cardId];
        if (card.cardType == CardType.Binary) {
            // Binary: 0 (NO), 1 (YES), or INVALID_MARKET
            if (_alternativeValue != 0 && _alternativeValue != 1 && _alternativeValue != INVALID_MARKET) {
                revert InvalidBinaryOutcome();
            }
        } else {
            // Multi: option index or INVALID_MARKET  
            if (_alternativeValue != INVALID_MARKET && _alternativeValue >= card.optionNames.length) {
                revert InvalidOption();
            }
        }
        
        // Challenger pays 1.5x proposer's bond
        uint256 requiredBond = (proposal.bondAmount * challengerMultiplier) / 100;
        if (_bondAmount < requiredBond) revert InsufficientBond();
        
        // Receive bond
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _bondAmount);
        
        proposal.disputed = true;
        proposal.challenger = msg.sender;
        proposal.challengerBond = _bondAmount;
        proposal.challengerToken = _token;
        proposal.challengerValue = _alternativeValue;
        proposal.votingStartTime = block.timestamp; // Track when voting started
        
        emit ResolutionDisputed(_cardId, msg.sender, _alternativeValue, _bondAmount);
    }
    
    /**
     * @notice Vote on a disputed resolution
     * @param _cardId Card to vote on
     * @param _supportsProposer True to support proposer, false for challenger
     */
    function voteOnResolution(uint256 _cardId, bool _supportsProposer) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) revert VotingNotActive();
        if (hasVoted[_cardId][msg.sender]) revert AlreadyVoted();
        
        // Check voting period is active
        if (block.timestamp >= proposal.votingStartTime + votingPeriod) {
            revert VotingNotActive();
        }
        
        Card storage card = cards[_cardId];
        
        // Get user's stake (voting weight)
        uint256 voteWeight = 0;
        if (card.cardType == CardType.Binary) {
            voteWeight = binaryBets[_cardId][msg.sender][true].amount + 
                        binaryBets[_cardId][msg.sender][false].amount;
        } else {
            for (uint256 i = 0; i < card.optionNames.length; i++) {
                voteWeight += multiBets[_cardId][msg.sender][i].amount;
            }
        }
        
        if (voteWeight == 0) revert NotParticipant();
        
        hasVoted[_cardId][msg.sender] = true;
        
        if (_supportsProposer) {
            proposal.yesVotes += voteWeight;
        } else {
            proposal.noVotes += voteWeight;
        }
        
        emit VoteCast(_cardId, msg.sender, _supportsProposer, voteWeight);
    }
    
    /**
     * @notice Finalize resolution after dispute/voting period
     * @param _cardId Card to finalize
     */
    function finalizeResolution(uint256 _cardId) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        Proposal storage proposal = proposals[_cardId];
        
        if (card.resolved) revert CardAlreadyResolved();
        if (proposal.proposer == address(0)) revert NoProposalExists();
        
        bool proposerWins;
        address bondWinner;
        
        if (!proposal.disputed) {
            // No dispute - check period passed
            if (block.timestamp < proposal.proposalTime + disputePeriod) {
                revert DisputePeriodActive();
            }
            proposerWins = true;
            bondWinner = proposal.proposer;
        } else {
            // Disputed - check voting period ended
            if (block.timestamp < proposal.votingStartTime + votingPeriod) {
                revert VotingPeriodNotEnded();
            }
            
            // Proposer wins on tie
            proposerWins = proposal.yesVotes >= proposal.noVotes;
            bondWinner = proposerWins ? proposal.proposer : proposal.challenger;
        }
        
        // Resolve card with winning value
        card.resolved = true;
        uint256 winningValue = proposerWins ? proposal.proposedValue : proposal.challengerValue;
        
        if (card.cardType == CardType.Binary) {
            if (winningValue == INVALID_MARKET) {
                isInvalidMarket[_cardId] = true;
                emit MarketInvalidated(_cardId);
            } else {
                // winningValue is 0 (NO) or 1 (YES)
                card.outcome = (winningValue == 1);
            }
        } else {
            if (winningValue == INVALID_MARKET) {
                isInvalidMarket[_cardId] = true;
                card.winningOption = INVALID_MARKET;
                emit MarketInvalidated(_cardId);
            } else {
                card.winningOption = winningValue;
            }
        }
        
        // Pay winner - each bond in its original token
        IERC20(proposal.bondToken).safeTransfer(bondWinner, proposal.bondAmount);
        if (proposal.disputed && proposal.challengerBond > 0) {
            IERC20(proposal.challengerToken).safeTransfer(bondWinner, proposal.challengerBond);
        }
        
        emit ResolutionFinalized(_cardId, proposerWins, bondWinner, proposal.bondAmount, proposal.challengerBond);
        emit CardResolved(_cardId, winningValue);
    }
    
    /**
     * @notice Emergency resolve by owner after timeout
     * @param _cardId Card to resolve
     * @param _outcome For Binary: 0=NO, 1=YES, 2+=INVALID
     *                 For Multi: option index or INVALID_MARKET
     */
    function emergencyResolve(uint256 _cardId, uint256 _outcome) external onlyOwner nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        if (card.resolved) revert CardAlreadyResolved();
        if (block.timestamp < card.timestamp + emergencyTimeout) revert EmergencyTimeoutNotReached();
        
        card.resolved = true;
        
        if (card.cardType == CardType.Binary) {
            if (_outcome > 1) {
                // Any value > 1 is treated as invalid (including INVALID_MARKET)
                isInvalidMarket[_cardId] = true;
                emit MarketInvalidated(_cardId);
            } else {
                // 0 = NO wins, 1 = YES wins
                card.outcome = (_outcome == 1);
            }
        } else {
            if (_outcome == INVALID_MARKET) {
                isInvalidMarket[_cardId] = true;
                card.winningOption = INVALID_MARKET;
                emit MarketInvalidated(_cardId);
            } else {
                if (_outcome >= card.optionNames.length) revert InvalidOption();
                card.winningOption = _outcome;
            }
        }
        
        // Return any locked bonds to their owners
        Proposal storage proposal = proposals[_cardId];
        if (proposal.proposer != address(0) && proposal.bondAmount > 0) {
            IERC20(proposal.bondToken).safeTransfer(proposal.proposer, proposal.bondAmount);
        }
        if (proposal.disputed && proposal.challengerBond > 0) {
            IERC20(proposal.challengerToken).safeTransfer(proposal.challenger, proposal.challengerBond);
        }
        
        emit EmergencyResolved(_cardId, _outcome);
    }

    // ============ Resolution View Functions ============
    
    function getProposal(uint256 _cardId) external view returns (Proposal memory) {
        return proposals[_cardId];
    }
    
    function getRequiredBond(uint256 _cardId) external view returns (uint256) {
        return _getRequiredBond(_cardId);
    }
    
    function _getRequiredBond(uint256 _cardId) internal view returns (uint256) {
        CardTokenBalance storage bal = cardBalances[_cardId];
        uint256 totalLiquidity = bal.usdtLiquidity + bal.usdcLiquidity;
        
        // Bond is max of: fixed bond OR percentage of liquidity
        uint256 liquidityBond = (totalLiquidity * minBondPercentage) / FEE_DENOMINATOR;
        return liquidityBond > resolutionBond ? liquidityBond : resolutionBond;
    }
    
    /**
     * @notice Check if voting is currently active for a card
     */
    function isVotingActive(uint256 _cardId) external view returns (bool) {
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) return false;
        return block.timestamp < proposal.votingStartTime + votingPeriod;
    }
    
    /**
     * @notice Get time remaining for dispute period
     */
    function getDisputeTimeRemaining(uint256 _cardId) external view returns (uint256) {
        Proposal storage proposal = proposals[_cardId];
        if (proposal.proposer == address(0) || proposal.disputed) return 0;
        
        uint256 endTime = proposal.proposalTime + disputePeriod;
        if (block.timestamp >= endTime) return 0;
        return endTime - block.timestamp;
    }
    
    /**
     * @notice Get time remaining for voting period
     */
    function getVotingTimeRemaining(uint256 _cardId) external view returns (uint256) {
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) return 0;
        
        uint256 endTime = proposal.votingStartTime + votingPeriod;
        if (block.timestamp >= endTime) return 0;
        return endTime - block.timestamp;
    }

    // ============ Admin Setters ============
    
    function setResolutionBond(uint256 _bond) external onlyOwner {
        resolutionBond = _bond;
    }
    
    function setChallengerMultiplier(uint256 _multiplier) external onlyOwner {
        require(_multiplier >= 100, "Min 100%");
        challengerMultiplier = _multiplier;
    }
    
    function setDisputePeriod(uint256 _period) external onlyOwner {
        require(_period >= 1 hours && _period <= 7 days, "Invalid period");
        disputePeriod = _period;
    }
    
    function setVotingPeriod(uint256 _period) external onlyOwner {
        require(_period >= 1 hours && _period <= 7 days, "Invalid period");
        votingPeriod = _period;
    }
    
    function setEmergencyTimeout(uint256 _timeout) external onlyOwner {
        require(_timeout >= 7 days, "Min 7 days");
        emergencyTimeout = _timeout;
    }
    
    function setNoticePeriod(uint256 _period) external onlyOwner {
        require(_period >= 1 hours && _period <= 7 days, "Invalid period");
        noticePeriod = _period;
    }
    
    function setMinBondPercentage(uint256 _percentage) external onlyOwner {
        require(_percentage <= 1000, "Max 10%");
        minBondPercentage = _percentage;
    }
}
