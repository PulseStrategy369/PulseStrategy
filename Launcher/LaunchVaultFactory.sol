// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/**
 * PULSECHAIN COMPILE (Remix):
 *   Compiler 0.8.29  ·  Optimizer on  ·  EVM Version = shanghai
 *   Do NOT leave EVM Version on default/cancun/prague.
 *   PulseChain does not have the MCOPY opcode; a cancun build
 *   will deploy the factory, then revert every createVault with
 *   "invalid opcode: MCOPY" and burn the gas.
 *
 *   Compile LaunchVault.sol in the same run (this file imports it).
 *   Deploy only LaunchVaultFactory. Paste the address into FACTORY_ADDR.
 */

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "./LaunchVault.sol";

/**
 * @title LaunchVaultFactory
 * @notice Permissionless factory for LaunchVault tokens on PulseChain.
 *         Anyone can deploy a vault backed by one of the six allowlisted
 *         assets. The factory has no owner, no pause, no fee switch.
 *
 *         Creating a vault:
 *           1. costs a fixed 10,000 PLS, paid to PROTOCOL_FEE
 *           2. requires a bootstrap mint of at least 10 whole tokens of
 *              the chosen backing asset, in the same transaction
 *
 *         The PLS fee cannot be changed, waived, or redirected.
 *         The seed mint puts vault tokens in the creator's wallet and
 *         makes empty-vault spam expensive. The rest of the genesis
 *         epoch is uncapped (same as PulseStrategy); the 5%/10% cap
 *         starts at the next 7-day epoch rollover.
 *
 *         Names and symbols are unique (ASCII case-insensitive) across
 *         all vaults this factory has created.
 *
 *         The on-chain vault list IS the index. Frontends enumerate
 *         vaultsRange / vaultAt / vaultCount, or listen to VaultCreated.
 *         A hosted leaderboard.json is only a cache — the chain is the source.
 *         Always require isLaunchVault[vault] == true before treating a
 *         contract as a canonical launch vault.
 */
