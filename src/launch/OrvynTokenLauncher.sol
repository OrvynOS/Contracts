// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AgentIdGate} from "./AgentIdGate.sol";
import {OrvynLaunchToken} from "./OrvynLaunchToken.sol";
import {TickMath} from "./TickMath.sol";
import {IPancakeV2Pair, IPancakeV3Factory, IPancakeV3Pool, INonfungiblePositionManager} from "./IPancake.sol";

/// @title OrvynTokenLauncher (BNB Smart Chain)
/// @notice Launch a token paired with ORVYN, free. Only wallets holding a Binance Agent ID can launch.
///
/// Every token has 1,000,000,000 supply, and all of it goes into a PancakeSwap V3 pool against ORVYN
/// with the 1% fee tier, one-sided: the pool starts at a $3,000 market cap and the token's price
/// can only rise from there as people buy. Nobody, not even its launcher, gets any for free.
///
/// The starting price in ORVYN comes from two PancakeSwap pools, both read as averages over at least
/// 30 minutes (so a price pushed for one transaction can't move a launch): BNB's dollar price from
/// the WBNB/USDC V3 pool, and ORVYN's BNB price from the ORVYN/WBNB V2 pool.
///
/// This contract holds every pool position NFT forever, so liquidity can never be taken out. Anyone
/// can collect a pool's trading fees (in the token and in ORVYN): 80% go to the token's creator,
/// 20% to Orvyn's treasury.
///
/// It stays switched off until the owner sets the ORVYN/WBNB and WBNB/USDC pools, once.
///
/// Who can do what (disclosed): the owner (Ownable2Step) sets those pools once, can pause new
/// launches and change the treasury. The owner can't touch positions, tokens or fees owed to
/// creators. A creator can hand their fee share to another wallet. This contract isn't upgradeable.
contract OrvynTokenLauncher is AgentIdGate, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint24 public constant FEE = 10_000;
    uint256 public constant SUPPLY = 1_000_000_000e18;
    /// $3,000 for the whole supply: $0.000003 a token, with 18 decimals.
    uint256 public constant START_PRICE_USD_E18 = 3_000e18 / 1_000_000_000;
    uint256 public constant CREATOR_BPS = 8_000;
    uint32 public constant MIN_WINDOW = 30 minutes;
    uint32 public constant MAX_WINDOW = 24 hours;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IPancakeV3Factory public immutable factory;
    INonfungiblePositionManager public immutable positions;
    address public immutable wbnb;
    address public immutable usdc;
    int24 public immutable tickSpacing;

    address public treasury;
    bool public paused;

    // set once, by `activate`
    address public orvyn;
    IPancakeV2Pair public orvynWbnbPair;
    IPancakeV3Pool public wbnbUsdcPool;
    bool internal orvynIsToken0;
    bool internal wbnbIsToken0InUsdcPool;

    /// ORVYN's BNB price, averaged: two checkpoints of the V2 pair's cumulative price.
    struct Checkpoint {
        uint256 cumulative;
        uint32 at;
    }

    Checkpoint public older;
    Checkpoint public newer;

    struct Launch {
        address creator;
        address launcher;
        uint256 positionId;
        address pool;
        uint64 launchedAt;
    }

    mapping(address => Launch) public launches;
    address[] public tokens;

    event Activated(address orvyn, address orvynWbnbPair, address wbnbUsdcPool);
    /// The token's name, symbol and meta are on the token itself.
    event Launched(address indexed token, address indexed creator, address indexed launcher, address pool, uint256 positionId, uint160 sqrtPriceX96, uint256 orvynPerTokenE18);
    event FeesCollected(address indexed token, address indexed creator, uint256 tokenToCreator, uint256 orvynToCreator, uint256 tokenToTreasury, uint256 orvynToTreasury);
    event CreatorChanged(address indexed token, address indexed creator);
    event TreasuryChanged(address treasury);
    event Paused(bool paused);

    error Inactive();
    error AlreadyActive();
    error BadPool();
    error BadConfig();
    error PriceWarmingUp();
    error PriceStale();
    error BadPrice();
    error PoolExists();
    error NotLaunched();
    error NotCreator();
    error BadName();

    constructor(address registry, address factory_, address positions_, address wbnb_, address usdc_, address treasury_, address owner_)
        AgentIdGate(registry)
        Ownable(owner_)
    {
        if (treasury_ == address(0)) revert BadConfig();
        factory = IPancakeV3Factory(factory_);
        positions = INonfungiblePositionManager(positions_);
        wbnb = wbnb_;
        usdc = usdc_;
        treasury = treasury_;
        int24 spacing = IPancakeV3Factory(factory_).feeAmountTickSpacing(FEE);
        if (spacing <= 0) revert BadConfig();
        tickSpacing = spacing;
    }

    // ---------- switching on ----------

    /// Set the ORVYN token and its two price pools, once: after this nothing about them can change.
    function activate(address orvyn_, address orvynWbnbPair_, address wbnbUsdcPool_) external onlyOwner {
        if (orvyn != address(0)) revert AlreadyActive();
        IPancakeV2Pair pair = IPancakeV2Pair(orvynWbnbPair_);
        (address p0, address p1) = (pair.token0(), pair.token1());
        if (!((p0 == orvyn_ && p1 == wbnb) || (p0 == wbnb && p1 == orvyn_))) revert BadPool();
        IPancakeV3Pool pool = IPancakeV3Pool(wbnbUsdcPool_);
        (address q0, address q1) = (pool.token0(), pool.token1());
        if (!((q0 == wbnb && q1 == usdc) || (q0 == usdc && q1 == wbnb))) revert BadPool();
        if (IERC20Metadata(orvyn_).decimals() != 18 || IERC20Metadata(usdc).decimals() != 18 || IERC20Metadata(wbnb).decimals() != 18) revert BadConfig();
        orvyn = orvyn_;
        orvynWbnbPair = pair;
        wbnbUsdcPool = pool;
        orvynIsToken0 = p0 == orvyn_;
        wbnbIsToken0InUsdcPool = q0 == wbnb;
        usdPerWbnbE18(); // the V3 pool keeps enough history
        Checkpoint memory c = Checkpoint(_cumulative(), uint32(block.timestamp));
        older = c;
        newer = c;
        emit Activated(orvyn_, orvynWbnbPair_, wbnbUsdcPool_);
    }

    // ---------- prices ----------

    /// ORVYN's cumulative BNB price (UQ112x112 seconds) now, as the V2 pair would record it.
    function _cumulative() internal view returns (uint256 c) {
        IPancakeV2Pair pair = orvynWbnbPair;
        c = orvynIsToken0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        (uint112 r0, uint112 r1, uint32 last) = pair.getReserves();
        uint32 nowTs = uint32(block.timestamp);
        if (last != nowTs && r0 != 0 && r1 != 0) {
            (uint256 rOrvyn, uint256 rWbnb) = orvynIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
            unchecked {
                c += ((rWbnb << 112) / rOrvyn) * (nowTs - last);
            }
        }
    }

    /// Keep ORVYN's average price fresh. Anyone can call it; every launch does.
    function poke() public {
        if (orvyn == address(0)) revert Inactive();
        if (uint32(block.timestamp) - newer.at >= MIN_WINDOW) {
            older = newer;
            newer = Checkpoint(_cumulative(), uint32(block.timestamp));
        }
    }

    /// BNB in ORVYN's terms: WBNB per ORVYN, averaged over 30 minutes to 24 hours, with 18 decimals.
    function wbnbPerOrvynE18() public view returns (uint256) {
        uint32 nowTs = uint32(block.timestamp);
        Checkpoint memory c = nowTs - newer.at >= MIN_WINDOW ? newer : older;
        uint32 window = nowTs - c.at;
        if (window < MIN_WINDOW) revert PriceWarmingUp();
        if (window > MAX_WINDOW) revert PriceStale();
        uint256 avg;
        unchecked {
            avg = (_cumulative() - c.cumulative) / window;
        }
        return Math.mulDiv(avg, 1e18, 1 << 112);
    }

    /// BNB's dollar price from the WBNB/USDC V3 pool, averaged over 30 minutes, with 18 decimals.
    function usdPerWbnbE18() public view returns (uint256) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = MIN_WINDOW;
        (int56[] memory cum,) = wbnbUsdcPool.observe(ago);
        int56 delta = cum[1] - cum[0];
        int24 tick = int24(delta / int56(uint56(MIN_WINDOW)));
        if (delta < 0 && delta % int56(uint56(MIN_WINDOW)) != 0) tick--;
        uint160 sqrtP = TickMath.getSqrtRatioAtTick(tick);
        // token1 per token0, with 18 decimals
        uint256 p = Math.mulDiv(Math.mulDiv(sqrtP, sqrtP, 1 << 64), 1e18, 1 << 128);
        if (p == 0) revert BadPrice();
        return wbnbIsToken0InUsdcPool ? p : 1e36 / p;
    }

    /// What a new token starts at, in ORVYN per token, with 18 decimals.
    function startPriceInOrvynE18() public view returns (uint256) {
        uint256 usdPerOrvyn = Math.mulDiv(usdPerWbnbE18(), wbnbPerOrvynE18(), 1e18);
        if (usdPerOrvyn == 0) revert BadPrice();
        uint256 p = Math.mulDiv(START_PRICE_USD_E18, 1e18, usdPerOrvyn);
        if (p == 0) revert BadPrice();
        return p;
    }

    // ---------- launching ----------

    /// Launch a token. Free. `creator` gets 80% of its pool's trading fees: you, or a wallet you name
    /// (your agent's, say). `salt`: any value; if the launch is ever blocked, try another.
    function launch(string calldata name, string calldata symbol, string calldata meta, address creator, bytes32 salt)
        external
        onlyAgentId
        nonReentrant
        returns (address token, uint256 positionId)
    {
        if (orvyn == address(0) || paused) revert Inactive();
        uint256 nl = bytes(name).length;
        uint256 sl = bytes(symbol).length;
        if (nl == 0 || nl > 32 || sl == 0 || sl > 12 || bytes(meta).length > 256) revert BadName();
        if (creator == address(0)) creator = msg.sender;
        poke();
        uint256 orvynPerToken = startPriceInOrvynE18();
        token = address(new OrvynLaunchToken{salt: keccak256(abi.encode(msg.sender, salt))}(name, symbol, meta, SUPPLY, address(this)));
        if (factory.getPool(token, orvyn, FEE) != address(0)) revert PoolExists();
        Plan memory plan = _plan(token, orvynPerToken);
        address pool = factory.createPool(plan.t0, plan.t1, FEE);
        IPancakeV3Pool(pool).initialize(plan.sqrtStart);
        positionId = _mintPosition(token, plan);
        launches[token] = Launch(creator, msg.sender, positionId, pool, uint64(block.timestamp));
        tokens.push(token);
        emit Launched(token, creator, msg.sender, pool, positionId, plan.sqrtStart, orvynPerToken);
    }

    struct Plan {
        address t0;
        address t1;
        bool tokenIs0;
        int24 lower;
        int24 upper;
        uint160 sqrtStart;
    }

    /// Where the pool starts and where the position sits: one-sided, only the token, from the start
    /// price outwards, on the fee tier's tick spacing.
    function _plan(address token, uint256 orvynPerToken) internal view returns (Plan memory plan) {
        plan.tokenIs0 = token < orvyn;
        (plan.t0, plan.t1) = plan.tokenIs0 ? (token, orvyn) : (orvyn, token);
        // price as token1 per token0, Q64.96 square root
        uint256 priceX192 = plan.tokenIs0 ? Math.mulDiv(orvynPerToken, 1 << 192, 1e18) : Math.mulDiv(1 << 192, 1e18, orvynPerToken);
        uint256 sqrtTarget = Math.sqrt(priceX192);
        if (sqrtTarget < TickMath.MIN_SQRT_RATIO || sqrtTarget >= TickMath.MAX_SQRT_RATIO) revert BadPrice();
        int24 target = TickMath.getTickAtSqrtRatio(uint160(sqrtTarget));
        int24 spacing = tickSpacing;
        int24 minTick = (TickMath.MIN_TICK / spacing) * spacing;
        int24 maxTick = (TickMath.MAX_TICK / spacing) * spacing;
        int24 start = plan.tokenIs0 ? _ceil(target, spacing) : _floor(target, spacing);
        if (start <= minTick || start >= maxTick) revert BadPrice();
        (plan.lower, plan.upper) = plan.tokenIs0 ? (start, maxTick) : (minTick, start);
        plan.sqrtStart = TickMath.getSqrtRatioAtTick(start);
    }

    function _mintPosition(address token, Plan memory plan) internal returns (uint256 positionId) {
        IERC20(token).forceApprove(address(positions), SUPPLY);
        (positionId,,,) = positions.mint(
            INonfungiblePositionManager.MintParams({
                token0: plan.t0,
                token1: plan.t1,
                fee: FEE,
                tickLower: plan.lower,
                tickUpper: plan.upper,
                amount0Desired: plan.tokenIs0 ? SUPPLY : 0,
                amount1Desired: plan.tokenIs0 ? 0 : SUPPLY,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp
            })
        );
        // rounding leaves a few wei of the token here: burned, so none is ever outside the pool
        uint256 left = IERC20(token).balanceOf(address(this));
        if (left > 0) IERC20(token).safeTransfer(DEAD, left);
    }

    function _floor(int24 t, int24 s) internal pure returns (int24) {
        int24 c = (t / s) * s;
        return (t < 0 && c != t) ? c - s : c;
    }

    function _ceil(int24 t, int24 s) internal pure returns (int24) {
        int24 f = _floor(t, s);
        return f == t ? t : f + s;
    }

    // ---------- fees ----------

    /// Collect a token's pool fees: 80% to its creator, 20% to Orvyn. Anyone can call it.
    function collect(address token) external nonReentrant returns (uint256 tokenFees, uint256 orvynFees) {
        Launch memory l = launches[token];
        if (l.positionId == 0) revert NotLaunched();
        address o = orvyn;
        uint256 tokenBefore = IERC20(token).balanceOf(address(this));
        uint256 orvynBefore = IERC20(o).balanceOf(address(this));
        positions.collect(INonfungiblePositionManager.CollectParams(l.positionId, address(this), type(uint128).max, type(uint128).max));
        tokenFees = IERC20(token).balanceOf(address(this)) - tokenBefore;
        orvynFees = IERC20(o).balanceOf(address(this)) - orvynBefore;
        uint256 tokenToCreator = (tokenFees * CREATOR_BPS) / 10_000;
        uint256 orvynToCreator = (orvynFees * CREATOR_BPS) / 10_000;
        if (tokenToCreator > 0) IERC20(token).safeTransfer(l.creator, tokenToCreator);
        if (orvynToCreator > 0) IERC20(o).safeTransfer(l.creator, orvynToCreator);
        if (tokenFees > tokenToCreator) IERC20(token).safeTransfer(treasury, tokenFees - tokenToCreator);
        if (orvynFees > orvynToCreator) IERC20(o).safeTransfer(treasury, orvynFees - orvynToCreator);
        emit FeesCollected(token, l.creator, tokenToCreator, orvynToCreator, tokenFees - tokenToCreator, orvynFees - orvynToCreator);
    }

    /// Hand your fee share to another wallet.
    function setCreator(address token, address next) external {
        Launch storage l = launches[token];
        if (l.positionId == 0) revert NotLaunched();
        if (msg.sender != l.creator) revert NotCreator();
        if (next == address(0)) revert BadConfig();
        l.creator = next;
        emit CreatorChanged(token, next);
    }

    function tokenCount() external view returns (uint256) {
        return tokens.length;
    }

    // ---------- owner ----------

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert BadConfig();
        treasury = t;
        emit TreasuryChanged(t);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit Paused(p);
    }

    /// Position NFTs sent here are kept (the position manager mints them here).
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}
