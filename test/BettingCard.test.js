const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");

describe("BettingCard", function () {
  let bettingCard;
  let usdt;
  let usdc;
  let owner;
  let user1;
  let user2;
  let user3;

  const DECIMALS = 6;
  const parseAmount = (amount) => ethers.parseUnits(amount.toString(), DECIMALS);
  const ONE_DAY = 24 * 60 * 60;
  const INVALID_MARKET = ethers.MaxUint256;

  beforeEach(async function () {
    [owner, user1, user2, user3] = await ethers.getSigners();

    // Deploy mock tokens
    const MockERC20 = await ethers.getContractFactory("MockERC20");
    usdt = await MockERC20.deploy("USDT", "USDT", DECIMALS);
    usdc = await MockERC20.deploy("USDC", "USDC", DECIMALS);

    // Deploy BettingCard
    const BettingCard = await ethers.getContractFactory("BettingCard");
    bettingCard = await BettingCard.deploy();

    // Configure tokens (one-time setup - immutable)
    await bettingCard.configureTokens(
      await usdt.getAddress(),
      await usdc.getAddress()
    );

    // Mint tokens to users
    await usdt.mint(user1.address, parseAmount(10000));
    await usdt.mint(user2.address, parseAmount(10000));
    await usdt.mint(user3.address, parseAmount(10000));
    await usdc.mint(user1.address, parseAmount(10000));
    await usdc.mint(user2.address, parseAmount(10000));
    await usdc.mint(user3.address, parseAmount(10000));

    // Approve contract
    const contractAddr = await bettingCard.getAddress();
    await usdt.connect(user1).approve(contractAddr, ethers.MaxUint256);
    await usdt.connect(user2).approve(contractAddr, ethers.MaxUint256);
    await usdt.connect(user3).approve(contractAddr, ethers.MaxUint256);
    await usdc.connect(user1).approve(contractAddr, ethers.MaxUint256);
    await usdc.connect(user2).approve(contractAddr, ethers.MaxUint256);
    await usdc.connect(user3).approve(contractAddr, ethers.MaxUint256);
  });

  describe("Token Configuration", function () {
    it("Should configure tokens correctly", async function () {
      const configuredUsdt = await bettingCard.usdtAddress();
      const configuredUsdc = await bettingCard.usdcAddress();
      const isConfigured = await bettingCard.tokensConfigured();
      
      expect(configuredUsdt).to.equal(await usdt.getAddress());
      expect(configuredUsdc).to.equal(await usdc.getAddress());
      expect(isConfigured).to.be.true;
    });

    it("Should reject reconfiguration", async function () {
      await expect(
        bettingCard.configureTokens(
          await usdt.getAddress(),
          await usdc.getAddress()
        )
      ).to.be.revertedWithCustomError(bettingCard, "TokensAlreadySet");
    });

    it("Should accept configured tokens", async function () {
      expect(await bettingCard.isTokenAccepted(await usdt.getAddress())).to.be.true;
      expect(await bettingCard.isTokenAccepted(await usdc.getAddress())).to.be.true;
      expect(await bettingCard.isTokenAccepted(owner.address)).to.be.false;
    });
  });

  describe("Card Creation", function () {
    it("Should create a binary card", async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      const usdtAddr = await usdt.getAddress();

      await expect(
        bettingCard.connect(user1).createBinaryCard(
          1, // netuid
          parseAmount(100), // betted price
          timestamp,
          0, // category: Subnet
          "Will price reach $100?",
          usdtAddr,
          parseAmount(10) // fee
        )
      ).to.emit(bettingCard, "CardCreated");

      const card = await bettingCard.getCard(1);
      expect(card.creator).to.equal(user1.address);
      expect(card.question).to.equal("Will price reach $100?");
      expect(card.platformFeeBps).to.equal(150); // 1.5% fee snapshot
    });

    it("Should create a multi-option card", async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      const usdtAddr = await usdt.getAddress();

      await bettingCard.connect(user1).createMultiCard(
        0, // netuid (General)
        ["Option A", "Option B", "Option C"],
        timestamp,
        "Which option wins?",
        usdtAddr,
        parseAmount(10)
      );

      const card = await bettingCard.getCard(1);
      expect(card.cardType).to.equal(1); // Multi
    });

    it("Should reject card creation with insufficient fee", async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await expect(
        bettingCard.connect(user1).createBinaryCard(
          1, parseAmount(100), timestamp, 0, "Test?",
          await usdt.getAddress(), parseAmount(5)
        )
      ).to.be.revertedWithCustomError(bettingCard, "InsufficientFee");
    });

    it("Should reject card creation with past timestamp", async function () {
      const timestamp = (await time.latest()) - ONE_DAY;
      await expect(
        bettingCard.connect(user1).createBinaryCard(
          1, parseAmount(100), timestamp, 0, "Test?",
          await usdt.getAddress(), parseAmount(10)
        )
      ).to.be.revertedWithCustomError(bettingCard, "InvalidTimestamp");
    });

    it("Should reject unaccepted token", async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await expect(
        bettingCard.connect(user1).createBinaryCard(
          1, parseAmount(100), timestamp, 0, "Test?",
          user1.address, // Not a token
          parseAmount(10)
        )
      ).to.be.revertedWithCustomError(bettingCard, "TokenNotAccepted");
    });
  });

  describe("Betting", function () {
    let cardId;

    beforeEach(async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );
      cardId = 1;
    });

    it("Should place a binary bet", async function () {
      await expect(
        bettingCard.connect(user2).placeBinaryBet(
          cardId, true, await usdt.getAddress(), parseAmount(100)
        )
      ).to.emit(bettingCard, "BetPlaced");

      const bet = await bettingCard.getUserBinaryBet(cardId, user2.address, true);
      expect(bet.amount).to.equal(parseAmount(100));
    });

    it("Should reject bet below minimum", async function () {
      await expect(
        bettingCard.connect(user2).placeBinaryBet(
          cardId, true, await usdt.getAddress(), parseAmount(0.5)
        )
      ).to.be.revertedWithCustomError(bettingCard, "BetTooSmall");
    });

    it("Should reject mixing tokens on same side", async function () {
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, true, await usdt.getAddress(), parseAmount(50)
      );

      await expect(
        bettingCard.connect(user2).placeBinaryBet(
          cardId, true, await usdc.getAddress(), parseAmount(50)
        )
      ).to.be.revertedWithCustomError(bettingCard, "CannotMixTokens");
    });

    it("Should allow different tokens on different sides", async function () {
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, true, await usdt.getAddress(), parseAmount(50)
      );

      // Should succeed - different side
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, false, await usdc.getAddress(), parseAmount(50)
      );
    });

    it("Should update card balances correctly", async function () {
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, true, await usdt.getAddress(), parseAmount(100)
      );
      await bettingCard.connect(user3).placeBinaryBet(
        cardId, false, await usdc.getAddress(), parseAmount(100)
      );

      const balance = await bettingCard.getCardBalance(cardId);
      expect(balance.usdtTotal).to.equal(parseAmount(100));
      expect(balance.usdcTotal).to.equal(parseAmount(100));
      // Liquidity should be less due to fees (1.5%)
      expect(balance.usdtLiquidity).to.equal(parseAmount(98.5));
      expect(balance.usdcLiquidity).to.equal(parseAmount(98.5));
    });
  });

  describe("Resolution System", function () {
    let cardId;

    beforeEach(async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );
      cardId = 1;

      // Place bets
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, true, await usdt.getAddress(), parseAmount(100)
      );
      await bettingCard.connect(user3).placeBinaryBet(
        cardId, false, await usdc.getAddress(), parseAmount(100)
      );

      // Move time past deadline
      await time.increase(ONE_DAY + 1);
    });

    it("Should propose resolution with binary semantics (0=NO, 1=YES)", async function () {
      // Propose YES wins (value = 1)
      await expect(
        bettingCard.connect(user2).proposeResolution(
          cardId, 1, await usdt.getAddress(), parseAmount(100)
        )
      ).to.emit(bettingCard, "ResolutionProposed");

      const proposal = await bettingCard.getProposal(cardId);
      expect(proposal.proposer).to.equal(user2.address);
      expect(proposal.proposedValue).to.equal(1);
    });

    it("Should reject invalid binary values", async function () {
      // Value must be 0, 1, or INVALID_MARKET
      await expect(
        bettingCard.connect(user2).proposeResolution(
          cardId, 2, await usdt.getAddress(), parseAmount(100)
        )
      ).to.be.revertedWithCustomError(bettingCard, "InvalidBinaryOutcome");
    });

    it("Should dispute resolution", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100) // YES wins
      );

      // Challenger says NO wins, pays 1.5x
      await expect(
        bettingCard.connect(user3).disputeResolution(
          cardId, 0, await usdc.getAddress(), parseAmount(150) // NO wins
        )
      ).to.emit(bettingCard, "ResolutionDisputed");
    });

    it("Should reject dispute with same value", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100)
      );

      await expect(
        bettingCard.connect(user3).disputeResolution(
          cardId, 1, await usdc.getAddress(), parseAmount(150) // Same as proposal
        )
      ).to.be.revertedWithCustomError(bettingCard, "SameAsProposal");
    });

    it("Should finalize undisputed resolution", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100) // YES wins
      );

      // Wait dispute period
      await time.increase(ONE_DAY + 1);

      await expect(
        bettingCard.finalizeResolution(cardId)
      ).to.emit(bettingCard, "ResolutionFinalized");

      const card = await bettingCard.getCard(cardId);
      expect(card.resolved).to.be.true;
      expect(card.outcome).to.be.true; // YES wins
    });

    it("Should allow voting on disputed resolution", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100)
      );
      await bettingCard.connect(user3).disputeResolution(
        cardId, 0, await usdc.getAddress(), parseAmount(150)
      );

      await expect(
        bettingCard.connect(user2).voteOnResolution(cardId, true)
      ).to.emit(bettingCard, "VoteCast");
    });

    it("Should determine winner by votes", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100)
      );
      await bettingCard.connect(user3).disputeResolution(
        cardId, 0, await usdc.getAddress(), parseAmount(150)
      );

      // Both vote - tie goes to proposer
      await bettingCard.connect(user2).voteOnResolution(cardId, true);
      await bettingCard.connect(user3).voteOnResolution(cardId, false);

      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      const card = await bettingCard.getCard(cardId);
      expect(card.resolved).to.be.true;
      // Tie: proposer wins
    });
  });

  describe("Payouts & Liquidity Accounting", function () {
    let cardId;

    beforeEach(async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );
      cardId = 1;

      // User2 bets YES with USDT
      await bettingCard.connect(user2).placeBinaryBet(
        cardId, true, await usdt.getAddress(), parseAmount(100)
      );
      // User3 bets NO with USDC
      await bettingCard.connect(user3).placeBinaryBet(
        cardId, false, await usdc.getAddress(), parseAmount(100)
      );

      // Move time and resolve (YES wins)
      await time.increase(ONE_DAY + 1);
      await bettingCard.connect(user2).proposeResolution(
        cardId, 1, await usdt.getAddress(), parseAmount(100)
      );
      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);
    });

    it("Should allow winner to redeem winnings", async function () {
      const balanceBefore = await usdt.balanceOf(user2.address);

      await expect(
        bettingCard.connect(user2).redeemBinaryWinnings(cardId)
      ).to.emit(bettingCard, "WinningsRedeemed");

      // Winner should receive more than they bet (original + profit)
      const balanceAfter = await usdt.balanceOf(user2.address);
      expect(balanceAfter).to.be.gt(balanceBefore);
    });

    it("Should decrement liquidity on redemption", async function () {
      const balanceBefore = await bettingCard.getCardBalance(cardId);
      
      await bettingCard.connect(user2).redeemBinaryWinnings(cardId);
      
      const balanceAfter = await bettingCard.getCardBalance(cardId);
      expect(balanceAfter.usdtLiquidity).to.be.lt(balanceBefore.usdtLiquidity);
    });

    it("Should reject double redemption", async function () {
      await bettingCard.connect(user2).redeemBinaryWinnings(cardId);

      await expect(
        bettingCard.connect(user2).redeemBinaryWinnings(cardId)
      ).to.be.revertedWithCustomError(bettingCard, "NoSharesToRedeem");
    });

    it("Should reject loser redemption", async function () {
      await expect(
        bettingCard.connect(user3).redeemBinaryWinnings(cardId)
      ).to.be.revertedWithCustomError(bettingCard, "NoSharesToRedeem");
    });
  });

  describe("Emergency Controls", function () {
    it("Should pause and unpause contract", async function () {
      await bettingCard.emergencyPause();
      
      const timestamp = (await time.latest()) + ONE_DAY;
      await expect(
        bettingCard.connect(user1).createBinaryCard(
          1, parseAmount(100), timestamp, 0, "Test?",
          await usdt.getAddress(), parseAmount(10)
        )
      ).to.be.revertedWith("Pausable: paused");
      
      await bettingCard.emergencyUnpause();
      
      // Should work after unpause
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );
    });

    it("Should only allow owner to pause", async function () {
      await expect(
        bettingCard.connect(user1).emergencyPause()
      ).to.be.revertedWith("Ownable: caller is not the owner");
    });

    it("Should allow emergency resolve after timeout", async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );

      // Wait for emergency timeout (14 days)
      await time.increase(15 * ONE_DAY);

      await expect(
        bettingCard.emergencyResolve(1, 1) // YES wins
      ).to.emit(bettingCard, "EmergencyResolved");

      const card = await bettingCard.getCard(1);
      expect(card.resolved).to.be.true;
      expect(card.outcome).to.be.true;
    });
  });

  describe("Timelock", function () {
    it("Should initiate platform fee change with timelock", async function () {
      await expect(
        bettingCard.initiatePlatformFeeChange(200)
      ).to.emit(bettingCard, "TimelockInitiated");

      const changeId = ethers.keccak256(ethers.toUtf8Bytes("PLATFORM_FEE"));
      const [newValue, executeTime, pending] = await bettingCard.getPendingChange(changeId);
      expect(newValue).to.equal(200);
      expect(pending).to.be.true;
    });

    it("Should reject execution before timelock expires", async function () {
      await bettingCard.initiatePlatformFeeChange(200);

      await expect(
        bettingCard.executePlatformFeeChange()
      ).to.be.revertedWithCustomError(bettingCard, "TimelockNotExpired");
    });

    it("Should execute after timelock expires", async function () {
      await bettingCard.initiatePlatformFeeChange(200);
      
      // Wait for timelock (24 hours)
      await time.increase(ONE_DAY + 1);

      await expect(
        bettingCard.executePlatformFeeChange()
      ).to.emit(bettingCard, "TimelockExecuted");

      expect(await bettingCard.platformFee()).to.equal(200);
    });

    it("Should cancel pending change", async function () {
      await bettingCard.initiatePlatformFeeChange(200);

      await expect(
        bettingCard.cancelPlatformFeeChange()
      ).to.emit(bettingCard, "TimelockCancelled");

      const changeId = ethers.keccak256(ethers.toUtf8Bytes("PLATFORM_FEE"));
      const [, , pending] = await bettingCard.getPendingChange(changeId);
      expect(pending).to.be.false;
    });

    it("Fee change should not affect existing cards", async function () {
      // Create card with current fee (150 bps)
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );

      const cardBefore = await bettingCard.getCard(1);
      expect(cardBefore.platformFeeBps).to.equal(150);

      // Change fee via timelock
      await bettingCard.initiatePlatformFeeChange(300);
      await time.increase(ONE_DAY + 1);
      await bettingCard.executePlatformFeeChange();

      // Card should still have old fee
      const cardAfter = await bettingCard.getCard(1);
      expect(cardAfter.platformFeeBps).to.equal(150);

      // New card should have new fee
      const timestamp2 = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp2, 0, "Test2?",
        await usdt.getAddress(), parseAmount(10)
      );
      
      const newCard = await bettingCard.getCard(2);
      expect(newCard.platformFeeBps).to.equal(300);
    });
  });

  describe("Admin Functions", function () {
    it("Should set minimum bet amount", async function () {
      await bettingCard.setMinBetAmount(parseAmount(5));
      expect(await bettingCard.minBetAmount()).to.equal(parseAmount(5));
    });

    it("Should withdraw accumulated fees", async function () {
      // Create card and place bet to generate fees
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createBinaryCard(
        1, parseAmount(100), timestamp, 0, "Test?",
        await usdt.getAddress(), parseAmount(10)
      );

      await bettingCard.connect(user2).placeBinaryBet(
        1, true, await usdt.getAddress(), parseAmount(100)
      );

      const feesBefore = await bettingCard.accumulatedFeesUSDT();
      expect(feesBefore).to.be.gt(0);

      const ownerBalanceBefore = await usdt.balanceOf(owner.address);
      await bettingCard.withdrawFees();
      const ownerBalanceAfter = await usdt.balanceOf(owner.address);

      expect(ownerBalanceAfter).to.be.gt(ownerBalanceBefore);
    });
  });

  describe("Invalid Market", function () {
    let cardId;

    beforeEach(async function () {
      const timestamp = (await time.latest()) + ONE_DAY;
      await bettingCard.connect(user1).createMultiCard(
        0, ["A", "B", "C"], timestamp, "Which?",
        await usdt.getAddress(), parseAmount(10)
      );
      cardId = 1;

      await bettingCard.connect(user2).placeMultiBet(
        cardId, 0, await usdt.getAddress(), parseAmount(100)
      );
      await bettingCard.connect(user3).placeMultiBet(
        cardId, 1, await usdc.getAddress(), parseAmount(100)
      );

      await time.increase(ONE_DAY + 1);
    });

    it("Should allow declaring market invalid", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, INVALID_MARKET, await usdt.getAddress(), parseAmount(100)
      );

      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      expect(await bettingCard.isInvalidMarket(cardId)).to.be.true;
    });

    it("Should allow refund on invalid market", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, INVALID_MARKET, await usdt.getAddress(), parseAmount(100)
      );
      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      const balanceBefore = await usdt.balanceOf(user2.address);
      await bettingCard.connect(user2).claimInvalidRefund(cardId);
      const balanceAfter = await usdt.balanceOf(user2.address);

      expect(balanceAfter).to.be.gt(balanceBefore);
    });

    it("Should decrement liquidity on refund", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, INVALID_MARKET, await usdt.getAddress(), parseAmount(100)
      );
      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      const balanceBefore = await bettingCard.getCardBalance(cardId);
      await bettingCard.connect(user2).claimInvalidRefund(cardId);
      const balanceAfter = await bettingCard.getCardBalance(cardId);

      expect(balanceAfter.usdtLiquidity).to.be.lt(balanceBefore.usdtLiquidity);
    });

    it("Should reject redemption on invalid market", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, INVALID_MARKET, await usdt.getAddress(), parseAmount(100)
      );
      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      await expect(
        bettingCard.connect(user2).redeemMultiWinnings(cardId)
      ).to.be.revertedWithCustomError(bettingCard, "MarketIsInvalid");
    });

    it("Should reject refund on valid market", async function () {
      await bettingCard.connect(user2).proposeResolution(
        cardId, 0, await usdt.getAddress(), parseAmount(100)
      );
      await time.increase(ONE_DAY + 1);
      await bettingCard.finalizeResolution(cardId);

      await expect(
        bettingCard.connect(user2).claimInvalidRefund(cardId)
      ).to.be.revertedWithCustomError(bettingCard, "MarketIsNotInvalid");
    });
  });
});
