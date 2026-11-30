// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {OrvynIds} from "./OrvynIds.sol";

/// @title Orvyn Arena stakes (BNB Smart Chain)
/// @notice Players of Orvyn's games (Ace, Kizuna) can stake on themselves: everyone in a match puts
/// in the same stake in USDT or USDC, and the winner takes the pot minus Orvyn's fee (5% at launch).
///
/// - Join: each player joins with a ticket Orvyn's operator signed for that player, that match and
///   those terms, so nobody else can take a seat. When every seat is filled the match is live.
/// - Settle: the operator names the winner, who must be one of the players. The game servers decide
///   the result (Kizuna is played on the server; Ace races are replayed there from each player's
///   inputs), so the result can't be faked from a browser.
/// - Refund: the operator returns every stake in full (a draw, or a match that couldn't be played).
///   The operator can never pay anyone else.
/// - Expire: if the seats aren't filled by the join deadline, anyone can return the stakes.
/// - Reclaim: if a live match isn't settled within `maxMatchTime` of its join deadline, anyone can
///   return the stakes, so money is never stuck if Orvyn goes away.
///
/// The fee is snapshotted when a match opens. Every state change is final before transfers go out;
/// a payout that fails is kept as `owed` and withdrawn by its receiver later.
contract OrvynArena is Initializable, UUPSUpgradeable, Ownable2StepUpgradeable, ReentrancyGuardUpgradeable {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    uint16 public constant MAX_FEE_BPS = 1_000;
    uint256 public constant BPS = 10_000;
    uint8 public constant MAX_SEATS = 8;
    uint64 public constant MAX_JOIN_WINDOW = 1 days;

    enum Status {
        None,
        Open, // taking players
        Live, // every seat filled; being played
        Settled, // paid to the winner
        Refunded // every stake returned
    }

    struct Match {
        address token;
        uint256 stake;
        uint16 feeBps;
        uint8 seats;
        Status status;
        uint64 joinBy;
        address winner;
        uint256 fee;
        address[] players;
    }

    // ---------- Storage (append only) ----------

    EnumerableSet.AddressSet private _operators;
    EnumerableSet.AddressSet private _tokens;
    mapping(address token => uint256) public minStake;
    mapping(address token => uint256) public maxStake;
    uint16 public feeBps;
    uint64 public maxMatchTime;
    mapping(bytes32 matchKey => Match) private _matches;
    mapping(bytes32 matchKey => mapping(address player => bool)) public seated;
    mapping(address token => uint256) public fees;
    mapping(address account => mapping(address token => uint256)) public owed;
    /// Stakes in open and live matches plus owed payouts (never withdrawable as fees).
    mapping(address token => uint256) public held;

    uint256[40] private __gap;

    // ---------- Events ----------

    event MatchOpened(bytes32 indexed matchKey, string matchId, address token, uint256 stake, uint8 seats, uint16 feeBps, uint64 joinBy);
    event PlayerJoined(bytes32 indexed matchKey, address indexed player, uint8 joined);
    event MatchLive(bytes32 indexed matchKey);
    event MatchSettled(bytes32 indexed matchKey, address indexed winner, uint256 prize, uint256 fee);
    event MatchRefunded(bytes32 indexed matchKey, string reason);
    event PayoutOwed(address indexed account, address indexed token, uint256 amount);
    event OwedWithdrawn(address indexed account, address indexed token, uint256 amount);
    event FeesWithdrawn(address indexed token, uint256 amount, address indexed receiver);
    event TokenSet(address indexed token, uint256 minStake, uint256 maxStake);
    event TokenRemoved(address indexed token);
    event OperatorSet(address indexed account, bool enabled);
    event FeeBpsSet(uint16 feeBps);
    event MaxMatchTimeSet(uint64 seconds_);

    // ---------- Errors ----------

    error ZeroAddress();
    error FeeTooHigh();
    error TokenNotAccepted();
    error StakeOutOfRange();
    error BadSeats();
    error BadDeadline();
    error JoinClosed();
    error TermsDiffer();
    error AlreadySeated();
    error BadTicket();
    error NotOperator();
    error WrongStatus();
    error NotAPlayer();
    error TooEarly();
    error NothingOwed();
    error ExceedsCollected();
    error ReceivedLess();
    error BadMatchTime();

    // ---------- Init / upgrades ----------

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address owner_, uint16 feeBps_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        __Ownable_init(owner_);
        __Ownable2Step_init();
        __ReentrancyGuard_init();
        feeBps = feeBps_;
        maxMatchTime = 2 days;
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    function version() external pure virtual returns (string memory) {
        return "1.0.0";
    }

    // ---------- Admin ----------

    modifier onlyOperator() {
        if (!_operators.contains(msg.sender) && msg.sender != owner()) revert NotOperator();
        _;
    }

    function setToken(address token, uint256 minStake_, uint256 maxStake_) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (maxStake_ < minStake_) revert StakeOutOfRange();
        _tokens.add(token);
        minStake[token] = minStake_;
        maxStake[token] = maxStake_;
        emit TokenSet(token, minStake_, maxStake_);
    }

    function removeToken(address token) external onlyOwner {
        _tokens.remove(token);
        emit TokenRemoved(token);
    }

    function addOperator(address account) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        _operators.add(account);
        emit OperatorSet(account, true);
    }

    function removeOperator(address account) external onlyOwner {
        _operators.remove(account);
        emit OperatorSet(account, false);
    }

    /// @notice Applies to matches opened from now on.
    function setFeeBps(uint16 feeBps_) external onlyOwner {
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = feeBps_;
        emit FeeBpsSet(feeBps_);
    }

    function setMaxMatchTime(uint64 seconds_) external onlyOwner {
        if (seconds_ < 1 hours || seconds_ > 14 days) revert BadMatchTime();
        maxMatchTime = seconds_;
        emit MaxMatchTimeSet(seconds_);
    }

    function withdrawFees(address token, uint256 amount, address receiver) external onlyOwner nonReentrant {
        if (receiver == address(0)) revert ZeroAddress();
        if (amount > fees[token]) revert ExceedsCollected();
        fees[token] -= amount;
        IERC20(token).safeTransfer(receiver, amount);
        emit FeesWithdrawn(token, amount, receiver);
    }

    // ---------- Players ----------

    /// @notice What the operator signs (EIP-191) to let `player` take a seat on these terms.
    function ticketHash(string calldata matchId, address player, address token, uint256 stake, uint8 seats, uint64 joinBy)
        public
        view
        returns (bytes32)
    {
        return keccak256(abi.encode("OrvynArena.join", block.chainid, address(this), OrvynIds.key(matchId), player, token, stake, seats, joinBy));
    }

    /// @notice Take a seat: pays the stake in. The first player opens the match on these terms;
    /// everyone after must join on the same terms.
    function join(string calldata matchId, address token, uint256 stake, uint8 seats, uint64 joinBy, bytes calldata ticket)
        external
        nonReentrant
    {
        bytes32 k = OrvynIds.check(matchId);
        address signer = ECDSA.recover(MessageHashUtils.toEthSignedMessageHash(ticketHash(matchId, msg.sender, token, stake, seats, joinBy)), ticket);
        if (!_operators.contains(signer) && signer != owner()) revert BadTicket();
        if (block.timestamp > joinBy) revert JoinClosed();
        Match storage m = _matches[k];
        if (m.status == Status.None) {
            if (!_tokens.contains(token)) revert TokenNotAccepted();
            if (stake < minStake[token] || stake > maxStake[token] || stake == 0) revert StakeOutOfRange();
            if (seats < 2 || seats > MAX_SEATS) revert BadSeats();
            if (joinBy > block.timestamp + MAX_JOIN_WINDOW) revert BadDeadline();
            m.token = token;
            m.stake = stake;
            m.seats = seats;
            m.joinBy = joinBy;
            m.feeBps = feeBps;
            m.status = Status.Open;
            emit MatchOpened(k, matchId, token, stake, seats, feeBps, joinBy);
        } else {
            if (m.status != Status.Open) revert WrongStatus();
            if (m.token != token || m.stake != stake || m.seats != seats || m.joinBy != joinBy) revert TermsDiffer();
        }
        if (seated[k][msg.sender]) revert AlreadySeated();
        seated[k][msg.sender] = true;
        m.players.push(msg.sender);
        held[token] += stake;
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), stake);
        if (IERC20(token).balanceOf(address(this)) - before < stake) revert ReceivedLess();
        emit PlayerJoined(k, msg.sender, uint8(m.players.length));
        if (m.players.length == m.seats) {
            m.status = Status.Live;
            emit MatchLive(k);
        }
    }

    // ---------- Results ----------

    /// @notice Pay the pot, minus the fee, to the winner.
    function settle(string calldata matchId, address winner) external onlyOperator nonReentrant {
        bytes32 k = OrvynIds.key(matchId);
        Match storage m = _matches[k];
        if (m.status != Status.Live) revert WrongStatus();
        if (!seated[k][winner]) revert NotAPlayer();
        uint256 pot = m.stake * m.players.length;
        uint256 fee = (pot * m.feeBps) / BPS;
        m.status = Status.Settled;
        m.winner = winner;
        m.fee = fee;
        held[m.token] -= pot;
        fees[m.token] += fee;
        emit MatchSettled(k, winner, pot - fee, fee);
        _payOrOwe(m.token, winner, pot - fee);
    }

    /// @notice Return every stake in full (a draw, or a match that can't be played).
    function refund(string calldata matchId, string calldata reason) external onlyOperator nonReentrant {
        bytes32 k = OrvynIds.key(matchId);
        Match storage m = _matches[k];
        if (m.status != Status.Open && m.status != Status.Live) revert WrongStatus();
        _refundAll(k, m, reason);
    }

    /// @notice After the join deadline, a match that never filled returns its stakes.
    function expire(string calldata matchId) external nonReentrant {
        bytes32 k = OrvynIds.key(matchId);
        Match storage m = _matches[k];
        if (m.status != Status.Open) revert WrongStatus();
        if (block.timestamp <= m.joinBy) revert TooEarly();
        _refundAll(k, m, "expired");
    }

    /// @notice A live match nobody settled in time returns its stakes.
    function reclaim(string calldata matchId) external nonReentrant {
        bytes32 k = OrvynIds.key(matchId);
        Match storage m = _matches[k];
        if (m.status != Status.Live) revert WrongStatus();
        if (block.timestamp <= uint256(m.joinBy) + maxMatchTime) revert TooEarly();
        _refundAll(k, m, "unsettled");
    }

    function withdrawOwed(address token) external nonReentrant {
        uint256 amount = owed[msg.sender][token];
        if (amount == 0) revert NothingOwed();
        owed[msg.sender][token] = 0;
        held[token] -= amount;
        IERC20(token).safeTransfer(msg.sender, amount);
        emit OwedWithdrawn(msg.sender, token, amount);
    }

    // ---------- Views ----------

    function getMatch(string calldata matchId) external view returns (Match memory) {
        return _matches[OrvynIds.key(matchId)];
    }

    function tokens() external view returns (address[] memory) {
        return _tokens.values();
    }

    function isOperator(address account) external view returns (bool) {
        return _operators.contains(account);
    }

    // ---------- Internals ----------

    function _refundAll(bytes32 k, Match storage m, string memory reason) private {
        m.status = Status.Refunded;
        uint256 n = m.players.length;
        held[m.token] -= m.stake * n;
        emit MatchRefunded(k, reason);
        for (uint256 i; i < n; ++i) {
            _payOrOwe(m.token, m.players[i], m.stake);
        }
    }

    function _payOrOwe(address token, address to, uint256 amount) private {
        if (amount == 0) return;
        (bool success, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (success && (data.length == 0 ? token.code.length > 0 : abi.decode(data, (bool)))) return;
        owed[to][token] += amount;
        held[token] += amount;
        emit PayoutOwed(to, token, amount);
    }
}
