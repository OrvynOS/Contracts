// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface IPancakeV2Factory {
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

interface IPancakeV2Router {
    function factory() external view returns (address);
    function WETH() external view returns (address);
    function swapExactTokensForETHSupportingFeeOnTransferTokens(uint256 amountIn, uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external;
}

/// @title Orvyn (ORVYN)
/// @notice The Orvyn token on BNB Chain. 1,000,000,000 tokens, all minted once at deployment;
/// there is no mint or burn function after that.
///
/// Trades with its PancakeSwap V2 pair (ORVYN/WBNB) pay a 2% tax, buys and sells alike. Plain
/// transfers between wallets pay nothing. The tax is held by this contract and, on sells, swapped to
/// BNB and sent to the marketing wallet. The rate is fixed: nobody can change it.
///
/// Max wallet and max transfer limit how much one wallet holds and moves at a time. The owner can
/// change them, never below 0.1% of the supply, so trading can't be shut off. The dead wallet is
/// never limited; the owner can exempt other addresses (its own and this contract's are).
///
/// Ownership can be transferred or renounced (OpenZeppelin Ownable). The owner's exemptions move
/// with ownership: the old owner loses them, a new owner gets them, and after renouncing nobody
/// holds them. Once renounced, the limits, marketing wallet, threshold and exemptions are fixed for
/// good; the 2% tax and its swap to BNB carry on by themselves.
contract Orvyn is ERC20, Ownable {
    using SafeERC20 for IERC20;

    uint256 public constant SUPPLY = 1_000_000_000 ether;
    /// 2% of a pair trade, in basis points. Fixed.
    uint256 public constant TAX_BPS = 200;
    /// The lowest max wallet or max transfer the owner can set: 0.1% of the supply.
    uint256 public constant MIN_LIMIT = SUPPLY / 1000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IPancakeV2Router public immutable router;
    /// The ORVYN/WBNB pair on PancakeSwap V2, created at deployment (without liquidity).
    address public immutable pair;
    address public immutable wbnb;

    address public marketingWallet;
    uint256 public maxWallet;
    uint256 public maxTransfer;
    /// Taxed tokens this contract gathers before it swaps them to BNB (on the next sell).
    uint256 public swapThreshold;

    mapping(address => bool) public isTaxExempt;
    mapping(address => bool) public isLimitExempt;

    bool private swapping;

    event MarketingWalletSet(address wallet);
    event LimitsSet(uint256 maxWallet, uint256 maxTransfer);
    event SwapThresholdSet(uint256 amount);
    event TaxExemptSet(address indexed account, bool exempt);
    event LimitExemptSet(address indexed account, bool exempt);
    event TaxSwapped(uint256 tokens, uint256 bnb);

    error ZeroAddress();
    error LimitTooLow();
    error BadThreshold();
    error OverMaxTransfer();
    error OverMaxWallet();

    constructor(address owner_, address router_, address marketing_, uint256 maxWallet_, uint256 maxTransfer_)
        ERC20("Orvyn", "ORVYN")
        Ownable(owner_)
    {
        if (router_ == address(0) || marketing_ == address(0)) revert ZeroAddress();
        if (maxWallet_ < MIN_LIMIT || maxTransfer_ < MIN_LIMIT) revert LimitTooLow();
        router = IPancakeV2Router(router_);
        wbnb = router.WETH();
        pair = IPancakeV2Factory(router.factory()).createPair(address(this), wbnb);
        marketingWallet = marketing_;
        maxWallet = maxWallet_;
        maxTransfer = maxTransfer_;
        swapThreshold = SUPPLY / 2000; // 0.05%

        isTaxExempt[address(this)] = true;
        isLimitExempt[address(this)] = true;
        isLimitExempt[DEAD] = true;

        _mint(owner_, SUPPLY);
    }

    // ---------- owner ----------

    /// The owner's exemptions follow ownership (also on renounceOwnership, where the new owner is 0).
    function _transferOwnership(address newOwner) internal override {
        address old = owner();
        if (old != address(0)) {
            isTaxExempt[old] = false;
            isLimitExempt[old] = false;
            emit TaxExemptSet(old, false);
            emit LimitExemptSet(old, false);
        }
        super._transferOwnership(newOwner);
        if (newOwner != address(0)) {
            isTaxExempt[newOwner] = true;
            isLimitExempt[newOwner] = true;
            emit TaxExemptSet(newOwner, true);
            emit LimitExemptSet(newOwner, true);
        }
    }

    function setLimits(uint256 maxWallet_, uint256 maxTransfer_) external onlyOwner {
        if (maxWallet_ < MIN_LIMIT || maxTransfer_ < MIN_LIMIT) revert LimitTooLow();
        maxWallet = maxWallet_;
        maxTransfer = maxTransfer_;
        emit LimitsSet(maxWallet_, maxTransfer_);
    }

    function setMarketingWallet(address wallet) external onlyOwner {
        if (wallet == address(0)) revert ZeroAddress();
        marketingWallet = wallet;
        emit MarketingWalletSet(wallet);
    }

    function setSwapThreshold(uint256 amount) external onlyOwner {
        if (amount == 0 || amount > SUPPLY / 100) revert BadThreshold();
        swapThreshold = amount;
        emit SwapThresholdSet(amount);
    }

    function setTaxExempt(address account, bool exempt) external onlyOwner {
        isTaxExempt[account] = exempt;
        emit TaxExemptSet(account, exempt);
    }

    function setLimitExempt(address account, bool exempt) external onlyOwner {
        // the dead wallet is always exempt
        if (account == DEAD) return;
        isLimitExempt[account] = exempt;
        emit LimitExemptSet(account, exempt);
    }

    /// Swap the tax gathered so far now, instead of waiting for a sell.
    function swapTaxNow() external onlyOwner {
        uint256 amount = balanceOf(address(this));
        if (amount > 0) _swapToMarketing(amount);
    }

    /// Send out other tokens or BNB sent here by mistake. ORVYN itself (the gathered tax) only
    /// leaves as BNB to the marketing wallet.
    function rescue(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "send");
        } else {
            require(token != address(this), "ORVYN");
            IERC20(token).safeTransfer(to, amount);
        }
    }

    receive() external payable {}

    // ---------- transfers ----------

    function _update(address from, address to, uint256 amount) internal override {
        // mint (only in the constructor) and anything inside our own swap pass straight through
        if (from == address(0) || swapping) {
            super._update(from, to, amount);
            return;
        }

        bool buy = from == pair;
        bool sell = to == pair;

        if (!isLimitExempt[from] && !isLimitExempt[to] && amount > maxTransfer) revert OverMaxTransfer();

        // on a sell, swap what's gathered first (never fails the sell)
        if (sell && !isTaxExempt[from]) {
            uint256 held = balanceOf(address(this));
            if (held >= swapThreshold) _swapToMarketing(swapThreshold);
        }

        uint256 tax = (buy || sell) && !isTaxExempt[from] && !isTaxExempt[to] ? amount * TAX_BPS / 10_000 : 0;
        if (tax > 0) super._update(from, address(this), tax);
        uint256 received = amount - tax;

        // the pair holds the pool, not a wallet
        if (to != pair && !isLimitExempt[to] && balanceOf(to) + received > maxWallet) revert OverMaxWallet();
        super._update(from, to, received);
    }

    function _swapToMarketing(uint256 amount) private {
        swapping = true;
        _approve(address(this), address(router), amount);
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = wbnb;
        uint256 before = marketingWallet.balance;
        try router.swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, marketingWallet, block.timestamp) {
            emit TaxSwapped(amount, marketingWallet.balance - before);
        } catch {
            // no liquidity yet, or the marketing wallet refuses BNB: keep the tokens for next time
            _approve(address(this), address(router), 0);
        }
        swapping = false;
    }
}
