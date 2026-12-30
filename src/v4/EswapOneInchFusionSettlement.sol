// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EswapRouter} from "./EswapRouter.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {Currency} from "./types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/**
 * @title EswapOneInchFusionSettlement
 * @notice Permissionless 1inch Fusion-style settlement that opens Eswap leveraged positions.
 *         External solvers (fillers) call fill() as msg.sender, bond borrow via router escrow,
 *         and are credited as positionSolver for senior repayment + 100% rehypo LP yield routing
 *         per hook logic.
 */
contract EswapOneInchFusionSettlement is Ownable {
    using SafeERC20 for IERC20;

    EswapRouter public immutable router;
    bytes32 public immutable DOMAIN_SEPARATOR;

    // [AUDIT H-02] Trader consent. A filler may only pull the trader's margin
    // when the trader signed this exact fill (EIP-712) or is the caller.
    bytes32 public constant FILL_TYPEHASH = keccak256(
        "Fill(address trader,address marginToken,uint256 margin,uint8 leverage,address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks,address standardCurrency0,address standardCurrency1,uint24 standardFee,int24 standardTickSpacing,address standardHooks,uint256 minAmountOut,uint256 deadline,uint256 nonce)"
    );
    mapping(address => mapping(uint256 => bool)) public fillNonceUsed;

    error ZeroAddress();
    error ZeroSolver();
    error InvalidAmount();
    error InvalidLeverage();
    error DeadlineExpired();
    error InsufficientBorrowEscrow(uint256 available, uint256 required);
    error InvalidTraderSignature();
    error NonceAlreadyUsed();
    error FeeTooHigh();

    /// @notice Settlement-rail service fee (bps of margin) charged to the solver
    ///         in the margin token. Default 0; owner-capped at 100 bps.
    uint256 public protocolFeeBps;
    /// @notice Recipient of settlement-rail fees.
    address public feeRecipient;

    event ProtocolFeeBpsSet(uint256 bps);
    event FeeRecipientSet(address indexed recipient);
    event RailFeeCharged(address indexed solver, address indexed token, uint256 amount);

    event LeveragedFillOpened(
        address indexed solver,
        address indexed trader,
        address indexed marginToken,
        uint256 margin,
        uint8 leverage,
        uint256 borrow
    );

    constructor(EswapRouter _router) Ownable(msg.sender) {
        if (address(_router) == address(0)) revert ZeroAddress();
        router = _router;
        feeRecipient = msg.sender;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("EswapOneInchFusionSettlement")),
                keccak256(bytes("1")),
                block.chainid,
                address(this)
            )
        );
    }

    function setProtocolFeeBps(uint256 bps) external onlyOwner {
        if (bps > 100) revert FeeTooHigh();
        protocolFeeBps = bps;
        emit ProtocolFeeBpsSet(bps);
    }

    function setFeeRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        feeRecipient = recipient;
        emit FeeRecipientSet(recipient);
    }

    struct FillParams {
        address trader;
        address marginToken;
        uint256 margin;
        uint8 leverage;
        PoolKey key;
        PoolKey standardPoolKey;
        uint256 minAmountOut;
        uint256 deadline;
        uint256 nonce;
        bytes signature;
    }

    /// @dev EIP-712 digest of a trader-signed fill. Binds EVERY field of both
    ///      pool keys, not just the hooks address: the fee/tick spacing and
    ///      currencies select the actual execution venue, so leaving them free
    ///      would let a filler substitute a hostile pool at the same hook.
    function hashFill(FillParams calldata p) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                FILL_TYPEHASH,
                p.trader,
                p.marginToken,
                p.margin,
                p.leverage,
                Currency.unwrap(p.key.currency0),
                Currency.unwrap(p.key.currency1),
                p.key.fee,
                p.key.tickSpacing,
                p.key.hooks,
                Currency.unwrap(p.standardPoolKey.currency0),
                Currency.unwrap(p.standardPoolKey.currency1),
                p.standardPoolKey.fee,
                p.standardPoolKey.tickSpacing,
                p.standardPoolKey.hooks,
                p.minAmountOut,
                p.deadline,
                p.nonce
            )
        );
    }

    /**
     * @notice Permissionless fill: caller is the solver/filler funding the borrow leg via escrow.
     */
    function fill(FillParams calldata p) external {
        if (p.trader == address(0)) revert ZeroAddress();
        if (p.margin == 0) revert InvalidAmount();
        if (p.leverage < 2) revert InvalidLeverage();
        if (block.timestamp > p.deadline) revert DeadlineExpired();

        // [AUDIT H-02] Consent before the margin transferFrom. The trader may
        // fill itself; otherwise it must have signed this exact payload. A
        // one-shot nonce prevents signature replay.
        if (msg.sender != p.trader) {
            if (fillNonceUsed[p.trader][p.nonce]) revert NonceAlreadyUsed();
            fillNonceUsed[p.trader][p.nonce] = true;
            bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, hashFill(p)));
            if (!SignatureChecker.isValidSignatureNow(p.trader, digest, p.signature)) revert InvalidTraderSignature();
        }

        address solver = msg.sender;
        uint256 borrow = p.margin * (uint256(p.leverage) - 1);

        // Verify solver has funded borrow escrow for the margin/borrow token context.
        // Router enforces escrow/registration at execution; we do a best-effort precheck.
        uint256 escrowBal = router.erc20BorrowEscrow(solver, p.marginToken);
        if (escrowBal < borrow) revert InsufficientBorrowEscrow(escrowBal, borrow);

        // Pull trader margin into this contract, then fund router.
        IERC20(p.marginToken).safeTransferFrom(p.trader, address(this), p.margin);
        IERC20(p.marginToken).forceApprove(address(router), p.margin);

        EswapRouter.SwapParams memory sp = EswapRouter.SwapParams({
            key: p.key,
            standardPoolKey: p.standardPoolKey,
            zeroForOne: _isZeroForOne(p.marginToken, p.key),
            amountSpecified: -int256(p.margin),
            leverage: p.leverage,
            solver: solver,
            hookData: abi.encode(true, p.leverage, p.trader),
            deadline: p.deadline,
            minAmountOut: p.minAmountOut
        });

        router.swapMultiPoolForSolverFunded(sp, p.trader, address(this));
        IERC20(p.marginToken).forceApprove(address(router), 0);

        // Settlement-rail fee: charged to the solver in the margin token,
        // pulled directly to the fee recipient.
        uint256 railFee = (p.margin * protocolFeeBps) / 10_000;
        if (railFee > 0) {
            IERC20(p.marginToken).safeTransferFrom(solver, feeRecipient, railFee);
            emit RailFeeCharged(solver, p.marginToken, railFee);
        }

        emit LeveragedFillOpened(solver, p.trader, p.marginToken, p.margin, p.leverage, borrow);
    }

    function _isZeroForOne(address marginToken, PoolKey memory key) internal pure returns (bool) {
        address c0 = Currency.unwrap(key.currency0);
        address c1 = Currency.unwrap(key.currency1);
        if (marginToken == c0) return true;
        if (marginToken == c1) return false;
        revert("margin token not in pool");
    }

    function rescueToken(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
    }
}
