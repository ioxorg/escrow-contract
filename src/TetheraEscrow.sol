// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "./interfaces/IERC20.sol";

/**
 * @title TetheraEscrow
 * @notice An M-of-N escrow vault for TRX and TRC20 tokens on TRON.
 *
 * @dev The design goal is not "the signers are honest". It is that a signer set which has been
 *      completely compromised still cannot steal, and that funds always find a way out even if
 *      every signer disappears. Three rules produce that:
 *
 *      1. **Both destinations are fixed when the money goes in.** A deal records `payee` and
 *         `refundTo` at lock time and they are immutable afterwards. The signers' only power is
 *         choosing which of the two pre-committed addresses receives the funds -- never where.
 *      2. **The deadline is a real exit.** Once it passes, anyone at all may call `refund` and
 *         the money goes back to `refundTo`. Signers can extend a deadline while a dispute is
 *         open, but never past `createdAt + MAX_TOTAL_LOCK`, so the exit cannot be postponed
 *         indefinitely.
 *      3. **Config power and fund power are separate.** `owner` rotates signers and the fee
 *         collector and can sweep only tokens that no deal and no claim accounts for. There is
 *         no owner path that touches escrowed money, and deliberately no rescue hatch.
 *
 *      Approvals are EIP-712 signatures rather than on-chain votes: on TRON every call burns
 *      energy, so collecting M signatures off-chain and submitting one transaction is both
 *      cheaper and lets a relayer -- not the signers -- pay for it.
 *
 *      Payouts never revert the settlement. A transfer that fails (a rejecting receiver, a
 *      blacklisted address, a paused token) is converted into a `claimable` balance the
 *      recipient can pull later, so one bad address cannot freeze a deal or grief the others.
 *
 * @custom:tron Compile for the Paris EVM target. TVM has no PUSH0, which Solidity emits from
 *      0.8.20 under Shanghai, and such bytecode simply does not execute on TRON.
 */
