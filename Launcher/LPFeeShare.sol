// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/**
 * PULSECHAIN COMPILE (Remix):
 *   Compiler 0.8.29  ·  Optimizer on  ·  EVM Version = shanghai
 *   Optimizer on, 200 runs. viaIR on (same as the factory).
 *   Do NOT leave EVM Version on default/cancun/prague.
 *
 *   Deploy from any wallet — there is no owner. Core deposits can only
 *   come from the hardcoded protocol-fee address
 *   (0x3E5a5764EBd24d8142638366d4c5674D86c2EC64).
 *   Core pairs are PLSstr and HEXstr-3000 through HEXstr-8000.
 *   Paste the new address into LP_FEE_SHARE in vaults/index.html AND launch/index.html.
 *
 *   Core vaults: connect that wallet on the vaults LP card → Deposit.
 *   Launch vaults: the vault creator taps Enable LP rewards (once per pair)
 *   then Deposit. The protocol-fee wallet can also Deposit on any enrolled
 *   launch pair (same backing asset). Reward token is the vault's backing
 *   asset (creator mint fee). Neither funder can claim.
 *
 *   Each checkpoint / claim / deposit also refreshes up to 50 other enrolled
 *   LPs (gas-capped) so dumpers get caught as people use the contract.
 *   Dust below 0.01% of pair LP supply is not enrolled.
 *   User checkpoint/claim always update themselves first.
 */

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface ILaunchVaultFactory {
    function isLaunchVault(address) external view returns (bool);
    function infoOf(address)
        external
        view
        returns (
            address vault,
            address creator,
            address asset,
            string memory name,
            string memory symbol,
            uint256 initialQuotaBps,
            uint256 createdAt,
            uint256 seedAssetIn,
            uint256 tokensOut
        );
}

interface IUniswapV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

/**
 * @title LPFeeShare
 * @notice Protocol-fee share for LPs. Ownerless. LP stays in the wallet — not a farm.
 *
 *         Clock: checkpoint, wait 30 days, then earn.
 *         Boost: 1× at 30 days, 2× at 60, … up to 6× at 180 days of
 *         continuous hold. Removing any LP resets the clock and boost.
 *
 *         totalEligible is the sum of (lp × boost) for qualified LPs.
 */
