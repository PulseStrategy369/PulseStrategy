// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

interface IRH20 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IRHVault {
    function mint(uint256 assetIn, uint256 minTokensOut) external returns (uint256);
    function previewMint(uint256 assetIn) external view returns (uint256);
    function mintQuotaRemaining() external view returns (uint256);
    function backingPerToken() external view returns (uint256);
}

interface IRHRouter {
    function swapExactETHForTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external payable returns (uint256[] memory);
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
}

/// @title VaultNFTCD
/// @notice HEXstr certificate set. vNFT-CD. A pack's PLS is split evenly across the
///         vaults still dripping. Each slice mints that HEXstr if the mint returns at
///         least as many tokens as the DEX, and buys the DEX otherwise. The slice size
///         does not follow a pool price. Each vault drips to its own claim day, 90 days
///         before that HTT's redemption. Claim on that day pays the rung in full and
///         keeps the card. An earlier burn pays only what has already dripped, minus 2%
///         that stays with the cards still held. This contract pays HEXstr. It does not
///         redeem HTT into HEX.
///         Compile with 0.8.29, viaIR, shanghai, optimizer on, runs 50.
///         Optimizer runs 200 makes the bytecode larger than the 24576-byte deploy limit.
contract VaultNFTCD {
    string public constant name = "VaultNFT CD";
    string public constant symbol = "vNFT-CD";
    uint256 public constant MAX_BURN = 25;
    uint256 internal constant MINT_WINDOW = 1164 days;
    uint256 private constant ACC = 1e18;
    /// streamPerSec is HEXstr wei * RATE per second. A raw per-second rate
    /// rounds a buy smaller than the seconds left in the rung to zero and
    /// credits the whole slice at once. HEXstr has 8 decimals and the far
    /// rungs run for years, so the rate is scaled.
    uint256 private constant RATE = 1e18;
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_SLIP = 1_000;

    uint256 private constant W_MYTH = 5629499534;
    uint256 private constant W_SR = 28147497671;
    uint256 private constant W_SPEC = 93824992236;
    uint256 private constant W_RAREPOOL = 22517998136852;
    uint256 private constant W_UNC = 84442493013196;
    uint256 private constant W_LEG = 14073748835;
    uint256 private constant W_ULT = 641293821940;
    uint256 private constant W_COMMON = 168884986026393;
    bytes private constant NAMED = hex"00010045006f00de014d017101a401bc022b029a0309037803e7045704bc08ae0d05115c15b3";
    bytes private constant ULTRAS = hex"006f00de014d01bc022b0309037803e7";
    bytes private constant SALT = "0x1233f3af18aae7f71c5034c2591ccdbf3d2b91a1a429ab739ee5c711364dd450";
    // Certificate art, not the OG Set. Files are cd-00.jpg through cd-63.jpg, same tier
    // spans as the PLSstr set (Mythic 2, Legendary 2, Epic 3, Special 2, Ultra 6, Rare 7, Uncommon 18, Common 24).
    bytes private constant SCENES = "cd-00,cd-01,cd-02,cd-03,cd-04,cd-05,cd-06,cd-07,cd-08,cd-09,cd-10,cd-11,cd-12,cd-13,cd-14,cd-15,cd-16,cd-17,cd-18,cd-19,cd-20,cd-21,cd-22,cd-23,cd-24,cd-25,cd-26,cd-27,cd-28,cd-29,cd-30,cd-31,cd-32,cd-33,cd-34,cd-35,cd-36,cd-37,cd-38,cd-39,cd-40,cd-41,cd-42,cd-43,cd-44,cd-45,cd-46,cd-47,cd-48,cd-49,cd-50,cd-51,cd-52,cd-53,cd-54,cd-55,cd-56,cd-57,cd-58,cd-59,cd-60,cd-61,cd-62,cd-63";

    address public constant HEX_TOKEN = 0x2b591e99afE9f32eAA6214f7B7629768c40Eeb39;
    address public constant PULSEX = 0x165C3410fC91EF562C50559f7d2289fEbed552d9;
    address public constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;

    address public constant HEXSTR_3000 = 0xd992b901474715accB07C5e933EDb8992715b4c2;
    address public constant HEXSTR_4000 = 0x26E1C36F8fcd4fFD6cBf047E91be8E5E8829f61e;
    address public constant HEXSTR_5000 = 0xa82d3b19929f412A72B5711d97b302d40B14f4F4;
    address public constant HEXSTR_6000 = 0x369206C9566F9982Ba14fd86897D512b6dBC6602;
    address public constant HEXSTR_7000 = 0x9DeE9ee99228931AE9bF579407ff3608aFe231D3;

    address public constant HEXSTR_8000 = 0x17aed837086dCBeA89F00c783C1e02Fa6B650893;
    address public constant HTT_8000 = 0xA737EA6FF4094FeDEe5a762CA34116207f34B4c6;
    address public constant HTT_3000 = 0xE9E1340A2b31d5D2a2dB28FB854a794E106b430a;
    address public constant HTT_4000 = 0x3Cf372aA6aAa46eDc4B8da86294deC0DDecED632;
    address public constant HTT_5000 = 0xE2D03779147A32064511dd2b9D37F66f3EeFAd7C;
    address public constant HTT_6000 = 0xcdBFaf528c7CeA55d0AEbdB93C218D6f23B24af3;
    address public constant HTT_7000 = 0x47810bb3ECDc6b080CeB2d39E769F21Ff14AB7E9;

    uint8 public constant COMMON = 0;
    uint8 public constant UNCOMMON = 1;
    uint8 public constant RARE = 2;
    uint8 public constant ULTRA = 3;
    uint8 public constant SPECIAL = 4;
    uint8 public constant EPIC = 5;
    uint8 public constant LEGENDARY = 6;
    uint8 public constant MYTHIC = 7;

    error Closed();
    error Locked();
    error BadPayment();
    error BadPack();
    error NotOwner();
    error NotCardOwner();
    error ZeroAddress();
    error Reentered();
    error NoYield();
    error TransferFailed();
    error NotTokenOwner();
    error TooEarly();
    error NotEOA();

    struct Card {
        uint8 tier;
        uint8 scene;
        uint16 num;
        bool firstEd;
        uint8 claimed;
        address origin;
        uint256[6] debt;
        uint8 pack;     // 1, 3, 7, or 12 cards in the pack this came from
        uint256 paid;   // PLS wei this card cost at the buy (pack price / count)
    }

    struct Commit {
        address buyer;
        uint64 blk;
        uint8 n;       // 1, 3, 7, or 12
        uint8 kind;    // 0 = pack of 1, 1 = pack of 3, 2 = pack of 7, 3 = pack of 12. Same fact as n.
        bool done;
        uint256[6] got;
        uint256 price; // PLS paid for the whole pack
    }

    address public owner;
    bool public open;
    string public imageBase = "ipfs://REPLACE_WITH_CID/";

    uint256 public singlePrice;
    uint256 public pack3;
    uint256 public pack7;
    uint256 public pack12;
    uint256 public minted;
    uint256 public reserved;
    uint256 public nextId = 1;
    uint256 public burned;
    uint256 public nextCommit = 1;
    uint256 public revealCursor = 1;
    uint64 public mintStart;
    uint256 public sceneMinted;
    uint256 private _lock;

    uint256[6] public acc;
    /// HEXstr wei * 1e18 per second. Divide by 1e18 for raw tokens per second.
    uint256[6] public streamPerSec;
    uint64[6] public streamLast;
    uint256[6] public banked;
    uint256[6] public booked;
    uint256[6] public held;
    uint256[6] public rungWeight;

    mapping(uint256 => address) public ownerOf;
    mapping(address => uint256) public balanceOf;
    mapping(uint256 => address) public getApproved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    mapping(address => uint256[]) private _own;
    mapping(uint256 => uint256) private _ownIx;
    mapping(uint256 => Card) private _card;
    mapping(uint256 => Commit) private _commits;

    event Transfer(address indexed from, address indexed to, uint256 indexed id);
    event Approval(address indexed owner, address indexed spender, uint256 indexed id);
    event ApprovalForAll(address indexed owner, address indexed operator, bool ok);
    event Pack(address indexed to, uint256 indexed commitId, uint8 kind, uint256 count);
    event PackRevealed(uint256 indexed commitId, uint256 firstId, uint256 count, bool late);
    event FirstEdition(uint8 indexed sceneId, uint256 indexed tokenId);
    event Bought(uint8 indexed rung, uint256 pls, uint256 hexstr, bool minted);
    event Claimed(address indexed to, uint256 indexed id, uint8 indexed rung, uint256 amount);
    event Redeemed(address indexed to, uint256 indexed id, uint8 rung, uint256 amount);
    event OpenSet(bool open);
    event Prices(uint256 single, uint256 p3, uint256 p7, uint256 p12);
    event Renounced(address indexed previous);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier lock() {
        if (_lock == 1) revert Reentered();
        _lock = 1;
        _;
        _lock = 0;
    }

    constructor() {
        owner = msg.sender;
    }


    function card(uint256 id) external view returns (uint8 tier, uint8 scene, uint16 num, bool firstEd, uint8 claimed, address origin, uint8 pack, uint256 paid) {
        Card storage c = _card[id];
        return (c.tier, c.scene, c.num, c.firstEd, c.claimed, c.origin, c.pack, c.paid);
    }

    function commitOf(uint256 cid) external view returns (address buyer, uint64 blk, uint8 n, uint8 kind, bool done) {
        Commit storage c = _commits[cid];
        return (c.buyer, c.blk, c.n, c.kind, c.done);
    }

    function vaultOf(uint8 i) public pure returns (address) {
        if (i == 0) return HEXSTR_3000;
        if (i == 1) return HEXSTR_4000;
        if (i == 2) return HEXSTR_5000;
        if (i == 3) return HEXSTR_6000;
        if (i == 4) return HEXSTR_7000;
        if (i == 5) return HEXSTR_8000;
        revert BadPack();
    }

    function httOf(uint8 i) public pure returns (address) {
        if (i == 0) return HTT_3000;
        if (i == 1) return HTT_4000;
        if (i == 2) return HTT_5000;
        if (i == 3) return HTT_6000;
        if (i == 4) return HTT_7000;
        if (i == 5) return HTT_8000;
        revert BadPack();
    }

    /// @notice 00:00 UTC, 90 days before that vault's redemption day.
    function unlockAt(uint8 i) public pure returns (uint64) {
        if (i > 5) revert BadPack();
        // 00:00 UTC, 91 days before HEX day 3000 + 1000*i starts (= 90 days before the vaults-page date)
        return uint64(1575331200 + (3000 + 1000 * uint256(i)) * 1 days - 91 days);
    }

    function weightOf(uint8 tier) public pure returns (uint256) {
        if (tier == COMMON) return 10;
        if (tier == UNCOMMON) return 12;
        if (tier == RARE) return 16;
        if (tier == ULTRA) return 40;
        if (tier == SPECIAL) return 120;
        if (tier == EPIC) return 400;
        if (tier == LEGENDARY) return 1200;
        if (tier == MYTHIC) return 4000;
        revert BadPack();
    }

    function cardWeight(uint256 id) public view returns (uint256) {
        return weightOf(_card[id].tier) * (_card[id].firstEd ? 11 : 10);
    }

    function rungClaimed(uint256 id, uint8 rung) public view returns (bool) {
        return (_card[id].claimed & uint8(1 << rung)) != 0;
    }

    /// @notice HEXstr already dripped to this card on this rung, after the 2% early-burn fee.
    ///         On and after the claim day the fee is zero.
    function pending(uint256 id, uint8 rung) public view returns (uint256) {
        if (ownerOf[id] == address(0) || rung > 5 || rungClaimed(id, rung)) return 0;
        uint256 w = cardWeight(id);
        if (rungWeight[rung] == w) return _free(rung);
        uint256 a = acc[rung];
        uint256 vested = _vested(rung, streamLast[rung]);
        if (vested > 0 && rungWeight[rung] > 0) a += (vested * ACC) / rungWeight[rung];
        uint256 gross = (w * a) / ACC;
        uint256 debt = _card[id].debt[rung];
        uint256 part = gross > debt ? gross - debt : 0;
        if (block.timestamp >= unlockAt(rung)) return part;
        return _net(part);
    }

    function art(uint256 id) public view returns (string memory) {
        return string.concat(_sceneName(_card[id].scene), ".jpg");
    }

    function tokenOfOwnerByIndex(address who, uint256 index) external view returns (uint256) {
        return _own[who][index];
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x80ac58cd || id == 0x5b5e139f || id == 0x01ffc9a7;
    }

    function tokenURI(uint256 id) external view returns (string memory) {
        if (ownerOf[id] == address(0)) revert NotTokenOwner();
        Card storage c = _card[id];
        string memory j = string.concat(
            '{"name":"VaultNFT CD #', _u(c.num),
            '","description":"HEXstr certificate.","external_url":"https://pulsestrategy369.com/vaultnfts/?card=',
            _u(id), '","image":"', imageBase, art(id)
        );
        j = string.concat(
            j, '","attributes":[{"trait_type":"Number","value":"', _u(c.num),
            '"},{"trait_type":"Tier","value":"', _tierName(c.tier),
            '"},{"trait_type":"Scene","value":"', _sceneName(c.scene),
            '"},{"trait_type":"Claimed","value":"', _u(c.claimed), '"}'
        );
        if (c.firstEd) j = string.concat(j, ',{"trait_type":"Edition","value":"1st Edition"}');
        j = string.concat(j, ',{"trait_type":"Pack","value":"', _u(c.pack), '-card pack"}');
        j = string.concat(j, "]}");
        return string.concat("data:application/json;base64,", _b64(bytes(j)));
    }

    /// @notice Per open rung, HEXstr from a mint and from the DEX, for an even slice of `pls`.
    function quote(uint256 pls) external view returns (uint256[6] memory mintHex, uint256[6] memory dexHex, uint256[6] memory leg) {
        (uint256 n, bool[6] memory on) = _open();
        if (n == 0 || pls == 0) return (mintHex, dexHex, leg);
        uint256 base = pls / n;
        uint256 rem = pls - (base * n);
        uint256 seen;
        for (uint8 i; i < 6; i++) {
            if (!on[i]) continue;
            seen++;
            leg[i] = base + (seen == n ? rem : 0);
            (mintHex[i],, dexHex[i]) = _legQuote(i, leg[i]);
        }
    }

    function mintSingle(uint16 slip) external payable lock returns (uint256 cid) {
        cid = _commit(1, singlePrice, slip, 0);
    }

    function mintPack(uint8 kind, uint16 slip) external payable lock returns (uint256 cid) {
        (uint256 n, uint256 price) = _pack(kind);
        cid = _commit(n, price, slip, kind + 1);
    }

    function reveal(uint256 cid) external lock {
        if (cid < revealCursor || cid >= nextCommit || _commits[cid].done) revert BadPack();
        uint256 i = revealCursor;
        while (i <= cid) {
            if (!_commits[i].done) {
                if (block.number <= uint256(_commits[i].blk) + 1) revert TooEarly();
                _reveal(i);
            }
            i++;
        }
        revealCursor = i;
    }

    function revealMany(uint256 maxN) external lock {
        if (maxN == 0) revert BadPack();
        _autoN(maxN);
    }

    /// @notice Take every finished rung on these cards. One transaction, one payout per vault.
    ///         Rungs still dripping are skipped. The cards stay. At most 25 cards.
    function claim(uint256[] calldata ids) external lock {
        uint256 len = ids.length;
        if (len == 0 || len > MAX_BURN) revert BadPack();
        uint256[6] memory pay;
        for (uint256 i; i < len; i++) {
            uint256 id = ids[i];
            if (ownerOf[id] != msg.sender) revert NotCardOwner();
            for (uint8 r; r < 6; r++) {
                if (block.timestamp < unlockAt(r) || rungClaimed(id, r)) continue;
                uint256 part = _take(id, r, true, pay[r]);
                if (part == 0) continue;
                pay[r] += part;
                emit Claimed(msg.sender, id, r, part);
            }
        }
        for (uint8 r; r < 6; r++) {
            if (pay[r] > 0) _send(vaultOf(r), msg.sender, pay[r]);
        }
        _autoReveal();
    }

    /// @notice Burn the cards. Finished rungs pay in full. Dripping rungs pay what has
    ///         already dripped, minus 2% that stays in that drip. The last card on a rung
    ///         pays no fee and takes what that rung still holds.
    function redeem(uint256[] calldata ids) external lock {
        uint256 len = ids.length;
        if (len == 0 || len > MAX_BURN) revert BadPack();
        uint256[6] memory pay;
        for (uint256 i; i < len; i++) {
            uint256 id = ids[i];
            if (ownerOf[id] != msg.sender) revert NotCardOwner();
            for (uint8 r; r < 6; r++) {
                uint256 part = _take(id, r, false, pay[r]);
                pay[r] += part;
                if (part > 0) emit Redeemed(msg.sender, id, r, part);
            }
            burned += 1;
            _destroy(id);
        }
        for (uint8 r; r < 6; r++) {
            if (pay[r] > 0) _send(vaultOf(r), msg.sender, pay[r]);
        }
        _autoReveal();
    }

    /// @notice Buy leftover PLS into the open rungs, and drop donated HEXstr into its own drip.
    ///         Never sells one vault to buy another. EOA only.
    function sweep(uint16 slip) external payable lock {
        if (msg.sender != tx.origin) revert NotEOA();
        if (slip > MAX_SLIP) revert BadPayment();
        uint256 pls = address(this).balance;
        if (pls > 0) {
            (uint256 n,) = _open();
            if (n > 0) _spend(pls, slip);
        }
        for (uint8 i; i < 6; i++) {
            uint256 bal = IRH20(vaultOf(i)).balanceOf(address(this));
            uint256 known = booked[i] + held[i] + banked[i];
            if (bal > known) _stream(i, bal - known);
            _flush(i);
        }
        _autoReveal();
    }

    function fundRung(uint8 rung, uint256 amount) external lock {
        if (amount == 0 || rung > 5) revert BadPayment();
        _pullToken(vaultOf(rung), msg.sender, amount);
        _stream(rung, amount);
        _flush(rung);
        emit Bought(rung, 0, amount, false);
    }

    function mintEnds() public view returns (uint256) {
        return mintStart == 0 ? 0 : uint256(mintStart) + MINT_WINDOW;
    }

    function setOpen(bool next) external onlyOwner {
        if (next) {
            if (singlePrice == 0 || pack3 == 0 || pack7 == 0 || pack12 == 0) revert BadPayment();
            uint256 e = mintEnds();
            if (e != 0 && block.timestamp >= e) revert Closed();
            if (mintStart == 0) mintStart = uint64(block.timestamp);
        }
        open = next;
        emit OpenSet(next);
    }

    function setPrices(uint256 single, uint256 p3, uint256 p7, uint256 p12) external onlyOwner {
        if (open) revert Locked();
        if (single == 0 || p3 == 0 || p7 == 0 || p12 == 0) revert BadPayment();
        singlePrice = single;
        pack3 = p3;
        pack7 = p7;
        pack12 = p12;
        emit Prices(single, p3, p7, p12);
    }

    function setImageBase(string calldata next) external onlyOwner {
        imageBase = next;
    }

    function renounceOwnership() external onlyOwner {
        emit Renounced(owner);
        owner = address(0);
    }

    receive() external payable {}

    function approve(address spender, uint256 id) external {
        address who = ownerOf[id];
        if (msg.sender != who && !isApprovedForAll[who][msg.sender]) revert NotCardOwner();
        getApproved[id] = spender;
        emit Approval(who, spender, id);
    }

    function setApprovalForAll(address operator, bool ok) external {
        isApprovedForAll[msg.sender][operator] = ok;
        emit ApprovalForAll(msg.sender, operator, ok);
    }

    function transferFrom(address from, address to, uint256 id) public {
        if (to == address(0)) revert ZeroAddress();
        if (!_can(msg.sender, id)) revert NotCardOwner();
        if (ownerOf[id] != from) revert NotCardOwner();
        _move(from, to, id);
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        transferFrom(from, to, id);
        _checkOnERC721Received(from, to, id, "");
    }

    function safeTransferFrom(address from, address to, uint256 id, bytes calldata data) external {
        transferFrom(from, to, id);
        _checkOnERC721Received(from, to, id, data);
    }

    function _commit(uint256 n, uint256 price, uint16 slip, uint8 kind) internal returns (uint256 cid) {
        if (!open || mintEnds() == 0 || block.timestamp >= mintEnds()) revert Closed();
        if (n == 0 || price == 0 || msg.value != price || slip > MAX_SLIP) revert BadPayment();
        reserved += n;
        _autoReveal();
        uint256[6] memory got = _spend(msg.value, slip);
        for (uint8 i; i < 6; i++) held[i] += got[i];
        cid = nextCommit++;
        Commit storage c = _commits[cid];
        c.buyer = msg.sender;
        c.blk = uint64(block.number);
        c.n = uint8(n);
        c.kind = kind;
        c.got = got;
        c.price = price;
        emit Pack(msg.sender, cid, kind, n);
    }

    function _spend(uint256 pls, uint256 slip) internal returns (uint256[6] memory got) {
        (uint256 n, bool[6] memory on) = _open();
        if (n == 0) revert Closed();
        uint256 base = pls / n;
        uint256 rem = pls - (base * n);
        uint256 seen;
        for (uint8 i; i < 6; i++) {
            if (!on[i]) continue;
            seen++;
            uint256 leg = base + (seen == n ? rem : 0);
            (uint256 mintHex,, uint256 dexHex) = _legQuote(i, leg);
            if (mintHex == 0 && dexHex == 0) continue; // C-4: dead rung skipped; its PLS waits for sweep()
            bool useMint = mintHex >= dexHex && mintHex > 0;
            got[i] = useMint ? _mintLeg(i, leg, slip) : _dexLeg(i, leg, slip, dexHex);
            emit Bought(i, leg, got[i], useMint);
        }
    }

    function _reveal(uint256 cid) internal {
        Commit storage c = _commits[cid];
        if (c.buyer == address(0) || c.done) revert BadPack();
        if (block.number <= uint256(c.blk) + 1) revert TooEarly();
        c.done = true;
        bytes32 bh = blockhash(uint256(c.blk) + 1);
        bool late = bh == bytes32(0);
        bytes32 seed = keccak256(abi.encodePacked(bh, c.buyer, cid, address(this)));
        uint256 first = nextId;
        uint256[6] memory got = c.got;
        uint256 each = c.price / c.n;
        uint256 dust = c.price - (each * c.n);
        uint8 rungMask;
        for (uint8 r; r < 6; r++) {
            _sync(r);
            if (got[r] > 0) rungMask |= uint8(1 << r);
        }
        for (uint256 i; i < c.n; i++) {
            uint256 s = uint256(keccak256(abi.encodePacked(seed, i)));
            uint256 u = s >> 208;
            uint8 tier;
            uint16 num;
            if (late) (tier, num) = (COMMON, _skipNamed(1501, ((u % W_COMMON) * 4051) / W_COMMON));
            else (tier, num) = _pull(u);
            address origin = address(uint160(s));
            uint256 cost = each + (i + 1 == c.n ? dust : 0);
            _mintCard(c.buyer, tier, _scene(origin, tier), num, origin, c.n, cost, rungMask);
        }
        for (uint8 r; r < 6; r++) {
            if (got[r] == 0) continue;
            held[r] -= got[r];
            _stream(r, got[r]);
            _flush(r);
        }
        emit PackRevealed(cid, first, c.n, late);
    }

    function _autoReveal() internal {
        _autoN(4);
    }

    function _autoN(uint256 maxN) internal {
        uint256 i = revealCursor;
        uint256 n;
        while (n < maxN && i < nextCommit) {
            if (!_commits[i].done) {
                if (block.number <= uint256(_commits[i].blk) + 1) break;
                _reveal(i);
                n++;
            }
            i++;
        }
        revealCursor = i;
    }

    function _take(uint256 id, uint8 rung, bool claimOnly, uint256 paid) internal returns (uint256 pay) {
        if (rung > 5 || rungClaimed(id, rung)) return 0;
        if (claimOnly && block.timestamp < unlockAt(rung)) revert TooEarly();
        _sync(rung);
        uint256 w = cardWeight(id);
        uint256 fee;
        bool last;
        if (rungWeight[rung] == w) {
            pay = _freeAfter(rung, paid);
            streamPerSec[rung] = 0;
            streamLast[rung] = uint64(block.timestamp);
            banked[rung] = 0;
            acc[rung] = 0;
            last = true;
        } else {
            uint256 gross = _live(id, rung);
            if (claimOnly || block.timestamp >= unlockAt(rung)) pay = gross;
            else {
                pay = _net(gross);
                fee = gross - pay;
            }
            uint256 bal = _freeAfter(rung, paid);
            if (pay > bal) {
                pay = bal;
                fee = 0;
            }
        }
        rungWeight[rung] -= w;
        _card[id].claimed = _card[id].claimed | uint8(1 << rung);
        if (last) booked[rung] = 0;
        else {
            uint256 takeAmt = pay + fee;
            booked[rung] = booked[rung] > takeAmt ? booked[rung] - takeAmt : 0;
            if (fee > 0) _stream(rung, fee);
        }
    }

    function _mintLeg(uint8 i, uint256 pls, uint256 slip) internal returns (uint256 got) {
        (uint256 mintHex, uint256 httQuoted,) = _legQuote(i, pls);
        if (mintHex == 0 || httQuoted == 0) revert NoYield();
        uint256 httMin = httQuoted * (BPS - slip) / BPS;
        if (httMin == 0) httMin = 1;
        uint256 hexMin = IRHVault(vaultOf(i)).previewMint(httMin);
        if (hexMin == 0) hexMin = 1;
        address htt = httOf(i);
        uint256 beforeH = IRH20(htt).balanceOf(address(this));
        IRHRouter(PULSEX).swapExactETHForTokens{value: pls}(httMin, _path(htt), address(this), block.timestamp);
        uint256 httGot = IRH20(htt).balanceOf(address(this)) - beforeH;
        _approve(htt, vaultOf(i), httGot);
        uint256 before = IRH20(vaultOf(i)).balanceOf(address(this));
        IRHVault(vaultOf(i)).mint(httGot, hexMin);
        got = IRH20(vaultOf(i)).balanceOf(address(this)) - before;
        if (got == 0) revert NoYield();
    }

    function _dexLeg(uint8 i, uint256 pls, uint256 slip, uint256 quoted) internal returns (uint256 got) {
        if (quoted == 0) revert NoYield();
        uint256 minOut = quoted * (BPS - slip) / BPS;
        if (minOut == 0) minOut = 1;
        address token = vaultOf(i);
        uint256 before = IRH20(token).balanceOf(address(this));
        IRHRouter(PULSEX).swapExactETHForTokens{value: pls}(minOut, _path(token), address(this), block.timestamp);
        got = IRH20(token).balanceOf(address(this)) - before;
        if (got == 0) revert NoYield();
    }

    function _legQuote(uint8 i, uint256 pls) internal view returns (uint256 mintHex, uint256 httOut, uint256 dexHex) {
        httOut = _out(pls, httOf(i));
        if (httOut > 0) {
            uint256 q = IRHVault(vaultOf(i)).previewMint(httOut);
            if (q > 0 && IRHVault(vaultOf(i)).mintQuotaRemaining() >= q) mintHex = q;
        }
        dexHex = _out(pls, vaultOf(i));
    }

    function _out(uint256 pls, address token) internal view returns (uint256 out) {
        if (pls == 0) return 0;
        try IRHRouter(PULSEX).getAmountsOut(pls, _path(token)) returns (uint256[] memory amounts) {
            if (amounts.length > 0) out = amounts[amounts.length - 1];
        } catch {}
    }

    function _path(address token) internal pure returns (address[] memory path) {
        path = new address[](3);
        path[0] = WPLS;
        path[1] = HEX_TOKEN;
        path[2] = token;
    }

    function _open() internal view returns (uint256 n, bool[6] memory on) {
        for (uint8 i; i < 6; i++) {
            if (block.timestamp < unlockAt(i)) {
                on[i] = true;
                n++;
            }
        }
    }

    function _stream(uint8 i, uint256 amount) internal {
        if (amount == 0) return;
        if (rungWeight[i] == 0) {
            banked[i] += amount;
            return;
        }
        booked[i] += amount;
        _sync(i);
        uint256 end = unlockAt(i);
        if (block.timestamp >= end) {
            acc[i] += (amount * ACC) / rungWeight[i];
            return;
        }
        uint256 timeLeft = end - block.timestamp;
        uint256 unreleased = (streamPerSec[i] * timeLeft) / RATE;
        uint256 total = unreleased + amount;
        streamPerSec[i] = (total * RATE) / timeLeft;
        uint256 streamed = (streamPerSec[i] * timeLeft) / RATE;
        uint256 dust = total - streamed;
        if (dust > 0) acc[i] += (dust * ACC) / rungWeight[i];
        streamLast[i] = uint64(block.timestamp);
    }

    function _flush(uint8 i) internal {
        if (banked[i] == 0 || rungWeight[i] == 0) return;
        uint256 b = banked[i];
        banked[i] = 0;
        _stream(i, b);
    }

    function _sync(uint8 i) internal {
        if (rungWeight[i] == 0) return;
        uint256 vested = _vested(i, streamLast[i]);
        if (vested > 0) acc[i] += (vested * ACC) / rungWeight[i];
        uint256 end = block.timestamp < unlockAt(i) ? block.timestamp : unlockAt(i);
        if (end > streamLast[i]) streamLast[i] = uint64(end);
    }

    function _vested(uint8 i, uint64 last) internal view returns (uint256) {
        if (streamPerSec[i] == 0 || rungWeight[i] == 0) return 0;
        uint256 end = block.timestamp < unlockAt(i) ? block.timestamp : unlockAt(i);
        if (end <= last) return 0;
        return (streamPerSec[i] * (end - last)) / RATE;
    }

    function _freeAfter(uint8 i, uint256 paid) internal view returns (uint256 f) {
        f = _free(i);
        f = f > paid ? f - paid : 0;
    }

    function _free(uint8 i) internal view returns (uint256) {
        uint256 b = IRH20(vaultOf(i)).balanceOf(address(this));
        return b > held[i] ? b - held[i] : 0;
    }

    function _net(uint256 v) internal pure returns (uint256) {
        return v * 9800 / BPS;
    }

    function _live(uint256 id, uint8 rung) internal view returns (uint256) {
        uint256 gross = (cardWeight(id) * acc[rung]) / ACC;
        uint256 debt = _card[id].debt[rung];
        return gross > debt ? gross - debt : 0;
    }

    function _mintCard(address to, uint8 tier, uint8 scene, uint16 num, address origin, uint8 pack, uint256 paid, uint8 rungMask) internal returns (uint256 id) {
        id = nextId++;
        uint256 bit = uint256(1) << scene;
        bool first = (sceneMinted & bit) == 0;
        if (first) sceneMinted |= bit;
        uint8 claimed;
        uint256 w = weightOf(tier) * (first ? 11 : 10);
        uint256[6] memory debt;
        for (uint8 i; i < 6; i++) {
            // A pack can only be bought while the rung is open. If the reveal
            // lands after the claim day, the card still joins the rungs that
            // pack paid for, so that HEXstr is not left with nobody to claim it.
            bool bought = (rungMask & uint8(1 << i)) != 0;
            if (block.timestamp >= unlockAt(i) && !bought) {
                claimed |= uint8(1 << i);
            } else {
                debt[i] = (w * acc[i]) / ACC;
                rungWeight[i] += w;
            }
        }
        _card[id] = Card(tier, scene, num, first, claimed, origin, debt, pack, paid);
        minted += 1;
        _add(to, id);
        emit Transfer(address(0), to, id);
        if (first) emit FirstEdition(scene, id);
    }

    function _destroy(uint256 id) internal {
        address who = ownerOf[id];
        getApproved[id] = address(0);
        _remove(who, id);
        ownerOf[id] = address(0);
        delete _card[id];
        emit Transfer(who, address(0), id);
    }

    function _pull(uint256 u) internal pure returns (uint8 tier, uint16 num) {
        uint256 x = u;
        if (x < W_MYTH) return (MYTHIC, 369);
        x -= W_MYTH;
        if (x < W_MYTH) return (MYTHIC, 5555);
        x -= W_MYTH;
        if (x < W_LEG) return (LEGENDARY, 69);
        x -= W_LEG;
        if (x < W_LEG) return (LEGENDARY, 1);
        x -= W_LEG;
        if (x < W_SR) return (EPIC, 420);
        x -= W_SR;
        if (x < W_SR) return (EPIC, 666);
        x -= W_SR;
        if (x < W_SR) return (SPECIAL, 1212);
        x -= W_SR;
        if (x < W_SPEC) return (SPECIAL, 1111);
        x -= W_SPEC;
        if (x < W_SPEC) return (SPECIAL, 2222);
        x -= W_SPEC;
        if (x < W_SPEC) return (SPECIAL, 3333);
        x -= W_SPEC;
        if (x < W_SPEC) return (SPECIAL, 4444);
        x -= W_SPEC;
        if (x < 8 * W_ULT) {
            uint256 i = x / W_ULT;
            uint256 o = i * 2;
            uint16 h = (uint16(uint8(ULTRAS[o])) << 8) | uint16(uint8(ULTRAS[o + 1]));
            return (ULTRA, h);
        }
        x -= 8 * W_ULT;
        if (x < W_RAREPOOL) return (RARE, _skipNamed(2, (x * 98) / W_RAREPOOL));
        x -= W_RAREPOOL;
        if (x < W_UNC) return (UNCOMMON, _skipNamed(101, (x * 1387) / W_UNC));
        x -= W_UNC;
        return (COMMON, _skipNamed(1501, (x * 4051) / W_COMMON));
    }

    function _skipNamed(uint16 start, uint256 idx) internal pure returns (uint16) {
        uint256 n = uint256(start) + idx;
        uint256 len = NAMED.length;
        for (uint256 i; i < len; i += 2) {
            uint16 r = (uint16(uint8(NAMED[i])) << 8) | uint16(uint8(NAMED[i + 1]));
            if (r >= start && n >= r) n += 1;
        }
        return uint16(n);
    }

    function _span(uint8 tier) internal pure returns (uint8 start, uint8 len) {
        if (tier == MYTHIC) return (0, 2);
        if (tier == LEGENDARY) return (2, 2);
        if (tier == EPIC) return (4, 3);
        if (tier == SPECIAL) return (7, 2);
        if (tier == ULTRA) return (9, 6);
        if (tier == RARE) return (15, 7);
        if (tier == UNCOMMON) return (22, 18);
        return (40, 24);
    }

    /// One picture roll for every pack size. `who` is the card's random origin, not the buyer.
    function _seed(bytes memory pre, address who) internal pure returns (uint32) {
        return _fnvMem(2166136261, abi.encodePacked(pre, _addr(who), "|card|", SALT));
    }

    function _scene(address who, uint8 tier) internal pure returns (uint8) {
        (uint8 start, uint8 len) = _span(tier);
        (, uint32 o) = _step(_seed("mon|", who));
        return start + uint8((uint256(o) * len) >> 32);
    }

    function _fnvMem(uint32 h, bytes memory s) internal pure returns (uint32) {
        unchecked {
            for (uint256 i; i < s.length; i++) {
                h ^= uint8(s[i]);
                h = uint32(uint256(h) * 16777619);
            }
        }
        return h;
    }

    function _step(uint32 state) internal pure returns (uint32 h, uint32 out) {
        unchecked {
            h = state + 0x6D2B79F5;
            uint32 t = uint32(int32(h ^ (h >> 15)) * int32(h | 1));
            uint32 q = uint32(int32(t ^ (t >> 7)) * int32(t | 61));
            t = t ^ (t + q);
            out = t ^ (t >> 14);
        }
    }

    function _pick(bytes memory list, uint256 idx) internal pure returns (string memory) {
        uint256 start;
        uint256 n;
        for (uint256 i; i <= list.length; i++) {
            if (i == list.length || list[i] == ",") {
                if (n == idx) {
                    bytes memory out = new bytes(i - start);
                    for (uint256 j; j < out.length; j++) out[j] = list[start + j];
                    return string(out);
                }
                n++;
                start = i + 1;
            }
        }
        return "";
    }

    function _sceneName(uint256 idx) internal pure returns (string memory) {
        return _pick(SCENES, idx);
    }

    function _addr(address a) internal pure returns (bytes memory s) {
        s = new bytes(42);
        s[0] = "0";
        s[1] = "x";
        uint160 v = uint160(a);
        for (uint256 i; i < 20; i++) {
            uint8 b = uint8(v >> uint160(8 * (19 - i)));
            s[2 + i * 2] = _hex(b >> 4);
            s[3 + i * 2] = _hex(b & 15);
        }
    }

    function _hex(uint8 v) internal pure returns (bytes1) {
        return bytes1(v < 10 ? 48 + v : 87 + v);
    }

    function _pack(uint8 kind) internal view returns (uint256 n, uint256 price) {
        if (kind == 0) return (3, pack3);
        if (kind == 1) return (7, pack7);
        if (kind == 2) return (12, pack12);
        revert BadPack();
    }

    function _move(address from, address to, uint256 id) internal {
        getApproved[id] = address(0);
        _remove(from, id);
        _add(to, id);
        emit Transfer(from, to, id);
    }

    function _add(address to, uint256 id) internal {
        _ownIx[id] = _own[to].length;
        _own[to].push(id);
        ownerOf[id] = to;
        balanceOf[to] += 1;
    }

    function _remove(address from, uint256 id) internal {
        uint256[] storage arr = _own[from];
        uint256 i = _ownIx[id];
        uint256 last = arr[arr.length - 1];
        arr[i] = last;
        _ownIx[last] = i;
        arr.pop();
        balanceOf[from] -= 1;
    }

    function _can(address who, uint256 id) internal view returns (bool) {
        address o = ownerOf[id];
        return who == o || getApproved[id] == who || isApprovedForAll[o][who];
    }

    function _approve(address token, address spender, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IRH20.approve.selector, spender, amt));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _send(address token, address to, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IRH20.transfer.selector, to, amt));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _pullToken(address token, address from, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(IRH20.transferFrom.selector, from, address(this), amt)
        );
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _checkOnERC721Received(address from, address to, uint256 id, bytes memory data) internal {
        if (to.code.length == 0) return;
        (bool ok, bytes memory ret) = to.call(abi.encodeWithSelector(0x150b7a02, msg.sender, from, id, data));
        if (!ok || ret.length < 32 || abi.decode(ret, (bytes4)) != bytes4(0x150b7a02)) revert TransferFailed();
    }

    function _b64(bytes memory data) internal pure returns (string memory) {
        bytes memory T = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        uint256 len = data.length;
        bytes memory out = new bytes(4 * ((len + 2) / 3));
        uint256 j;
        for (uint256 i; i < len; i += 3) {
            uint256 a = uint8(data[i]);
            uint256 b = i + 1 < len ? uint8(data[i + 1]) : 0;
            uint256 c = i + 2 < len ? uint8(data[i + 2]) : 0;
            uint256 x = (a << 16) | (b << 8) | c;
            out[j++] = T[(x >> 18) & 63];
            out[j++] = T[(x >> 12) & 63];
            out[j++] = i + 1 < len ? T[(x >> 6) & 63] : bytes1("=");
            out[j++] = i + 2 < len ? T[x & 63] : bytes1("=");
        }
        return string(out);
    }

    function _tierName(uint8 tier) internal pure returns (string memory) {
        if (tier == COMMON) return "Common";
        if (tier == UNCOMMON) return "Uncommon";
        if (tier == RARE) return "Rare";
        if (tier == ULTRA) return "Ultra Rare";
        if (tier == SPECIAL) return "Special Rare";
        if (tier == EPIC) return "Epic";
        if (tier == LEGENDARY) return "Legendary";
        return "Mythic";
    }

    function _u(uint256 n) internal pure returns (string memory) {
        if (n == 0) return "0";
        uint256 m = n;
        uint256 d;
        while (m != 0) {
            d++;
            m /= 10;
        }
        bytes memory b = new bytes(d);
        while (n != 0) {
            d--;
            b[d] = bytes1(uint8(48 + (n % 10)));
            n /= 10;
        }
        return string(b);
    }
}