contract TetheraEscrow {
    // --------------------------------------------------------------- types

    enum State {
        None,
        Locked,
        Released,
        Refunded
    }

    struct Deal {
        address token; // address(0) for native TRX
        address payee; // where the crypto goes when the fiat leg is confirmed
        address refundTo; // where it returns on refund; the seller's address
        uint128 amount; // actually received, in the asset's base units
        uint64 deadline; // after this, refund is permissionless and release is closed
        uint64 createdAt;
        uint16 feeBps; // fixed at lock time so it cannot be inflated later
        State state;
    }

    // ----------------------------------------------------------- constants

    address public constant NATIVE = address(0);
    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 500; // 5%
    uint64 public constant MIN_LOCK = 10 minutes;
    uint64 public constant MAX_LOCK = 30 days;
    uint64 public constant MAX_TOTAL_LOCK = 90 days; // ceiling on extensions, from createdAt

    /// @dev secp256k1n / 2. Signatures above it are the malleable twin of a valid one.
    uint256 private constant HALF_CURVE_ORDER =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant RELEASE_TYPEHASH =
        keccak256("Release(bytes32 dealId,address payee,uint256 amount,uint256 expiry)");
    bytes32 public constant REFUND_TYPEHASH =
        keccak256("Refund(bytes32 dealId,address refundTo,uint256 amount,uint256 expiry)");
    bytes32 public constant EXTEND_TYPEHASH =
        keccak256("Extend(bytes32 dealId,uint64 newDeadline,uint256 expiry)");

    // ------------------------------------------------------------- storage

    address public owner;
    address public pendingOwner;
    address public feeCollector;

    uint256 public threshold;
    address[] private _signerList;
    mapping(address => bool) public isSigner;

    mapping(bytes32 => Deal) public deals;

    /// @notice Escrowed funds per asset. Never touched by any admin path.
    mapping(address => uint256) public totalLocked;
    /// @notice Payouts that failed and are waiting to be pulled, per asset.
    mapping(address => uint256) public totalClaimable;
    /// @notice token => account => amount waiting to be pulled.
    mapping(address => mapping(address => uint256)) public claimable;

    uint256 private immutable _cachedChainId;
    bytes32 private immutable _cachedDomainSeparator;
    uint256 private _entered;

    // -------------------------------------------------------------- events

    event DealLocked(
        bytes32 indexed dealId,
        address indexed token,
        address indexed funder,
        address payee,
        address refundTo,
        uint256 amount,
        uint64 deadline,
        uint16 feeBps
    );
    event DealReleased(bytes32 indexed dealId, address indexed payee, uint256 payout, uint256 fee);
    event DealRefunded(bytes32 indexed dealId, address indexed refundTo, uint256 amount);
    event DeadlineExtended(bytes32 indexed dealId, uint64 previousDeadline, uint64 newDeadline);
    event PayoutDeferred(address indexed token, address indexed to, uint256 amount);
    event Claimed(address indexed token, address indexed to, uint256 amount);
    event Swept(address indexed token, address indexed to, uint256 amount);
    event SignersUpdated(address[] signers, uint256 threshold);
    event FeeCollectorUpdated(address indexed previous, address indexed next);
    event OwnershipTransferStarted(address indexed previous, address indexed next);
    event OwnershipTransferred(address indexed previous, address indexed next);

    // -------------------------------------------------------------- errors

    error AmountTooLarge();
    error BadDeadline(uint64 deadline);
    error BadSignatureLength(uint256 length);
    error BadSignatureV(uint8 v);
    error BadSignerSet();
    error DeadlineNotReached(bytes32 dealId, uint64 deadline);
    error DeadlinePassed(bytes32 dealId);
    error DealExists(bytes32 dealId);
    error DealNotLocked(bytes32 dealId, State state);
    error FeeTooHigh(uint16 feeBps);
    error InvalidSignature();
    error MalleableSignature();
    error NotASigner(address signer);
    error NotAContract(address token);
    error NotOwner(address caller);
    error NotPendingOwner(address caller);
    error NothingToClaim();
    error NothingToSweep();
    error QuorumNotMet(uint256 provided, uint256 required);
    error Reentrancy();
    error SignatureExpired(uint256 expiry);
    error SignersNotSorted();
    error TransferFailed();
    error ZeroAddress();
    error ZeroAmount();

    // ----------------------------------------------------------- modifiers

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    modifier nonReentrant() {
        if (_entered == 1) revert Reentrancy();
        _entered = 1;
        _;
        _entered = 0;
    }

    // --------------------------------------------------------- constructor

    constructor(address owner_, address feeCollector_, address[] memory signers_, uint256 threshold_) {
        if (owner_ == address(0) || feeCollector_ == address(0)) revert ZeroAddress();
        owner = owner_;
        feeCollector = feeCollector_;
        _setSigners(signers_, threshold_);

        _cachedChainId = block.chainid;
        _cachedDomainSeparator = _buildDomainSeparator();

        emit OwnershipTransferred(address(0), owner_);
        emit FeeCollectorUpdated(address(0), feeCollector_);
    }

    // ------------------------------------------------------------- locking

    /// @notice Escrow native TRX for a deal. Anyone may fund: the destinations are already fixed.
    function lockNative(bytes32 dealId, address payee, address refundTo, uint64 deadline, uint16 feeBps)
        external
        payable
        nonReentrant
    {
        _open(dealId, NATIVE, msg.value, payee, refundTo, deadline, feeBps);
    }

    /// @notice Escrow a TRC20 amount. Requires an allowance from `msg.sender` to this contract.
    /// @dev The deal is opened for what actually arrived, not for what was asked for, so a
    ///      fee-on-transfer token cannot leave the escrow promising more than it holds.
    function lockToken(
        bytes32 dealId,
        address token,
        uint256 amount,
        address payee,
        address refundTo,
        uint64 deadline,
        uint16 feeBps
    ) external nonReentrant {
        if (token == NATIVE) revert ZeroAddress();
        if (token.code.length == 0) revert NotAContract(token);

        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        _pullToken(token, msg.sender, amount);
        uint256 received = IERC20(token).balanceOf(address(this)) - balanceBefore;

        _open(dealId, token, received, payee, refundTo, deadline, feeBps);
    }

    // ---------------------------------------------------------- settlement

    /// @notice Pay a locked deal out to its payee, minus the fee fixed at lock time.
    /// @param expiry Unix time after which the signatures are worthless.
    /// @param signatures At least `threshold` EIP-712 signatures, ordered by ascending signer.
    function release(bytes32 dealId, uint256 expiry, bytes[] calldata signatures) external nonReentrant {
        Deal storage deal = _lockedDeal(dealId);
        // Past the deadline the seller's exit takes precedence; extend it instead.
        if (block.timestamp >= deal.deadline) revert DeadlinePassed(dealId);

        _requireQuorum(
            keccak256(abi.encode(RELEASE_TYPEHASH, dealId, deal.payee, uint256(deal.amount), expiry)),
            expiry,
            signatures
        );

        address token = deal.token;
        address payee = deal.payee;
        uint256 amount = deal.amount;
        uint256 fee = (amount * deal.feeBps) / BPS;

        deal.state = State.Released;
        totalLocked[token] -= amount;

        _pay(token, payee, amount - fee);
        _pay(token, feeCollector, fee);

        emit DealReleased(dealId, payee, amount - fee, fee);
    }

    /// @notice Return a locked deal to its seller once the deadline has passed. Callable by anyone.
    /// @dev This is the guarantee that outlives the operator: it needs no signature and no key.
    function refund(bytes32 dealId) external nonReentrant {
        Deal storage deal = _lockedDeal(dealId);
        if (block.timestamp < deal.deadline) revert DeadlineNotReached(dealId, deal.deadline);
        _refund(dealId, deal);
    }

    /// @notice Return a locked deal to its seller before the deadline, on quorum.
    function refundEarly(bytes32 dealId, uint256 expiry, bytes[] calldata signatures) external nonReentrant {
        Deal storage deal = _lockedDeal(dealId);
        _requireQuorum(
            keccak256(abi.encode(REFUND_TYPEHASH, dealId, deal.refundTo, uint256(deal.amount), expiry)),
            expiry,
            signatures
        );
        _refund(dealId, deal);
    }

    /// @notice Push a deadline out while a dispute is open. Capped at `createdAt + MAX_TOTAL_LOCK`.
    function extendDeadline(bytes32 dealId, uint64 newDeadline, uint256 expiry, bytes[] calldata signatures)
        external
    {
        Deal storage deal = _lockedDeal(dealId);
        if (newDeadline <= deal.deadline || newDeadline > deal.createdAt + MAX_TOTAL_LOCK) {
            revert BadDeadline(newDeadline);
        }

        _requireQuorum(
            keccak256(abi.encode(EXTEND_TYPEHASH, dealId, newDeadline, expiry)), expiry, signatures
        );

        emit DeadlineExtended(dealId, deal.deadline, newDeadline);
        deal.deadline = newDeadline;
    }

    /// @notice Pull a payout that could not be pushed at settlement time.
    function claim(address token) external nonReentrant returns (uint256 amount) {
        amount = claimable[token][msg.sender];
        if (amount == 0) revert NothingToClaim();

        claimable[token][msg.sender] = 0;
        totalClaimable[token] -= amount;

        if (token == NATIVE) {
            if (!_sendNative(msg.sender, amount)) revert TransferFailed();
        } else {
            _pushToken(token, msg.sender, amount);
        }

        emit Claimed(token, msg.sender, amount);
    }

    // ---------------------------------------------------------------- admin

    /// @notice Move tokens that no deal and no claim accounts for -- mistaken transfers only.
    /// @dev Provably cannot reach escrowed funds: the amount is `balance - locked - claimable`.
    function sweepUnaccounted(address token, address to)
        external
        onlyOwner
        nonReentrant
        returns (uint256 amount)
    {
        if (to == address(0)) revert ZeroAddress();

        uint256 balance = token == NATIVE ? address(this).balance : IERC20(token).balanceOf(address(this));
        uint256 spokenFor = totalLocked[token] + totalClaimable[token];
        if (balance <= spokenFor) revert NothingToSweep();
        amount = balance - spokenFor;

        if (token == NATIVE) {
            if (!_sendNative(to, amount)) revert TransferFailed();
        } else {
            _pushToken(token, to, amount);
        }

        emit Swept(token, to, amount);
    }

    /// @notice Replace the signer set. Rotating keys never moves money.
    function setSigners(address[] calldata signers_, uint256 threshold_) external onlyOwner {
        _setSigners(signers_, threshold_);
    }

    function setFeeCollector(address next) external onlyOwner {
        if (next == address(0)) revert ZeroAddress();
        emit FeeCollectorUpdated(feeCollector, next);
        feeCollector = next;
    }

    function transferOwnership(address next) external onlyOwner {
        pendingOwner = next;
        emit OwnershipTransferStarted(owner, next);
    }

    /// @dev Two-step: a mistyped owner address cannot brick configuration.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner(msg.sender);
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // ----------------------------------------------------------------views

    function signers() external view returns (address[] memory) {
        return _signerList;
    }

    function signerCount() external view returns (uint256) {
        return _signerList.length;
    }

    function domainSeparator() public view returns (bytes32) {
        return block.chainid == _cachedChainId ? _cachedDomainSeparator : _buildDomainSeparator();
    }

    /// @notice The digest signers must sign to release `dealId`. Built for off-chain signers.
    function releaseDigest(bytes32 dealId, uint256 expiry) external view returns (bytes32) {
        Deal storage deal = deals[dealId];
        return
            _digest(keccak256(abi.encode(RELEASE_TYPEHASH, dealId, deal.payee, uint256(deal.amount), expiry)));
    }

    function refundDigest(bytes32 dealId, uint256 expiry) external view returns (bytes32) {
        Deal storage deal = deals[dealId];
        return
            _digest(
                keccak256(abi.encode(REFUND_TYPEHASH, dealId, deal.refundTo, uint256(deal.amount), expiry))
            );
    }

    function extendDigest(bytes32 dealId, uint64 newDeadline, uint256 expiry)
        external
        view
        returns (bytes32)
    {
        return _digest(keccak256(abi.encode(EXTEND_TYPEHASH, dealId, newDeadline, expiry)));
    }

    // ------------------------------------------------------------ internals

    function _open(
        bytes32 dealId,
        address token,
        uint256 amount,
        address payee,
        address refundTo,
        uint64 deadline,
        uint16 feeBps
    ) private {
        if (deals[dealId].state != State.None) revert DealExists(dealId);
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max) revert AmountTooLarge();
        if (payee == address(0) || refundTo == address(0)) revert ZeroAddress();
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh(feeBps);
        if (deadline < block.timestamp + MIN_LOCK || deadline > block.timestamp + MAX_LOCK) {
            revert BadDeadline(deadline);
        }

        deals[dealId] = Deal({
            token: token,
            payee: payee,
            refundTo: refundTo,
            amount: uint128(amount),
            deadline: deadline,
            createdAt: uint64(block.timestamp),
            feeBps: feeBps,
            state: State.Locked
        });
        totalLocked[token] += amount;

        emit DealLocked(dealId, token, msg.sender, payee, refundTo, amount, deadline, feeBps);
    }

    function _refund(bytes32 dealId, Deal storage deal) private {
        address token = deal.token;
        address refundTo = deal.refundTo;
        uint256 amount = deal.amount;

        deal.state = State.Refunded;
        totalLocked[token] -= amount;

        // A refund carries no fee: the trade did not happen.
        _pay(token, refundTo, amount);

        emit DealRefunded(dealId, refundTo, amount);
    }

    function _lockedDeal(bytes32 dealId) private view returns (Deal storage deal) {
        deal = deals[dealId];
        if (deal.state != State.Locked) revert DealNotLocked(dealId, deal.state);
    }

    function _requireQuorum(bytes32 structHash, uint256 expiry, bytes[] calldata signatures) private view {
        if (block.timestamp > expiry) revert SignatureExpired(expiry);

        uint256 required = threshold;
        if (signatures.length < required) revert QuorumNotMet(signatures.length, required);

        bytes32 digest = _digest(structHash);
        address previous = address(0);
        for (uint256 i; i < signatures.length; ++i) {
            address signer = _recover(digest, signatures[i]);
            // Strictly ascending, so the same signer cannot be counted twice.
            if (signer <= previous) revert SignersNotSorted();
            if (!isSigner[signer]) revert NotASigner(signer);
            previous = signer;
        }
    }

    function _recover(bytes32 digest, bytes calldata signature) private pure returns (address signer) {
        if (signature.length != 65) revert BadSignatureLength(signature.length);

        bytes32 r = bytes32(signature[0:32]);
        bytes32 s = bytes32(signature[32:64]);
        uint8 v = uint8(signature[64]);

        if (uint256(s) > HALF_CURVE_ORDER) revert MalleableSignature();
        if (v != 27 && v != 28) revert BadSignatureV(v);

        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert InvalidSignature();
    }

    function _buildDomainSeparator() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes("TetheraEscrow")),
                keccak256(bytes("1")),
                block.chainid,
                address(this)
            )
        );
    }

    function _digest(bytes32 structHash) private view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    function _setSigners(address[] memory next, uint256 threshold_) private {
        uint256 previousLength = _signerList.length;
        for (uint256 i; i < previousLength; ++i) {
            isSigner[_signerList[i]] = false;
        }
        delete _signerList;

        if (next.length == 0 || threshold_ == 0 || threshold_ > next.length) revert BadSignerSet();

        address previous = address(0);
        for (uint256 i; i < next.length; ++i) {
            // Ascending order makes the set unique and rules out the zero address in one check.
            if (next[i] <= previous) revert SignersNotSorted();
            previous = next[i];
            isSigner[next[i]] = true;
            _signerList.push(next[i]);
        }

        threshold = threshold_;
        emit SignersUpdated(next, threshold_);
    }

    /// @dev Never reverts. A payout that cannot be pushed becomes one the recipient can pull,
    ///      so a rejecting or blacklisted address grieves only itself.
    function _pay(address token, address to, uint256 amount) private {
        if (amount == 0) return;

        bool ok = token == NATIVE ? _sendNative(to, amount) : _tryPushToken(token, to, amount);
        if (ok) return;

        claimable[token][to] += amount;
        totalClaimable[token] += amount;
        emit PayoutDeferred(token, to, amount);
    }

    function _sendNative(address to, uint256 amount) private returns (bool ok) {
        (ok,) = to.call{value: amount}("");
    }

    function _tryPushToken(address token, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && _saysTrue(data);
    }

    function _pushToken(address token, address to, uint256 amount) private {
        if (!_tryPushToken(token, to, amount)) revert TransferFailed();
    }

    function _pullToken(address token, address from, uint256 amount) private {
        (bool ok, bytes memory data) =
            token.call(abi.encodeCall(IERC20.transferFrom, (from, address(this), amount)));
        if (!ok || !_saysTrue(data)) revert TransferFailed();
    }

    /// @dev Tether returns nothing at all, so empty returndata is success, not failure.
    function _saysTrue(bytes memory data) private pure returns (bool) {
        if (data.length == 0) return true;
        return data.length >= 32 && abi.decode(data, (bool));
    }
}
