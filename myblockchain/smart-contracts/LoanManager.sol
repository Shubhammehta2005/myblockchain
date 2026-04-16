// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v4.9.0/contracts/access/Ownable.sol";
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v4.9.0/contracts/security/ReentrancyGuard.sol";

interface IKYCRegistry {
    function isVerified(address user) external view returns (bool);
}

interface ICreditScore {
    function getScore(address user) external view returns (uint256);
    function updateScore(address user, uint256 score) external;
    function MAX_SCORE() external view returns (uint256);
    function MIN_SCORE() external view returns (uint256);
}

interface ICollateralManager {
    function registerLoan(uint256 loanId, address borrower) external;
    function releaseCollateral(uint256 loanId, address borrower) external;
    function seizeCollateral(uint256 loanId, address recipient) external;
    function collateralAmount(uint256 loanId) external view returns (uint256);
}

/**
 * @title LoanManager
 * @dev Core contract for managing loan requests, approvals, repayments, and defaults
 */
contract LoanManager is Ownable, ReentrancyGuard {
    // Loan type enumeration
    enum LoanType {
        Personal,
        Home,
        Business
    }

    // Configuration for each loan type
    struct LoanConfig {
        uint256 interestRateBps;
        uint256 collateralRatioBps;
        uint256 maxDurationDays;
        bool enabled;
    }

    // Loan structure
    struct Loan {
        uint256 loanId;
        address borrower;
        LoanType loanType;
        uint256 amount;
        uint256 duration;
        bool collateralRequired;
        bool approved;
        bool repaid;
        uint256 collateralAmount;
        uint256 interestRateBps;
        uint256 dueDate;
        uint256 totalRepayment;
        bool defaulted;
    }

    // Storage
    mapping(uint256 => Loan) public loans;
    mapping(address => uint256[]) public userLoans;
    uint256 public loanCounter;

    // Liquidity pool
    mapping(address => uint256) public lenderBalances;
    uint256 public totalLiquidity;

    // Interfaces
    IKYCRegistry public kycRegistry;
    ICreditScore public creditScore;
    ICollateralManager public collateralManager;

    uint256 public constant MIN_CREDIT_SCORE = 600;
    uint256 private constant BPS_DENOMINATOR = 10_000;
    uint256 private constant SECONDS_PER_DAY = 1 days;

    mapping(LoanType => LoanConfig) public loanConfigs;

    event LoanApplied(uint256 indexed loanId, address indexed borrower, LoanType loanType, uint256 amount, uint256 duration, bool collateralRequired);
    event LoanApproved(uint256 indexed loanId, address indexed borrower);
    event LoanRepaid(uint256 indexed loanId, address indexed borrower, uint256 amount, uint256 interestPaid);
    event LoanDefaulted(uint256 indexed loanId, address indexed borrower, uint256 timestamp);
    event LiquidityDeposited(address indexed lender, uint256 amount);
    event LiquidityWithdrawn(address indexed lender, uint256 amount);

    constructor(address _kycRegistry, address _creditScore, address _collateralManager) {
        kycRegistry = IKYCRegistry(_kycRegistry);
        creditScore = ICreditScore(_creditScore);
        collateralManager = ICollateralManager(_collateralManager);

        loanConfigs[LoanType.Personal] = LoanConfig(800, 0, 365, true);
        loanConfigs[LoanType.Home] = LoanConfig(500, 5000, 3650, true);
        loanConfigs[LoanType.Business] = LoanConfig(1000, 3000, 1095, true);
    }

    function setLoanConfig(LoanType loanType, uint256 interestRateBps, uint256 collateralRatioBps, uint256 maxDurationDays, bool enabled) external onlyOwner {
        require(collateralRatioBps <= BPS_DENOMINATOR, "LoanManager: Invalid collateral ratio");
        loanConfigs[loanType] = LoanConfig(interestRateBps, collateralRatioBps, maxDurationDays, enabled);
    }

    function depositLiquidity() external payable nonReentrant {
        require(msg.value > 0, "LoanManager: Amount must be greater than 0");
        lenderBalances[msg.sender] += msg.value;
        totalLiquidity += msg.value;
        emit LiquidityDeposited(msg.sender, msg.value);
    }

    function withdrawLiquidity(uint256 amount) external nonReentrant {
        require(amount > 0, "LoanManager: Amount must be greater than 0");
        require(lenderBalances[msg.sender] >= amount, "LoanManager: Insufficient balance");
        require(totalLiquidity >= amount, "LoanManager: Insufficient pool liquidity");

        lenderBalances[msg.sender] -= amount;
        totalLiquidity -= amount;

        (bool success, ) = payable(msg.sender).call{value: amount}("");
        require(success, "LoanManager: Withdraw transfer failed");

        emit LiquidityWithdrawn(msg.sender, amount);
    }

    function requestLoan(LoanType loanType, uint256 amount, uint256 duration) external returns (uint256) {
        require(kycRegistry.isVerified(msg.sender), "KYC not completed");
        require(creditScore.getScore(msg.sender) >= MIN_CREDIT_SCORE, "LoanManager: Credit score must be at least 600");
        require(amount > 0, "LoanManager: Loan amount must be greater than 0");
        require(duration > 0, "LoanManager: Duration must be greater than 0");
        
        LoanConfig memory cfg = loanConfigs[loanType];
        require(cfg.enabled, "LoanManager: Loan type disabled");
        require(duration <= cfg.maxDurationDays, "LoanManager: Duration exceeds maximum for this loan type");

        bool collateralRequired = cfg.collateralRatioBps > 0;
        uint256 interest = (amount * cfg.interestRateBps * duration) / (365 * BPS_DENOMINATOR);
        uint256 totalRepayment = amount + interest;
        uint256 dueDate = block.timestamp + (duration * SECONDS_PER_DAY);

        loanCounter++;
        uint256 newLoanId = loanCounter;

        loans[newLoanId] = Loan({
            loanId: newLoanId,
            borrower: msg.sender,
            loanType: loanType,
            amount: amount,
            duration: duration,
            collateralRequired: collateralRequired,
            approved: false,
            repaid: false,
            collateralAmount: 0,
            interestRateBps: cfg.interestRateBps,
            dueDate: dueDate,
            totalRepayment: totalRepayment,
            defaulted: false
        });

        userLoans[msg.sender].push(newLoanId);

        if (collateralRequired) {
            collateralManager.registerLoan(newLoanId, msg.sender);
        }

        emit LoanApplied(newLoanId, msg.sender, loanType, amount, duration, collateralRequired);
        return newLoanId;
    }

    function getUserLoans(address user) external view returns (uint256[] memory) {
        return userLoans[user];
    }

    function approveLoan(uint256 loanId) external onlyOwner nonReentrant {
        Loan storage loan = loans[loanId];
        require(loan.borrower != address(0), "LoanManager: Loan does not exist");
        require(!loan.approved, "LoanManager: Loan already approved");
        require(!loan.repaid, "LoanManager: Loan already repaid");
        require(!loan.defaulted, "LoanManager: Loan is defaulted");

        if (loan.collateralRequired) {
            LoanConfig memory cfg = loanConfigs[loan.loanType];
            uint256 requiredCollateral = (loan.amount * cfg.collateralRatioBps) / BPS_DENOMINATOR;
            require(collateralManager.collateralAmount(loanId) >= requiredCollateral, "LoanManager: Insufficient collateral");
        }

        require(totalLiquidity >= loan.amount, "LoanManager: Insufficient liquidity");

        loan.approved = true;
        totalLiquidity -= loan.amount;

        (bool success, ) = payable(loan.borrower).call{value: loan.amount}("");
        require(success, "LoanManager: Principal transfer failed");

        emit LoanApproved(loanId, loan.borrower);
    }

    function repayLoan(uint256 loanId) external payable nonReentrant {
        Loan storage loan = loans[loanId];
        require(loan.borrower == msg.sender, "LoanManager: Only borrower can repay");
        require(loan.approved, "LoanManager: Loan must be approved first");
        require(!loan.repaid, "LoanManager: Loan already repaid");
        require(!loan.defaulted, "LoanManager: Loan is defaulted");
        require(msg.value >= loan.totalRepayment, "LoanManager: Insufficient repayment amount");

        loan.repaid = true;

        if (loan.collateralRequired) {
            collateralManager.releaseCollateral(loanId, loan.borrower);
        }

        totalLiquidity += msg.value;

        uint256 currentScore = creditScore.getScore(loan.borrower);
        uint256 newScore;
        
        if (block.timestamp <= loan.dueDate) {
            newScore = currentScore + 10;
            if (newScore > creditScore.MAX_SCORE()) newScore = creditScore.MAX_SCORE();
        } else {
            uint256 minScore = creditScore.MIN_SCORE();
            newScore = currentScore >= (minScore + 20) ? currentScore - 20 : minScore;
            if (newScore < minScore) newScore = minScore;
        }
        
        creditScore.updateScore(loan.borrower, newScore);

        uint256 interestPaid = loan.totalRepayment - loan.amount;
        emit LoanRepaid(loanId, msg.sender, loan.totalRepayment, interestPaid);
    }

    function markLoanDefaulted(uint256 loanId) external nonReentrant {
        Loan storage loan = loans[loanId];
        require(loan.borrower != address(0), "LoanManager: Loan does not exist");
        require(loan.approved, "LoanManager: Loan must be approved");
        require(!loan.repaid, "LoanManager: Loan already repaid");
        require(!loan.defaulted, "LoanManager: Loan already defaulted");
        require(block.timestamp > loan.dueDate, "LoanManager: Loan not overdue yet");

        loan.defaulted = true;

        if (loan.collateralRequired) {
            collateralManager.seizeCollateral(loanId, owner());
        }

        uint256 currentScore = creditScore.getScore(loan.borrower);
        uint256 minScore = creditScore.MIN_SCORE();
        uint256 newScore = currentScore >= (minScore + 50) ? currentScore - 50 : minScore;
        if (newScore < minScore) newScore = minScore;
        
        creditScore.updateScore(loan.borrower, newScore);

        emit LoanDefaulted(loanId, loan.borrower, block.timestamp);
    }

    function getLoan(uint256 loanId) external view returns (Loan memory) {
        return loans[loanId];
    }
}