contract LPFeeShare is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error ZeroAddress();
    error ZeroAmount();
    error NotPool();
    error AlreadyPool();
    error NotDepositor();
    error NotCreator();
    error NotLaunchVault();
    error NotVaultPair();
    error NotPulseXPair();
    error NotEligible();
    error NothingToClaim();
    error Blocked();

    event PoolRegistered(address indexed pair, address indexed vault, address indexed funder, address rewardToken);
    event Deposited(address indexed pair, address indexed from, uint256 amount);
    event Started(address indexed pair, address indexed account, uint256 lp);
    event Increased(address indexed pair, address indexed account, uint256 fromLp, uint256 toLp);
    event Qualified(address indexed pair, address indexed account, uint256 lp);
    event Reset(address indexed pair, address indexed account, uint256 fromLp, uint256 toLp);
    event Claimed(address indexed pair, address indexed account, uint256 amount);
    event SyncedRange(address indexed pair, uint256 next, uint256 remaining);

    uint256 public constant QUALIFY    = 30 days;
    uint256 public constant DURATION   = 30 days;
    uint256 public constant MAX_BOOST  = 6;
    uint256 public constant MIN_LP_BPS = 1; // 1 / 10_000 = 0.01% of pair LP supply
    uint256 public constant MIN_ADD_BPS = 100; // 100 / 10_000 = 1% min increase to blend hold clock (blocks dust griefing)
    uint256 public constant NUDGE      = 50;
    uint256 private constant RATE      = 1e18;
    uint256 private constant ACC       = 1e36; // 1e18 extra precision over RATE for 8-decimal reward tokens
    uint256 private constant NUDGE_GAS = 200_000;

    address public constant PROTOCOL_FEE     = 0x3E5a5764EBd24d8142638366d4c5674D86c2EC64;
    address public constant LAUNCH_FACTORY   = 0x1F3Ef0bf7fE0c6bEBD0ba1503734F87014dBa5e5;
    address public constant PULSEX_V2_FACTORY = 0x29eA7545DEf87022BAdc76323F373EA1e707C523;

    struct Pool {
        address rewardToken;
        uint256 rewardRate;
        uint256 periodFinish;
        uint256 lastUpdateTime;
        uint256 rewardPerTokenStored;
        uint256 totalEligible;
        uint256 queued;
        address vault;
        address funder;
    }

    struct User {
        uint256 lp;
        uint256 joinedAt;
        uint256 rewardPerTokenPaid;
        uint256 rewards;
        bool qualified;
        uint256 weight;
    }

    mapping(address => Pool) public pools;
    mapping(address => mapping(address => User)) public users;
    mapping(address => address[]) private _holders;
    mapping(address => mapping(address => uint256)) private _holderIndex;
    mapping(address => uint256) public syncCursor;

    address public constant PAIR_PLSSTR  = 0x38b204b4f9c38a5115186b1E20d55884a97ed1de;
    address public constant PAIR_HEX3000 = 0x8126066BdFe45d456735f7193F022B448BE67776;
    address public constant PAIR_HEX4000 = 0xD1cF5CA96788674C478Ba6C94f5297346910FFc4;
    address public constant PAIR_HEX5000 = 0xb34f93d1AaAA5E28bcf2379fdF1852773F469701;
    address public constant PAIR_HEX6000 = 0x09a48d046aF49b4D5152838C2623769Ef1787a18;
    address public constant PAIR_HEX7000 = 0x6F5a5387dd6aDAf5fE5A0340144162785fd6AC7F;
    address public constant PAIR_HEX8000 = 0xa402b32Ff063550fdC20b2BC2FF2F4A94aF4F95F;

    address public constant VPLS     = 0x79BB3A0Ee435f957ce4f54eE8c3CFADc7278da0C;
    address public constant HTT_3000 = 0xE9E1340A2b31d5D2a2dB28FB854a794E106b430a;
    address public constant HTT_4000 = 0x3Cf372aA6aAa46eDc4B8da86294deC0DDecED632;
    address public constant HTT_5000 = 0xE2D03779147A32064511dd2b9D37F66f3EeFAd7C;
    address public constant HTT_6000 = 0xcdBFaf528c7CeA55d0AEbdB93C218D6f23B24af3;
    address public constant HTT_7000 = 0x47810bb3ECDc6b080CeB2d39E769F21Ff14AB7E9;
    address public constant HTT_8000 = 0xA737EA6FF4094FeDEe5a762CA34116207f34B4c6;

    constructor() {
        _core(PAIR_PLSSTR,  VPLS);
        _core(PAIR_HEX3000, HTT_3000);
        _core(PAIR_HEX4000, HTT_4000);
        _core(PAIR_HEX5000, HTT_5000);
        _core(PAIR_HEX6000, HTT_6000);
        _core(PAIR_HEX7000, HTT_7000);
        _core(PAIR_HEX8000, HTT_8000);
    }

    function _core(address pair, address reward) internal {
        pools[pair].rewardToken = reward;
        pools[pair].funder = PROTOCOL_FEE;
    }

    function allPairs() public pure returns (address[7] memory) {
        return [PAIR_PLSSTR, PAIR_HEX3000, PAIR_HEX4000, PAIR_HEX5000, PAIR_HEX6000, PAIR_HEX7000, PAIR_HEX8000];
    }

    function isPool(address pair) public view returns (bool) {
        return pools[pair].rewardToken != address(0);
    }

    function holderCount(address pair) public view returns (uint256) {
        return _holders[pair].length;
    }

    function holderAt(address pair, uint256 i) external view returns (address) {
        return _holders[pair][i];
    }

    /// @notice 0 if not yet 30 days. Then 1×, 2×, … capped at MAX_BOOST.
    function boostOf(address pair, address account) public view returns (uint256) {
        return _boost(users[pair][account].joinedAt);
    }

    function blocked(address pair, address account) public view returns (bool) {
        if (account == address(0) || account == PROTOCOL_FEE) return true;
        address funder = pools[pair].funder;
        return funder != address(0) && account == funder;
    }

    function lastTimeRewardApplicable(address pair) public view returns (uint256) {
        uint256 finish = pools[pair].periodFinish;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken(address pair) public view returns (uint256) {
        Pool storage p = pools[pair];
        if (p.totalEligible == 0) return p.rewardPerTokenStored;
        uint256 dt = lastTimeRewardApplicable(pair) - p.lastUpdateTime;
        return p.rewardPerTokenStored + (dt * p.rewardRate * (ACC / RATE)) / p.totalEligible;
    }

    function earned(address pair, address account) public view returns (uint256) {
        if (blocked(pair, account)) return 0;
        User storage u = users[pair][account];
        if (!u.qualified) return u.rewards;
        return _accrued(pair, account);
    }

    /// @dev Unfiltered. Blocked wallets still cannot claim; this only feeds _update / recycle.
    function _accrued(address pair, address account) internal view returns (uint256) {
        User storage u = users[pair][account];
        if (!u.qualified) return u.rewards;
        return (u.weight * (rewardPerToken(pair) - u.rewardPerTokenPaid)) / ACC + u.rewards;
    }

    function position(address pair, address account)
        external
        view
        returns (
            uint256 lpLive,
            uint256 lpStored,
            uint256 joinedAt,
            uint256 eligibleAt,
            bool qualified,
            uint256 pending,
            uint256 qualifyLeft
        )
    {
        User storage u = users[pair][account];
        lpLive = IERC20(pair).balanceOf(account);
        lpStored = u.lp;
        joinedAt = u.joinedAt;
        eligibleAt = u.joinedAt == 0 ? 0 : u.joinedAt + QUALIFY;
        qualified = u.qualified;
        pending = earned(pair, account);
        if (u.joinedAt != 0 && block.timestamp < u.joinedAt + QUALIFY) {
            qualifyLeft = (u.joinedAt + QUALIFY) - block.timestamp;
        }
    }

    function register(address vault, address pair) external nonReentrant {
        if (vault == address(0) || pair == address(0)) revert ZeroAddress();
        if (pools[pair].rewardToken != address(0)) revert AlreadyPool();
        ILaunchVaultFactory f = ILaunchVaultFactory(LAUNCH_FACTORY);
        if (!f.isLaunchVault(vault)) revert NotLaunchVault();
        (, address cre, address reward, , , , , , ) = f.infoOf(vault);
        if (msg.sender != cre) revert NotCreator();
        if (reward == address(0)) revert ZeroAddress();
        address t0 = IUniswapV2Pair(pair).token0();
        address t1 = IUniswapV2Pair(pair).token1();
        if (t0 != vault && t1 != vault) revert NotVaultPair();
        if (IUniswapV2Factory(PULSEX_V2_FACTORY).getPair(t0, t1) != pair) revert NotPulseXPair();
        Pool storage p = pools[pair];
        p.rewardToken = reward;
        p.vault = vault;
        p.funder = cre;
        emit PoolRegistered(pair, vault, cre, reward);
    }

    /// @notice Start a 30-day drip. Does not iterate holders (use syncPairRange).
    function deposit(address pair, uint256 amount) external nonReentrant {
        Pool storage p = pools[pair];
        if (p.rewardToken == address(0)) revert NotPool();
        if (amount == 0) revert ZeroAmount();
        if (msg.sender != p.funder && msg.sender != PROTOCOL_FEE) revert NotDepositor();
        _update(pair, address(0));
        IERC20 tok = IERC20(p.rewardToken);
        uint256 before = tok.balanceOf(address(this));
        tok.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = tok.balanceOf(address(this)) - before;
        if (received == 0) revert ZeroAmount();
        if (p.totalEligible == 0) p.queued += received;
        else _notify(p, received);
        emit Deposited(pair, msg.sender, received);
        _nudge(pair);
    }

    /// @notice Refresh every enrolled LP. May run out of gas on a huge list — use syncPairRange.
    function syncPair(address pair) external nonReentrant {
        if (pools[pair].rewardToken == address(0)) revert NotPool();
        _syncAll(pair);
    }

    /// @notice Refresh up to `limit` enrolled LPs starting at `start`. Returns the next index.
    function syncPairRange(address pair, uint256 start, uint256 limit) external nonReentrant returns (uint256 next) {
        if (pools[pair].rewardToken == address(0)) revert NotPool();
        if (limit == 0) return start;
        address[] storage hs = _holders[pair];
        uint256 i = start;
        uint256 done;
        while (done < limit && i < hs.length) {
            uint256 n = hs.length;
            _checkpoint(pair, hs[i]);
            if (hs.length == n) i++;
            done++;
        }
        emit SyncedRange(pair, i, hs.length);
        return i;
    }

    function checkpoint(address pair) external nonReentrant {
        _checkpoint(pair, msg.sender);
        _nudge(pair);
    }

    function checkpointFor(address pair, address account) external nonReentrant {
        if (account == address(0)) revert ZeroAddress();
        _checkpoint(pair, account);
        _nudge(pair);
    }

    function claim(address pair) external nonReentrant {
        if (blocked(pair, msg.sender)) revert Blocked();
        _checkpoint(pair, msg.sender);
        User storage u = users[pair][msg.sender];
        if (!u.qualified && u.rewards == 0) revert NotEligible();
        uint256 amt = u.rewards;
        if (amt == 0) revert NothingToClaim();
        u.rewards = 0;
        IERC20(pools[pair].rewardToken).safeTransfer(msg.sender, amt);
        emit Claimed(pair, msg.sender, amt);
        _nudge(pair);
    }

    function _nudge(address pair) internal {
        address[] storage hs = _holders[pair];
        uint256 len = hs.length;
        if (len == 0) return;
        if (len == 1 && hs[0] == msg.sender) return;
        uint256 i = syncCursor[pair];
        if (i >= len) i = 0;
        uint256 todo = len < NUDGE ? len : NUDGE;
        uint256 scanned;
        while (scanned < todo && gasleft() > NUDGE_GAS && hs.length > 0) {
            if (i >= hs.length) i = 0;
            uint256 n = hs.length;
            address a = hs[i];
            if (a != msg.sender) _checkpoint(pair, a);
            unchecked { scanned++; }
            if (hs.length == n) {
                unchecked { i++; }
                if (i >= hs.length) i = 0;
            }
        }
        syncCursor[pair] = i;
    }

    function _eligibleLp(address pair, uint256 raw) internal view returns (uint256) {
        if (raw == 0) return 0;
        uint256 supply = IERC20(pair).totalSupply();
        if (supply == 0) return 0;
        if (raw * 10_000 < supply * MIN_LP_BPS) return 0;
        return raw;
    }

    function _boost(uint256 joinedAt) internal view returns (uint256) {
        if (joinedAt == 0 || block.timestamp < joinedAt + QUALIFY) return 0;
        uint256 cycles = (block.timestamp - joinedAt) / QUALIFY;
        return cycles > MAX_BOOST ? MAX_BOOST : cycles;
    }

    function _track(address pair, address account) internal {
        if (_holderIndex[pair][account] != 0) return;
        _holders[pair].push(account);
        _holderIndex[pair][account] = _holders[pair].length;
    }

    function _untrack(address pair, address account) internal {
        uint256 i = _holderIndex[pair][account];
        if (i == 0) return;
        uint256 last = _holders[pair].length;
        address tail = _holders[pair][last - 1];
        if (i != last) {
            _holders[pair][i - 1] = tail;
            _holderIndex[pair][tail] = i;
        }
        _holders[pair].pop();
        _holderIndex[pair][account] = 0;
    }

    function _applyWeight(address pair, address account) internal {
        User storage u = users[pair][account];
        uint256 w = (u.qualified && u.lp > 0) ? u.lp * _boost(u.joinedAt) : 0;
        if (w == u.weight) return;
        pools[pair].totalEligible = pools[pair].totalEligible - u.weight + w;
        u.weight = w;
    }

    function _syncAll(address pair) internal {
        address[] storage hs = _holders[pair];
        uint256 i;
        while (i < hs.length) {
            uint256 n = hs.length;
            _checkpoint(pair, hs[i]);
            if (hs.length == n) i++;
        }
    }

    function _update(address pair, address account) internal {
        Pool storage p = pools[pair];
        p.rewardPerTokenStored = rewardPerToken(pair);
        p.lastUpdateTime = lastTimeRewardApplicable(pair);
        if (account != address(0)) {
            User storage u = users[pair][account];
            if (u.qualified) {
                u.rewards = _accrued(pair, account);
                u.rewardPerTokenPaid = p.rewardPerTokenStored;
            }
        }
    }

    function _notify(Pool storage p, uint256 amount) internal {
        uint256 leftover = block.timestamp < p.periodFinish
            ? ((p.periodFinish - block.timestamp) * p.rewardRate) / RATE
            : 0;
        uint256 toStream = leftover + p.queued + amount;
        p.rewardRate = (toStream * RATE) / DURATION;
        p.queued = toStream - (p.rewardRate * DURATION) / RATE;
        p.periodFinish = block.timestamp + DURATION;
        p.lastUpdateTime = block.timestamp;
    }

    function _flushEmpty(Pool storage p) internal {
        if (p.totalEligible != 0) return;
        if (p.rewardRate == 0) return;
        uint256 leftover = block.timestamp < p.periodFinish
            ? ((p.periodFinish - block.timestamp) * p.rewardRate) / RATE
            : 0;
        p.queued += leftover;
        p.rewardRate = 0;
        p.periodFinish = block.timestamp;
        p.lastUpdateTime = block.timestamp;
    }

    function _kick(Pool storage p) internal {
        if (p.totalEligible == 0) return;
        if (p.queued == 0 && p.rewardRate == 0) return;
        if (p.rewardRate == 0) _notify(p, 0);
    }

    function _recycle(Pool storage p, uint256 amt) internal {
        if (amt == 0) return;
        if (p.totalEligible == 0) p.queued += amt;
        else p.rewardPerTokenStored += (amt * ACC) / p.totalEligible;
    }

    function _checkpoint(address pair, address account) internal {
        Pool storage p = pools[pair];
        if (p.rewardToken == address(0)) revert NotPool();
        _update(pair, account);
        if (blocked(pair, account)) {
            User storage b = users[pair][account];
            uint256 forfeit = b.rewards;
            b.rewards = 0;
            if (b.qualified) {
                p.totalEligible -= b.weight;
                b.weight = 0;
            }
            _recycle(p, forfeit);
            _flushEmpty(p);
            b.lp = 0;
            b.joinedAt = 0;
            b.qualified = false;
            b.rewardPerTokenPaid = p.rewardPerTokenStored;
            _untrack(pair, account);
            return;
        }

        User storage u = users[pair][account];
        uint256 live = _eligibleLp(pair, IERC20(pair).balanceOf(account));
        uint256 stored = u.lp;
        bool wasQ = u.qualified;

        if (live < stored) {
            uint256 forfeit = u.rewards;
            u.rewards = 0;
            if (wasQ) {
                p.totalEligible -= u.weight;
                u.weight = 0;
            }
            _recycle(p, forfeit);
            _flushEmpty(p);
            u.rewardPerTokenPaid = p.rewardPerTokenStored;
            u.qualified = false;
            u.lp = live;
            u.joinedAt = live == 0 ? 0 : block.timestamp;
            if (live == 0) _untrack(pair, account);
            else _track(pair, account);
            emit Reset(pair, account, stored, live);
            return;
        }

        if (stored == 0 && live > 0) {
            u.lp = live;
            u.joinedAt = block.timestamp;
            u.rewards = 0;
            u.rewardPerTokenPaid = p.rewardPerTokenStored;
            u.qualified = false;
            u.weight = 0;
            _track(pair, account);
            emit Started(pair, account, live);
            return;
        }

        if (live > stored && msg.sender == account) {
            uint256 added = live - stored;
            if (added * 10_000 >= stored * MIN_ADD_BPS) {
                uint256 maxAge = MAX_BOOST * QUALIFY;
                uint256 effectiveJoined = (block.timestamp > u.joinedAt && block.timestamp - u.joinedAt > maxAge)
                    ? block.timestamp - maxAge
                    : u.joinedAt;
                u.joinedAt = (stored * effectiveJoined + added * block.timestamp) / live;
                emit Increased(pair, account, stored, live);
                u.lp = live;
                stored = live;
                if (u.qualified && block.timestamp < u.joinedAt + QUALIFY) {
                    u.qualified = false;
                }
            }
        }

        if (!u.qualified && stored > 0 && u.joinedAt != 0 && block.timestamp >= u.joinedAt + QUALIFY) {
            u.rewardPerTokenPaid = p.rewardPerTokenStored;
            u.qualified = true;
            _track(pair, account);
            emit Qualified(pair, account, stored);
        }

        _applyWeight(pair, account);
        _flushEmpty(p);
        if (u.qualified) _kick(p);
    }
}
