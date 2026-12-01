// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ORVYN staking, which earns CORE
/// @notice Stake ORVYN and earn CORE, which Orvyn TCG spends on cards.
///
/// - CORE a day = the square root of the ORVYN staked, divided by 10: 10,000 earns 10, 1,000,000
///   earns 100. At least 1,000 ORVYN has to be staked to earn.
/// - CORE isn't a token. It's a number here that only goes up, for one wallet, and nothing can move
///   it: there's no transfer, approval or mint. What's been spent is kept by the game. Cards don't
///   move between accounts either, so splitting a stake across wallets gains nothing.
/// - It pays nothing else, and stakes come back in full, at any time.
///
/// No owner, no pause, no upgrade: nobody but the staker can touch a stake, and nobody can grant
/// CORE.
contract OrvynStaking is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MIN_STAKE = 1_000e18;

    struct Stake {
        uint256 amount;
        uint256 earned; // CORE, 18 decimals, up to `since`
        uint256 since;
    }

    IERC20 public immutable orvyn;
    mapping(address account => Stake) private _stakes;
    uint256 public totalStaked;

    event Staked(address indexed account, uint256 amount);
    event Unstaked(address indexed account, uint256 amount);

    error NothingToStake();
    error NotThatMuch();

    constructor(IERC20 orvyn_) {
        if (address(orvyn_).code.length == 0) revert NothingToStake();
        orvyn = orvyn_;
    }

    /// @notice CORE a day (18 decimals) for a stake (ORVYN has 18 decimals).
    function perDay(uint256 amount) public pure returns (uint256) {
        return amount < MIN_STAKE ? 0 : Math.sqrt(amount * 1e18) / 10;
    }

    /// @notice All the CORE `account` has ever earned (18 decimals). It never goes down.
    function earnedOf(address account) public view returns (uint256) {
        Stake storage s = _stakes[account];
        return s.earned + perDay(s.amount) * (block.timestamp - s.since) / 1 days;
    }

    function stakeOf(address account) external view returns (uint256 amount, uint256 earned, uint256 daily) {
        amount = _stakes[account].amount;
        return (amount, earnedOf(account), perDay(amount));
    }

    /// @notice Stake what actually arrives (a token may tax transfers).
    function stake(uint256 amount) external nonReentrant {
        uint256 before = orvyn.balanceOf(address(this));
        orvyn.safeTransferFrom(msg.sender, address(this), amount);
        uint256 got = orvyn.balanceOf(address(this)) - before;
        if (got == 0) revert NothingToStake();
        _settle(msg.sender).amount += got;
        totalStaked += got;
        emit Staked(msg.sender, got);
    }

    function unstake(uint256 amount) external nonReentrant {
        Stake storage s = _settle(msg.sender);
        if (amount == 0 || amount > s.amount) revert NotThatMuch();
        s.amount -= amount;
        totalStaked -= amount;
        emit Unstaked(msg.sender, amount);
        orvyn.safeTransfer(msg.sender, amount);
    }

    /// Bank what the stake has earned so far, before it changes.
    function _settle(address account) private returns (Stake storage s) {
        s = _stakes[account];
        s.earned = earnedOf(account);
        s.since = block.timestamp;
    }
}
