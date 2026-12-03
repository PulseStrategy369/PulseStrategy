// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/*
    PulseStrategy Swap Router
    Best price across PulseChain DEXs. No fee.

    - No owner, no fee, no pause, no withdraw, no upgrade. Nothing in this
      contract can be changed after deployment.
    - Every pool it touches is looked up from a hard-coded factory (or is a
      hard-coded constant). A route can never name an arbitrary contract to call.
    - It pulls the input once from msg.sender, runs every step in one
      transaction, and checks ONE minimum on the total the recipient receives.
    - It keeps nothing. Output goes to the recipient, leftovers go back to
      msg.sender, and the contract ends every swap holding zero.

    Remix: compiler 0.8.29, EVM version "shanghai" (PulseChain), optimizer on (200).
*/

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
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
    function token0() external view returns (address);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IV3Factory {
    function getPool(address, address, uint24) external view returns (address);
}

interface IAlgebraFactory {
    function poolByPair(address, address) external view returns (address);
}

interface IV3Pool {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256, int256);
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

contract PulseStrategySwapRouter {
    // ---------------------------------------------------------------- constants

    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address public constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // V2 DEXes. Output is priced here with each pair contract's own swap fee (the fee in
    // its K check, read from the verified pair source), in units of 1/10000:
    // PulseX v1/v2 29, 9inch v2 29, 9mm v2 25, Uniswap v2 copy 30.
    address public constant PULSEX_V1_FACTORY = 0x1715a3E4A142d8b698131108995174F37aEBA10D;
    address public constant PULSEX_V2_FACTORY = 0x29eA7545DEf87022BAdc76323F373EA1e707C523;
    address public constant NINEINCH_V2_FACTORY = 0x5b9F077A77db37F3Be0A5b5d31BAeff4bc5C0bD7;
    address public constant NINEMM_V2_FACTORY = 0x3a0Fa7884dD93f3cd234bBE2A0958Ef04b05E13b;
    // Uniswap v2 factory as copied into PulseChain's genesis state. Pairs created on PulseChain since.
    address public constant UNI_V2_FACTORY = 0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f;

    // V3 DEXes.
    address public constant NINEMM_V3_FACTORY = 0xe50DbDC88E87a2C92984d794bcF3D1d76f619C68;
    address public constant NINEINCH_V3_FACTORY = 0xCfd33C867C9F031AadfF7939Cb8086Ee5ae88c41;
    address public constant LIBERTY_V3_FACTORY = 0x796fcbDC956b85797EFe21145Aa97599B7FB36a6; // callback libertyV3SwapCallback
    address public constant UNI_V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984; // genesis copy, uniswapV3SwapCallback
    address public constant PDEX_V3_FACTORY = 0x271Fd3BDBD6e56c16c8b32b9a72D635191c9ECcf; // callback pDexV3SwapCallback
    address public constant SWITCHX_FACTORY = 0xeF72cbCcF4A807DfA1fbecd61DdB488fF8a05fa3; // Algebra-style, poolByPair, v4SwapCallback

    // PulseX stable pool: coins(0) USDT, coins(1) USDC, coins(2) DAI.
    address public constant PULSEX_STABLE = 0xE3acFA6C40d53C3faf2aa62D0a715C737071511c;
    address public constant USDT = 0x0Cb6F5a34ad42ec934882A05265A7d5F59b51A2f;
    address public constant USDC = 0x15D38573d2feeb82e7ad5187aB8c1D52810B1f07;
    address public constant DAI = 0xefD766cCb38EaF1dfd701853BFCe31359239F305;

    // PHUX (Balancer v2 fork) vault.
    address public constant PHUX_VAULT = 0x7F51AC3df6A034273FB09BB29e383FCF655e473c;

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    // Step kinds
    uint8 public constant KIND_V2 = 0; //      path = token path, dex = 0..4
    uint8 public constant KIND_V3 = 1; //      path = [tokenIn, tokenOut], dex 0 9mm, 1 9inch, 2 Liberty, 3 Uniswap, 4 SwitchX, 5 pDex; fee
    uint8 public constant KIND_STABLE = 2; //  path = [tokenIn, tokenOut], both in the PulseX stable pool
    uint8 public constant KIND_PHUX = 3; //    path = [tokenIn, tokenOut], poolId

    // ---------------------------------------------------------------- types

    /// One step of a route. `bps` is the share of the router's CURRENT balance of
    /// path[0] that this step spends (10000 = all of it). Steps run in order, so a
    /// split is "6000 then 10000", and later steps can spend what earlier steps produced.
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
    error NoPool();
    error NotPool();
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
    /// tokenIn  : ERC-20, or NATIVE (0xEeee…) to pay in PLS (msg.value must equal amountIn).
    /// tokenOut : ERC-20, or NATIVE to receive PLS.
    /// minOut   : the least the recipient must receive in total, or the whole swap reverts.
    /// recipient: who receives the output. address(0) means msg.sender.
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

    /// @notice Same as swap, but the input is pulled through Permit2 with a signature
    /// instead of an approval to this router. The permit's owner is always msg.sender,
    /// so only the signer can use the signature.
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
        // Output sent to the router itself would be stuck (or revert for PLS), so refuse it.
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

    /// Sends everything the router holds of the output token to the recipient.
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

    /// Returns any leftovers (unspent input, dust in a middle token) to the payer.
    function _refundAll(address tokenIn, address outToken, Step[] calldata steps) internal {
        bool nativeIn = tokenIn == NATIVE;
        _refund(nativeIn ? WPLS : tokenIn, outToken, nativeIn);
        for (uint256 i = 0; i < steps.length; i++) {
            address[] calldata path = steps[i].path;
            for (uint256 k = 0; k < path.length; k++) {
                _refund(path[k], outToken, nativeIn && path[k] == WPLS);
            }
        }
    }

    function _refund(address token, address outToken, bool unwrap) internal {
        if (token == outToken) return;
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
            _stable(tIn, s.path[1], amt);
        } else if (s.kind == KIND_PHUX) {
            if (n != 2) revert BadStep();
            _phux(s.poolId, tIn, s.path[1], amt);
        } else {
            revert BadStep();
        }
    }

    // ---------------------------------------------------------------- V2 (fee-on-transfer safe)

    /// (factory, pair swap fee in 1/10000). The fee must equal the pair's K-check fee.
    function _v2Dex(uint8 dex) internal pure returns (address factory, uint256 feeBps) {
        if (dex == 0) return (PULSEX_V1_FACTORY, 29);
        if (dex == 1) return (PULSEX_V2_FACTORY, 29);
        if (dex == 2) return (NINEINCH_V2_FACTORY, 29); // NineInchPair: amountIn.mul(29); its router charges 30
        if (dex == 3) return (NINEMM_V2_FACTORY, 25);
        if (dex == 4) return (UNI_V2_FACTORY, 30);
        revert BadStep();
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
            _v2Hop(IV2Pair(pairs[i]), path[i], i + 1 < hops ? pairs[i + 1] : address(this), feeBps);
        }
    }

    function _v2Hop(IV2Pair pair, address input, address to, uint256 feeBps) internal {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        bool inIs0 = input == pair.token0();
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 got = IERC20(input).balanceOf(address(pair)) - rIn; // what actually arrived
        uint256 out = _v2Out(got, rIn, rOut, feeBps);
        (uint256 a0, uint256 a1) = inIs0 ? (uint256(0), out) : (out, uint256(0));
        pair.swap(a0, a1, to, new bytes(0));
    }

    // ---------------------------------------------------------------- V3 (9mm = Pancake-style, 9inch)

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

    /// The pool comes only from an allowlisted factory, never from calldata.
    function _v3Pool(uint8 dex, address a, address b, uint24 fee) internal view returns (address) {
        if (dex == 0) return IV3Factory(NINEMM_V3_FACTORY).getPool(a, b, fee);
        if (dex == 1) return IV3Factory(NINEINCH_V3_FACTORY).getPool(a, b, fee);
        if (dex == 2) return IV3Factory(LIBERTY_V3_FACTORY).getPool(a, b, fee);
        if (dex == 3) return IV3Factory(UNI_V3_FACTORY).getPool(a, b, fee);
        if (dex == 5) return IV3Factory(PDEX_V3_FACTORY).getPool(a, b, fee);
        if (dex == 4) {
            (address t0, address t1) = a < b ? (a, b) : (b, a);
            return IAlgebraFactory(SWITCHX_FACTORY).poolByPair(t0, t1);
        }
        revert BadStep();
    }

    function libertyV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function pDexV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function v4SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function algebraSwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function nineinchV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _v3Pay(a0, a1, data);
    }

    function _v3Pay(int256 a0, int256 a1, bytes calldata data) internal {
        // Only the pool this router just called, while it is mid-swap, can collect.
        if (msg.sender != _activePool || _activePool == address(0)) revert NotPool();
        (address tIn, uint256 maxIn) = abi.decode(data, (address, uint256));
        uint256 owed = a0 > 0 ? uint256(a0) : uint256(a1);
        if (owed > maxIn) revert BadStep(); // a pool may never take more than this step spends
        _safeTransfer(tIn, msg.sender, owed);
    }

    // ---------------------------------------------------------------- PulseX stable pool

    function _stableIndex(address t) internal pure returns (uint256) {
        if (t == USDT) return 0;
        if (t == USDC) return 1;
        if (t == DAI) return 2;
        revert BadStep();
    }

    function _stable(address tIn, address tOut, uint256 amt) internal {
        uint256 i = _stableIndex(tIn);
        uint256 j = _stableIndex(tOut);
        if (i == j) revert BadStep();
        _safeApprove(tIn, PULSEX_STABLE, amt);
        IStablePool(PULSEX_STABLE).exchange(i, j, amt, 0); // total minOut is checked at the end
        _safeApprove(tIn, PULSEX_STABLE, 0);
    }

    // ---------------------------------------------------------------- PHUX (Balancer v2 vault)

    function _phux(bytes32 poolId, address tIn, address tOut, uint256 amt) internal {
        _safeApprove(tIn, PHUX_VAULT, amt);
        IBalancerVault(PHUX_VAULT).swap(
            IBalancerVault.SingleSwap(poolId, 0, tIn, tOut, amt, new bytes(0)),
            IBalancerVault.FundManagement(address(this), false, payable(address(this)), false),
            0, // total minOut is checked at the end
            block.timestamp
        );
        _safeApprove(tIn, PHUX_VAULT, 0);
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
        // USDT-like tokens revert when changing a nonzero allowance to another nonzero value.
        if (v > 0) {
            (bool ok0, bytes memory r0) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, 0));
            ok0; r0; // already-zero may revert or return false; the real approve below is what matters
        }
        (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _sendNative(address to, uint256 v) internal {
        (bool ok,) = payable(to).call{value: v}("");
        if (!ok) revert TransferFailed();
    }
}
