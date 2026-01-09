// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title BullBearCasino
 * @notice A P2P betting game where users bet on Bull or Bear sides
 * @dev Two game modes alternate:
 *   - Bull Rush: Side with MORE money wins
 *   - Bear Trap: Side with LESS money wins (underdog wins)
 */
contract BullBearCasino is ReentrancyGuard, Ownable {
    // ==================== ENUMS ====================
    
    enum GameType {
        BullRush,   // More money wins
        BearTrap    // Less money wins (underdog)
    }
    
    enum Side {
        Bull,
        Bear
    }
    
    enum GamePhase {
        NotStarted,
        Betting,      // Active betting period
        Calculating,  // Brief pause before result
        Resolved,     // Winner determined, claiming open
        Finalized     // All claims processed, game archived
    }

    // ==================== STRUCTS ====================
    
    struct Game {
        uint256 id;
        GameType gameType;
        GamePhase phase;
        uint256 bullPool;           // Total TAO on Bull
        uint256 bearPool;           // Total TAO on Bear
        uint256 bullBettors;        // Number of Bull bettors
        uint256 bearBettors;        // Number of Bear bettors
        uint256 startTime;          // When betting opens
        uint256 endTime;            // When betting closes
        uint256 resolvedTime;       // When game was resolved
        Side winningSide;           // Which side won
        uint256 totalLiquidity;     // Net pool after fees
        bool hasWinner;             // True if game has been resolved
    }
    
    struct UserBet {
        uint256 amount;
        Side side;
        bool claimed;
    }

    // ==================== CUSTOM ERRORS ====================
    
    error GameNotFound();
    error GameNotInBettingPhase();
    error GameAlreadyResolved();
    error GameNotResolved();
    error BettingPeriodEnded();
    error BettingPeriodNotEnded();
    error InvalidBetAmount();
    error AlreadyBetOnThisSide();
    error NoBetTolaim();
    error AlreadyClaimed();
    error TransferFailed();
    error NoActiveGame();
    error GameStillActive();
    error InvalidGameDuration();
    error NotEnoughParticipation();

    // ==================== STATE VARIABLES ====================
    
    uint256 public nextGameId = 1;
    uint256 public platformFee = 150; // 1.5% (150/10000)
    uint256 public constant FEE_DENOMINATOR = 10000;
    uint256 public accumulatedFees = 0;
    
    // Game timing parameters (in seconds)
    uint256 public bettingDuration = 105 minutes;  // 1h 45m betting
    uint256 public finalCallDuration = 15 minutes; // 15m final call (part of betting)
    uint256 public breakDuration = 15 minutes;     // 15m between games
    
    // Minimum participation for game to be valid
    uint256 public minTotalBets = 2;          // At least 2 bettors total
    uint256 public minPoolSize = 0.1 ether;   // Minimum 0.1 TAO in pool
    
    // Current active game
    uint256 public currentGameId = 0;
    
    // Mappings
    mapping(uint256 => Game) public games;
    mapping(uint256 => mapping(address => UserBet)) public userBets;
    mapping(uint256 => address[]) public gameBettors; // Track all bettors per game
    
    // ==================== EVENTS ====================
    
    event GameCreated(
        uint256 indexed gameId,
        GameType gameType,
        uint256 startTime,
        uint256 endTime
    );
    
    event BetPlaced(
        uint256 indexed gameId,
        address indexed bettor,
        Side side,
        uint256 amount,
        uint256 newPoolTotal
    );
    
    event GameResolved(
        uint256 indexed gameId,
        GameType gameType,
        Side winningSide,
        uint256 bullPool,
        uint256 bearPool,
        uint256 bullBettors,
        uint256 bearBettors
    );
    
    event WinningsClaimed(
        uint256 indexed gameId,
        address indexed bettor,
        uint256 betAmount,
        uint256 winnings
    );
    
    event GameCancelled(
        uint256 indexed gameId,
        string reason
    );
    
    event RefundClaimed(
        uint256 indexed gameId,
        address indexed bettor,
        uint256 amount
    );

    // ==================== CONSTRUCTOR ====================
    
    constructor() {
        // No initialization needed - first game starts when startNewGame is called
    }

    // ==================== MAIN FUNCTIONS ====================
    
    /**
     * @notice Start a new game (can be called by anyone if no active game)
     * @param _gameType The type of game (BullRush or BearTrap)
     */
    function startNewGame(GameType _gameType) external {
        // Ensure no active game or previous game is finalized
        if (currentGameId > 0) {
            Game storage prevGame = games[currentGameId];
            if (prevGame.phase == GamePhase.Betting) revert GameStillActive();
            if (prevGame.phase == GamePhase.Calculating) revert GameStillActive();
            // Allow starting new game if previous is Resolved/Finalized
        }
        
        uint256 gameId = nextGameId++;
        uint256 startTime = block.timestamp;
        uint256 endTime = startTime + bettingDuration;
        
        games[gameId] = Game({
            id: gameId,
            gameType: _gameType,
            phase: GamePhase.Betting,
            bullPool: 0,
            bearPool: 0,
            bullBettors: 0,
            bearBettors: 0,
            startTime: startTime,
            endTime: endTime,
            resolvedTime: 0,
            winningSide: Side.Bull, // Default, updated on resolve
            totalLiquidity: 0,
            hasWinner: false
        });
        
        currentGameId = gameId;
        
        emit GameCreated(gameId, _gameType, startTime, endTime);
    }
    
    /**
     * @notice Place a bet on Bull or Bear
     * @param _gameId The game ID to bet on
     * @param _side Bull or Bear
     */
    function placeBet(uint256 _gameId, Side _side) external payable nonReentrant {
        if (_gameId == 0 || _gameId >= nextGameId) revert GameNotFound();
        
        Game storage game = games[_gameId];
        
        if (game.phase != GamePhase.Betting) revert GameNotInBettingPhase();
        if (block.timestamp >= game.endTime) revert BettingPeriodEnded();
        if (msg.value == 0) revert InvalidBetAmount();
        
        UserBet storage existingBet = userBets[_gameId][msg.sender];
        
        // If user already bet, they can only add to the same side
        if (existingBet.amount > 0 && existingBet.side != _side) {
            revert AlreadyBetOnThisSide();
        }
        
        uint256 amount = msg.value;
        uint256 feeAmount = (amount * platformFee) / FEE_DENOMINATOR;
        uint256 netAmount = amount - feeAmount;
        
        // Update user bet
        bool isNewBettor = existingBet.amount == 0;
        existingBet.amount += amount;
        existingBet.side = _side;
        existingBet.claimed = false;
        
        // Update game pools
        if (_side == Side.Bull) {
            game.bullPool += amount;
            if (isNewBettor) {
                game.bullBettors++;
                gameBettors[_gameId].push(msg.sender);
            }
        } else {
            game.bearPool += amount;
            if (isNewBettor) {
                game.bearBettors++;
                gameBettors[_gameId].push(msg.sender);
            }
        }
        
        game.totalLiquidity += netAmount;
        accumulatedFees += feeAmount;
        
        uint256 newPoolTotal = _side == Side.Bull ? game.bullPool : game.bearPool;
        
        emit BetPlaced(_gameId, msg.sender, _side, amount, newPoolTotal);
    }
    
    /**
     * @notice Resolve a game after betting period ends
     * @param _gameId The game ID to resolve
     */
    function resolveGame(uint256 _gameId) external {
        if (_gameId == 0 || _gameId >= nextGameId) revert GameNotFound();
        
        Game storage game = games[_gameId];
        
        if (game.phase != GamePhase.Betting) revert GameAlreadyResolved();
        if (block.timestamp < game.endTime) revert BettingPeriodNotEnded();
        
        uint256 totalBettors = game.bullBettors + game.bearBettors;
        uint256 totalPool = game.bullPool + game.bearPool;
        
        // Check minimum participation
        if (totalBettors < minTotalBets || totalPool < minPoolSize) {
            // Cancel game and allow refunds
            game.phase = GamePhase.Finalized;
            game.hasWinner = false;
            
            // Return fees to liquidity for refunds
            game.totalLiquidity = totalPool;
            accumulatedFees -= (totalPool * platformFee) / FEE_DENOMINATOR;
            
            emit GameCancelled(_gameId, "Insufficient participation");
            return;
        }
        
        // Determine winner based on game type
        Side winner;
        
        if (game.gameType == GameType.BullRush) {
            // More money wins
            if (game.bullPool >= game.bearPool) {
                winner = Side.Bull;
            } else {
                winner = Side.Bear;
            }
        } else {
            // Bear Trap: Less money wins (underdog)
            if (game.bullPool <= game.bearPool) {
                winner = Side.Bull;
            } else {
                winner = Side.Bear;
            }
        }
        
        game.winningSide = winner;
        game.hasWinner = true;
        game.phase = GamePhase.Resolved;
        game.resolvedTime = block.timestamp;
        
        emit GameResolved(
            _gameId,
            game.gameType,
            winner,
            game.bullPool,
            game.bearPool,
            game.bullBettors,
            game.bearBettors
        );
    }
    
    /**
     * @notice Claim winnings from a resolved game
     * @param _gameId The game ID to claim from
     */
    function claimWinnings(uint256 _gameId) external nonReentrant {
        if (_gameId == 0 || _gameId >= nextGameId) revert GameNotFound();
        
        Game storage game = games[_gameId];
        UserBet storage bet = userBets[_gameId][msg.sender];
        
        if (bet.amount == 0) revert NoBetTolaim();
        if (bet.claimed) revert AlreadyClaimed();
        
        uint256 payout = 0;
        
        // Handle cancelled games (refund)
        if (!game.hasWinner && game.phase == GamePhase.Finalized) {
            // Full refund (fees were already returned to pool)
            payout = bet.amount;
            bet.claimed = true;
            
            (bool success, ) = payable(msg.sender).call{value: payout}("");
            if (!success) revert TransferFailed();
            
            emit RefundClaimed(_gameId, msg.sender, payout);
            return;
        }
        
        if (game.phase != GamePhase.Resolved && game.phase != GamePhase.Finalized) {
            revert GameNotResolved();
        }
        
        // Check if user is on winning side
        if (bet.side != game.winningSide) {
            // User lost - mark as claimed but no payout
            bet.claimed = true;
            return;
        }
        
        // Calculate winnings
        uint256 winningPool = game.winningSide == Side.Bull ? game.bullPool : game.bearPool;
        
        // User's share of the total liquidity (after fees)
        payout = (bet.amount * game.totalLiquidity) / winningPool;
        
        bet.claimed = true;
        
        if (payout > 0) {
            (bool success, ) = payable(msg.sender).call{value: payout}("");
            if (!success) revert TransferFailed();
        }
        
        emit WinningsClaimed(_gameId, msg.sender, bet.amount, payout);
    }

    // ==================== VIEW FUNCTIONS ====================
    
    /**
     * @notice Get game details
     */
    function getGame(uint256 _gameId) external view returns (Game memory) {
        if (_gameId == 0 || _gameId >= nextGameId) revert GameNotFound();
        return games[_gameId];
    }
    
    /**
     * @notice Get current active game
     */
    function getCurrentGame() external view returns (Game memory) {
        if (currentGameId == 0) revert NoActiveGame();
        return games[currentGameId];
    }
    
    /**
     * @notice Get user's bet for a game
     */
    function getUserBet(uint256 _gameId, address _user) external view returns (UserBet memory) {
        return userBets[_gameId][_user];
    }
    
    /**
     * @notice Calculate potential payout for a bet
     * @dev Returns current potential payout based on pool state
     */
    function calculatePotentialPayout(
        uint256 _gameId, 
        Side _side, 
        uint256 _amount
    ) external view returns (uint256) {
        if (_gameId == 0 || _gameId >= nextGameId) return 0;
        
        Game storage game = games[_gameId];
        
        uint256 feeAmount = (_amount * platformFee) / FEE_DENOMINATOR;
        uint256 netAmount = _amount - feeAmount;
        
        uint256 sidePool = _side == Side.Bull ? game.bullPool : game.bearPool;
        uint256 newSidePool = sidePool + _amount;
        uint256 newTotalLiquidity = game.totalLiquidity + netAmount;
        
        // Potential payout if this side wins
        return (_amount * newTotalLiquidity) / newSidePool;
    }
    
    /**
     * @notice Get current multiplier for a side
     * @dev Returns multiplier as basis points (10000 = 1x)
     */
    function getCurrentMultiplier(uint256 _gameId, Side _side) external view returns (uint256) {
        if (_gameId == 0 || _gameId >= nextGameId) return 10000;
        
        Game storage game = games[_gameId];
        
        uint256 sidePool = _side == Side.Bull ? game.bullPool : game.bearPool;
        if (sidePool == 0) return 0; // Can't calculate
        
        // Multiplier = totalLiquidity / sidePool (in basis points)
        return (game.totalLiquidity * 10000) / sidePool;
    }
    
    /**
     * @notice Get time remaining in current betting period
     */
    function getTimeRemaining(uint256 _gameId) external view returns (uint256) {
        if (_gameId == 0 || _gameId >= nextGameId) return 0;
        
        Game storage game = games[_gameId];
        
        if (game.phase != GamePhase.Betting) return 0;
        if (block.timestamp >= game.endTime) return 0;
        
        return game.endTime - block.timestamp;
    }
    
    /**
     * @notice Check if we're in final call period
     */
    function isInFinalCall(uint256 _gameId) external view returns (bool) {
        if (_gameId == 0 || _gameId >= nextGameId) return false;
        
        Game storage game = games[_gameId];
        
        if (game.phase != GamePhase.Betting) return false;
        
        uint256 finalCallStart = game.endTime - finalCallDuration;
        return block.timestamp >= finalCallStart && block.timestamp < game.endTime;
    }
    
    /**
     * @notice Get total games count
     */
    function getGameCount() external view returns (uint256) {
        return nextGameId - 1;
    }
    
    /**
     * @notice Get all bettors for a game
     */
    function getGameBettors(uint256 _gameId) external view returns (address[] memory) {
        return gameBettors[_gameId];
    }
    
    /**
     * @notice Get next game type (alternates)
     */
    function getNextGameType() external view returns (GameType) {
        if (currentGameId == 0) return GameType.BullRush;
        
        Game storage current = games[currentGameId];
        if (current.gameType == GameType.BullRush) {
            return GameType.BearTrap;
        } else {
            return GameType.BullRush;
        }
    }

    // ==================== ADMIN FUNCTIONS ====================
    
    function setPlatformFee(uint256 _fee) external onlyOwner {
        require(_fee <= 1000, "Fee cannot exceed 10%");
        platformFee = _fee;
    }
    
    function setBettingDuration(uint256 _duration) external onlyOwner {
        if (_duration < 30 minutes || _duration > 24 hours) revert InvalidGameDuration();
        bettingDuration = _duration;
    }
    
    function setBreakDuration(uint256 _duration) external onlyOwner {
        if (_duration < 5 minutes || _duration > 1 hours) revert InvalidGameDuration();
        breakDuration = _duration;
    }
    
    function setMinParticipation(uint256 _minBets, uint256 _minPool) external onlyOwner {
        minTotalBets = _minBets;
        minPoolSize = _minPool;
    }
    
    function withdrawFees() external onlyOwner {
        uint256 fees = accumulatedFees;
        if (fees > 0) {
            accumulatedFees = 0;
            (bool success, ) = payable(owner()).call{value: fees}("");
            if (!success) revert TransferFailed();
        }
    }
    
    function getAccumulatedFees() external view returns (uint256) {
        return accumulatedFees;
    }
    
    /**
     * @notice Emergency: Cancel an active game and enable refunds
     */
    function emergencyCancelGame(uint256 _gameId) external onlyOwner {
        if (_gameId == 0 || _gameId >= nextGameId) revert GameNotFound();
        
        Game storage game = games[_gameId];
        
        if (game.phase == GamePhase.Finalized) revert GameAlreadyResolved();
        
        // Return fees to pool for refunds
        uint256 totalPool = game.bullPool + game.bearPool;
        uint256 feesPaid = (totalPool * platformFee) / FEE_DENOMINATOR;
        
        game.totalLiquidity = totalPool;
        if (accumulatedFees >= feesPaid) {
            accumulatedFees -= feesPaid;
        }
        
        game.phase = GamePhase.Finalized;
        game.hasWinner = false;
        
        emit GameCancelled(_gameId, "Emergency cancellation by owner");
    }

    // Allow contract to receive native TAO
    receive() external payable {}
}

