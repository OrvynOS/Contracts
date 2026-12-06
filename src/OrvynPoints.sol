// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Binance Agent ID (`name.ai`): a non-transferable ERC-721 on BNB Chain.
interface IAgentIdBalance {
    function balanceOf(address owner) external view returns (uint256);
}

/// @title OrvynPoints (BNB Smart Chain)
/// @notice Orvyn Points on chain. Orvyn counts points off chain, for what people and their agents
/// do on Orvyn, and brings them here as each wallet's **cumulative total**, two ways:
/// - **Claim**: the operator posts a Merkle root of every wallet's total; a wallet (or anyone for
///   it) claims with a proof, and is credited what it hasn't had yet;
/// - **Push**: the operator writes totals for a batch of wallets directly.
/// Both use the same totals, so nothing is ever credited twice.
///
/// Points can't be transferred. They're spent by **redeeming** a reward from the catalog: a perk or
/// merch that Orvyn delivers off chain (the event is the order), or a token paid from this
/// contract's own stock of it, at a fixed amount per unit. Each reward can have a limited supply.
/// Points aren't a token and have no cash value; rewards are offered while they last.
///
/// Wallets that hold a Binance Agent ID can also join (once, naming who referred them) and check in
/// once a day; Orvyn counts those off chain.
///
/// Who can do what (disclosed):
/// - the owner (Ownable2Step) sets the operator, pauses claims, pushes and redemptions, and adds,
///   changes or closes rewards, and can take back token stock (token rewards are paid the moment
///   they're redeemed, so no stock is ever owed to anyone); nobody can take points away;
/// - the operator (or the owner) posts roots, pushes totals and marks orders as delivered or
///   refunded (a refund returns the points);
/// - no upgrades.
contract OrvynPoints is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Kind {
        Perk,
        Merch,
        Token
    }

    struct Reward {
        Kind kind;
        bool active;
        uint64 cost; // points per unit
        uint64 supply; // units left (type(uint64).max: unlimited)
        address token; // Kind.Token: what's paid
        uint256 amount; // Kind.Token: token amount per unit
        string name;
    }

    IAgentIdBalance public immutable agentId;
    address public operator;

    // ---- points ----
    /// Every point a wallet has been credited, ever.
    mapping(address => uint256) public credited;
    /// What a wallet can spend now.
    mapping(address => uint256) public balanceOf;
    /// Points spent on rewards, ever.
    mapping(address => uint256) public redeemed;
    uint256 public totalCredited;
    uint256 public totalRedeemed;

    bytes32 public root;
    uint64 public epoch;

    // ---- rewards ----
    Reward[] internal _rewards;
    uint256 public orders;

    // ---- joining ----
    mapping(address => uint64) public joinedAt;
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referrals;
    mapping(address => uint256) public lastCheckIn;
    uint256 public members;

    event OperatorSet(address indexed operator);
    event RootPosted(uint64 indexed epoch, bytes32 root);
    event Credited(address indexed account, uint256 amount, uint256 total);
    event RewardSet(uint256 indexed id, Kind kind, bool active, uint64 cost, uint64 supply, address token, uint256 amount, string name);
    event Redeemed(uint256 indexed order, address indexed account, uint256 indexed rewardId, uint64 units, uint256 points);
    event OrderClosed(uint256 indexed order, bool delivered, string note);
    event Refunded(uint256 indexed order, address indexed account, uint256 points);
    event Joined(address indexed member, address indexed referrer);
    event CheckedIn(address indexed member, uint256 indexed day);

    error NotOperator();
    error StaleEpoch();
    error BadProof();
    error LengthMismatch();
    error NotEnoughPoints();
    error RewardClosed();
    error SoldOut();
    error ZeroUnits();
    error BadReward();
    error NoAgentId();
    error AlreadyJoined();
    error NotJoined();
    error AlreadyCheckedIn();
    error UnknownOrder();
    error OrderSettled();

    /// Orders of off-chain rewards, so they can be closed or refunded once.
    struct Order {
        address account;
        uint64 rewardId;
        uint64 units;
        uint8 state; // 1 open, 2 delivered, 3 refunded
        uint256 points;
    }

    mapping(uint256 => Order) public orderOf;

    modifier onlyOperator() {
        if (msg.sender != operator && msg.sender != owner()) revert NotOperator();
        _;
    }

    constructor(IAgentIdBalance agentIdRegistry, address owner_, address operator_) Ownable(owner_) {
        agentId = agentIdRegistry;
        operator = operator_;
        emit OperatorSet(operator_);
    }

    // ---------- owner ----------

    function setOperator(address operator_) external onlyOwner {
        operator = operator_;
        emit OperatorSet(operator_);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Add a reward (id = rewardCount() before the call).
    function addReward(Kind kind, uint64 cost, uint64 supply, address token, uint256 amount, string calldata name) external onlyOwner returns (uint256 id) {
        _checkReward(kind, cost, token, amount);
        id = _rewards.length;
        _rewards.push(Reward(kind, true, cost, supply, token, amount, name));
        emit RewardSet(id, kind, true, cost, supply, token, amount, name);
    }

    /// @notice Change a reward's price, supply or name, or open or close it. Its kind and token stay.
    function updateReward(uint256 id, bool active, uint64 cost, uint64 supply, uint256 amount, string calldata name) external onlyOwner {
        if (id >= _rewards.length) revert BadReward();
        Reward storage r = _rewards[id];
        _checkReward(r.kind, cost, r.token, amount);
        (r.active, r.cost, r.supply, r.amount, r.name) = (active, cost, supply, amount, name);
        emit RewardSet(id, r.kind, active, cost, supply, r.token, amount, name);
    }

    /// @notice Take back token stock. Redeemed tokens were already paid, so this never touches them.
    function withdrawTokens(IERC20 token, address to, uint256 amount) external onlyOwner {
        token.safeTransfer(to, amount);
    }

    function _checkReward(Kind kind, uint64 cost, address token, uint256 amount) internal pure {
        if (cost == 0) revert BadReward();
        if (kind == Kind.Token ? (token == address(0) || amount == 0) : (token != address(0) || amount != 0)) revert BadReward();
    }

    // ---------- operator: bringing points on chain ----------

    /// @notice Post the Merkle root of every wallet's cumulative total. Leaves are
    /// keccak256(bytes.concat(keccak256(abi.encode(account, total)))), as OpenZeppelin's
    /// StandardMerkleTree makes them. A new root replaces the last one.
    function postRoot(bytes32 root_, uint64 epoch_) external onlyOperator {
        if (epoch_ <= epoch) revert StaleEpoch();
        (root, epoch) = (root_, epoch_);
        emit RootPosted(epoch_, root_);
    }

    /// @notice Write totals for a batch of wallets. A total at or below what a wallet already has
    /// changes nothing, so a push and a claim of the same total never both count.
    function push(address[] calldata accounts, uint256[] calldata totals) external onlyOperator whenNotPaused {
        if (accounts.length != totals.length) revert LengthMismatch();
        for (uint256 i; i < accounts.length; ++i) {
            _credit(accounts[i], totals[i]);
        }
    }

    /// @notice Claim a wallet's total from the current root. Anyone can send it; the points go to
    /// `account`.
    function claim(address account, uint256 total, bytes32[] calldata proof) external whenNotPaused {
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(account, total))));
        if (!MerkleProof.verifyCalldata(proof, root, leaf)) revert BadProof();
        _credit(account, total);
    }

    function _credit(address account, uint256 total) internal {
        uint256 had = credited[account];
        if (total <= had) return;
        uint256 add = total - had;
        credited[account] = total;
        balanceOf[account] += add;
        totalCredited += add;
        emit Credited(account, add, total);
    }

    // ---------- redeeming ----------

    function rewardCount() external view returns (uint256) {
        return _rewards.length;
    }

    function reward(uint256 id) external view returns (Reward memory) {
        if (id >= _rewards.length) revert BadReward();
        return _rewards[id];
    }

    /// @notice Spend points on `units` of a reward. A token reward is paid now from this contract's
    /// stock; a perk or merch is an order Orvyn delivers (the order id is in the event).
    function redeem(uint256 rewardId, uint64 units) external whenNotPaused nonReentrant returns (uint256 order) {
        if (units == 0) revert ZeroUnits();
        if (rewardId >= _rewards.length) revert BadReward();
        Reward storage r = _rewards[rewardId];
        if (!r.active) revert RewardClosed();
        if (r.supply != type(uint64).max) {
            if (r.supply < units) revert SoldOut();
            r.supply -= units;
        }
        uint256 cost = uint256(r.cost) * units;
        if (balanceOf[msg.sender] < cost) revert NotEnoughPoints();
        balanceOf[msg.sender] -= cost;
        redeemed[msg.sender] += cost;
        totalRedeemed += cost;
        order = ++orders;
        if (r.kind == Kind.Token) {
            orderOf[order] = Order(msg.sender, uint64(rewardId), units, 2, cost);
            emit Redeemed(order, msg.sender, rewardId, units, cost);
            IERC20(r.token).safeTransfer(msg.sender, r.amount * units);
        } else {
            orderOf[order] = Order(msg.sender, uint64(rewardId), units, 1, cost);
            emit Redeemed(order, msg.sender, rewardId, units, cost);
        }
    }

    /// @notice An off-chain order was delivered (or can't be: refund its points and its supply).
    function closeOrder(uint256 order, bool delivered, string calldata note) external onlyOperator {
        Order storage o = orderOf[order];
        if (o.account == address(0)) revert UnknownOrder();
        if (o.state != 1) revert OrderSettled();
        o.state = delivered ? 2 : 3;
        if (!delivered) {
            balanceOf[o.account] += o.points;
            redeemed[o.account] -= o.points;
            totalRedeemed -= o.points;
            Reward storage r = _rewards[o.rewardId];
            if (r.supply != type(uint64).max) r.supply += o.units;
            emit Refunded(order, o.account, o.points);
        }
        emit OrderClosed(order, delivered, note);
    }

    // ---------- joining with an Agent ID ----------

    /// @notice Join with the Agent ID in this wallet. `referrer` counts only if it's already a
    /// member and isn't this wallet; otherwise it's ignored.
    function join(address referrer) external {
        if (joinedAt[msg.sender] != 0) revert AlreadyJoined();
        if (agentId.balanceOf(msg.sender) == 0) revert NoAgentId();
        joinedAt[msg.sender] = uint64(block.timestamp);
        members += 1;
        if (referrer != address(0) && referrer != msg.sender && joinedAt[referrer] != 0) {
            referrerOf[msg.sender] = referrer;
            referrals[referrer] += 1;
        } else {
            referrer = address(0);
        }
        emit Joined(msg.sender, referrer);
    }

    /// @notice Check in, once a day (UTC), while this wallet still holds an Agent ID.
    function checkIn() external {
        if (joinedAt[msg.sender] == 0) revert NotJoined();
        if (agentId.balanceOf(msg.sender) == 0) revert NoAgentId();
        uint256 day = block.timestamp / 1 days;
        if (lastCheckIn[msg.sender] >= day) revert AlreadyCheckedIn();
        lastCheckIn[msg.sender] = day;
        emit CheckedIn(msg.sender, day);
    }
}
