// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EswapRouter} from "./EswapRouter.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {Currency} from "./types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";

/**
 * @title EswapSettlement
 * @notice ERC-7683 destination settler for leveraged position opens.
 *
 * @dev Fill model (rev. X-01 / X-03):
 *      - ORIGIN BINDING [X-01]: the fill is authorised by the position RECIPIENT,
 *        who signs an EIP-712 `FillConsent(orderId, keccak256(originData), deadline)`.
 *        `fillerData` carries `abi.encode(uint256 deadline, bytes signature)`. The
 *        signature covers every execution parameter in `originData` (pools, size,
 *        leverage, direction, `minAmountOut`, recipient), so a filler can no longer
 *        substitute a zero slippage floor or a different recipient / leverage.
 *      - FILLER IS THE SOLVER [X-03]: the filler is recorded as the position's
 *        `positionSolver`. The borrow leg is drawn from the filler's own borrow
 *        escrow on the router, and the hook pays principal (debt token) and LP
 *        yield (collateral token) DIRECTLY to the filler. The settlement never holds
 *        a balance between transactions, so there is no pooled, unattributable
 *        repayment or yield pot to misallocate or rescue.
 *
 *      Consequences: a filler must pre-deposit `router.depositBorrowEscrow` (ERC-20)
 *      or `router.depositNativeBorrow`, and must be a registered solver for native
 *      borrow legs. Shortfall on a position is borne by the filler (after insurance)
 *      instead of being shared pro-rata across fillers.
 */
contract EswapSettlement is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    EswapRouter public immutable router;

    /// @dev EIP-712 domain for the recipient's fill consent. Pinned to this contract.
    bytes32 public immutable DOMAIN_SEPARATOR;
    bytes32 public constant FILL_CONSENT_TYPEHASH =
        keccak256("FillConsent(bytes32 orderId,bytes32 originDataHash,uint256 deadline)");

    uint8 public constant MAX_LEVERAGE = 20;

    error ZeroAddress();
    error OrderAlreadyFilled();
    error InvalidNotional();
    error InvalidLeverage();
    error FillConsentExpired();
    error InvalidFillConsent();

    event PositionFilled(
        bytes32 indexed orderId, address indexed recipient, address indexed tokenIn, uint256 marginAmount
    );

    // M-3: orderId replay protection
    mapping(bytes32 => bool) public filledOrders;
    // orderId => credited recipient (the position owner)
    mapping(bytes32 => address) public filledRecipient;
    // orderId => filler (the position's solver; receives principal and yield)
    mapping(bytes32 => address) public orderFiller;

    constructor(EswapRouter _router) Ownable(msg.sender) {
        router = _router;
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("EswapSettlement")),
                keccak256(bytes("1")),
                block.chainid,
                address(this)
            )
        );
    }

    /**
     * @notice Fill a cross-chain order on the destination chain.
     * @param orderId     Unique order identifier from the origin chain.
     * @param originData  ABI-encoded SwapParams from the origin order:
     *                    (PoolKey key, PoolKey standardPoolKey, bool zeroForOne,
     *                     int256 amountSpecified, uint8 leverage, address solver,
     *                     bytes hookData, uint256 minAmountOut).
     *                    `solver` is ignored: the caller is always the solver.
     * @param fillerData  abi.encode(uint256 deadline, bytes recipientSignature),
     *                    where the signature is the recipient's FillConsent.
     */
    function fill(bytes32 orderId, bytes calldata originData, bytes calldata fillerData)
        external
        payable
        nonReentrant
    {
        if (filledOrders[orderId]) revert OrderAlreadyFilled();
        filledOrders[orderId] = true;

        (
            PoolKey memory key,
            PoolKey memory standardPoolKey,
            bool zeroForOne,
            int256 amountSpecified,
            uint8 leverage,,
            bytes memory hookData,
            uint256 minAmountOut
        ) = abi.decode(originData, (PoolKey, PoolKey, bool, int256, uint8, address, bytes, uint256));

        (,, address recipient) = abi.decode(hookData, (bool, uint8, address));
        if (recipient == address(0) || recipient == address(this)) revert ZeroAddress();
        if (leverage == 0 || leverage > MAX_LEVERAGE) revert InvalidLeverage();

        _verifyFillConsent(orderId, originData, recipient, fillerData);

        uint256 marginAmount = uint256(amountSpecified < 0 ? -amountSpecified : amountSpecified);
        Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
        address inputToken = Currency.unwrap(inputCurrency);
        bool native = NativeTokens.isNative(inputCurrency);

        // Only the MARGIN is pulled here. The borrow leg is drawn from the
        // filler's own escrow on the router, so it never passes through this
        // contract.
        if (native) {
            if (msg.value != marginAmount) revert InvalidNotional();
        } else {
            if (msg.value != 0) revert InvalidNotional();
            IERC20(inputToken).safeTransferFrom(msg.sender, address(this), marginAmount);
            IERC20(inputToken).forceApprove(address(router), marginAmount);
        }

        EswapRouter.SwapParams memory params = EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: zeroForOne,
            // Router expects exact-input (negative) amountSpecified.
            amountSpecified: -int256(marginAmount),
            leverage: leverage,
            solver: msg.sender,
            hookData: abi.encode(true, leverage, recipient),
            deadline: block.timestamp + router.DEFAULT_DEADLINE_SLACK(),
            minAmountOut: minAmountOut
        });

        // The settlement is the margin funder and a whitelisted relay. The
        // filler is the solver: it consented by calling `fill`, and its borrow is
        // drawn from its own escrow (or its own wallet for a registered solver).
        router.swapMultiPoolForSolverFunded{value: msg.value}(params, recipient, address(this));

        if (!native) IERC20(inputToken).forceApprove(address(router), 0);

        filledRecipient[orderId] = recipient;
        orderFiller[orderId] = msg.sender;
        emit PositionFilled(orderId, recipient, inputToken, marginAmount);
    }

    /// @dev Requires the recipient (position owner) to have signed exactly this
    ///      originData for this orderId before the deadline. Binds every execution
    ///      parameter, including the slippage floor, to the user's consent.
    function _verifyFillConsent(
        bytes32 orderId,
        bytes calldata originData,
        address recipient,
        bytes calldata fillerData
    ) internal view {
        (uint256 deadline, bytes memory signature) = abi.decode(fillerData, (uint256, bytes));
        if (block.timestamp > deadline) revert FillConsentExpired();
        bytes32 structHash =
            keccak256(abi.encode(FILL_CONSENT_TYPEHASH, orderId, keccak256(originData), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
        if (!_isValidSignature(recipient, digest, signature)) revert InvalidFillConsent();
    }

    /// @dev ECDSA first, then ERC-1271 for contract wallets (EIP-7702-safe ordering,
    ///      matching EswapRouter._isValidSignature).
    function _isValidSignature(address expectedSigner, bytes32 digest, bytes memory signature)
        internal
        view
        returns (bool)
    {
        if (expectedSigner == address(0)) return false;
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == expectedSigner) return true;
        return expectedSigner.code.length > 0
            && SignatureChecker.isValidERC1271SignatureNow(expectedSigner, digest, signature);
    }

    /// @dev Accepts native ETH refunds from the router (excess margin, if any).
    receive() external payable {}

    /**
     * @notice Recovery for stray tokens sent to this contract. The settlement holds
     *         no user balances between transactions, so this only moves dust.
     */
    function rescueToken(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
    }
}