contract LaunchVaultFactory is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error ZeroAddress();
    error AssetNotAllowed();
    error BadQuota();
    error BadName();
    error NameTaken();
    error SymbolTaken();
    error WrongLaunchFee();
    error FeeTransferFailed();
    error SeedTooSmall();

    event VaultCreated(
        address indexed vault,
        address indexed creator,
        address indexed asset,
        string name,
        string symbol,
        uint256 initialQuotaBps,
        uint256 seedAssetIn,
        uint256 tokensOut,
        uint256 index
    );
    event LaunchFeePaid(address indexed payer, uint256 amount);

    address public constant PROTOCOL_FEE = 0x3E5a5764EBd24d8142638366d4c5674D86c2EC64;

    /// @notice Native PLS required to create a vault. Immutable. 10,000 PLS.
    uint256 public constant LAUNCH_FEE = 10_000 ether;

    /// @notice Minimum whole tokens of the backing asset for the bootstrap mint.
    uint256 public constant MIN_SEED_TOKENS = 10;

    // PulseChain allowlist — the only assets a launched vault may hold.
    address public constant PLSX   = 0x95B303987A60C71504D99Aa1b13B4DA07b0790ab;
    address public constant PLSstr = 0x71ff5C9C9938E39E819246ef939FFb5Fd228922d;
    address public constant PRVX   = 0xF6f8Db0aBa00007681F8fAF16A0FDa1c9B030b11;
    address public constant WPLS   = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address public constant INC    = 0x2fa878Ab3F87CC1C9737Fc071108F904c0B0C95d;
    address public constant PDAI   = 0x6B175474E89094C44Da98b954EedeAC495271d0F;

    mapping(address => bool) public allowedAsset;
    mapping(address => bool) public isLaunchVault;
    mapping(bytes32 => bool) public nameTaken;
    mapping(bytes32 => bool) public symbolTaken;

    address[] public vaults;

    struct VaultInfo {
        address vault;
        address creator;
        address asset;
        string  name;
        string  symbol;
        uint256 initialQuotaBps;
        uint256 createdAt;
        uint256 seedAssetIn;
        uint256 tokensOut;
    }

    mapping(address => VaultInfo) public infoOf;

    constructor() {
        allowedAsset[PLSX]   = true;
        allowedAsset[PLSstr] = true;
        allowedAsset[PRVX]   = true;
        allowedAsset[WPLS]   = true;
        allowedAsset[INC]    = true;
        allowedAsset[PDAI]   = true;
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }

    function allVaults() external view returns (address[] memory) {
        return vaults;
    }

    function vaultAt(uint256 i) external view returns (address) {
        return vaults[i];
    }

    /// @notice Paginated index. Prefer this over allVaults() as the list grows.
    function vaultsRange(uint256 start, uint256 count) external view returns (address[] memory out) {
        uint256 n = vaults.length;
        if (start >= n || count == 0) return new address[](0);
        uint256 end = start + count;
        if (end > n) end = n;
        out = new address[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = vaults[i];
        }
    }

    function allowedAssets() external pure returns (address[6] memory) {
        return [PLSX, PLSstr, PRVX, WPLS, INC, PDAI];
    }

    function minSeedAmount(address asset_) public view returns (uint256) {
        uint8 dec = IERC20Metadata(asset_).decimals();
        return MIN_SEED_TOKENS * (10 ** uint256(dec));
    }

    function isNameTaken(string calldata name_) external view returns (bool) {
        return nameTaken[_normKey(name_)];
    }

    function isSymbolTaken(string calldata symbol_) external view returns (bool) {
        return symbolTaken[_normKey(symbol_)];
    }

    /**
     * @param name_            ERC-20 name, 1–32 chars, unique (ASCII case-insensitive)
     * @param symbol_          ERC-20 ticker, 1–12 chars, unique (ASCII case-insensitive)
     * @param asset_           one of the six allowlisted backing tokens
     * @param initialQuotaBps_ 500 (5%) or 1000 (10%) mintable supply per epoch after genesis
     * @param seedAssetIn_     backing tokens to mint with. Min 10 whole tokens.
     * @param minTokensOut_    slippage floor on the bootstrap mint
     * @dev Requires msg.value == LAUNCH_FEE (10,000 PLS). Extra or short reverts.
     *      Creator must have approved this factory for seedAssetIn_ of asset_.
     *      The PLS is forwarded to PROTOCOL_FEE in the same transaction.
     *      Seed mint is issued to the creator (Minted.minter = creator).
     */
    function createVault(
        string calldata name_,
        string calldata symbol_,
        address asset_,
        uint256 initialQuotaBps_,
        uint256 seedAssetIn_,
        uint256 minTokensOut_
    ) external payable nonReentrant returns (address vault, uint256 tokensOut) {
        if (msg.value != LAUNCH_FEE) revert WrongLaunchFee();
        if (asset_ == address(0)) revert ZeroAddress();
        if (!allowedAsset[asset_]) revert AssetNotAllowed();
        if (initialQuotaBps_ != 500 && initialQuotaBps_ != 1_000) revert BadQuota();
        if (bytes(name_).length == 0 || bytes(name_).length > 32) revert BadName();
        if (bytes(symbol_).length == 0 || bytes(symbol_).length > 12) revert BadName();
        if (seedAssetIn_ < minSeedAmount(asset_)) revert SeedTooSmall();

        bytes32 nameKey = _normKey(name_);
        bytes32 symbolKey = _normKey(symbol_);
        if (nameTaken[nameKey]) revert NameTaken();
        if (symbolTaken[symbolKey]) revert SymbolTaken();
        nameTaken[nameKey] = true;
        symbolTaken[symbolKey] = true;

        LaunchVault deployed = new LaunchVault(
            name_,
            symbol_,
            asset_,
            msg.sender,
            PROTOCOL_FEE,
            address(this),
            initialQuotaBps_
        );
        vault = address(deployed);

        IERC20 tok = IERC20(asset_);
        tok.safeTransferFrom(msg.sender, address(this), seedAssetIn_);
        tok.safeIncreaseAllowance(vault, seedAssetIn_);
        tokensOut = deployed.mintTo(seedAssetIn_, minTokensOut_, msg.sender);
        uint256 leftover = tok.balanceOf(address(this));
        if (leftover > 0) tok.safeTransfer(msg.sender, leftover);

        isLaunchVault[vault] = true;
        infoOf[vault] = VaultInfo({
            vault: vault,
            creator: msg.sender,
            asset: asset_,
            name: name_,
            symbol: symbol_,
            initialQuotaBps: initialQuotaBps_,
            createdAt: block.timestamp,
            seedAssetIn: seedAssetIn_,
            tokensOut: tokensOut
        });
        vaults.push(vault);

        (bool ok, ) = PROTOCOL_FEE.call{value: msg.value}("");
        if (!ok) revert FeeTransferFailed();
        emit LaunchFeePaid(msg.sender, msg.value);

        emit VaultCreated(
            vault,
            msg.sender,
            asset_,
            name_,
            symbol_,
            initialQuotaBps_,
            seedAssetIn_,
            tokensOut,
            vaults.length - 1
        );
    }

    /// @dev ASCII A-Z folded to a-z so "PLSstr" and "plsstr" collide. Non-ASCII left as-is.
    function _normKey(string memory s) internal pure returns (bytes32) {
        bytes memory b = bytes(s);
        for (uint256 i = 0; i < b.length; i++) {
            uint8 c = uint8(b[i]);
            if (c >= 65 && c <= 90) b[i] = bytes1(c + 32);
        }
        return keccak256(b);
    }
}
