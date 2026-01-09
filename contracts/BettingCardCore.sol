// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title BettingCardCore
 * @notice Core betting card functionality with multi-token support (USDT + USDC)
 * @dev Fixed version with proper liquidity accounting and immutable token addresses
 */
contract BettingCardCore is ReentrancyGuard, Pausable, Ownable {
    using SafeERC20 for IERC20;
    
    // ============ Types ============
    enum CardType { Binary, Multi }
    enum CardCategory { Subnet, TAO, BTC, General }

    // ============ Custom Errors ============
    error InvalidTimestamp();
    error InvalidPrice();
    error InvalidQuestion();
    error CardNotFound();
    error CardAlreadyResolved();
    error CardNotResolved();
    error BettingPeriodEnded();
    error NoSharesToRedeem();
    error InvalidOption();
    error InvalidOptionsArray();
    error InvalidCardType();
    error TokenNotAccepted();
    error ZeroAmount();
    error InsufficientFee();
    error MarketIsInvalid();      // Renamed: user trying to redeem winnings on invalid market
    error MarketIsNotInvalid();   // Renamed: user trying to claim refund on valid market
    error NotOpenEndedCard();
    error ResolutionNotTriggered();
    error ResolutionAlreadyTriggered();
    error InsufficientBond();
    error CannotMixTokens();
    error TokensNotConfigured();
    error NoFundsToRefund();
    error BetTooSmall();
    error TimelockNotExpired();
    error NoTimelockPending();
    error TokensAlreadySet();
    error InsufficientLiquidity();

    // ============ Constants ============
    uint256 public constant INVALID_MARKET = type(uint256).max;
    uint256 public constant OPEN_ENDED_THRESHOLD = 5 * 365 days;
    uint256 public constant FEE_DENOMINATOR = 10000;
    uint256 public constant CREATOR_FEE_SHARE = 1000; // 10%
    uint256 public constant TIMELOCK_DURATION = 24 hours;
    uint256 public constant TOKEN_DECIMALS = 6; // USDT/USDC use 6 decimals

    // ============ Immutable Token Addresses ============
    // Set once and never changed - prevents reordering issues
    address public usdtAddress;
    address public usdcAddress;
    bool public tokensConfigured;

    // ============ State Variables ============
    
    // Card data with fee snapshot
    struct Card {
        uint256 id;
        uint256 netuid;
        uint256 bettedPrice;      // Target price for Binary cards
        uint256 timestamp;         // Resolution deadline
        address creator;
        uint256 creationTime;
        CardType cardType;
        CardCategory category;
        string question;
        string[] optionNames;      // For Multi cards
        bool resolved;
        bool outcome;              // For Binary: true = YES wins
        uint256 winningOption;     // For Multi cards
        uint256 platformFeeBps;    // Fee snapshot at card creation (basis points)
    }
    
    // Token balances per card (for multi-token payouts)
    struct CardTokenBalance {
        uint256 usdtTotal;
        uint256 usdcTotal;
        uint256 usdtLiquidity;     // After fees, decremented on payout
        uint256 usdcLiquidity;     // After fees, decremented on payout
    }
    
    // User bet tracking with token info
    struct UserBet {
        uint256 amount;
        address token;
        bool claimed;  // Track if user has claimed
    }
    
    uint256 public nextCardId = 1;
    uint256 public platformFee = 150; // 1.5% default for NEW cards
    uint256 public cardCreationFee = 10 * 10**TOKEN_DECIMALS; // $10
    uint256 public minBetAmount = 1 * 10**TOKEN_DECIMALS; // $1 minimum
    uint256 public accumulatedFeesUSDT;
    uint256 public accumulatedFeesUSDC;
    
    // Timelock
    struct PendingChange {
        uint256 newValue;
        uint256 executeTime;
        bool pending;
    }
    mapping(bytes32 => PendingChange) public pendingChanges;
    
    // Core mappings
    mapping(uint256 => Card) public cards;
    mapping(uint256 => bool) public cardExists;
    mapping(uint256 => CardTokenBalance) public cardBalances;
    mapping(uint256 => bool) public isInvalidMarket;
    
    // Binary card bets: cardId => user => side (true=YES) => UserBet
    mapping(uint256 => mapping(address => mapping(bool => UserBet))) public binaryBets;
    // Binary totals: cardId => side => total amount
    mapping(uint256 => mapping(bool => uint256)) public binaryTotals;
    
    // Multi card bets: cardId => user => optionIndex => UserBet
    mapping(uint256 => mapping(address => mapping(uint256 => UserBet))) public multiBets;
    // Multi totals: cardId => optionIndex => total amount
    mapping(uint256 => mapping(uint256 => uint256)) public multiTotals;
    
    // Creator fees
    mapping(address => uint256) public creatorFeesUSDT;
    mapping(address => uint256) public creatorFeesUSDC;
    
    // Open-ended cards
    mapping(uint256 => bool) public resolutionTriggered;
    mapping(uint256 => uint256) public resolutionTriggerTime;
    uint256 public noticePeriod = 24 hours;

    // ============ Events ============
    event TokensConfigured(address indexed usdt, address indexed usdc);
    event CardCreated(uint256 indexed cardId, address indexed creator, CardType cardType, string question, uint256 feeBps);
    event BetPlaced(uint256 indexed cardId, address indexed user, uint256 side, uint256 amount, address token);
    event CardResolved(uint256 indexed cardId, uint256 winningOutcome);
    event WinningsRedeemed(uint256 indexed cardId, address indexed user, uint256 usdtAmount, uint256 usdcAmount);
    event RefundClaimed(uint256 indexed cardId, address indexed user, uint256 usdtAmount, uint256 usdcAmount);
    event ResolutionTriggered(uint256 indexed cardId, address indexed triggeredBy);
    event EmergencyPaused(address indexed by);
    event EmergencyUnpaused(address indexed by);
    event TimelockInitiated(bytes32 indexed changeId, uint256 newValue, uint256 executeTime);
    event TimelockExecuted(bytes32 indexed changeId, uint256 newValue);
    event TimelockCancelled(bytes32 indexed changeId);

    // ============ Constructor ============
    constructor() {}

    // ============ Token Configuration (One-time) ============
    
    /**
     * @notice Configure USDT and USDC addresses (can only be called once)
     * @param _usdt USDT token address
     * @param _usdc USDC token address
     */
    function configureTokens(address _usdt, address _usdc) external onlyOwner {
        if (tokensConfigured) revert TokensAlreadySet();
        require(_usdt != address(0) && _usdc != address(0), "Invalid addresses");
        require(_usdt != _usdc, "Must be different tokens");
        
        usdtAddress = _usdt;
        usdcAddress = _usdc;
        tokensConfigured = true;
        
        emit TokensConfigured(_usdt, _usdc);
    }
    
    /**
     * @notice Check if a token is accepted
     */
    function isTokenAccepted(address _token) public view returns (bool) {
        return _token == usdtAddress || _token == usdcAddress;
    }

    // ============ Admin Functions ============
    
    function setCardCreationFee(uint256 _fee) external onlyOwner {
        cardCreationFee = _fee;
    }
    
    function setMinBetAmount(uint256 _amount) external onlyOwner {
        minBetAmount = _amount;
    }
    
    // ============ Emergency Controls ============
    
    function emergencyPause() external onlyOwner {
        _pause();
        emit EmergencyPaused(msg.sender);
    }
    
    function emergencyUnpause() external onlyOwner {
        _unpause();
        emit EmergencyUnpaused(msg.sender);
    }
    
    // ============ Timelock Functions (for platformFee) ============
    // NOTE: No immediate setPlatformFee - all fee changes go through timelock
    
    function initiatePlatformFeeChange(uint256 _newFee) external onlyOwner {
        require(_newFee <= 1000, "Max 10%");
        bytes32 changeId = keccak256("PLATFORM_FEE");
        pendingChanges[changeId] = PendingChange({
            newValue: _newFee,
            executeTime: block.timestamp + TIMELOCK_DURATION,
            pending: true
        });
        emit TimelockInitiated(changeId, _newFee, block.timestamp + TIMELOCK_DURATION);
    }
    
    function executePlatformFeeChange() external onlyOwner {
        bytes32 changeId = keccak256("PLATFORM_FEE");
        PendingChange storage change = pendingChanges[changeId];
        if (!change.pending) revert NoTimelockPending();
        if (block.timestamp < change.executeTime) revert TimelockNotExpired();
        
        platformFee = change.newValue;
        change.pending = false;
        emit TimelockExecuted(changeId, change.newValue);
    }
    
    function cancelPlatformFeeChange() external onlyOwner {
        bytes32 changeId = keccak256("PLATFORM_FEE");
        PendingChange storage change = pendingChanges[changeId];
        if (!change.pending) revert NoTimelockPending();
        
        change.pending = false;
        emit TimelockCancelled(changeId);
    }
    
    function getPendingChange(bytes32 _changeId) external view returns (uint256 newValue, uint256 executeTime, bool pending) {
        PendingChange storage change = pendingChanges[_changeId];
        return (change.newValue, change.executeTime, change.pending);
    }

    // ============ Card Creation ============
    
    function createBinaryCard(
        uint256 _netuid,
        uint256 _bettedPrice,
        uint256 _timestamp,
        CardCategory _category,
        string calldata _question,
        address _token,
        uint256 _feeAmount
    ) external nonReentrant whenNotPaused returns (uint256) {
        if (!tokensConfigured) revert TokensNotConfigured();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        if (_feeAmount < cardCreationFee) revert InsufficientFee();
        if (_timestamp <= block.timestamp) revert InvalidTimestamp();
        if (_bettedPrice == 0) revert InvalidPrice();
        
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _feeAmount);
        _addToAccumulatedFees(_token, _feeAmount);
        
        uint256 cardId = nextCardId++;
        
        Card storage card = cards[cardId];
        card.id = cardId;
        card.netuid = _netuid;
        card.bettedPrice = _bettedPrice;
        card.timestamp = _timestamp;
        card.creator = msg.sender;
        card.creationTime = block.timestamp;
        card.cardType = CardType.Binary;
        card.category = _category;
        card.question = _question;
        card.platformFeeBps = platformFee; // Snapshot fee at creation
        
        cardExists[cardId] = true;
        
        emit CardCreated(cardId, msg.sender, CardType.Binary, _question, platformFee);
        return cardId;
    }
    
    function createMultiCard(
        uint256 _netuid,
        string[] calldata _optionNames,
        uint256 _timestamp,
        string calldata _question,
        address _token,
        uint256 _feeAmount
    ) external nonReentrant whenNotPaused returns (uint256) {
        if (!tokensConfigured) revert TokensNotConfigured();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        if (_feeAmount < cardCreationFee) revert InsufficientFee();
        if (_timestamp <= block.timestamp) revert InvalidTimestamp();
        if (_optionNames.length < 2 || _optionNames.length > 20) revert InvalidOptionsArray();
        if (bytes(_question).length == 0) revert InvalidQuestion();
        
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _feeAmount);
        _addToAccumulatedFees(_token, _feeAmount);
        
        uint256 cardId = nextCardId++;
        
        Card storage card = cards[cardId];
        card.id = cardId;
        card.netuid = _netuid;
        card.timestamp = _timestamp;
        card.creator = msg.sender;
        card.creationTime = block.timestamp;
        card.cardType = CardType.Multi;
        card.category = _netuid > 0 ? CardCategory.Subnet : CardCategory.General;
        card.question = _question;
        card.platformFeeBps = platformFee; // Snapshot fee at creation
        
        for (uint256 i = 0; i < _optionNames.length; i++) {
            card.optionNames.push(_optionNames[i]);
        }
        
        cardExists[cardId] = true;
        
        emit CardCreated(cardId, msg.sender, CardType.Multi, _question, platformFee);
        return cardId;
    }

    // ============ Betting Functions ============
    
    function placeBinaryBet(
        uint256 _cardId,
        bool _isYes,
        address _token,
        uint256 _amount
    ) external nonReentrant whenNotPaused {
        if (!cardExists[_cardId]) revert CardNotFound();
        if (!tokensConfigured) revert TokensNotConfigured();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        if (_amount == 0) revert ZeroAmount();
        if (_amount < minBetAmount) revert BetTooSmall();
        
        Card storage card = cards[_cardId];
        if (card.cardType != CardType.Binary) revert InvalidCardType();
        if (card.resolved) revert CardAlreadyResolved();
        if (_isBettingFrozen(_cardId)) revert BettingPeriodEnded();
        
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _amount);
        
        // Use card's snapshotted fee
        uint256 feeAmount = (_amount * card.platformFeeBps) / FEE_DENOMINATOR;
        uint256 netAmount = _amount - feeAmount;
        
        UserBet storage bet = binaryBets[_cardId][msg.sender][_isYes];
        if (bet.amount > 0 && bet.token != _token) revert CannotMixTokens();
        bet.amount += _amount;
        bet.token = _token;
        
        binaryTotals[_cardId][_isYes] += _amount;
        _updateCardBalance(_cardId, _token, _amount, netAmount);
        
        uint256 creatorFee = (feeAmount * CREATOR_FEE_SHARE) / FEE_DENOMINATOR;
        uint256 platformShare = feeAmount - creatorFee;
        
        _addCreatorFee(card.creator, _token, creatorFee);
        _addToAccumulatedFees(_token, platformShare);
        
        emit BetPlaced(_cardId, msg.sender, _isYes ? 1 : 0, _amount, _token);
    }
    
    function placeMultiBet(
        uint256 _cardId,
        uint256 _optionIndex,
        address _token,
        uint256 _amount
    ) external nonReentrant whenNotPaused {
        if (!cardExists[_cardId]) revert CardNotFound();
        if (!tokensConfigured) revert TokensNotConfigured();
        if (!isTokenAccepted(_token)) revert TokenNotAccepted();
        if (_amount == 0) revert ZeroAmount();
        if (_amount < minBetAmount) revert BetTooSmall();
        
        Card storage card = cards[_cardId];
        if (card.cardType != CardType.Multi) revert InvalidCardType();
        if (card.resolved) revert CardAlreadyResolved();
        if (_optionIndex >= card.optionNames.length) revert InvalidOption();
        if (_isBettingFrozen(_cardId)) revert BettingPeriodEnded();
        
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _amount);
        
        uint256 feeAmount = (_amount * card.platformFeeBps) / FEE_DENOMINATOR;
        uint256 netAmount = _amount - feeAmount;
        
        UserBet storage bet = multiBets[_cardId][msg.sender][_optionIndex];
        if (bet.amount > 0 && bet.token != _token) revert CannotMixTokens();
        bet.amount += _amount;
        bet.token = _token;
        
        multiTotals[_cardId][_optionIndex] += _amount;
        _updateCardBalance(_cardId, _token, _amount, netAmount);
        
        uint256 creatorFee = (feeAmount * CREATOR_FEE_SHARE) / FEE_DENOMINATOR;
        uint256 platformShare = feeAmount - creatorFee;
        
        _addCreatorFee(card.creator, _token, creatorFee);
        _addToAccumulatedFees(_token, platformShare);
        
        emit BetPlaced(_cardId, msg.sender, _optionIndex, _amount, _token);
    }

    // ============ Payout Functions (with proper liquidity accounting) ============
    
    function redeemBinaryWinnings(uint256 _cardId) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        Card storage card = cards[_cardId];
        if (card.cardType != CardType.Binary) revert InvalidCardType();
        if (!card.resolved) revert CardNotResolved();
        if (isInvalidMarket[_cardId]) revert MarketIsInvalid();
        
        bool winningSide = card.outcome;
        UserBet storage userBet = binaryBets[_cardId][msg.sender][winningSide];
        
        if (userBet.amount == 0 || userBet.claimed) revert NoSharesToRedeem();
        
        uint256 userAmount = userBet.amount;
        address userToken = userBet.token;
        
        // Mark as claimed BEFORE transfer
        userBet.claimed = true;
        
        (uint256 usdtPayout, uint256 usdcPayout) = _calculateProportionalPayout(
            _cardId,
            userAmount,
            userToken,
            binaryTotals[_cardId][winningSide],
            binaryTotals[_cardId][!winningSide]
        );
        
        // CRITICAL: Decrement liquidity
        _decrementLiquidity(_cardId, usdtPayout, usdcPayout);
        
        // Transfer
        if (usdtPayout > 0) {
            IERC20(usdtAddress).safeTransfer(msg.sender, usdtPayout);
        }
        if (usdcPayout > 0) {
            IERC20(usdcAddress).safeTransfer(msg.sender, usdcPayout);
        }
        
        emit WinningsRedeemed(_cardId, msg.sender, usdtPayout, usdcPayout);
    }
    
    function redeemMultiWinnings(uint256 _cardId) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        Card storage card = cards[_cardId];
        if (card.cardType != CardType.Multi) revert InvalidCardType();
        if (!card.resolved) revert CardNotResolved();
        if (isInvalidMarket[_cardId]) revert MarketIsInvalid();
        
        uint256 winningOption = card.winningOption;
        UserBet storage userBet = multiBets[_cardId][msg.sender][winningOption];
        
        if (userBet.amount == 0 || userBet.claimed) revert NoSharesToRedeem();
        
        uint256 userAmount = userBet.amount;
        address userToken = userBet.token;
        
        userBet.claimed = true;
        
        uint256 losingTotal = 0;
        for (uint256 i = 0; i < card.optionNames.length; i++) {
            if (i != winningOption) {
                losingTotal += multiTotals[_cardId][i];
            }
        }
        
        (uint256 usdtPayout, uint256 usdcPayout) = _calculateProportionalPayout(
            _cardId,
            userAmount,
            userToken,
            multiTotals[_cardId][winningOption],
            losingTotal
        );
        
        // CRITICAL: Decrement liquidity
        _decrementLiquidity(_cardId, usdtPayout, usdcPayout);
        
        if (usdtPayout > 0) {
            IERC20(usdtAddress).safeTransfer(msg.sender, usdtPayout);
        }
        if (usdcPayout > 0) {
            IERC20(usdcAddress).safeTransfer(msg.sender, usdcPayout);
        }
        
        emit WinningsRedeemed(_cardId, msg.sender, usdtPayout, usdcPayout);
    }
    
    function claimInvalidRefund(uint256 _cardId) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        if (!isInvalidMarket[_cardId]) revert MarketIsNotInvalid();
        
        Card storage card = cards[_cardId];
        uint256 totalUserBet = 0;
        
        if (card.cardType == CardType.Binary) {
            UserBet storage yesBet = binaryBets[_cardId][msg.sender][true];
            UserBet storage noBet = binaryBets[_cardId][msg.sender][false];
            
            if (!yesBet.claimed) totalUserBet += yesBet.amount;
            if (!noBet.claimed) totalUserBet += noBet.amount;
            
            yesBet.claimed = true;
            noBet.claimed = true;
        } else {
            for (uint256 i = 0; i < card.optionNames.length; i++) {
                UserBet storage bet = multiBets[_cardId][msg.sender][i];
                if (!bet.claimed) totalUserBet += bet.amount;
                bet.claimed = true;
            }
        }
        
        if (totalUserBet == 0) revert NoSharesToRedeem();
        
        CardTokenBalance storage bal = cardBalances[_cardId];
        uint256 totalPool = bal.usdtLiquidity + bal.usdcLiquidity;
        if (totalPool == 0) revert NoFundsToRefund();
        
        // Use card's snapshotted fee for refund calculation
        uint256 netUserBet = (totalUserBet * (FEE_DENOMINATOR - card.platformFeeBps)) / FEE_DENOMINATOR;
        
        uint256 usdtRefund = (netUserBet * bal.usdtLiquidity) / totalPool;
        uint256 usdcRefund = (netUserBet * bal.usdcLiquidity) / totalPool;
        
        // Cap to available liquidity
        if (usdtRefund > bal.usdtLiquidity) usdtRefund = bal.usdtLiquidity;
        if (usdcRefund > bal.usdcLiquidity) usdcRefund = bal.usdcLiquidity;
        
        // CRITICAL: Decrement liquidity
        _decrementLiquidity(_cardId, usdtRefund, usdcRefund);
        
        if (usdtRefund > 0) {
            IERC20(usdtAddress).safeTransfer(msg.sender, usdtRefund);
        }
        if (usdcRefund > 0) {
            IERC20(usdcAddress).safeTransfer(msg.sender, usdcRefund);
        }
        
        emit RefundClaimed(_cardId, msg.sender, usdtRefund, usdcRefund);
    }

    // ============ Internal Helpers ============
    
    function _calculateProportionalPayout(
        uint256 _cardId,
        uint256 _userAmount,
        address _userToken,
        uint256 _winningTotal,
        uint256 _losingTotal
    ) internal view returns (uint256 usdtPayout, uint256 usdcPayout) {
        if (_winningTotal == 0) return (0, 0);
        
        CardTokenBalance storage bal = cardBalances[_cardId];
        uint256 totalLiquidity = bal.usdtLiquidity + bal.usdcLiquidity;
        if (totalLiquidity == 0) return (0, 0);
        
        Card storage card = cards[_cardId];
        uint256 feeBps = card.platformFeeBps; // Use snapshotted fee
        
        uint256 userShare = (_userAmount * FEE_DENOMINATOR) / _winningTotal;
        uint256 feeAdjustedLosingPool = (_losingTotal * (FEE_DENOMINATOR - feeBps)) / FEE_DENOMINATOR;
        uint256 profitShare = (feeAdjustedLosingPool * userShare) / FEE_DENOMINATOR;
        
        bool isUsdt = (_userToken == usdtAddress);
        uint256 netUserAmount = (_userAmount * (FEE_DENOMINATOR - feeBps)) / FEE_DENOMINATOR;
        
        if (isUsdt) {
            usdtPayout = netUserAmount;
            uint256 profitUsdt = (profitShare * bal.usdtLiquidity) / totalLiquidity;
            uint256 profitUsdc = profitShare - profitUsdt;
            usdtPayout += profitUsdt;
            usdcPayout = profitUsdc;
        } else {
            usdcPayout = netUserAmount;
            uint256 profitUsdt = (profitShare * bal.usdtLiquidity) / totalLiquidity;
            uint256 profitUsdc = profitShare - profitUsdt;
            usdtPayout = profitUsdt;
            usdcPayout += profitUsdc;
        }
        
        // Cap to available (shouldn't trigger with correct accounting, but safety)
        if (usdtPayout > bal.usdtLiquidity) usdtPayout = bal.usdtLiquidity;
        if (usdcPayout > bal.usdcLiquidity) usdcPayout = bal.usdcLiquidity;
    }
    
    /**
     * @notice Decrement liquidity after payout (CRITICAL for correct accounting)
     */
    function _decrementLiquidity(uint256 _cardId, uint256 _usdtAmount, uint256 _usdcAmount) internal {
        CardTokenBalance storage bal = cardBalances[_cardId];
        
        if (_usdtAmount > bal.usdtLiquidity) revert InsufficientLiquidity();
        if (_usdcAmount > bal.usdcLiquidity) revert InsufficientLiquidity();
        
        bal.usdtLiquidity -= _usdtAmount;
        bal.usdcLiquidity -= _usdcAmount;
    }
    
    function _updateCardBalance(
        uint256 _cardId,
        address _token,
        uint256 _grossAmount,
        uint256 _netAmount
    ) internal {
        CardTokenBalance storage bal = cardBalances[_cardId];
        bool isUsdt = (_token == usdtAddress);
        
        if (isUsdt) {
            bal.usdtTotal += _grossAmount;
            bal.usdtLiquidity += _netAmount;
        } else {
            bal.usdcTotal += _grossAmount;
            bal.usdcLiquidity += _netAmount;
        }
    }
    
    function _addToAccumulatedFees(address _token, uint256 _amount) internal {
        if (_token == usdtAddress) {
            accumulatedFeesUSDT += _amount;
        } else {
            accumulatedFeesUSDC += _amount;
        }
    }
    
    function _addCreatorFee(address _creator, address _token, uint256 _amount) internal {
        if (_token == usdtAddress) {
            creatorFeesUSDT[_creator] += _amount;
        } else {
            creatorFeesUSDC[_creator] += _amount;
        }
    }
    
    function _isBettingFrozen(uint256 _cardId) internal view returns (bool) {
        Card storage card = cards[_cardId];
        
        if (card.timestamp > card.creationTime + OPEN_ENDED_THRESHOLD) {
            return resolutionTriggered[_cardId];
        }
        
        return block.timestamp >= card.timestamp;
    }

    // ============ Open-Ended Card Functions ============
    
    function triggerResolution(uint256 _cardId) external {
        if (!cardExists[_cardId]) revert CardNotFound();
        Card storage card = cards[_cardId];
        
        bool cardIsOpenEnded = card.timestamp > card.creationTime + OPEN_ENDED_THRESHOLD;
        if (!cardIsOpenEnded) revert NotOpenEndedCard();
        if (card.resolved) revert CardAlreadyResolved();
        if (resolutionTriggered[_cardId]) revert ResolutionAlreadyTriggered();
        
        require(msg.sender == card.creator || msg.sender == owner(), "Not authorized");
        
        resolutionTriggered[_cardId] = true;
        resolutionTriggerTime[_cardId] = block.timestamp;
        
        emit ResolutionTriggered(_cardId, msg.sender);
    }

    // ============ View Functions ============
    
    function getCard(uint256 _cardId) external view returns (Card memory) {
        if (!cardExists[_cardId]) revert CardNotFound();
        return cards[_cardId];
    }
    
    function getCardBalance(uint256 _cardId) external view returns (CardTokenBalance memory) {
        return cardBalances[_cardId];
    }
    
    function getUserBinaryBet(uint256 _cardId, address _user, bool _isYes) external view returns (UserBet memory) {
        return binaryBets[_cardId][_user][_isYes];
    }
    
    function getUserMultiBet(uint256 _cardId, address _user, uint256 _option) external view returns (UserBet memory) {
        return multiBets[_cardId][_user][_option];
    }
    
    function isOpenEnded(uint256 _cardId) public view returns (bool) {
        if (!cardExists[_cardId]) return false;
        Card storage card = cards[_cardId];
        return card.timestamp > card.creationTime + OPEN_ENDED_THRESHOLD;
    }
    
    function canProposeResolution(uint256 _cardId) public view returns (bool) {
        if (!cardExists[_cardId]) return false;
        Card storage card = cards[_cardId];
        if (card.resolved) return false;
        
        if (isOpenEnded(_cardId)) {
            if (!resolutionTriggered[_cardId]) return false;
            return block.timestamp >= resolutionTriggerTime[_cardId] + noticePeriod;
        }
        
        return block.timestamp >= card.timestamp;
    }

    // ============ Fee Withdrawal ============
    
    function withdrawFees() external onlyOwner {
        if (accumulatedFeesUSDT > 0) {
            uint256 amount = accumulatedFeesUSDT;
            accumulatedFeesUSDT = 0;
            IERC20(usdtAddress).safeTransfer(owner(), amount);
        }
        if (accumulatedFeesUSDC > 0) {
            uint256 amount = accumulatedFeesUSDC;
            accumulatedFeesUSDC = 0;
            IERC20(usdcAddress).safeTransfer(owner(), amount);
        }
    }
    
    function claimCreatorFees() external nonReentrant {
        uint256 usdtFees = creatorFeesUSDT[msg.sender];
        uint256 usdcFees = creatorFeesUSDC[msg.sender];
        
        require(usdtFees > 0 || usdcFees > 0, "No fees to claim");
        
        if (usdtFees > 0) {
            creatorFeesUSDT[msg.sender] = 0;
            IERC20(usdtAddress).safeTransfer(msg.sender, usdtFees);
        }
        if (usdcFees > 0) {
            creatorFeesUSDC[msg.sender] = 0;
            IERC20(usdcAddress).safeTransfer(msg.sender, usdcFees);
        }
    }
}
