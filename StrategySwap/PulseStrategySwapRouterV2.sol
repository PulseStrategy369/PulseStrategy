// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @title PulseStrategySwapRouterV2
/// @notice Immutable, ownerless, zero-fee, no-pause, no-upgrade multi-venue swap router for PulseChain.
/// @dev Drop-in ABI-compatible with PulseStrategySwapRouter v1 (`swap` selector 0xf10b430a).
///      Compiler target: Solidity 0.8.29, EVM "shanghai", optimizer runs 200.

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function approve(address spender, uint256 value) external returns (bool);
}

interface IWPLS {
    function deposit() external payable;
    function withdraw(uint256) external;
}

interface IV2Factory {
    function getPair(address, address) external view returns (address);
}

interface IV2Pair {
    function getReserves() external view returns (uint112, uint112, uint32);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IV3Factory {
    function getPool(address, address, uint24) external view returns (address);
}

interface IV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256, int256);
}

interface IStablePool {
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy) external;
}

interface IBalancerVault {
    struct SingleSwap {
        bytes32 poolId;
        uint8 kind; // 0 = GIVEN_IN
        address assetIn;
        address assetOut;
        uint256 amount;
        bytes userData;
    }

    struct FundManagement {
        address sender;
        bool fromInternalBalance;
        address payable recipient;
        bool toInternalBalance;
    }

    function swap(SingleSwap calldata singleSwap, FundManagement calldata funds, uint256 limit, uint256 deadline)
        external
        payable
        returns (uint256);
}

interface IPermit2 {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes calldata signature
    ) external;
}

interface IPulseStrategyVault {
    function mint(uint256 assetAmount, uint256 minTokensOut) external returns (uint256);
    function redeem(uint256 tokenAmount, uint256 minAssetOut) external returns (uint256);
}

interface IVouchUserDeposit {
    function deposit() external payable;
}

interface ILaunchVaultFactory {
    function isLaunchVault(address vault) external view returns (bool);
}

interface ILaunchVault {
    function asset() external view returns (address);
}

