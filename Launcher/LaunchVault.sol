// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/**
 * PULSECHAIN COMPILE (Remix):
 *   Compiler 0.8.29  ·  Optimizer on  ·  EVM Version = shanghai
 *   Do NOT leave EVM Version on default/cancun/prague.
 *   PulseChain does not have the MCOPY opcode; a cancun build
 *   will deploy the factory, then revert every createVault with
 *   "invalid opcode: MCOPY" and burn the gas.
 */

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title LaunchVault
 * @notice Immutable, ownerless vault token deployed by LaunchVaultFactory.
 *         Same ratchet as PulseStrategy StrategyVault, with two changes:
 *
 *           mint premium 4.5%
 *             3.5% stays in the vault (raises the floor)
 *             0.5% protocol fee
 *             0.5% token creator fee
 *
 *           redeem fee 0.5% stays in the vault (waived on 100% redeem)
 *
 *         GENESIS EPOCH is uncapped (same as PulseStrategy / HEXstr).
 *         The factory seed mint does not consume a cap. Anyone may mint
 *         unlimited until the 7-day epoch rolls. From the second week
 *         onward, minting is capped at 5% or 10% of supply (creator's
 *         choice), holds that rate for 13 weeks of age, then linearly
 *         decays to 1% over the next 39 weeks, and stays at 1% forever.
 *
 *         Deployable only by LaunchVaultFactory (`msg.sender == factory`).
 *         Frontends must still index via factory.isLaunchVault — a vault
 *         that did not come from the canonical factory is not listed.
 *
 *         No owner, no admin, no upgrade, no pause, no transfer tax.
 *         Backing-per-token in the asset cannot fall from any operation.
 */
