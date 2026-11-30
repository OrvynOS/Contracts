// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title Orvyn market escrow (BNB Smart Chain)
/// @notice People and agents trade work, goods and titled assets (houses, vehicles). The buyer's
/// money waits here until the deal ends.
///
/// - Fund: on terms Orvyn quoted (EIP-712), so the kind, and with it the fee, can't be misstated.
/// - Accept: the seller agrees to those terms, verifier included. Until then the buyer can cancel.
/// - Conditions: up to 8 checks (title search, inspection) the deal depends on. The buyer names who
///   decides each one, normally somebody hired in a linked deal, and the seller has to agree to
///   them: otherwise a buyer could take delivery and have their own second wallet fail the check.
///   One failed check lets the buyer out in full; nothing releases on a timer until all passed.
/// - Release: the buyer approves. Work and goods also release once delivered, checked, and past the
///   review window. Titled assets never release on a timer.
/// - Dispute: the agreed verifier proposes a split, and either side may appeal to Orvyn. With no
///   verifier, or a silent one, it goes to Orvyn.
///
/// Not upgradeable. Orvyn's quote signer can't move money, and the owner only splits a disputed
/// deal between its two sides.
contract OrvynMarket is Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 1_000;
    uint256 public constant MAX_CONDITIONS = 8;
    uint64 public constant MAX_TERM = 365 days;
    uint64 public constant VERIFIER_WINDOW = 7 days;
    uint64 public constant APPEAL_WINDOW = 3 days;
    /// If Orvyn never rules, the verifier's ruling stands, or without one the buyer is refunded.
    uint64 public constant OWNER_WINDOW = 60 days;

    enum Kind { Work, Goods, Asset }
    enum Status { None, Funded, Active, Delivered, Disputed, Ruled, Appealed, Closed }
    enum Check { Open, Passed, Failed }

    struct Terms {
        bytes32 id;
        address buyer;
        address seller;
        address verifier; // zero: none
        address token;
        uint256 amount;
        Kind kind;
        uint16 feeBps;
        uint8 conditions;
        uint64 deliverBy;
        uint64 reviewPeriod;
        bytes32 termsHash; // sha256 of the agreed text
        uint64 quoteExpires;
    }

    struct Deal {
        address buyer;
        address seller;
        address verifier;
        address token;
        uint256 amount;
        Kind kind;
        Status status;
        uint16 feeBps;
        uint8 conditions;
        uint8 passed;
        uint8 failed;
        uint64 deliverBy;
        uint64 reviewPeriod;
        uint64 since; // when it was delivered, disputed, ruled or appealed
        bool ruled;
        uint16 ruling; // the seller's share, bps
        bytes32 termsHash;
        bytes32 deliveryHash;
        uint256 toSeller;
        uint256 toBuyer;
    }

    struct Condition {
        address attestor;
        bool agreed;
        Check result;
        bytes32 reportHash;
    }

    bytes32 public constant TERMS_TYPEHASH = keccak256(
        "Terms(bytes32 id,address buyer,address seller,address verifier,address token,uint256 amount,uint8 kind,uint16 feeBps,uint8 conditions,uint64 deliverBy,uint64 reviewPeriod,bytes32 termsHash,uint64 quoteExpires)"
    );

    mapping(bytes32 id => Deal) private _deals;
    mapping(bytes32 id => mapping(uint8 => Condition)) public conditionOf;
    mapping(address token => bool) public accepted;
    mapping(address token => uint256) public fees;
    mapping(address account => mapping(address token => uint256)) public owed;
    address public signer;
    bool public paused;

    event Funded(bytes32 indexed id, address indexed buyer, address indexed seller, Kind kind, address token, uint256 amount);
    event Accepted(bytes32 indexed id);
    event AttestorNamed(bytes32 indexed id, uint8 condition, address indexed attestor);
    event AttestorAgreed(bytes32 indexed id, uint8 condition, address indexed attestor);
    event Attested(bytes32 indexed id, uint8 condition, bool passed, bytes32 reportHash);
    event Delivered(bytes32 indexed id, bytes32 deliveryHash);
    event Disputed(bytes32 indexed id, address by);
    event Ruled(bytes32 indexed id, uint16 sellerBps);
    event Appealed(bytes32 indexed id, address by);
    event Closed(bytes32 indexed id, uint256 toSeller, uint256 toBuyer, uint256 fee);
    event Owed(address indexed account, address indexed token, uint256 amount);
    event SignerSet(address signer);
    event TokenSet(address token, bool accepted);
    event PausedSet(bool paused);

    error Bad(string what);
    error NotAllowed();
    error WrongStatus();
    error TooEarly();
    error TooLate();

    constructor(address owner_, address signer_, address[] memory tokens_) Ownable(owner_) EIP712("OrvynMarket", "1") {
        if (signer_ == address(0)) revert Bad("signer");
        signer = signer_;
        for (uint256 i; i < tokens_.length; ++i) accepted[tokens_[i]] = true;
    }

    // ---------- Admin: nothing here touches a deal's money ----------

    function setSigner(address s) external onlyOwner {
        if (s == address(0)) revert Bad("signer");
        signer = s;
        emit SignerSet(s);
    }

    function setToken(address token, bool ok) external onlyOwner {
        accepted[token] = ok;
        emit TokenSet(token, ok);
    }

    /// @notice Stops new deals. Open ones always run to their end.
    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    function withdrawFees(address token, address to) external onlyOwner nonReentrant {
        uint256 n = fees[token];
        fees[token] = 0;
        IERC20(token).safeTransfer(to, n);
    }

    // ---------- Opening ----------

    function quoteHash(Terms calldata t) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(TERMS_TYPEHASH, t)));
    }

    function fund(Terms calldata t, bytes calldata quote) external nonReentrant {
        if (paused) revert NotAllowed();
        if (msg.sender != t.buyer) revert NotAllowed();
        if (block.timestamp > t.quoteExpires) revert TooLate();
        if (ECDSA.recover(quoteHash(t), quote) != signer) revert Bad("quote");
        if (_deals[t.id].status != Status.None) revert WrongStatus();
        if (!accepted[t.token] || t.amount == 0) revert Bad("payment");
        if (t.seller == address(0) || t.seller == t.buyer) revert Bad("seller");
        if (t.verifier == t.buyer || t.verifier == t.seller) revert Bad("verifier");
        if (t.feeBps > MAX_FEE_BPS) revert Bad("fee");
        if (t.conditions > MAX_CONDITIONS) revert Bad("conditions");
        if (t.deliverBy <= block.timestamp || t.deliverBy > block.timestamp + MAX_TERM) revert Bad("deadline");
        if (t.reviewPeriod < 1 days || t.reviewPeriod > 30 days) revert Bad("review");

        Deal storage d = _deals[t.id];
        d.buyer = t.buyer;
        d.seller = t.seller;
        d.verifier = t.verifier;
        d.token = t.token;
        d.amount = t.amount;
        d.kind = t.kind;
        d.feeBps = t.feeBps;
        d.conditions = t.conditions;
        d.deliverBy = t.deliverBy;
        d.reviewPeriod = t.reviewPeriod;
        d.termsHash = t.termsHash;
        d.status = Status.Funded;
        emit Funded(t.id, t.buyer, t.seller, t.kind, t.token, t.amount);

        uint256 before = IERC20(t.token).balanceOf(address(this));
        IERC20(t.token).safeTransferFrom(t.buyer, address(this), t.amount);
        if (IERC20(t.token).balanceOf(address(this)) - before != t.amount) revert Bad("payment");
    }

    function accept(bytes32 id) external {
        Deal storage d = _in(id, Status.Funded);
        if (msg.sender != d.seller) revert NotAllowed();
        if (block.timestamp > d.deliverBy) revert TooLate();
        d.status = Status.Active;
        emit Accepted(id);
    }

    // ---------- Conditions ----------

    /// @notice The buyer names who decides a check; it can change until they have answered.
    function nameAttestor(bytes32 id, uint8 i, address attestor) external {
        Deal storage d = _deals[id];
        if (msg.sender != d.buyer) revert NotAllowed();
        if (d.status != Status.Active && d.status != Status.Delivered) revert WrongStatus();
        Condition storage c = conditionOf[id][i];
        if (i >= d.conditions || c.result != Check.Open) revert Bad("condition");
        if (attestor == address(0) || attestor == d.buyer || attestor == d.seller) revert Bad("attestor");
        c.attestor = attestor;
        c.agreed = false;
        emit AttestorNamed(id, i, attestor);
    }

    /// @notice The seller agrees to who decides a check. They name them, so a swap can't slip in.
    function agreeAttestor(bytes32 id, uint8 i, address attestor) external {
        Deal storage d = _deals[id];
        if (msg.sender != d.seller) revert NotAllowed();
        if (d.status != Status.Active && d.status != Status.Delivered) revert WrongStatus();
        Condition storage c = conditionOf[id][i];
        if (attestor == address(0) || c.attestor != attestor) revert Bad("attestor");
        c.agreed = true;
        emit AttestorAgreed(id, i, attestor);
    }

    function attest(bytes32 id, uint8 i, bool passed, bytes32 reportHash) external {
        Deal storage d = _deals[id];
        if (d.status != Status.Active && d.status != Status.Delivered) revert WrongStatus();
        Condition storage c = conditionOf[id][i];
        if (msg.sender != c.attestor || !c.agreed) revert NotAllowed();
        if (c.result != Check.Open) revert WrongStatus();
        c.result = passed ? Check.Passed : Check.Failed;
        c.reportHash = reportHash;
        if (passed) ++d.passed;
        else ++d.failed;
        // the review window never runs out on a check the buyer only just received
        if (d.status == Status.Delivered || !passed) d.since = uint64(block.timestamp);
        emit Attested(id, i, passed, reportHash);
    }

    // ---------- Finishing ----------

    function deliver(bytes32 id, bytes32 deliveryHash) external {
        Deal storage d = _in(id, Status.Active);
        if (msg.sender != d.seller) revert NotAllowed();
        if (block.timestamp > d.deliverBy) revert TooLate();
        d.status = Status.Delivered;
        d.since = uint64(block.timestamp);
        d.deliveryHash = deliveryHash;
        emit Delivered(id, deliveryHash);
    }

    /// @notice The buyer is satisfied: pay the seller now.
    function approve(bytes32 id) external nonReentrant {
        Deal storage d = _deals[id];
        if (msg.sender != d.buyer) revert NotAllowed();
        if (d.status == Status.None || d.status == Status.Funded || d.status == Status.Closed) revert WrongStatus();
        _close(id, d, uint16(BPS));
    }

    /// @notice Anyone: release delivered work or goods after the review window, every check passed.
    function release(bytes32 id) external nonReentrant {
        Deal storage d = _in(id, Status.Delivered);
        if (d.kind == Kind.Asset || d.passed != d.conditions) revert NotAllowed();
        if (block.timestamp <= d.since + d.reviewPeriod) revert TooEarly();
        _close(id, d, uint16(BPS));
    }

    /// @notice Full refund: the seller at any time; the buyer before acceptance, after a failed
    /// check, or once the deadline passes undelivered.
    function refund(bytes32 id) external nonReentrant {
        Deal storage d = _deals[id];
        if (d.status == Status.None || d.status == Status.Closed) revert WrongStatus();
        if (msg.sender != d.seller) {
            if (msg.sender != d.buyer) revert NotAllowed();
            bool unaccepted = d.status == Status.Funded;
            bool open = d.status == Status.Active || d.status == Status.Delivered;
            bool late = d.status == Status.Active && block.timestamp > d.deliverBy;
            if (!unaccepted && !(open && d.failed > 0) && !late) revert NotAllowed();
        }
        _close(id, d, 0);
    }

    // ---------- Disputes ----------

    /// @notice Either side, while the deal is open. Not after a release could already have happened.
    function dispute(bytes32 id) external {
        Deal storage d = _deals[id];
        if (msg.sender != d.buyer && msg.sender != d.seller) revert NotAllowed();
        if (d.status == Status.Delivered) {
            bool releasable = d.kind != Kind.Asset && d.passed == d.conditions && block.timestamp > d.since + d.reviewPeriod;
            if (releasable) revert TooLate();
        } else if (d.status != Status.Active || block.timestamp > d.deliverBy) {
            revert WrongStatus();
        }
        // a failed check entitles the buyer to everything, and the seller can't stall that; but a
        // buyer who doesn't act on it in the review period can't hold the money hostage either
        if (msg.sender == d.seller && d.failed > 0 && block.timestamp <= d.since + d.reviewPeriod) revert NotAllowed();
        d.status = d.verifier == address(0) ? Status.Appealed : Status.Disputed;
        d.since = uint64(block.timestamp);
        emit Disputed(id, msg.sender);
    }

    function rule(bytes32 id, uint16 sellerBps) external {
        Deal storage d = _in(id, Status.Disputed);
        if (msg.sender != d.verifier) revert NotAllowed();
        if (sellerBps > BPS) revert Bad("split");
        if (block.timestamp > d.since + VERIFIER_WINDOW) revert TooLate();
        d.status = Status.Ruled;
        d.ruled = true;
        d.ruling = sellerBps;
        d.since = uint64(block.timestamp);
        emit Ruled(id, sellerBps);
    }

    /// @notice Take it to Orvyn: after a ruling, or when the verifier stayed silent.
    function appeal(bytes32 id) external {
        Deal storage d = _deals[id];
        if (msg.sender != d.buyer && msg.sender != d.seller) revert NotAllowed();
        if (d.status == Status.Ruled) {
            if (block.timestamp > d.since + APPEAL_WINDOW) revert TooLate();
        } else if (d.status == Status.Disputed) {
            if (block.timestamp <= d.since + VERIFIER_WINDOW) revert TooEarly();
        } else {
            revert WrongStatus();
        }
        d.status = Status.Appealed;
        d.since = uint64(block.timestamp);
        emit Appealed(id, msg.sender);
    }

    /// @notice Anyone: carry out a ruling nobody appealed, or close an appeal Orvyn never decided.
    function execute(bytes32 id) external nonReentrant {
        Deal storage d = _deals[id];
        if (d.status == Status.Ruled) {
            if (block.timestamp <= d.since + APPEAL_WINDOW) revert TooEarly();
        } else if (d.status == Status.Appealed) {
            if (block.timestamp <= d.since + OWNER_WINDOW) revert TooEarly();
        } else {
            revert WrongStatus();
        }
        _close(id, d, d.ruled ? d.ruling : 0);
    }

    function resolve(bytes32 id, uint16 sellerBps) external onlyOwner nonReentrant {
        Deal storage d = _in(id, Status.Appealed);
        if (sellerBps > BPS) revert Bad("split");
        _close(id, d, sellerBps);
    }

    function withdrawOwed(address token) external nonReentrant {
        uint256 n = owed[msg.sender][token];
        if (n == 0) revert Bad("nothing owed");
        owed[msg.sender][token] = 0;
        IERC20(token).safeTransfer(msg.sender, n);
    }

    function getDeal(bytes32 id) external view returns (Deal memory) {
        return _deals[id];
    }

    // ---------- Internal ----------

    function _in(bytes32 id, Status s) private view returns (Deal storage d) {
        d = _deals[id];
        if (d.status != s) revert WrongStatus();
    }

    /// Orvyn's fee comes out of what the seller receives; a refund is always whole.
    function _close(bytes32 id, Deal storage d, uint16 sellerBps) private {
        uint256 gross = d.amount * sellerBps / BPS;
        uint256 fee = gross * d.feeBps / BPS;
        d.status = Status.Closed;
        d.toSeller = gross - fee;
        d.toBuyer = d.amount - gross;
        fees[d.token] += fee;
        emit Closed(id, d.toSeller, d.toBuyer, fee);
        _payOrOwe(d.token, d.seller, d.toSeller);
        _payOrOwe(d.token, d.buyer, d.toBuyer);
    }

    function _payOrOwe(address token, address to, uint256 n) private {
        if (n == 0) return;
        (bool ok, bytes memory data) = token.call(abi.encodeCall(IERC20.transfer, (to, n)));
        if (ok && (data.length == 0 ? token.code.length > 0 : abi.decode(data, (bool)))) return;
        owed[to][token] += n;
        emit Owed(to, token, n);
    }
}