contract PulseStrategySwapRouterV2 {
    // ---------------------------------------------------------------- core constants

    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address public constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // ---------------------------------------------------------------- V2 factories (KIND_V2 = 0)
    // Output is priced with each pair contract's K-check fee (units of 1/10000):
    // 0: PulseX v1 (29), 1: PulseX v2 (29), 2: 9inch v2 (29), 3: 9mm v2 (25).
    // Uniswap v2 copy (dex 4) intentionally removed; reverts BadDex().
    address public constant PULSEX_V1_FACTORY = 0x1715a3E4A142d8b698131108995174F37aEBA10D;
    address public constant PULSEX_V2_FACTORY = 0x29eA7545DEf87022BAdc76323F373EA1e707C523;
    address public constant NINEINCH_V2_FACTORY = 0x5b9F077A77db37F3Be0A5b5d31BAeff4bc5C0bD7;
    address public constant NINEMM_V2_FACTORY = 0x3a0Fa7884dD93f3cd234bBE2A0958Ef04b05E13b;

    // ---------------------------------------------------------------- V3 factories (KIND_V3 = 1)
    // Exact frontend dex indices preserved:
    // 0: 9mm v3, 1: 9inch v3, 2: Liberty v3, 5: pDex v3.
    // Uniswap v3 (dex 3) and SwitchX/Algebra (dex 4) intentionally removed; revert BadDex().
    address public constant NINEMM_V3_FACTORY = 0xe50DbDC88E87a2C92984d794bcF3D1d76f619C68;
    address public constant NINEINCH_V3_FACTORY = 0xCfd33C867C9F031AadfF7939Cb8086Ee5ae88c41;
    address public constant LIBERTY_V3_FACTORY = 0x796fcbDC956b85797EFe21145Aa97599B7FB36a6;
    address public constant PDEX_V3_FACTORY = 0x271Fd3BDBD6e56c16c8b32b9a72D635191c9ECcf;

    // ---------------------------------------------------------------- StableSwap pools (KIND_STABLE = 2)
    // dex 0: PulseX StableSwap 3pool (0 = USDT, 1 = USDC, 2 = DAI)
    address public constant PULSEX_STABLE = 0xE3acFA6C40d53C3faf2aa62D0a715C737071511c;
    address public constant USDT = 0x0Cb6F5a34ad42ec934882A05265A7d5F59b51A2f;
    address public constant USDC = 0x15D38573d2feeb82e7ad5187aB8c1D52810B1f07;
    address public constant DAI = 0xefD766cCb38EaF1dfd701853BFCe31359239F305;

    // ---------------------------------------------------------------- PHUX Balancer v2 (KIND_PHUX = 3)
    address public constant PHUX_VAULT = 0x7F51AC3df6A034273FB09BB29e383FCF655e473c;

    // ---------------------------------------------------------------- PulseStrategy Treasury Vaults (KIND_VAULT = 4)
    address public constant VPLS = 0x79BB3A0Ee435f957ce4f54eE8c3CFADc7278da0C;
    address public constant PLSSTR = 0x71ff5C9C9938E39E819246ef939FFb5Fd228922d;

    address public constant HTT_3000 = 0xE9E1340A2b31d5D2a2dB28FB854a794E106b430a;
    address public constant HEXSTR_3000 = 0xd992b901474715accB07C5e933EDb8992715b4c2;

    address public constant HTT_4000 = 0x3Cf372aA6aAa46eDc4B8da86294deC0DDecED632;
    address public constant HEXSTR_4000 = 0x26E1C36F8fcd4fFD6cBf047E91be8E5E8829f61e;

    address public constant HTT_5000 = 0xE2D03779147A32064511dd2b9D37F66f3EeFAd7C;
    address public constant HEXSTR_5000 = 0xa82d3b19929f412A72B5711d97b302d40B14f4F4;

    address public constant HTT_6000 = 0xcdBFaf528c7CeA55d0AEbdB93C218D6f23B24af3;
    address public constant HEXSTR_6000 = 0x369206C9566F9982Ba14fd86897D512b6dBC6602;

    address public constant HTT_7000 = 0x47810bb3ECDc6b080CeB2d39E769F21Ff14AB7E9;
    address public constant HEXSTR_7000 = 0x9DeE9ee99228931AE9bF579407ff3608aFe231D3;

    address public constant HTT_8000 = 0xA737EA6FF4094FeDEe5a762CA34116207f34B4c6;
    address public constant HEXSTR_8000 = 0x17aed837086dCBeA89F00c783C1e02Fa6B650893;

    // TreasuryLauncher factory for dynamic allowlisting of canonical LaunchVaults
    address public constant LAUNCH_FACTORY = 0x1F3Ef0bf7fE0c6bEBD0ba1503734F87014dBa5e5;

    // ---------------------------------------------------------------- Vouch liquid staking (KIND_VOUCH = 5)
    // ERC1967Proxy -> UserDeposit impl (0x6aAcff7ec8903c2C7883b1A6Af85e6e330999aa6), deposit() payable.
    address public constant VOUCH_DEPOSIT = 0x2D7Dcc5A1d90d08D484E38a4C99B8394daaF4B9e;

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    // Step kinds
    uint8 public constant KIND_V2 = 0; //      path = token path, dex = 0..3
    uint8 public constant KIND_V3 = 1; //      path = [tokenIn, tokenOut], dex 0 9mm, 1 9inch, 2 Liberty, 5 pDex; fee
    uint8 public constant KIND_STABLE = 2; //  path = [tokenIn, tokenOut], dex 0 PulseX stable
    uint8 public constant KIND_PHUX = 3; //    path = [tokenIn, tokenOut], poolId
    uint8 public constant KIND_VAULT = 4; //   path = [asset, vault] (mint) or [vault, asset] (redeem); 7 flagship + LAUNCH_FACTORY
    uint8 public constant KIND_VOUCH = 5; //   path = [WPLS, vPLS] (unwrap WPLS -> Vouch UserDeposit.deposit())

    // ---------------------------------------------------------------- types

    /// One step of a route. `bps` is the share of the router's CURRENT balance of
    /// path[0] that this step spends (10000 = all of it).
    struct Step {
        uint8 kind;
        uint8 dex;
        uint16 bps;
        uint24 fee;
        bytes32 poolId;
        address[] path;
    }

    struct SwapParams {
        address tokenIn;
        uint256 amountIn;
        address tokenOut;
        uint256 minOut;
        address recipient;
        uint256 deadline;
    }

    struct PermitData {
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    // ---------------------------------------------------------------- state

    uint256 private _lock = 1; // 1 = free, 2 = locked
    address private _activePool; // the only address allowed to call a v3 swap callback

    event Swapped(
        address indexed sender,
        address indexed recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    );

    error Locked();
    error Expired();
    error BadInput();
    error BadValue();
    error BadStep();
    error BadDex();
    error BadPool();
    error NoPool();
    error NotPool();
    error ZeroOut();
    error TooLittleReceived(uint256 got, uint256 min);
    error TransferFailed();
    error NotWPLS();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    receive() external payable {
        if (msg.sender != WPLS) revert NotWPLS();
    }

    // ---------------------------------------------------------------- entry points

    /// @notice Swap `p.amountIn` of `p.tokenIn` for `p.tokenOut` along `steps` in one transaction.
    /// Selector matches v1 exactly: 0xf10b430a
    function swap(SwapParams calldata p, Step[] calldata steps)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        _checkBasics(p, steps.length);
        if (p.tokenIn == NATIVE) {
            if (msg.value != p.amountIn) revert BadValue();
            IWPLS(WPLS).deposit{value: p.amountIn}();
        } else {
            if (msg.value != 0) revert BadValue();
            _safeTransferFrom(p.tokenIn, msg.sender, address(this), p.amountIn);
        }
        amountOut = _run(p, steps);
    }

    /// @notice Same as swap, pulling `p.tokenIn` through canonical Permit2 using a caller signature.
    function swapWithPermit2(SwapParams calldata p, Step[] calldata steps, PermitData calldata permit)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        _checkBasics(p, steps.length);
        if (p.tokenIn == NATIVE) revert BadInput();
        IPermit2(PERMIT2).permitTransferFrom(
            IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(p.tokenIn, p.amountIn), permit.nonce, permit.deadline),
            IPermit2.SignatureTransferDetails(address(this), p.amountIn),
            msg.sender,
            permit.signature
        );
        amountOut = _run(p, steps);
    }

    // ---------------------------------------------------------------- core

    function _checkBasics(SwapParams calldata p, uint256 n) internal view {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amountIn == 0 || p.tokenIn == p.tokenOut || p.tokenIn == address(0) || p.tokenOut == address(0)) {
            revert BadInput();
        }
        if (n == 0 || n > 24) revert BadInput();
        if (p.recipient == address(this)) revert BadInput();
    }

    function _run(SwapParams calldata p, Step[] calldata steps) internal returns (uint256 amountOut) {
        address recipient = p.recipient == address(0) ? msg.sender : p.recipient;
        bool nativeOut = p.tokenOut == NATIVE;
        uint256 before = nativeOut ? recipient.balance : IERC20(p.tokenOut).balanceOf(recipient);

        for (uint256 i = 0; i < steps.length; i++) {
            _step(steps[i]);
        }

        _deliver(nativeOut ? WPLS : p.tokenOut, nativeOut, recipient);

        uint256 afterBal = nativeOut ? recipient.balance : IERC20(p.tokenOut).balanceOf(recipient);
        amountOut = afterBal > before ? afterBal - before : 0;
        if (amountOut < p.minOut) revert TooLittleReceived(amountOut, p.minOut);

        _refundAll(p.tokenIn, nativeOut ? WPLS : p.tokenOut, steps);
        emit Swapped(msg.sender, recipient, p.tokenIn, p.tokenOut, p.amountIn, amountOut);
    }

    function _deliver(address outToken, bool nativeOut, address recipient) internal {
        uint256 held = IERC20(outToken).balanceOf(address(this));
        if (held == 0) return;
        if (nativeOut) {
            IWPLS(WPLS).withdraw(held);
            _sendNative(recipient, held);
        } else {
            _safeTransfer(outToken, recipient, held);
        }
    }

    /// Deduplicates tokens across tokenIn and all step paths so each token is checked/refunded at most once.
    function _refundAll(address tokenIn, address outToken, Step[] calldata steps) internal {
        bool nativeIn = tokenIn == NATIVE;
        address inToken = nativeIn ? WPLS : tokenIn;

        uint256 maxCount = 1;
        for (uint256 i = 0; i < steps.length; i++) {
            maxCount += steps[i].path.length;
        }
        address[] memory seen = new address[](maxCount);
        uint256 count = 0;

        if (inToken != outToken) {
            seen[count++] = inToken;
            _refund(inToken, nativeIn);
        }

        for (uint256 i = 0; i < steps.length; i++) {
            address[] calldata path = steps[i].path;
            for (uint256 k = 0; k < path.length; k++) {
                address t = path[k];
                if (t == outToken) continue;
                bool dup = false;
                for (uint256 j = 0; j < count; j++) {
                    if (seen[j] == t) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                seen[count++] = t;
                _refund(t, nativeIn && t == WPLS);
            }
        }
    }

    function _refund(address token, bool unwrap) internal {
        uint256 b = IERC20(token).balanceOf(address(this));
        if (b == 0) return;
        if (unwrap) {
            IWPLS(WPLS).withdraw(b);
            _sendNative(msg.sender, b);
        } else {
            _safeTransfer(token, msg.sender, b);
        }
    }

    function _step(Step calldata s) internal {
        uint256 n = s.path.length;
        if (n < 2 || s.bps == 0 || s.bps > 10000) revert BadStep();
        address tIn = s.path[0];
        uint256 bal = IERC20(tIn).balanceOf(address(this));
        uint256 amt = s.bps == 10000 ? bal : (bal * s.bps) / 10000;
        if (amt == 0) revert BadStep();

        if (s.kind == KIND_V2) {
            _v2(s.dex, s.path, amt);
        } else if (s.kind == KIND_V3) {
            if (n != 2) revert BadStep();
            _v3(s.dex, tIn, s.path[1], s.fee, amt);
        } else if (s.kind == KIND_STABLE) {
            if (n != 2) revert BadStep();
            _stable(s.dex, tIn, s.path[1], amt);
        } else if (s.kind == KIND_PHUX) {
            if (n != 2) revert BadStep();
            _phux(s.poolId, tIn, s.path[1], amt);
        } else if (s.kind == KIND_VAULT) {
            if (n != 2) revert BadStep();
            _vault(tIn, s.path[1], amt);
        } else if (s.kind == KIND_VOUCH) {
            if (n != 2) revert BadStep();
            _vouch(tIn, s.path[1], amt);
        } else {
            revert BadStep();
        }
    }

    // ---------------------------------------------------------------- V2 (KIND_V2 = 0, fee-on-transfer safe)

    function _v2Dex(uint8 dex) internal pure returns (address factory, uint256 feeBps) {
        if (dex == 0) return (PULSEX_V1_FACTORY, 29);
        if (dex == 1) return (PULSEX_V2_FACTORY, 29);
        if (dex == 2) return (NINEINCH_V2_FACTORY, 29); // NineInchPair K-check fee is 29 bps
        if (dex == 3) return (NINEMM_V2_FACTORY, 25);
        revert BadDex();
    }

    function _v2Out(uint256 amountIn, uint256 rIn, uint256 rOut, uint256 feeBps) internal pure returns (uint256) {
        if (amountIn == 0 || rIn == 0 || rOut == 0) revert NoPool();
        uint256 inWithFee = amountIn * (10000 - feeBps);
        return (inWithFee * rOut) / (rIn * 10000 + inWithFee);
    }

    function _v2(uint8 dex, address[] calldata path, uint256 amt) internal {
        (address factory, uint256 feeBps) = _v2Dex(dex);
        uint256 hops = path.length - 1;
        address[] memory pairs = new address[](hops);
        for (uint256 i = 0; i < hops; i++) {
            address pair = IV2Factory(factory).getPair(path[i], path[i + 1]);
            if (pair == address(0)) revert NoPool();
            pairs[i] = pair;
        }
        _safeTransfer(path[0], pairs[0], amt);
        for (uint256 i = 0; i < hops; i++) {
            _v2Hop(IV2Pair(pairs[i]), path[i], path[i + 1], i + 1 < hops ? pairs[i + 1] : address(this), feeBps);
        }
    }

    function _v2Hop(IV2Pair pair, address input, address output, address to, uint256 feeBps) internal {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        bool inIs0 = input < output;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 got = IERC20(input).balanceOf(address(pair)) - rIn;
        uint256 out = _v2Out(got, rIn, rOut, feeBps);
        (uint256 a0, uint256 a1) = inIs0 ? (uint256(0), out) : (out, uint256(0));
        pair.swap(a0, a1, to, new bytes(0));
    }

    // ---------------------------------------------------------------- V3 (KIND_V3 = 1, single-hop)

    function _v3(uint8 dex, address tIn, address tOut, uint24 fee, uint256 amt) internal {
        address pool = _v3Pool(dex, tIn, tOut, fee);
        if (pool == address(0)) revert NoPool();
        if (amt > uint256(type(int256).max)) revert BadStep();
        bool zeroForOne = tIn < tOut;
        _activePool = pool;
        IV3Pool(pool).swap(
            address(this),
            zeroForOne,
            int256(amt),
            zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
            abi.encode(tIn, amt)
        );
        _activePool = address(0);
    }

    /// Active V3 factories only; Uniswap v3 (dex 3) and SwitchX (dex 4) intentionally removed.
    function _v3Pool(uint8 dex, address a, address b, uint24 fee) internal view returns (address) {
        if (dex == 0) return IV3Factory(NINEMM_V3_FACTORY).getPool(a, b, fee);
        if (dex == 1) return IV3Factory(NINEINCH_V3_FACTORY).getPool(a, b, fee);
        if (dex == 2) return IV3Factory(LIBERTY_V3_FACTORY).getPool(a, b, fee);
        if (dex == 5) return IV3Factory(PDEX_V3_FACTORY).getPool(a, b, fee);
        revert BadDex();
    }

    function libertyV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function pDexV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function nineinchV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function _v3Pay(int256 a0, int256 a1, bytes calldata data) internal {
        if (msg.sender != _activePool || _activePool == address(0)) revert NotPool();
        (address tIn, uint256 maxIn) = abi.decode(data, (address, uint256));
        uint256 owed = a0 > 0 ? uint256(a0) : uint256(a1);
        if (owed > maxIn) revert BadStep();
        _safeTransfer(tIn, msg.sender, owed);
    }

    // ---------------------------------------------------------------- StableSwap (KIND_STABLE = 2)

    function _stablePool(uint8 dex, address tIn, address tOut) internal pure returns (address pool, uint256 i, uint256 j) {
        if (dex != 0) revert BadDex();
        pool = PULSEX_STABLE;
        i = _pulsexStableIndex(tIn);
        j = _pulsexStableIndex(tOut);
        if (i == j) revert BadStep();
    }

    function _pulsexStableIndex(address t) internal pure returns (uint256) {
        if (t == USDT) return 0;
        if (t == USDC) return 1;
        if (t == DAI) return 2;
        revert BadPool();
    }

    function _stable(uint8 dex, address tIn, address tOut, uint256 amt) internal {
        (address pool, uint256 i, uint256 j) = _stablePool(dex, tIn, tOut);
        _safeApprove(tIn, pool, amt);
        IStablePool(pool).exchange(i, j, amt, 0);
        _safeApprove(tIn, pool, 0);
    }

    // ---------------------------------------------------------------- PHUX Balancer v2 (KIND_PHUX = 3)

    function _phux(bytes32 poolId, address tIn, address tOut, uint256 amt) internal {
        _safeApprove(tIn, PHUX_VAULT, amt);
        IBalancerVault(PHUX_VAULT).swap(
            IBalancerVault.SingleSwap(poolId, 0, tIn, tOut, amt, new bytes(0)),
            IBalancerVault.FundManagement(address(this), false, payable(address(this)), false),
            0,
            block.timestamp
        );
        _safeApprove(tIn, PHUX_VAULT, 0);
    }

    // ---------------------------------------------------------------- PulseStrategy Treasury Vaults (KIND_VAULT = 4)

    function _vaultAsset(address vault) internal pure returns (address) {
        if (vault == PLSSTR) return VPLS;
        if (vault == HEXSTR_3000) return HTT_3000;
        if (vault == HEXSTR_4000) return HTT_4000;
        if (vault == HEXSTR_5000) return HTT_5000;
        if (vault == HEXSTR_6000) return HTT_6000;
        if (vault == HEXSTR_7000) return HTT_7000;
        if (vault == HEXSTR_8000) return HTT_8000;
        return address(0);
    }

    /// Checks the 7 flagship Treasury vaults first (pure fast path), then falls back to LAUNCH_FACTORY.
    function _isAllowedVault(address vault, address expectedAsset) internal view returns (bool) {
        address assetOf = _vaultAsset(vault);
        if (assetOf != address(0)) return assetOf == expectedAsset;
        if (ILaunchVaultFactory(LAUNCH_FACTORY).isLaunchVault(vault)) {
            return ILaunchVault(vault).asset() == expectedAsset;
        }
        return false;
    }

    /// Infers direction from [asset, vault] (mint) vs [vault, asset] (redeem).
    function _vault(address tIn, address tOut, uint256 amt) internal {
        if (_isAllowedVault(tOut, tIn)) {
            _safeApprove(tIn, tOut, amt);
            IPulseStrategyVault(tOut).mint(amt, 0);
            _safeApprove(tIn, tOut, 0);
            return;
        }
        if (_isAllowedVault(tIn, tOut)) {
            IPulseStrategyVault(tIn).redeem(amt, 0);
            return;
        }
        revert BadPool();
    }

    // ---------------------------------------------------------------- Vouch liquid staking (KIND_VOUCH = 5)

    /// Supports [WPLS, vPLS] only; UserDeposit has no instant unstake, so [vPLS, WPLS] reverts BadPool().
    function _vouch(address tIn, address tOut, uint256 amt) internal {
        if (tIn != WPLS || tOut != VPLS) revert BadPool();
        uint256 before = IERC20(VPLS).balanceOf(address(this));
        IWPLS(WPLS).withdraw(amt);
        IVouchUserDeposit(VOUCH_DEPOSIT).deposit{value: amt}();
        if (IERC20(VPLS).balanceOf(address(this)) <= before) revert ZeroOut();
    }

    // ---------------------------------------------------------------- token helpers

    function _safeTransfer(address token, address to, uint256 v) internal {
        (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 v) internal {
        (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, to, v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 v) internal {
        uint256 current = IERC20(token).allowance(address(this), spender);
        if (current == v) return;
        // USDT / pUSDT revert when changing a nonzero allowance directly to another nonzero value.
        if (v > 0 && current > 0) {
            (bool ok0, bytes memory r0) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, 0));
            if (!ok0 || (r0.length != 0 && !abi.decode(r0, (bool)))) revert TransferFailed();
        }
        (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _sendNative(address to, uint256 v) internal {
        (bool ok,) = payable(to).call{value: v}("");
        if (!ok) revert TransferFailed();
    }
}
