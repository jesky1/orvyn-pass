// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Antarmuka baca minimal untuk kontrak Agent ID (SPACE ID Agent ID,
///      ERC-721 non-transferable di BNB Chain, registry resmi
///      0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F). Pola yang sama persis
///      dengan yang dipakai AuraAgentHub dan ForgeMinersV2: nilai
///      balanceOf > 0 berarti alamat tersebut memegang Agent ID.
interface IAgentIDRegistry {
    function balanceOf(address account) external view returns (uint256);
}

/// @title OrvynPassport — NFT soulbound ORVYN Pass
/// @notice Passport reputasi untuk pemegang Agent ID di BSC (desain final
///         30 Nov 2026, DESAIN-AGENT-PASSPORT.md). Aturan keras:
///         - ERC-721 tulisan tangan + ERC-5192: locked(tokenId) SELALU true;
///           semua jalur transfer dan approval revert — reputasi tidak
///           boleh bisa dibeli atau dipindah.
///         - 1 wallet = 1 passport. Mint kedua dari wallet yang sama
///           revert.
///         - Mint GRATIS (gas saja, fungsi non-payable — mengirim nilai
///           apa pun revert) dan hanya untuk wallet yang memegang
///           Agent ID saat mint.
///         - tokenId berurutan mulai dari 1.
///         - Pemegang boleh burn passport-nya sendiri (berhenti total);
///           TIDAK ada fungsi burn oleh owner atas passport orang lain,
///           dan tidak ada fungsi withdraw — kontrak ini tidak memegang
///           aset apa pun.
///         - Skor TIDAK disimpan di sini; skor hidup di OrvynScoreRegistry.
///         Owner diteruskan eksplisit ke constructor karena deploy berjalan
///         lewat proxy CREATE2 — msg.sender saat konstruksi adalah proxy,
///         bukan Toyo.
contract OrvynPassport {
    string public constant name = "ORVYN Pass";
    string public constant symbol = "ORVYN";

    IAgentIDRegistry public immutable agentIdRegistry;
    address public immutable owner;

    /// @notice Awalan URI metadata (API dinamis milik Toyo, lihat Bagian 7
    ///         dokumen desain). tokenURI = baseURI + tokenId.
    string public baseURI;

    /// @notice Jumlah passport yang pernah diterbitkan (tokenId terakhir).
    uint256 public totalMinted;
    mapping(uint256 => address) private _owners;
    mapping(uint256 => uint256) private _issuedAt;
    mapping(address => uint256) private _passportIdOf;
    mapping(address => uint256) private _balances;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    /// @dev ERC-5192: dipancarkan saat mint — token terkunci sejak lahir.
    event Locked(uint256 tokenId);
    event BaseURISet(string newBaseURI);

    /// @param _agentIdRegistry kontrak Agent ID resmi di BNB Chain.
    /// @param _baseURI_        awalan URI metadata awal.
    /// @param _owner           wallet Toyo. Eksplisit karena deploy lewat
    ///                         proxy CREATE2.
    constructor(address _agentIdRegistry, string memory _baseURI_, address _owner) {
        require(_agentIdRegistry != address(0), "registry nol");
        require(_owner != address(0), "owner nol");
        agentIdRegistry = IAgentIDRegistry(_agentIdRegistry);
        baseURI = _baseURI_;
        owner = _owner;
    }

    // ---------------- Mint ----------------

    /// @notice Mint 1 passport soulbound untuk pemanggil. Gratis (tanpa
    ///         payable — nilai apa pun yang dikirim membuat panggilan
    ///         revert), syarat: pemanggil memegang Agent ID dan belum
    ///         punya passport.
    function mint() external {
        require(agentIdRegistry.balanceOf(msg.sender) > 0, "tidak memegang Agent ID");
        require(_passportIdOf[msg.sender] == 0, "sudah memiliki passport");
        uint256 tokenId = ++totalMinted;
        _owners[tokenId] = msg.sender;
        _issuedAt[tokenId] = block.timestamp;
        _passportIdOf[msg.sender] = tokenId;
        _balances[msg.sender] = 1;
        emit Transfer(address(0), msg.sender, tokenId);
        emit Locked(tokenId);
    }

    /// @notice Pemegang membakar passport-nya sendiri (berhenti total).
    ///         Setelah burn, wallet boleh mint ulang dari nol (tokenId
    ///         baru); skor di ScoreRegistry adalah urusan terpisah dan
    ///         tidak dihapus oleh burn di sini. Owner TIDAK bisa membakar
    ///         passport orang lain — tidak ada jalur untuk itu.
    function burn(uint256 tokenId) external {
        require(_owners[tokenId] == msg.sender, "bukan pemegang passport");
        delete _owners[tokenId];
        delete _issuedAt[tokenId];
        delete _passportIdOf[msg.sender];
        _balances[msg.sender] = 0;
        emit Transfer(msg.sender, address(0), tokenId);
    }

    // ---------------- Baca ----------------

    function ownerOf(uint256 tokenId) public view returns (address) {
        address o = _owners[tokenId];
        require(o != address(0), "token tidak ada");
        return o;
    }

    function balanceOf(address account) external view returns (uint256) {
        require(account != address(0), "alamat nol");
        return _balances[account];
    }

    /// @notice Nomor passport milik sebuah wallet; 0 bila tidak punya.
    function passportIdOf(address wallet) external view returns (uint256) {
        return _passportIdOf[wallet];
    }

    /// @notice Waktu terbit (unix timestamp) sebuah passport.
    function issuedAt(uint256 tokenId) external view returns (uint256) {
        require(_owners[tokenId] != address(0), "token tidak ada");
        return _issuedAt[tokenId];
    }

    /// @notice URI metadata dinamis: baseURI + tokenId (dirender API).
    function tokenURI(uint256 tokenId) external view returns (string memory) {
        require(_owners[tokenId] != address(0), "token tidak ada");
        return string(abi.encodePacked(baseURI, _toString(tokenId)));
    }

    // ---------------- ERC-5192 (soulbound) ----------------

    /// @notice Semua passport terkunci permanen sejak mint.
    function locked(uint256 tokenId) external view returns (bool) {
        require(_owners[tokenId] != address(0), "token tidak ada");
        return true;
    }

    // ---------------- Transfer & approval: SELALU revert ----------------

    function transferFrom(address, address, uint256) external pure {
        revert("soulbound: passport tidak bisa dipindah");
    }

    function safeTransferFrom(address, address, uint256) external pure {
        revert("soulbound: passport tidak bisa dipindah");
    }

    function safeTransferFrom(address, address, uint256, bytes memory) external pure {
        revert("soulbound: passport tidak bisa dipindah");
    }

    function approve(address, uint256) external pure {
        revert("soulbound: approval tidak tersedia");
    }

    function setApprovalForAll(address, bool) external pure {
        revert("soulbound: approval tidak tersedia");
    }

    function getApproved(uint256 tokenId) external view returns (address) {
        require(_owners[tokenId] != address(0), "token tidak ada");
        return address(0);
    }

    function isApprovedForAll(address, address) external pure returns (bool) {
        return false;
    }

    // ---------------- Owner ----------------

    /// @notice Owner mengganti awalan URI metadata (mis. pindah domain
    ///         API). Tercatat sebagai event; tidak menyentuh kepemilikan
    ///         atau skor apa pun.
    function setBaseURI(string calldata newBaseURI) external {
        require(msg.sender == owner, "bukan owner");
        baseURI = newBaseURI;
        emit BaseURISet(newBaseURI);
    }

    // ---------------- ERC-165 ----------------

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x01ffc9a7 // ERC165
            || interfaceId == 0x80ac58cd // ERC721
            || interfaceId == 0x5b5e139f // ERC721Metadata
            || interfaceId == 0xb45a3c0e; // ERC5192
    }

    // ---------------- Internal ----------------

    function _toString(uint256 value) private pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits -= 1;
            buffer[digits] = bytes1(uint8(48 + uint256(value % 10)));
            value /= 10;
        }
        return string(buffer);
    }
}
