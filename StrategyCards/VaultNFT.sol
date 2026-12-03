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
    function totalSupply() external view returns (uint256);
    function vaultBalance() external view returns (uint256);
    function previewMint(uint256 assetIn) external view returns (uint256);
    function mintQuotaRemaining() external view returns (uint256);
}

interface IRHVouch {
    function deposit() external payable;
    function getRate() external view returns (uint256);
    function minDeposit() external view returns (uint256);
}

interface IRHWPLS {
    function withdraw(uint256) external;
}

interface IRHRouter {
    function swapExactETHForTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external payable returns (uint256[] memory);
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
}

contract VaultNFT {
    string public constant name = "VaultNFT";
    string public constant symbol = "vNFT-OG";
    uint256 public constant DRIP = 30 days;
    uint256 public constant MAX_BURN = 25;
    uint256 internal constant MINT_WINDOW = 1164 days; // 3 years + 69 days
    uint256 private constant ACC = 1e18;
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_SLIP = 1_000;
    uint256 private constant PREMIUM = 450;
    uint256 private constant W_MYTH = 5629499534;           // 1/50,000
    uint256 private constant W_SR = 28147497671;            // 1/10,000
    uint256 private constant W_SPEC = 93824992236;          // 1/3,000 (quad Specials)
    uint256 private constant W_RAREPOOL = 22517998136852;   // 8% (Rare #2–#100)
    uint256 private constant W_UNC = 84442493013196;        // 30%
    uint256 private constant W_LEG = 14073748835;           // 1/20,000
    uint256 private constant W_ULT = 641293821940;          // eight cards, tier about 1 in 55
    uint256 private constant W_COMMON = 168884986026393;    // 60%
    // Sorted named numbers excluded from pool ranges (uint16 BE).
    // 1,69,111,222,333,369,420,444,555,666,777,888,999,1111,1212,2222,3333,4444,5555
    bytes private constant NAMED = hex"00010045006f00de014d017101a401bc022b029a0309037803e7045704bc08ae0d05115c15b3";
    // Ultra Rare numbers in band order: 111,222,333,444,555,777,888,999
    bytes private constant ULTRAS = hex"006f00de014d01bc022b0309037803e7";
    bytes private constant SALT = "0x1233f3af18aae7f71c5034c2591ccdbf3d2b91a1a429ab739ee5c711364dd450";
    // SCENE TABLE (v167, 64 slugs). The Order removed. Folder names on IPFS. Change with _span().
    // Mythic 2, Legendary 2, Epic 3, Special 2, Ultra 6, Rare 7, Uncommon 18, Common 24.
    bytes private constant SCENES = "hexpost,mainnet,helloeverybody,tablets,sacrifice,humbleheart,diamond,jail,letters,rednotice,outofsight,detained,courthouse,debate,freerh,hexico,tabletship,thevan,throne,keyshow,lamboduffel,jetcall,jetcabin,limejeep,hexevent,hexthumb,hexpoint,waterfall,watchvault,luxuryjet,ranch,tophatmic,shophaul,eurostreet,redbox,camobag,peacock,snakejewels,sequin,coffee,leatherneon,hotelwalk,watchpoint,jacketsling,navytrack,trenchwalk,bagwatches,orangeset,tealset,pinkshort,streetcap,whitecollar,pulsefit,goldhold,marblefit,checkshorts,darkmono,buckethat,redleather,orangesilk,checktrack,starshirt,wriststack,eyerub";

    address public constant PLSSTR = 0x71ff5C9C9938E39E819246ef939FFb5Fd228922d;
    address public constant VPLS = 0x79BB3A0Ee435f957ce4f54eE8c3CFADc7278da0C;
    address public constant VOUCH = 0x2D7Dcc5A1d90d08D484E38a4C99B8394daaF4B9e;
    address public constant PULSEX = 0x165C3410fC91EF562C50559f7d2289fEbed552d9;
    address public constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;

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
    error NoVpls();
    error NoYield();
    error TransferFailed();
    error NotTokenOwner();
    error TooEarly();
    error NotEOA();

    struct Card {
        uint8 tier;
        uint8 scene;
        uint16 num;
        bool firstEd;   // set once, at reveal, if this was the first token of this scene
        address origin; // seed address for the scene draw
        uint256 debt;
        uint8 pack;     // 1, 3, 7, or 12 cards in the pack this came from
        uint256 paid;   // PLS wei this card cost at the buy (pack price / count)
    }

    struct Commit {
        address buyer;
        uint64 blk;
        uint8 n;       // 1, 3, 7, or 12
        uint8 kind;    // 0 = pack of 1, 1 = pack of 3, 2 = pack of 7, 3 = pack of 12. Same fact as n.
        bool done;
        uint256 amount; // PLSstr received for this pack
        uint256 price;  // PLS paid for the whole pack
    }

    address public owner;
    bool public open;
    string public imageBase = "ipfs://REPLACE_WITH_CID/";

    uint256 public singlePrice;
    uint256 public pack3;
    uint256 public pack7;
    uint256 public pack12;
    uint256 public minted;   // cards that exist or existed
    uint256 public reserved; // minted + cards in unrevealed packs
    uint256 public nextId = 1;
    uint256 public totalWeight;
    uint256 public acc;
    uint256 public streamPerSec;
    uint64 public streamLast;
    uint64 public streamUntil;
    uint256 public banked;
    uint256 public booked; // PLSstr that belongs to cards (released + unreleased + banked)
    uint256 public held;   // PLSstr paid for packs not revealed yet
    uint256 public burned; // cards redeemed (burned) for their released PLSstr
    uint256 public claimed; // total PLSstr paid out on burns
    uint256 public nextCommit = 1;
    uint256 public revealCursor = 1;
    /// PLSstr waiting to reach minFund before joining the 30-day stream.
    uint256 public pendingStream;
    uint64 public mintStart; // first setOpen(true); never reset
    uint256 private _lock;

    mapping(uint256 => address) public ownerOf;
    mapping(address => uint256) public balanceOf;
    mapping(uint256 => address) public getApproved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    mapping(address => uint256[]) private _own;
    mapping(uint256 => uint256) private _ownIx;
    mapping(uint256 => Card) public card;
    mapping(uint256 => Commit) public commits;
    /// Bit i is set after the first token of scene i has been revealed. Never cleared.
    uint256 public sceneMinted;

    event Transfer(address indexed from, address indexed to, uint256 indexed id);
    event Approval(address indexed owner, address indexed spender, uint256 indexed id);
    event ApprovalForAll(address indexed owner, address indexed operator, bool ok);
    event Pack(address indexed to, uint256 indexed commitId, uint8 kind, uint256 count);
    event PackRevealed(uint256 indexed commitId, uint256 firstId, uint256 count, bool late);
    event FirstEdition(uint8 indexed sceneId, uint256 indexed tokenId);
    event YieldBought(uint256 pls, uint256 plsstr);
    event Redeemed(address indexed to, uint256 indexed id, uint256 amount, uint8 tier, uint8 scene, uint16 num, bool firstEd);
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

    /// Base weight * 10, or * 11 if 1st Edition (+10%). A 1st Edition stays under the next tier.
    function cardWeight(uint256 id) public view returns (uint256) {
        return weightOf(card[id].tier) * (card[id].firstEd ? 11 : 10);
    }

    function pending(uint256 id) public view returns (uint256) {
        if (ownerOf[id] == address(0)) return 0;
        uint256 w = cardWeight(id);
        if (totalWeight == w) return _free();
        uint256 a = acc;
        uint256 vested = _vested(streamLast);
        if (vested > 0 && totalWeight > 0) a += (vested * ACC) / totalWeight;
        uint256 gross = (w * a) / ACC;
        uint256 debt = card[id].debt;
        uint256 part = gross > debt ? gross - debt : 0;
        return _net(part);
    }

    /// Image path inside imageBase: one clean file per scene, no variants.
    function art(uint256 id) public view returns (string memory path) {
        path = string.concat(_sceneName(card[id].scene), ".jpg");
    }

    /// True only for the first token ever revealed for that token's scene. False after a burn (card deleted); the scene bit stays set.
    function isFirstEdition(uint256 id) public view returns (bool) {
        return card[id].firstEd;
    }

    function tokenOfOwnerByIndex(address who, uint256 index) external view returns (uint256) {
        return _own[who][index];
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0x80ac58cd || id == 0x5b5e139f || id == 0x01ffc9a7;
    }

    function tokenURI(uint256 id) external view returns (string memory) {
        if (ownerOf[id] == address(0)) revert NotTokenOwner();
        Card storage c = card[id];
        string memory path = art(id);
        string memory serial = _u(id);
        string memory j = string.concat(
            '{"name":"VaultNFT #', _u(c.num),
            '","description":"OG Set.","external_url":"https://pulsestrategy369.com/vaultnfts/?card=',
            serial, '","image":"', imageBase, path
        );
        j = string.concat(
            j, '","attributes":[{"trait_type":"Number","value":"', _u(c.num), '"},{"trait_type":"Tier","value":"',
            _tierName(c.tier), '"},{"trait_type":"Scene","value":"', _sceneName(c.scene), '"}'
        );
        if (c.firstEd) {
            j = string.concat(j, ',{"trait_type":"Edition","value":"1st Edition"}');
        }
        j = string.concat(j, ',{"trait_type":"Pack","value":"', _u(c.pack), '-card pack"}');
        j = string.concat(j, "]}");
        return string.concat("data:application/json;base64,", _b64(bytes(j)));
    }

    /// @notice PLSstr from staking `pls` through Vouch, PLSstr from PulseX, and which one a buy will use.
    function quote(uint256 pls) external view returns (uint256 mintOut, uint256 dexOut, bool useMint) {
        bool mintOk;
        (mintOut, mintOk) = _mintOut(pls);
        dexOut = _dexOut(pls);
        useMint = mintOk && mintOut > 0 && mintOut >= dexOut;
    }

    /// @notice Pay `singlePrice` in PLS. The contract stakes or buys PLSstr, whichever returns more.
    function mintSingle(uint16 slip) external payable lock returns (uint256 cid) {
        cid = _commit(1, singlePrice, slip, 0);
    }

    /// @notice Pay the pack price in PLS. Same next-block pull as a single.
    function mintPack(uint8 kind, uint16 slip) external payable lock returns (uint256 cid) {
        (uint256 n, uint256 price) = _pack(kind);
        cid = _commit(n, price, slip, kind + 1);
    }

    function _commit(uint256 n, uint256 price, uint16 slip, uint8 kind) internal returns (uint256 cid) {
        if (!open || mintEnds() == 0 || block.timestamp >= mintEnds()) revert Closed();
        if (n == 0 || price == 0 || msg.value != price || slip > MAX_SLIP) revert BadPayment();
        reserved += n;
        _queueYield(0);
        _autoReveal();
        uint256 got = _spend(msg.value, slip);
        held += got;
        cid = nextCommit++;
        commits[cid] = Commit(msg.sender, uint64(block.number), uint8(n), kind, false, got, price);
        emit Pack(msg.sender, cid, kind, n);
    }

    function reveal(uint256 cid) external lock {
        if (cid < revealCursor || cid >= nextCommit || commits[cid].done) revert BadPack();
        uint256 i = revealCursor;
        while (i <= cid) {
            if (!commits[i].done) {
                if (block.number <= uint256(commits[i].blk) + 1) revert TooEarly();
                _reveal(i);
            }
            i++;
        }
        revealCursor = i;
    }

    /// @notice Mint up to `maxN` ready packs, strictly in buy order.
    function revealMany(uint256 maxN) external lock {
        if (maxN == 0) revert BadPack();
        _autoN(maxN);
    }

    function _reveal(uint256 cid) internal {
        Commit storage c = commits[cid];
        if (c.buyer == address(0) || c.done) revert BadPack();
        if (block.number <= uint256(c.blk) + 1) revert TooEarly();
        c.done = true;
        held -= c.amount;
        bytes32 bh = blockhash(uint256(c.blk) + 1);
        bool late = bh == bytes32(0);
        bytes32 seed = keccak256(abi.encodePacked(bh, c.buyer, cid, address(this)));
        _addYield(c.amount);
        uint256 p = pendingStream;
        if (p != 0) { pendingStream = 0; _addYield(p); }
        uint256 first = nextId;
        uint256 each = c.price / c.n;
        uint256 dust = c.price - (each * c.n);
        for (uint256 i; i < c.n; i++) {
            uint256 s = uint256(keccak256(abi.encodePacked(seed, i)));
            uint256 u = s >> 208;
            uint8 tier;
            uint16 num;
            if (late) (tier, num) = (COMMON, _skipNamed(1501, ((u % W_COMMON) * 4051) / W_COMMON));
            else (tier, num) = _pull(u);
            address origin = address(uint160(s));
            uint256 cost = each + (i + 1 == c.n ? dust : 0);
            _mintCard(c.buyer, tier, _scene(origin, tier), num, origin, c.n, cost);
        }
        _releaseBank();
        emit PackRevealed(cid, first, c.n, late);
    }

    function _autoReveal() internal {
        _autoN(4);
    }

    function _autoN(uint256 maxN) internal {
        uint256 i = revealCursor;
        uint256 n;
        while (n < maxN && i < nextCommit) {
            if (!commits[i].done) {
                if (block.number <= uint256(commits[i].blk) + 1) break;
                _reveal(i);
                n++;
            }
            i++;
        }
        revealCursor = i;
    }

    /// @notice Burn these cards and pay the PLSstr already released to them. A 2% fee on a
    ///         non-last payout joins the 30-day drip, or pendingStream if under minFund.
    ///         The last living card pays no fee and takes all PLSstr here except unrevealed-pack
    ///         funds (released and unreleased drip, pendingStream, and dust). Approval does not
    ///         block a burn.
    function redeem(uint256[] calldata ids) external lock {
        uint256 len = ids.length;
        if (len == 0 || len > MAX_BURN) revert BadPack();
        _sync();
        uint256 bal = _free();
        uint256 pay;
        uint256 fees;
        bool last;
        for (uint256 i; i < len; i++) {
            uint256 id = ids[i];
            if (ownerOf[id] != msg.sender) revert NotCardOwner();
            uint256 w = cardWeight(id);
            uint256 part;
            uint256 fee;
            if (totalWeight == w) {
                part = bal > pay ? bal - pay : 0;
                streamPerSec = 0;
                streamUntil = 0;
                streamLast = uint64(block.timestamp);
                banked = 0;
                acc = 0;
                pendingStream = 0;
                last = true;
            } else {
                uint256 gross = _live(id);
                part = _net(gross);
                if (pay + part > bal) part = bal - pay;
                else fee = gross - part;
            }
            Card memory info = card[id];
            totalWeight -= w;
            fees += fee;
            pay += part;
            burned += 1;
            claimed += part;
            _destroy(id);
            emit Redeemed(msg.sender, id, part, info.tier, info.scene, info.num, info.firstEd);
        }
        if (last) booked = 0;
        else {
            uint256 take = pay + fees;
            booked = booked > take ? booked - take : 0;
            _queueYield(fees);
        }
        if (pay > 0) _send(PLSSTR, msg.sender, pay);
        _autoReveal();
    }

    /// @notice FIX-4: turn stray PLS / WPLS here, plus stray PLSstr, into the 30-day release
    ///         (or pendingStream if under minFund). EOA only, so nobody can move the PulseX
    ///         price and sweep in one transaction.
    function sweepRoyalty(uint256 minOut) external payable lock {
        if (msg.sender != tx.origin) revert NotEOA();
        uint256 w = IRH20(WPLS).balanceOf(address(this));
        if (w > 0) IRHWPLS(WPLS).withdraw(w);
        uint256 pls = address(this).balance;
        uint256 got;
        if (pls > 0) {
            (uint256 mintOut, bool mintOk) = _mintOut(pls);
            uint256 dexOut = _dexOut(pls);
            if (mintOk && mintOut >= dexOut) got = _buy(pls);
            else if (dexOut > 0) got = _swapAll(pls, minOut);
            else revert NoYield();
            if (got < minOut) revert NoYield();
        }
        uint256 bal = IRH20(PLSSTR).balanceOf(address(this));
        uint256 known = booked + held + got + pendingStream;
        uint256 stray = bal > known ? bal - known : 0;
        if (got + stray == 0) revert BadPayment();
        _queueYield(got + stray);
        _releaseBank();
        _autoReveal();
    }

    /// @notice A later set, or anyone, can add PLSstr. It joins the same 30-day release.
    function fundYield(uint256 amount) external lock {
        if (amount == 0) revert BadPayment();
        _pullToken(PLSSTR, msg.sender, amount);
        _queueYield(amount);
        _releaseBank();
        _autoReveal();
        emit YieldBought(0, amount);
    }

    function minFund() public view returns (uint256 m) {
        m = singlePrice;
        uint256 a = pack3 / 3;
        if (a < m) m = a;
        a = pack7 / 7;
        if (a < m) m = a;
        a = pack12 / 12;
        if (a < m) m = a;
        if (m < 1e15) m = 1e15;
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

    function _pack(uint8 kind) internal view returns (uint256 n, uint256 price) {
        if (kind == 0) return (3, pack3);
        if (kind == 1) return (7, pack7);
        if (kind == 2) return (12, pack12);
        revert BadPack();
    }

    function _buy(uint256 pls) internal returns (uint256 got) {
        uint256 before = IRH20(VPLS).balanceOf(address(this));
        IRHVouch(VOUCH).deposit{value: pls}();
        uint256 vplsGot = IRH20(VPLS).balanceOf(address(this)) - before;
        if (vplsGot == 0) revert NoVpls();
        got = _mintPlsstr(vplsGot, _minOut(vplsGot));
        emit YieldBought(pls, got);
    }

    /// @notice Spend this PLS on the path that returns more PLSstr. Slip is a percent cap in bps, max 10%.
    function _spend(uint256 pls, uint256 slip) internal returns (uint256 got) {
        (uint256 mintOut, bool mintOk) = _mintOut(pls);
        uint256 dexOut = _dexOut(pls);
        bool useMint = mintOk && mintOut > 0 && mintOut >= dexOut;
        if (useMint) {
            uint256 minOut = mintOut * (BPS - slip) / BPS;
            if (minOut == 0) minOut = 1;
            uint256 before = IRH20(VPLS).balanceOf(address(this));
            IRHVouch(VOUCH).deposit{value: pls}();
            uint256 vplsGot = IRH20(VPLS).balanceOf(address(this)) - before;
            if (vplsGot == 0) revert NoVpls();
            got = _mintPlsstr(vplsGot, minOut);
            emit YieldBought(pls, got);
            return got;
        }
        if (dexOut == 0) revert NoYield();
        uint256 minDex = dexOut * (BPS - slip) / BPS;
        if (minDex == 0) minDex = 1;
        return _swapAll(pls, minDex);
    }

    function _swapAll(uint256 pls, uint256 minOut) internal returns (uint256 got) {
        uint256 before = IRH20(PLSSTR).balanceOf(address(this));
        IRHRouter(PULSEX).swapExactETHForTokens{value: pls}(minOut, _path(), address(this), block.timestamp);
        got = IRH20(PLSSTR).balanceOf(address(this)) - before;
        if (got == 0) revert NoYield();
        emit YieldBought(pls, got);
    }

    function _mintOut(uint256 pls) internal view returns (uint256 out, bool ok) {
        if (pls < IRHVouch(VOUCH).minDeposit()) return (0, false);
        uint256 rate = IRHVouch(VOUCH).getRate();
        if (rate == 0) return (0, false);
        out = IRHVault(PLSSTR).previewMint(pls * 1e18 / rate);
        ok = out > 0 && IRHVault(PLSSTR).mintQuotaRemaining() >= out;
    }

    function _dexOut(uint256 pls) internal view returns (uint256 out) {
        try IRHRouter(PULSEX).getAmountsOut(pls, _path()) returns (uint256[] memory amounts) {
            if (amounts.length > 0) out = amounts[amounts.length - 1];
        } catch {}
    }

    function _path() internal pure returns (address[] memory path) {
        path = new address[](2);
        path[0] = WPLS;
        path[1] = PLSSTR;
    }

    function _pullToken(address token, address from, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(IRH20.transferFrom.selector, from, address(this), amt)
        );
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _mintPlsstr(uint256 vplsIn, uint256 minOut) internal returns (uint256 got) {
        _approve(VPLS, PLSSTR, vplsIn);
        uint256 before = IRH20(PLSSTR).balanceOf(address(this));
        IRHVault(PLSSTR).mint(vplsIn, minOut);
        got = IRH20(PLSSTR).balanceOf(address(this)) - before;
        if (got == 0) revert NoYield();
    }

    function _minOut(uint256 assetIn) internal view returns (uint256) {
        uint256 supply = IRHVault(PLSSTR).totalSupply();
        uint256 vb = IRHVault(PLSSTR).vaultBalance();
        if (supply == 0 || vb == 0) return 0;
        return ((assetIn * supply * BPS) / (vb * (BPS + PREMIUM)) * 95) / 100;
    }

    function _addYield(uint256 amount) internal {
        booked += amount;
        _stream(amount);
    }

    function _queueYield(uint256 amount) internal {
        if (amount == 0 && pendingStream == 0) return;
        amount += pendingStream;
        if (totalWeight == 0) {
            pendingStream = 0;
            _addYield(amount);
            return;
        }
        if (amount >= minFund()) {
            pendingStream = 0;
            _addYield(amount);
        } else pendingStream = amount;
    }

    function _stream(uint256 amount) internal {
        if (amount == 0) return;
        if (totalWeight == 0) {
            banked += amount;
            return;
        }
        _sync();
        uint256 remain = streamUntil > block.timestamp ? streamPerSec * (uint256(streamUntil) - block.timestamp) : 0;
        uint256 total = remain + amount;
        streamPerSec = total / DRIP;
        uint256 dust = total - (streamPerSec * DRIP);
        if (dust > 0) acc += (dust * ACC) / totalWeight;
        streamLast = uint64(block.timestamp);
        streamUntil = uint64(block.timestamp + DRIP);
    }

    function _releaseBank() internal {
        if (banked == 0 || totalWeight == 0) return;
        uint256 b = banked;
        banked = 0;
        _stream(b);
    }

    function _sync() internal {
        if (totalWeight == 0) return;
        uint256 vested = _vested(streamLast);
        if (vested > 0) acc += (vested * ACC) / totalWeight;
        uint256 end = block.timestamp < streamUntil ? block.timestamp : streamUntil;
        if (end > streamLast) streamLast = uint64(end);
    }

    function _vested(uint64 last) internal view returns (uint256) {
        if (streamPerSec == 0 || totalWeight == 0) return 0;
        uint256 end = block.timestamp < streamUntil ? block.timestamp : streamUntil;
        if (end <= last) return 0;
        return streamPerSec * (end - last);
    }

    function _free() internal view returns (uint256) {
        uint256 b = IRH20(PLSSTR).balanceOf(address(this));
        return b > held ? b - held : 0;
    }
    function _net(uint256 v) internal pure returns (uint256) { return v * 9800 / 10_000; }

    function _live(uint256 id) internal view returns (uint256) {
        uint256 gross = (cardWeight(id) * acc) / ACC;
        uint256 debt = card[id].debt;
        return gross > debt ? gross - debt : 0;
    }

    function _destroy(uint256 id) internal {
        address who = ownerOf[id];
        getApproved[id] = address(0);
        _remove(who, id);
        ownerOf[id] = address(0);
        delete card[id];
        emit Transfer(who, address(0), id);
    }

    function _mintCard(address to, uint8 tier, uint8 scene, uint16 num, address origin, uint8 pack, uint256 paid) internal returns (uint256 id) {
        id = nextId++;
        uint256 bit = uint256(1) << scene;
        bool first = (sceneMinted & bit) == 0;
        if (first) sceneMinted |= bit;
        card[id] = Card(tier, scene, num, first, origin, 0, pack, paid);
        uint256 w = cardWeight(id);
        card[id].debt = (w * acc) / ACC;
        totalWeight += w;
        minted += 1;
        _add(to, id);
        emit Transfer(address(0), to, id);
        if (first) emit FirstEdition(scene, id);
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

    /// Skip reserved named numbers at or above `start`, in sorted order.
    function _skipNamed(uint16 start, uint256 idx) internal pure returns (uint16) {
        uint256 n = uint256(start) + idx;
        uint256 len = NAMED.length;
        for (uint256 i; i < len; i += 2) {
            uint16 r = (uint16(uint8(NAMED[i])) << 8) | uint16(uint8(NAMED[i + 1]));
            if (r >= start && n >= r) n += 1;
        }
        return uint16(n);
    }

    // SCENE POOLS (catalog index ranges). Must match the page SP array.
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

    /// hhcMonster(): one mulberry32 draw picks the scene inside the tier pool.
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

    /// One mulberry32 step: (new state, output). JS r() = output / 2^32.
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
