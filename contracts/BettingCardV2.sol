// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title BettingCardV2
 * @notice Upgraded betting card contract with:
 *         - Migration functions from V1
 *         - Privileged resolution (no bond for owner/creator)
 *         - Multi-token support (USDT + USDC)
 *         - Decentralized resolution with dispute/voting
 * @dev All-in-one contract (not split into Core/Resolution for simpler migration)
 */
contract BettingCardV2 is ReentrancyGuard, Pausable, Ownable {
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
    error MarketIsInvalid();
    error MarketIsNotInvalid();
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
    error NotPrivileged();
    error MigrationNotActive();
    error MigrationAlreadyFinalized();
    error CardAlreadyMigrated();
    error InvalidMigrationData();
    error OptionNamesAlreadySet();

    // ============ Constants ============
    uint256 public constant INVALID_MARKET = type(uint256).max;
    uint256 public constant OPEN_ENDED_THRESHOLD = 5 * 365 days;
    uint256 public constant FEE_DENOMINATOR = 10000;
    uint256 public constant CREATOR_FEE_SHARE = 1000; // 10%
    uint256 public constant TIMELOCK_DURATION = 24 hours;
    uint256 public constant TOKEN_DECIMALS = 6; // USDT/USDC use 6 decimals

    // ============ Migration State ============
    bool public migrationActive = true;  // Starts as true, set to false after migration
    bool public migrationFinalized = false;
    address public oldContract;           // V1 contract address for reference
    mapping(uint256 => bool) public migratedCards;
    mapping(uint256 => mapping(address => bool)) public migratedUserBets;

    // ============ Token Addresses ============
    address public usdtAddress;
    address public usdcAddress;
    bool public tokensConfigured;

    // ============ State Variables ============
    
    struct Card {
        uint256 id;
        uint256 netuid;
        uint256 bettedPrice;
        uint256 timestamp;
        address creator;
        uint256 creationTime;
        CardType cardType;
        CardCategory category;
        string question;
        string[] optionNames;
        bool resolved;
        bool outcome;
        uint256 winningOption;
        uint256 platformFeeBps;
    }
    
    struct CardTokenBalance {
        uint256 usdtTotal;
        uint256 usdcTotal;
        uint256 usdtLiquidity;
        uint256 usdcLiquidity;
    }
    
    struct UserBet {
        uint256 amount;
        address token;
        bool claimed;
    }
    
    struct Proposal {
        address proposer;
        uint256 proposedValue;
        uint256 bondAmount;
        address bondToken;
        uint256 proposalTime;
        bool disputed;
        address challenger;
        uint256 challengerBond;
        address challengerToken;
        uint256 challengerValue;
        uint256 yesVotes;
        uint256 noVotes;
        uint256 votingStartTime;
        bool isPrivileged;  // NEW: If true, proposer was owner/creator (no bond)
    }
    
    struct PendingChange {
        uint256 newValue;
        uint256 executeTime;
        bool pending;
    }
    
    uint256 public nextCardId = 1;
    uint256 public platformFee = 150;
    uint256 public cardCreationFee = 10 * 10**TOKEN_DECIMALS;
    uint256 public minBetAmount = 1 * 10**TOKEN_DECIMALS;
    uint256 public accumulatedFeesUSDT;
    uint256 public accumulatedFeesUSDC;
    
    // Resolution parameters
    uint256 public resolutionBond = 100 * 10**TOKEN_DECIMALS;
    uint256 public challengerMultiplier = 150;
    uint256 public minBondPercentage = 100;
    uint256 public disputePeriod = 24 hours;
    uint256 public votingPeriod = 24 hours;
    uint256 public emergencyTimeout = 14 days;
    uint256 public noticePeriod = 24 hours;
    
    // Mappings
    mapping(bytes32 => PendingChange) public pendingChanges;
    mapping(uint256 => Card) public cards;
    mapping(uint256 => bool) public cardExists;
    mapping(uint256 => CardTokenBalance) public cardBalances;
    mapping(uint256 => bool) public isInvalidMarket;
    mapping(uint256 => mapping(address => mapping(bool => UserBet))) public binaryBets;
    mapping(uint256 => mapping(bool => uint256)) public binaryTotals;
    mapping(uint256 => mapping(address => mapping(uint256 => UserBet))) public multiBets;
    mapping(uint256 => mapping(uint256 => uint256)) public multiTotals;
    mapping(address => uint256) public creatorFeesUSDT;
    mapping(address => uint256) public creatorFeesUSDC;
    mapping(uint256 => bool) public resolutionTriggered;
    mapping(uint256 => uint256) public resolutionTriggerTime;
    mapping(uint256 => Proposal) public proposals;
    mapping(uint256 => mapping(address => bool)) public hasVoted;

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
    event ResolutionProposed(uint256 indexed cardId, address indexed proposer, uint256 value, uint256 bond, bool isPrivileged);
    event ResolutionDisputed(uint256 indexed cardId, address indexed challenger, uint256 value, uint256 bond);
    event VoteCast(uint256 indexed cardId, address indexed voter, bool supportsProposer, uint256 weight);
    event ResolutionFinalized(uint256 indexed cardId, bool proposerWon, address winner, uint256 proposerBond, uint256 challengerBond);
    event MarketInvalidated(uint256 indexed cardId);
    event EmergencyResolved(uint256 indexed cardId, uint256 outcome);
    
    // Migration events
    event MigrationStarted(address indexed oldContract);
    event CardMigrated(uint256 indexed cardId, address indexed creator);
    event UserBetMigrated(uint256 indexed cardId, address indexed user, uint256 side, uint256 amount);
    event MigrationFinalized();
    event OptionNamesFixed(uint256 indexed cardId, string[] optionNames);

    // ============ Modifiers ============
    
    modifier onlyDuringMigration() {
        if (!migrationActive || migrationFinalized) revert MigrationNotActive();
        _;
    }
    
    modifier onlyAfterMigration() {
        if (migrationActive) revert MigrationNotActive();
        _;
    }

    // ============ Constructor ============
    
    constructor(address _oldContract) {
        oldContract = _oldContract;
        emit MigrationStarted(_oldContract);
    }

    // ============ Migration Functions ============
    
    /**
     * @notice Migrate a card from V1 contract
     * @dev Only callable by owner during migration period
     */
    function migrateCard(
        uint256 _cardId,
        uint256 _netuid,
        uint256 _bettedPrice,
        uint256 _timestamp,
        address _creator,
        uint256 _creationTime,
        CardType _cardType,
        CardCategory _category,
        string calldata _question,
        string[] calldata _optionNames,
        bool _resolved,
        bool _outcome,
        uint256 _winningOption,
        uint256 _platformFeeBps,
        bool _isInvalid
    ) external onlyOwner onlyDuringMigration {
        if (migratedCards[_cardId]) revert CardAlreadyMigrated();
        
        Card storage card = cards[_cardId];
        card.id = _cardId;
        card.netuid = _netuid;
        card.bettedPrice = _bettedPrice;
        card.timestamp = _timestamp;
        card.creator = _creator;
        card.creationTime = _creationTime;
        card.cardType = _cardType;
        card.category = _category;
        card.question = _question;
        card.resolved = _resolved;
        card.outcome = _outcome;
        card.winningOption = _winningOption;
        card.platformFeeBps = _platformFeeBps;
        
        for (uint256 i = 0; i < _optionNames.length; i++) {
            card.optionNames.push(_optionNames[i]);
        }
        
        cardExists[_cardId] = true;
        migratedCards[_cardId] = true;
        isInvalidMarket[_cardId] = _isInvalid;
        
        // Update nextCardId if needed
        if (_cardId >= nextCardId) {
            nextCardId = _cardId + 1;
        }
        
        emit CardMigrated(_cardId, _creator);
    }
    
    /**
     * @notice Migrate card token balances
     */
    function migrateCardBalance(
        uint256 _cardId,
        uint256 _usdtTotal,
        uint256 _usdcTotal,
        uint256 _usdtLiquidity,
        uint256 _usdcLiquidity
    ) external onlyOwner onlyDuringMigration {
        if (!migratedCards[_cardId]) revert CardNotFound();
        
        CardTokenBalance storage bal = cardBalances[_cardId];
        bal.usdtTotal = _usdtTotal;
        bal.usdcTotal = _usdcTotal;
        bal.usdtLiquidity = _usdtLiquidity;
        bal.usdcLiquidity = _usdcLiquidity;
    }
    
    /**
     * @notice Migrate binary totals for a card
     */
    function migrateBinaryTotals(
        uint256 _cardId,
        uint256 _yesTotal,
        uint256 _noTotal
    ) external onlyOwner onlyDuringMigration {
        if (!migratedCards[_cardId]) revert CardNotFound();
        
        binaryTotals[_cardId][true] = _yesTotal;
        binaryTotals[_cardId][false] = _noTotal;
    }
    
    /**
     * @notice Migrate multi totals for a card
     */
    function migrateMultiTotals(
        uint256 _cardId,
        uint256[] calldata _optionTotals
    ) external onlyOwner onlyDuringMigration {
        if (!migratedCards[_cardId]) revert CardNotFound();
        
        for (uint256 i = 0; i < _optionTotals.length; i++) {
            multiTotals[_cardId][i] = _optionTotals[i];
        }
    }
    
    /**
     * @notice Migrate a user's binary bet
     */
    function migrateUserBinaryBet(
        uint256 _cardId,
        address _user,
        bool _isYes,
        uint256 _amount,
        address _token,
        bool _claimed
    ) external onlyOwner onlyDuringMigration {
        if (!migratedCards[_cardId]) revert CardNotFound();
        
        UserBet storage bet = binaryBets[_cardId][_user][_isYes];
        bet.amount = _amount;
        bet.token = _token;
        bet.claimed = _claimed;
        
        emit UserBetMigrated(_cardId, _user, _isYes ? 1 : 0, _amount);
    }
    
    /**
     * @notice Migrate a user's multi bet
     */
    function migrateUserMultiBet(
        uint256 _cardId,
        address _user,
        uint256 _optionIndex,
        uint256 _amount,
        address _token,
        bool _claimed
    ) external onlyOwner onlyDuringMigration {
        if (!migratedCards[_cardId]) revert CardNotFound();
        
        UserBet storage bet = multiBets[_cardId][_user][_optionIndex];
        bet.amount = _amount;
        bet.token = _token;
        bet.claimed = _claimed;
        
        emit UserBetMigrated(_cardId, _user, _optionIndex, _amount);
    }
    
    /**
     * @notice Migrate creator fees
     */
    function migrateCreatorFees(
        address _creator,
        uint256 _usdtFees,
        uint256 _usdcFees
    ) external onlyOwner onlyDuringMigration {
        creatorFeesUSDT[_creator] = _usdtFees;
        creatorFeesUSDC[_creator] = _usdcFees;
    }
    
    /**
     * @notice Transfer tokens from old contract (requires approval from old contract)
     * @dev Call this after migrating all data to transfer the funds
     */
    function migrateFunds(
        address _token,
        uint256 _amount
    ) external onlyOwner onlyDuringMigration {
        IERC20(_token).safeTransferFrom(oldContract, address(this), _amount);
    }
    
    /**
     * @notice Finalize migration - locks migration functions forever
     */
    function finalizeMigration() external onlyOwner onlyDuringMigration {
        migrationActive = false;
        migrationFinalized = true;
        emit MigrationFinalized();
    }

    /**
     * @notice Fix option names for already-migrated cards that have empty option names
     * @dev Only callable by owner, only works if optionNames array is currently empty
     * @param _cardId The card ID to fix
     * @param _optionNames The option names to set
     */
    function fixOptionNames(
        uint256 _cardId,
        string[] calldata _optionNames
    ) external onlyOwner {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        
        // Only allow fixing if it's a multi-option card
        if (card.cardType != CardType.Multi) revert InvalidCardType();
        
        // Only allow fixing if optionNames is currently empty
        if (card.optionNames.length > 0) revert OptionNamesAlreadySet();
        
        // Require at least 2 options
        if (_optionNames.length < 2) revert InvalidOptionsArray();
        
        // Set the option names
        for (uint256 i = 0; i < _optionNames.length; i++) {
            card.optionNames.push(_optionNames[i]);
        }
        
        emit OptionNamesFixed(_cardId, _optionNames);
    }

    // ============ Token Configuration ============
    
    function configureTokens(address _usdt, address _usdc) external onlyOwner {
        if (tokensConfigured) revert TokensAlreadySet();
        require(_usdt != address(0) && _usdc != address(0), "Invalid addresses");
        require(_usdt != _usdc, "Must be different tokens");
        
        usdtAddress = _usdt;
        usdcAddress = _usdc;
        tokensConfigured = true;
        
        emit TokensConfigured(_usdt, _usdc);
    }
    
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
    
    function emergencyPause() external onlyOwner {
        _pause();
        emit EmergencyPaused(msg.sender);
    }
    
    function emergencyUnpause() external onlyOwner {
        _unpause();
        emit EmergencyUnpaused(msg.sender);
    }
    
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
        card.platformFeeBps = platformFee;
        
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
        card.platformFeeBps = platformFee;
        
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

    // ============ Payout Functions ============
    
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
        
        userBet.claimed = true;
        
        (uint256 usdtPayout, uint256 usdcPayout) = _calculateProportionalPayout(
            _cardId,
            userAmount,
            userToken,
            binaryTotals[_cardId][winningSide],
            binaryTotals[_cardId][!winningSide]
        );
        
        _decrementLiquidity(_cardId, usdtPayout, usdcPayout);
        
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
        
        uint256 netUserBet = (totalUserBet * (FEE_DENOMINATOR - card.platformFeeBps)) / FEE_DENOMINATOR;
        
        uint256 usdtRefund = (netUserBet * bal.usdtLiquidity) / totalPool;
        uint256 usdcRefund = (netUserBet * bal.usdcLiquidity) / totalPool;
        
        if (usdtRefund > bal.usdtLiquidity) usdtRefund = bal.usdtLiquidity;
        if (usdcRefund > bal.usdcLiquidity) usdcRefund = bal.usdcLiquidity;
        
        _decrementLiquidity(_cardId, usdtRefund, usdcRefund);
        
        if (usdtRefund > 0) {
            IERC20(usdtAddress).safeTransfer(msg.sender, usdtRefund);
        }
        if (usdcRefund > 0) {
            IERC20(usdcAddress).safeTransfer(msg.sender, usdcRefund);
        }
        
        emit RefundClaimed(_cardId, msg.sender, usdtRefund, usdcRefund);
    }

    // ============ Resolution Functions ============
    
    /**
     * @notice Standard resolution proposal (requires bond)
     * @dev Anyone can call, but must pay bond
     * @param _cardId The card ID to propose resolution for
     * @param _value The proposed outcome:
     *               - Binary cards: 0 = NO wins, 1 = YES wins, INVALID_MARKET = invalid
     *               - Multi cards: option index (0, 1, 2, ...) or INVALID_MARKET = invalid
     * @param _token Token to pay bond with (USDT or USDC)
     * @param _bondAmount Bond amount (must be >= getRequiredBond())
     */
    function proposeResolution(
        uint256 _cardId,
        uint256 _value,
        address _token,
        uint256 _bondAmount
    ) external nonReentrant whenNotPaused {
        _proposeResolutionInternal(_cardId, _value, _token, _bondAmount, false);
    }
    
    /**
     * @notice Privileged resolution proposal (NO bond required)
     * @dev Only callable by card creator or contract owner
     *      Works for BOTH binary and multi-option cards
     * @param _cardId The card ID to propose resolution for
     * @param _value The proposed outcome:
     *               - Binary cards: 0 = NO wins, 1 = YES wins, INVALID_MARKET = invalid
     *               - Multi cards: option index (0, 1, 2, ...) or INVALID_MARKET = invalid
     * 
     * Example usage:
     *   Binary card (YES wins):  privilegedProposeResolution(cardId, 1)
     *   Binary card (NO wins):   privilegedProposeResolution(cardId, 0)
     *   Multi card (option 2):   privilegedProposeResolution(cardId, 2)
     *   Mark as invalid:         privilegedProposeResolution(cardId, INVALID_MARKET)
     */
    function privilegedProposeResolution(
        uint256 _cardId,
        uint256 _value
    ) external nonReentrant whenNotPaused {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        
        // Only owner or creator can use privileged resolution
        if (msg.sender != owner() && msg.sender != card.creator) {
            revert NotPrivileged();
        }
        
        // Pass zero bond, mark as privileged
        // Works for both Binary and Multi cards - validation happens in _proposeResolutionInternal
        _proposeResolutionInternal(_cardId, _value, address(0), 0, true);
    }
    
    /**
     * @notice Internal resolution proposal logic
     */
    function _proposeResolutionInternal(
        uint256 _cardId,
        uint256 _value,
        address _token,
        uint256 _bondAmount,
        bool _isPrivileged
    ) internal {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        if (card.resolved) revert CardAlreadyResolved();
        if (!canProposeResolution(_cardId)) revert ResolutionNotTriggered();
        if (proposals[_cardId].proposer != address(0)) revert ResolutionAlreadyProposed();
        
        // Validate value based on card type
        if (card.cardType == CardType.Binary) {
            if (_value != 0 && _value != 1 && _value != INVALID_MARKET) {
                revert InvalidBinaryOutcome();
            }
        } else {
            if (_value != INVALID_MARKET && _value >= card.optionNames.length) {
                revert InvalidOption();
            }
        }
        
        // If not privileged, require bond
        if (!_isPrivileged) {
            if (!tokensConfigured) revert TokensNotConfigured();
            if (!isTokenAccepted(_token)) revert TokenNotAccepted();
            
            uint256 requiredBond = _getRequiredBond(_cardId);
            if (_bondAmount < requiredBond) revert InsufficientBond();
            
            IERC20(_token).safeTransferFrom(msg.sender, address(this), _bondAmount);
        }
        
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
            votingStartTime: 0,
            isPrivileged: _isPrivileged
        });
        
        emit ResolutionProposed(_cardId, msg.sender, _value, _bondAmount, _isPrivileged);
    }
    
    /**
     * @notice Dispute a proposed resolution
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
        
        if (_alternativeValue == proposal.proposedValue) revert SameAsProposal();
        
        Card storage card = cards[_cardId];
        if (card.cardType == CardType.Binary) {
            if (_alternativeValue != 0 && _alternativeValue != 1 && _alternativeValue != INVALID_MARKET) {
                revert InvalidBinaryOutcome();
            }
        } else {
            if (_alternativeValue != INVALID_MARKET && _alternativeValue >= card.optionNames.length) {
                revert InvalidOption();
            }
        }
        
        // For privileged proposals (no bond), challenger just needs standard bond
        // For regular proposals, challenger needs 1.5x
        uint256 requiredBond;
        if (proposal.isPrivileged) {
            requiredBond = _getRequiredBond(_cardId);
        } else {
            requiredBond = (proposal.bondAmount * challengerMultiplier) / 100;
        }
        
        if (_bondAmount < requiredBond) revert InsufficientBond();
        
        IERC20(_token).safeTransferFrom(msg.sender, address(this), _bondAmount);
        
        proposal.disputed = true;
        proposal.challenger = msg.sender;
        proposal.challengerBond = _bondAmount;
        proposal.challengerToken = _token;
        proposal.challengerValue = _alternativeValue;
        proposal.votingStartTime = block.timestamp;
        
        emit ResolutionDisputed(_cardId, msg.sender, _alternativeValue, _bondAmount);
    }
    
    /**
     * @notice Vote on a disputed resolution
     */
    function voteOnResolution(uint256 _cardId, bool _supportsProposer) external nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) revert VotingNotActive();
        if (hasVoted[_cardId][msg.sender]) revert AlreadyVoted();
        
        if (block.timestamp >= proposal.votingStartTime + votingPeriod) {
            revert VotingNotActive();
        }
        
        Card storage card = cards[_cardId];
        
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
            if (block.timestamp < proposal.proposalTime + disputePeriod) {
                revert DisputePeriodActive();
            }
            proposerWins = true;
            bondWinner = proposal.proposer;
        } else {
            if (block.timestamp < proposal.votingStartTime + votingPeriod) {
                revert VotingPeriodNotEnded();
            }
            
            proposerWins = proposal.yesVotes >= proposal.noVotes;
            bondWinner = proposerWins ? proposal.proposer : proposal.challenger;
        }
        
        card.resolved = true;
        uint256 winningValue = proposerWins ? proposal.proposedValue : proposal.challengerValue;
        
        if (card.cardType == CardType.Binary) {
            if (winningValue == INVALID_MARKET) {
                isInvalidMarket[_cardId] = true;
                emit MarketInvalidated(_cardId);
            } else {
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
        
        // Pay winner bonds (if any)
        if (proposal.bondAmount > 0 && proposal.bondToken != address(0)) {
            IERC20(proposal.bondToken).safeTransfer(bondWinner, proposal.bondAmount);
        }
        if (proposal.disputed && proposal.challengerBond > 0) {
            IERC20(proposal.challengerToken).safeTransfer(bondWinner, proposal.challengerBond);
        }
        
        emit ResolutionFinalized(_cardId, proposerWins, bondWinner, proposal.bondAmount, proposal.challengerBond);
        emit CardResolved(_cardId, winningValue);
    }
    
    /**
     * @notice Emergency resolve by owner after timeout
     */
    function emergencyResolve(uint256 _cardId, uint256 _outcome) external onlyOwner nonReentrant {
        if (!cardExists[_cardId]) revert CardNotFound();
        
        Card storage card = cards[_cardId];
        if (card.resolved) revert CardAlreadyResolved();
        if (block.timestamp < card.timestamp + emergencyTimeout) revert EmergencyTimeoutNotReached();
        
        card.resolved = true;
        
        if (card.cardType == CardType.Binary) {
            if (_outcome > 1) {
                isInvalidMarket[_cardId] = true;
                emit MarketInvalidated(_cardId);
            } else {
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
        
        Proposal storage proposal = proposals[_cardId];
        if (proposal.proposer != address(0) && proposal.bondAmount > 0 && proposal.bondToken != address(0)) {
            IERC20(proposal.bondToken).safeTransfer(proposal.proposer, proposal.bondAmount);
        }
        if (proposal.disputed && proposal.challengerBond > 0) {
            IERC20(proposal.challengerToken).safeTransfer(proposal.challenger, proposal.challengerBond);
        }
        
        emit EmergencyResolved(_cardId, _outcome);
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
        uint256 feeBps = card.platformFeeBps;
        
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
        
        if (usdtPayout > bal.usdtLiquidity) usdtPayout = bal.usdtLiquidity;
        if (usdcPayout > bal.usdcLiquidity) usdcPayout = bal.usdcLiquidity;
    }
    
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
    
    function _getRequiredBond(uint256 _cardId) internal view returns (uint256) {
        CardTokenBalance storage bal = cardBalances[_cardId];
        uint256 totalLiquidity = bal.usdtLiquidity + bal.usdcLiquidity;
        
        uint256 liquidityBond = (totalLiquidity * minBondPercentage) / FEE_DENOMINATOR;
        return liquidityBond > resolutionBond ? liquidityBond : resolutionBond;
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
    
    function getProposal(uint256 _cardId) external view returns (Proposal memory) {
        return proposals[_cardId];
    }
    
    function getRequiredBond(uint256 _cardId) external view returns (uint256) {
        return _getRequiredBond(_cardId);
    }
    
    function isVotingActive(uint256 _cardId) external view returns (bool) {
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) return false;
        return block.timestamp < proposal.votingStartTime + votingPeriod;
    }
    
    function getDisputeTimeRemaining(uint256 _cardId) external view returns (uint256) {
        Proposal storage proposal = proposals[_cardId];
        if (proposal.proposer == address(0) || proposal.disputed) return 0;
        
        uint256 endTime = proposal.proposalTime + disputePeriod;
        if (block.timestamp >= endTime) return 0;
        return endTime - block.timestamp;
    }
    
    function getVotingTimeRemaining(uint256 _cardId) external view returns (uint256) {
        Proposal storage proposal = proposals[_cardId];
        if (!proposal.disputed) return 0;
        
        uint256 endTime = proposal.votingStartTime + votingPeriod;
        if (block.timestamp >= endTime) return 0;
        return endTime - block.timestamp;
    }
    
    function getPendingChange(bytes32 _changeId) external view returns (uint256 newValue, uint256 executeTime, bool pending) {
        PendingChange storage change = pendingChanges[_changeId];
        return (change.newValue, change.executeTime, change.pending);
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

    // ============ Admin Resolution Setters ============
    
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

