// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title EswapSolverVault
/// @notice V5 ERC-4626 solver credit vault for a single debt asset.
/// @dev NAV = on-chain cash + outstanding principal receivables. There is no
///      continuous borrow interest in V5; receivables are face-value principal.
///      Realized shortfall reduces the receivable and therefore NAV/share price.
///      Withdrawals are limited by available cash and reserve policy; when cash is
///      insufficient, users may enqueue a FIFO redemption request.
contract EswapSolverVault is ERC4626, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct WithdrawRequest {
        address owner;
        address receiver;
        uint256 shares;
        uint256 assetsOwed; // snapshot at enqueue time (0 for share-based redemption requests)
        bool claimed;
        bool cancelled;
    }

    uint256 public constant BPS = 10_000;

    /// @notice Minimum idle-liquidity reserve as bps of total assets.
    uint256 public liquidityReserveBps = 2000; // 20%

    /// @notice Protocol treasury receiving the mudarib profit share and ujrah fees.
    address public treasury;
    /// @notice Mudarabah profit share (bps of realized profit) retained by the
    ///         protocol (mudarib) as treasury revenue. LP (rabb-ul-mal) keeps the
    ///         remainder as NAV growth. Profit-contingent, never charged on loss.
    uint256 public profitShareBps = 1000; // 10%
    /// @notice Ujrah (service fee) charged on instant out-of-queue withdrawals.
    ///         Queued FIFO redemptions (processWithdrawQueue) pay no fee.
    uint256 public instantWithdrawFeeBps = 10; // 0.10%

    /// @notice Authorized borrowers (routers/solvers) that may draw credit.
    mapping(address => bool) public isBorrower;
    /// @notice Authorized reporters that may realize shortfall/profit (hook/router/owner ops).
    mapping(address => bool) public isReporter;

    /// @notice Outstanding principal owed to this vault across all positions.
    uint256 public totalPrincipalReceivable;
    /// @notice Principal receivable per positionId.
    mapping(uint256 => uint256) public positionPrincipal;

    /// @notice Cumulative realized shortfall/loss (accounting/audit trail).
    uint256 public totalRealizedLoss;
    /// @notice Cumulative realized profit attributed to the vault.
    uint256 public totalProfitAttributed;
    /// @notice Cumulative protocol (mudarib) cut of attributed profit.
    uint256 public totalProtocolProfitShare;

    WithdrawRequest[] public withdrawQueue;
    uint256 public queueHead;
    uint256 public totalQueuedShares;

    event BorrowerSet(address indexed account, bool allowed);
    event ReporterSet(address indexed account, bool allowed);
    event LiquidityReserveBpsSet(uint256 bps);
    event TreasurySet(address indexed treasury);
    event ProfitShareBpsSet(uint256 bps);
    event InstantWithdrawFeeBpsSet(uint256 bps);
    event ProfitAttributed(uint256 indexed positionId, uint256 profit, uint256 lpShare, uint256 protocolShare);
    event InstantWithdrawFeePaid(address indexed owner, address indexed receiver, uint256 fee);
    event Borrowed(uint256 indexed positionId, address indexed borrower, address indexed to, uint256 assets);
    event Repaid(uint256 indexed positionId, address indexed from, uint256 assets);
    event ShortfallRealized(uint256 indexed positionId, address indexed reporter, uint256 loss);
    event WithdrawQueued(
        uint256 indexed requestId, address indexed owner, address indexed receiver, uint256 shares, uint256 assetsOwed
    );
    event WithdrawRequestProcessed(
        uint256 indexed requestId, address indexed owner, address indexed receiver, uint256 shares, uint256 assets
    );
    event WithdrawRequestCancelled(uint256 indexed requestId, address indexed owner, uint256 shares);

    error ZeroAmount();
    error ZeroAddress();
    error Unauthorized();
    error UnsupportedToken();
    error BpsTooHigh();
    error ExistingReceivable();
    error UnknownReceivable();
    error ExceedsReceivable(uint256 requested, uint256 available);
    error InsufficientBorrowLiquidity(uint256 available, uint256 requested);
    error InsufficientLiquidity(uint256 available, uint256 requested);
    error InvalidRequest();
    error OutstandingReceivable();

    constructor(IERC20 asset_, string memory name_, string memory symbol_, address initialOwner)
        ERC20(name_, symbol_)
        ERC4626(asset_)
        Ownable(initialOwner)
    {
        if (initialOwner == address(0)) revert ZeroAddress();
        treasury = initialOwner;
    }

    /// @dev OZ v5 virtual-shares offset: 1000x virtual shares/assets mitigates
    ///      the ERC-4626 first-depositor share-inflation attack on an empty
    ///      vault. Shares stay redeemable 1:1 in value terms.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 3;
    }

    modifier onlyBorrower() {
        if (!isBorrower[msg.sender]) revert Unauthorized();
        _;
    }

    modifier onlyReporter() {
        if (!(isReporter[msg.sender] || msg.sender == owner())) revert Unauthorized();
        _;
    }

    function setBorrower(address account, bool allowed) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        isBorrower[account] = allowed;
        emit BorrowerSet(account, allowed);
    }

    function setReporter(address account, bool allowed) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        isReporter[account] = allowed;
        emit ReporterSet(account, allowed);
    }

    function setLiquidityReserveBps(uint256 bps) external onlyOwner {
        if (bps > BPS) revert BpsTooHigh();
        liquidityReserveBps = bps;
        emit LiquidityReserveBpsSet(bps);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function setProfitShareBps(uint256 bps) external onlyOwner {
        if (bps > 5000) revert BpsTooHigh();
        profitShareBps = bps;
        emit ProfitShareBpsSet(bps);
    }

    function setInstantWithdrawFeeBps(uint256 bps) external onlyOwner {
        if (bps > 500) revert BpsTooHigh();
        instantWithdrawFeeBps = bps;
        emit InstantWithdrawFeeBpsSet(bps);
    }

    /// @notice Total assets backing shares: idle cash + outstanding principal receivables.
    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) + totalPrincipalReceivable;
    }

    function queuedAssets() public view returns (uint256) {
        if (totalQueuedShares == 0) return 0;
        uint256 assets = convertToAssets(totalQueuedShares);
        uint256 cash = IERC20(asset()).balanceOf(address(this));
        return assets > cash ? cash : assets;
    }

    /// @notice Cash available for new borrowing after reserve and queued withdrawals.
    function availableToBorrow() public view returns (uint256) {
        uint256 cash = IERC20(asset()).balanceOf(address(this));
        uint256 reserve = (totalAssets() * liquidityReserveBps) / BPS;
        uint256 queued = queuedAssets();
        uint256 reserved = reserve + queued;
        if (cash <= reserved) return 0;
        return cash - reserved;
    }

    /// @notice Cash available for immediate withdrawals/redemptions after reserve and queued withdrawals.
    function availableLiquidity() public view returns (uint256) {
        uint256 cash = IERC20(asset()).balanceOf(address(this));
        uint256 reserve = (totalAssets() * liquidityReserveBps) / BPS;
        uint256 queued = queuedAssets();
        uint256 reserved = reserve + queued;
        if (cash <= reserved) return 0;
        return cash - reserved;
    }

    function maxWithdraw(address owner_) public view override returns (uint256) {
        uint256 byShares = convertToAssets(balanceOf(owner_));
        uint256 cash = availableLiquidity();
        return byShares < cash ? byShares : cash;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        uint256 byShares = balanceOf(owner_);
        uint256 cashShares = convertToShares(availableLiquidity());
        return byShares < cashShares ? byShares : cashShares;
    }

    /// @dev Keep ERC4626 deposit/mint/withdraw/redeem behavior standard; reserve/liquidity
    ///      constraints are enforced via maxWithdraw/maxRedeem and borrow checks.
    ///      Instant withdrawals pay the ujrah service fee (instantWithdrawFeeBps)
    ///      to the treasury; queued FIFO redemptions are exempt.
    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        uint256 cash = IERC20(asset()).balanceOf(address(this));
        if (assets > cash) revert InsufficientLiquidity(cash, assets);
        // Enforce reserve + queued-withdrawal priority for remaining assets after withdrawal.
        uint256 remainingCash = cash - assets;
        uint256 remainingTotal = totalAssets() - assets;
        uint256 reserve = (remainingTotal * liquidityReserveBps) / BPS;
        uint256 queued = queuedAssets();
        uint256 reserved = reserve + queued;
        if (remainingCash < reserved) revert InsufficientLiquidity(remainingCash + assets > reserved ? remainingCash + assets - reserved : 0, assets);
        if (caller != owner_) _spendAllowance(owner_, caller, shares);
        _burn(owner_, shares);
        uint256 fee = (assets * instantWithdrawFeeBps) / BPS;
        if (fee > 0) {
            IERC20(asset()).safeTransfer(treasury, fee);
            IERC20(asset()).safeTransfer(receiver, assets - fee);
            emit InstantWithdrawFeePaid(owner_, receiver, fee);
        } else {
            IERC20(asset()).safeTransfer(receiver, assets);
        }
        emit Withdraw(caller, receiver, owner_, assets, shares);
    }

    /// @notice Borrow vault liquidity for a position. Records a face-value receivable.
    /// @dev Caller (router/solver manager) is responsible for routing borrowed funds into the margin flow.
    function borrow(uint256 positionId, uint256 assets, address to) external onlyBorrower nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (assets == 0) revert ZeroAmount();
        if (positionPrincipal[positionId] != 0) revert ExistingReceivable();
        uint256 avail = availableToBorrow();
        if (assets > avail) revert InsufficientBorrowLiquidity(avail, assets);

        positionPrincipal[positionId] = assets;
        totalPrincipalReceivable += assets;

        IERC20(asset()).safeTransfer(to, assets);
        emit Borrowed(positionId, msg.sender, to, assets);
    }

    /// @notice Repay principal receivable for a position. No interest in V5.
    function repay(uint256 positionId, uint256 assets) external nonReentrant {
        if (assets == 0) revert ZeroAmount();
        uint256 owed = positionPrincipal[positionId];
        if (owed == 0) revert UnknownReceivable();
        if (assets > owed) revert ExceedsReceivable(assets, owed);

        uint256 balBefore = IERC20(asset()).balanceOf(address(this));
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), assets);
        uint256 received = IERC20(asset()).balanceOf(address(this)) - balBefore;
        // Fee-on-transfer/deflationary tokens are unsupported; require nominal receipt.
        if (received != assets) revert UnsupportedToken();

        positionPrincipal[positionId] = owed - assets;
        totalPrincipalReceivable -= assets;
        emit Repaid(positionId, msg.sender, assets);
    }

    /// @notice Attribute assets already received by the vault to a position receivable.
    /// @dev Used when settlement transferred repayment directly to the vault (e.g. vault is solver).
    ///      Clamps to the outstanding receivable so a settlement that also paid yield
    ///      can never revert attribution; the excess stays as vault cash.
    function attributeRepayment(uint256 positionId, uint256 assets) external onlyReporter nonReentrant {
        if (assets == 0) revert ZeroAmount();
        uint256 owed = positionPrincipal[positionId];
        if (owed == 0) revert UnknownReceivable();
        if (assets > owed) assets = owed;
        positionPrincipal[positionId] = owed - assets;
        totalPrincipalReceivable -= assets;
        emit Repaid(positionId, msg.sender, assets);
    }

    /// @notice Attribute realized profit already received by the vault for a
    ///         fully-repaid position. Splits it mudarabah-style: the protocol
    ///         (mudarib) takes `profitShareBps` to the treasury and the LP
    ///         (rabb-ul-mal) keeps the remainder as NAV growth.
    /// @dev Tokens must already sit in the vault (settlement paid the solver
    ///      vault directly). Principal must be fully attributed first, so profit
    ///      and receivable can never be double-counted.
    function attributeProfit(uint256 positionId, uint256 profit) external onlyReporter nonReentrant {
        if (profit == 0) revert ZeroAmount();
        if (positionPrincipal[positionId] != 0) revert OutstandingReceivable();
        uint256 protocolShare = (profit * profitShareBps) / BPS;
        uint256 lpShare = profit - protocolShare;
        totalProfitAttributed += profit;
        if (protocolShare > 0) {
            totalProtocolProfitShare += protocolShare;
            IERC20(asset()).safeTransfer(treasury, protocolShare);
        }
        emit ProfitAttributed(positionId, profit, lpShare, protocolShare);
    }

    /// @notice Realize shortfall/loss for a position receivable. Reduces NAV.
    /// @dev Used when settlement cannot fully repay principal (bad debt / shortfall).
    function realizeShortfall(uint256 positionId, uint256 loss) external onlyReporter nonReentrant {
        if (loss == 0) revert ZeroAmount();
        uint256 owed = positionPrincipal[positionId];
        if (owed == 0) revert UnknownReceivable();
        if (loss > owed) revert ExceedsReceivable(loss, owed);

        positionPrincipal[positionId] = owed - loss;
        totalPrincipalReceivable -= loss;
        totalRealizedLoss += loss;
        emit ShortfallRealized(positionId, msg.sender, loss);
    }

    // --- Withdrawal queue (FIFO) ---

    function queueLength() external view returns (uint256) {
        return withdrawQueue.length - queueHead;
    }

    /// @notice Enqueue a redemption request when immediate liquidity is unavailable.
    /// @dev Shares are escrowed in the vault until processed or cancelled.
    function requestRedeem(uint256 shares, address receiver) external nonReentrant returns (uint256 requestId) {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        if (balanceOf(msg.sender) < shares) revert InsufficientLiquidity(balanceOf(msg.sender), shares);

        // escrow shares
        _transfer(msg.sender, address(this), shares);
        totalQueuedShares += shares;
        requestId = withdrawQueue.length;
        withdrawQueue.push(
            WithdrawRequest({owner: msg.sender, receiver: receiver, shares: shares, assetsOwed: 0, claimed: false, cancelled: false})
        );
        emit WithdrawQueued(requestId, msg.sender, receiver, shares, 0);
    }

    /// @notice Cancel a queued request and return escrowed shares.
    function cancelWithdrawRequest(uint256 requestId) external nonReentrant {
        if (requestId >= withdrawQueue.length) revert InvalidRequest();
        WithdrawRequest storage r = withdrawQueue[requestId];
        if (r.owner != msg.sender) revert Unauthorized();
        if (r.claimed || r.cancelled) revert InvalidRequest();
        r.cancelled = true;
        totalQueuedShares -= r.shares;
        _transfer(address(this), r.owner, r.shares);
        emit WithdrawRequestCancelled(requestId, r.owner, r.shares);
    }

    /// @notice Claim solver-fee shares (open/close fee splits) accrued to this vault address.
    function claimSolverFee(address hook, address currency, uint256 amount, address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        (bool ok, bytes memory ret) = hook.call(abi.encodeWithSignature("claimSolverFee(address,uint256,address)", currency, amount, to));
        if (!ok) { assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) } }
    }

    /// @notice Process queued redemption requests in FIFO order where liquidity allows.
    function processWithdrawQueue(uint256 maxRequests) external nonReentrant returns (uint256 processed) {
        uint256 n = withdrawQueue.length;
        uint256 i = queueHead;
        uint256 limit = maxRequests == 0 ? type(uint256).max : maxRequests;
        while (i < n && processed < limit) {
            WithdrawRequest storage r = withdrawQueue[i];
            if (r.claimed || r.cancelled) {
                i++;
                continue;
            }
            uint256 assets = convertToAssets(r.shares);
            if (assets == 0) {
                // nothing claimable; skip but keep order moving
                r.claimed = true;
                totalQueuedShares -= r.shares;
                _transfer(address(this), r.owner, r.shares); // return shares
                emit WithdrawRequestCancelled(i, r.owner, r.shares);
                i++;
                continue;
            }
            uint256 cash = IERC20(asset()).balanceOf(address(this));
            uint256 reserve = (totalAssets() * liquidityReserveBps) / BPS;
            uint256 avail = cash > reserve ? cash - reserve : 0;
            if (assets > avail || assets > cash) {
                break; // FIFO: stop at first request that cannot be satisfied
            }
            // burn escrowed shares and pay assets
            r.claimed = true;
            totalQueuedShares -= r.shares;
            _burn(address(this), r.shares);
            IERC20(asset()).safeTransfer(r.receiver, assets);
            emit WithdrawRequestProcessed(i, r.owner, r.receiver, r.shares, assets);
            processed++;
            i++;
        }
        // advance head past claimed/cancelled
        while (queueHead < withdrawQueue.length && (withdrawQueue[queueHead].claimed || withdrawQueue[queueHead].cancelled)) {
            queueHead++;
        }
    }
}