contract LaunchVault is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error ZeroAmount();
    error ZeroAddress();
    error ZeroTokensOut();
    error SlippageExceeded();
    error InsufficientBalance();
    error BadQuota();
    error NotFactory();
    error MintQuotaExceeded(uint256 remainingQuota);

    event Minted(address indexed minter, uint256 assetIn, uint256 tokensOut, uint256 newBackingPerToken);
    event Redeemed(address indexed redeemer, uint256 tokensBurned, uint256 assetOut, uint256 assetFeeRetained, uint256 newBackingPerToken);
    event EpochRolled(uint256 indexed epoch, uint256 quotaBps, uint256 quota);
    event ProtocolFeePaid(address indexed recipient, uint256 amount);
    event CreatorFeePaid(address indexed recipient, uint256 amount);

    IERC20 public immutable asset;
    address public immutable creator;
    address public immutable protocolFee;
    address public immutable factory;
    uint256 public immutable initialQuotaBps;
    uint256 public immutable genesisEpoch;
    uint8   private immutable _dec;

    uint256 public constant MINT_PREMIUM_BPS  = 450;  // 4.5% over backing
    uint256 public constant PROTOCOL_FEE_BPS  = 50;   // 0.5 of the 4.5 points
    uint256 public constant CREATOR_FEE_BPS   = 50;   // 0.5 of the 4.5 points
    uint256 public constant REDEEM_FEE_BPS    = 50;   // 0.5% of redemption, retained
    uint256 public constant EPOCH_LENGTH      = 7 days;
    uint256 public constant FULL_RATE_EPOCHS  = 13;   // ~13 weeks at 5% or 10%
    uint256 public constant DECAY_EPOCHS      = 39;   // then 39 weeks down to 1%
    uint256 public constant FLOOR_QUOTA_BPS   = 100;  // 1% thereafter
    uint256 private constant BPS              = 10_000;
    uint256 private constant WAD              = 1e18;

    uint256 public totalProtocolFees;
    uint256 public totalCreatorFees;

    uint256 public lastEpoch;
    uint256 public epochQuota;
    uint256 public mintedThisEpoch;

    constructor(
        string memory name_,
        string memory symbol_,
        address asset_,
        address creator_,
        address protocolFee_,
        address factory_,
        uint256 initialQuotaBps_
    ) ERC20(name_, symbol_) {
        if (asset_ == address(0) || creator_ == address(0) || protocolFee_ == address(0) || factory_ == address(0)) {
            revert ZeroAddress();
        }
        if (msg.sender != factory_) revert NotFactory();
        if (initialQuotaBps_ != 500 && initialQuotaBps_ != 1_000) revert BadQuota();
        asset           = IERC20(asset_);
        creator         = creator_;
        protocolFee     = protocolFee_;
        factory         = factory_;
        initialQuotaBps = initialQuotaBps_;
        genesisEpoch    = block.timestamp / EPOCH_LENGTH;
        lastEpoch       = genesisEpoch;
        _dec            = IERC20Metadata(asset_).decimals();
        // Genesis epoch stays uncapped until it rolls, matching PulseStrategy.
        epochQuota      = type(uint256).max;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function vaultBalance() public view returns (uint256) {
        return asset.balanceOf(address(this));
    }

    /// @notice Asset backing per token, WAD-scaled (1e18 = 1.0 asset per token).
    function backingPerToken() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return WAD;
        return (vaultBalance() * WAD) / supply;
    }

    function currentEpoch() public view returns (uint256) {
        return block.timestamp / EPOCH_LENGTH;
    }

    /// @notice True while still in the deploy epoch — minting is uncapped.
    function genesisUncapped() public view returns (bool) {
        return currentEpoch() == genesisEpoch;
    }

    /// @notice Mint-quota bps that applies in `epoch` once genesis has rolled (500/1000 → 100 over time).
    function quotaBpsAt(uint256 epoch) public view returns (uint256) {
        uint256 age = epoch >= genesisEpoch ? epoch - genesisEpoch : 0;
        // age 0 is the uncapped genesis epoch; bps here is what week 2+ uses
        // age 0..12 = 13 weeks at the chosen 5% or 10% after genesis rolls
        if (age < FULL_RATE_EPOCHS) return initialQuotaBps;
        uint256 decayAge = age - FULL_RATE_EPOCHS + 1; // first decay week already steps down
        if (decayAge >= DECAY_EPOCHS) return FLOOR_QUOTA_BPS;
        uint256 drop = initialQuotaBps - FLOOR_QUOTA_BPS;
        return initialQuotaBps - (drop * decayAge) / DECAY_EPOCHS;
    }

    function currentQuotaBps() public view returns (uint256) {
        return quotaBpsAt(currentEpoch());
    }

    /// @notice Vault-token units still mintable right now. Genesis epoch is unlimited.
    function mintQuotaRemaining() public view returns (uint256) {
        if (currentEpoch() == genesisEpoch) return type(uint256).max;
        uint256 supply = totalSupply();
        if (currentEpoch() != lastEpoch) {
            return supply == 0 ? type(uint256).max : (supply * quotaBpsAt(currentEpoch())) / BPS;
        }
        return mintedThisEpoch >= epochQuota ? 0 : epochQuota - mintedThisEpoch;
    }

    function timeToNextEpoch() external view returns (uint256) {
        return (currentEpoch() + 1) * EPOCH_LENGTH - block.timestamp;
    }

    /// @notice Tokens received for `assetIn` at current state. Returns 0 if the mint would revert (quota or zero out).
    function previewMint(uint256 assetIn) public view returns (uint256 tokensOut) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            tokensOut = (assetIn * BPS) / (BPS + MINT_PREMIUM_BPS);
        } else {
            uint256 bal = vaultBalance();
            if (bal == 0) return 0;
            tokensOut = (assetIn * supply * BPS) / (bal * (BPS + MINT_PREMIUM_BPS));
        }
        if (tokensOut == 0) return 0;
        if (tokensOut > mintQuotaRemaining()) return 0;
    }

    function previewRedeem(uint256 tokenAmount) public view returns (uint256 assetOut, uint256 assetFee) {
        uint256 supply = totalSupply();
        if (supply == 0) return (0, 0);
        uint256 gross = (vaultBalance() * tokenAmount) / supply;
        assetFee = tokenAmount == supply ? 0 : (gross * REDEEM_FEE_BPS) / BPS;
        assetOut = gross - assetFee;
    }

    /// @notice Deposit asset, receive vault tokens at backing + 4.5%. Tokens go to `msg.sender`.
    function mint(uint256 assetIn, uint256 minTokensOut) external nonReentrant returns (uint256 tokensOut) {
        tokensOut = _mintTo(msg.sender, assetIn, minTokensOut);
    }

    /// @notice Same as mint, but vault tokens are issued to `to`. Asset is pulled from `msg.sender`.
    function mintTo(uint256 assetIn, uint256 minTokensOut, address to) external nonReentrant returns (uint256 tokensOut) {
        if (to == address(0)) revert ZeroAddress();
        tokensOut = _mintTo(to, assetIn, minTokensOut);
    }

    function _mintTo(address to, uint256 assetIn, uint256 minTokensOut) private returns (uint256 tokensOut) {
        if (assetIn == 0) revert ZeroAmount();

        _rollEpochIfNeeded();

        uint256 vaultBefore = vaultBalance();
        uint256 supply = totalSupply();

        asset.safeTransferFrom(msg.sender, address(this), assetIn);
        uint256 received = vaultBalance() - vaultBefore;
        if (received == 0) revert ZeroAmount();

        if (supply == 0) {
            tokensOut = (received * BPS) / (BPS + MINT_PREMIUM_BPS);
        } else {
            tokensOut = (received * supply * BPS) / (vaultBefore * (BPS + MINT_PREMIUM_BPS));
        }

        if (tokensOut == 0) revert ZeroTokensOut();
        if (tokensOut < minTokensOut) revert SlippageExceeded();

        // Same check as PulseStrategy. Genesis epochQuota is uint256.max, so this
        // never fires until the epoch rolls and the 5%/10% cap is installed.
        uint256 newMinted = mintedThisEpoch + tokensOut;
        if (newMinted > epochQuota) {
            revert MintQuotaExceeded(epochQuota > mintedThisEpoch ? epochQuota - mintedThisEpoch : 0);
        }
        mintedThisEpoch = newMinted;

        _mint(to, tokensOut);

        // 0.5% protocol + 0.5% creator, taken from the premium the minter
        // already paid. Vault keeps a net 3.5%, so every mint is accretive.
        uint256 denom = BPS + MINT_PREMIUM_BPS;
        uint256 proCut = (received * PROTOCOL_FEE_BPS) / denom;
        uint256 creCut = (received * CREATOR_FEE_BPS) / denom;

        if (proCut > 0) {
            totalProtocolFees += proCut;
            asset.safeTransfer(protocolFee, proCut);
            emit ProtocolFeePaid(protocolFee, proCut);
        }
        if (creCut > 0) {
            totalCreatorFees += creCut;
            asset.safeTransfer(creator, creCut);
            emit CreatorFeePaid(creator, creCut);
        }

        emit Minted(to, received, tokensOut, backingPerToken());
    }

    function redeem(uint256 tokenAmount, uint256 minAssetOut) external nonReentrant returns (uint256 assetOut) {
        if (tokenAmount == 0) revert ZeroAmount();
        if (balanceOf(msg.sender) < tokenAmount) revert InsufficientBalance();

        uint256 supply = totalSupply();
        uint256 gross = (vaultBalance() * tokenAmount) / supply;
        uint256 fee = tokenAmount == supply ? 0 : (gross * REDEEM_FEE_BPS) / BPS;
        assetOut = gross - fee;

        if (assetOut < minAssetOut) revert SlippageExceeded();

        _burn(msg.sender, tokenAmount);
        asset.safeTransfer(msg.sender, assetOut);

        emit Redeemed(msg.sender, tokenAmount, assetOut, fee, backingPerToken());
    }

    function _rollEpochIfNeeded() private {
        uint256 epoch = currentEpoch();
        if (epoch == lastEpoch) return;

        lastEpoch = epoch;
        mintedThisEpoch = 0;

        uint256 supply = totalSupply();
        uint256 bps = quotaBpsAt(epoch);
        epochQuota = supply == 0 ? type(uint256).max : (supply * bps) / BPS;

        emit EpochRolled(epoch, bps, epochQuota);
    }
}
