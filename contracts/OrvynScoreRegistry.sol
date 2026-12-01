// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Antarmuka baca minimal ke OrvynPassport (hanya yang dibutuhkan
///      registry ini untuk menjawab passportIdOf bagi proyek pemakai gate).
interface IOrvynPassport {
    function passportIdOf(address wallet) external view returns (uint256);
}

/// @title OrvynScoreRegistry — skor & tier ORVYN Pass
/// @notice Registry skor reputasi (desain final 30 Nov 2026,
///         DESAIN-AGENT-PASSPORT.md Bagian 5, 6, 8, 9). Prinsip pagar:
///         - Skor hanya bisa ditulis oleh UPDATER resmi (sistem pencatat
///           off-chain Toyo). Owner TIDAK bisa menulis skor langsung —
///           tidak ada jalur owner ke fungsi penulisan skor.
///         - Setiap perubahan skor memancarkan ScoreUpdated(wallet,
///           oldScore, newScore, reasonCode) — tidak ada perubahan skor
///           tanpa jejak publik.
///         - Owner hanya bisa: (i) mengusulkan updater baru lewat
///           timelock (event + jeda TIMELOCK sebelum bisa diaktifkan) dan
///           mencabut updater seketika, (ii) mengelola daftar kontrak
///           partner resmi (selalu lewat event), (iii) pause/unpause
///           penulisan skor saat darurat. Semua tindakan owner adalah
///           event publik.
///         - Kontrak ini TIDAK menerima, memegang, atau memindahkan aset
///           apa pun — tidak ada fungsi approve/withdraw/transfer atas
///           nama pengguna. Fungsi baca murni view dan gratis selamanya.
///
///         Model decay (Bagian 5): skor mentah (rawScore) dan puncak
///         (peakScore) disimpan; skor efektif dihitung malas (lazy) saat
///         dibaca dari lastActivityAt:
///         - 30 hari pertama tanpa aktivitas tercatat: tanpa decay. Di
///           dalam jendela ini, 7 hari pertama setelah aktivitas terakhir
///           adalah masa pemulihan bertahap dari nilai yang terbank
///           (recoveryBase) menuju skor mentah.
///         - Setelah 30 hari: skor efektif menyusut 5% per minggu penuh
///           ketidakaktifan, sampai lantai 50% dari peakScore (dan tidak
///           pernah di atas rawScore).
///         - recordActivity() membank skor efektif saat itu sebagai
///           recoveryBase dan menggeser lastActivityAt — dari situlah
///           pemulihan 7 hari dihitung.
///         Kode alasan (reasonCode, konvensi terdokumentasi):
///         skor — 0 inisial/lainnya, 1 streak Hub, 2 total check-in Hub,
///         3 umur Agent ID, 4 umur/aktivitas wallet, 5 partisipasi
///         partner, 6 kepemilikan ekosistem, 7 bonus pendiri,
///         255 koreksi. Aktivitas — 1 check-in Hub, 2 partisipasi
///         partner, 3 aktivitas lain.
contract OrvynScoreRegistry {
    address public immutable owner;
    IOrvynPassport public immutable passport;

    /// @notice Cap keras skor (Bagian 5).
    uint256 public constant MAX_SCORE = 2000;
    /// @notice Masa tenggang tanpa decay setelah aktivitas terakhir.
    uint256 public constant GRACE_PERIOD = 30 days;
    /// @notice Lama pemulihan bertahap skor efektif menuju skor mentah
    ///         setelah aktivitas kembali tercatat.
    uint256 public constant RECOVERY_PERIOD = 7 days;
    /// @notice Satu minggu — satuan langkah decay.
    uint256 public constant WEEK = 7 days;
    /// @notice Jeda timelock sebelum updater yang diusulkan bisa aktif.
    uint256 public constant TIMELOCK = 2 days;

    struct ScoreRecord {
        uint256 rawScore;      // skor mentah terakhir yang ditulis updater
        uint256 peakScore;     // skor mentah tertinggi yang pernah dicapai
        uint256 recoveryBase;  // skor efektif yang terbank saat pemulihan mulai
        uint64 lastActivityAt; // unix timestamp aktivitas tercatat terakhir (0 = belum pernah)
        uint64 recoveryStart;  // unix timestamp pemulihan berjalan mulai (0 = tidak ada pemulihan)
    }

    mapping(address => ScoreRecord) private _records;
    mapping(address => bool) public isUpdater;
    mapping(address => bool) public isPartner;
    address public pendingUpdater;
    uint256 public pendingUpdaterAt; // waktu paling awal usulan bisa diaktifkan
    bool public scoreWritingPaused;

    event ScoreUpdated(address indexed wallet, uint256 oldScore, uint256 newScore, uint8 reasonCode);
    event ActivityRecorded(address indexed wallet, uint256 effectiveScore, uint8 reasonCode);
    event UpdaterProposed(address indexed updater, uint256 activatesAt);
    event UpdaterProposalCancelled(address indexed updater);
    event UpdaterActivated(address indexed updater);
    event UpdaterRemoved(address indexed updater);
    event PartnerAdded(address indexed partner);
    event PartnerRemoved(address indexed partner);
    event ScoreWritingPaused(address indexed by);
    event ScoreWritingUnpaused(address indexed by);

    /// @param _passport      kontrak OrvynPassport (untuk passportIdOf).
    /// @param _owner         wallet Toyo — pengelola updater/partner/pause,
    ///                       BUKAN penulis skor. Eksplisit karena deploy
    ///                       lewat proxy CREATE2.
    /// @param _initialUpdater alamat updater resmi pertama (sistem pencatat
    ///                       off-chain Toyo), aktif seketika saat deploy.
    constructor(address _passport, address _owner, address _initialUpdater) {
        require(_passport != address(0), "passport nol");
        require(_owner != address(0), "owner nol");
        require(_initialUpdater != address(0), "updater nol");
        passport = IOrvynPassport(_passport);
        owner = _owner;
        isUpdater[_initialUpdater] = true;
        emit UpdaterActivated(_initialUpdater);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "bukan owner");
        _;
    }

    modifier onlyUpdater() {
        require(isUpdater[msg.sender], "bukan updater");
        _;
    }

    modifier whenWritingOpen() {
        require(!scoreWritingPaused, "penulisan skor di-pause");
        _;
    }

    // ---------------- Penulisan skor (updater saja) ----------------

    /// @notice Updater menulis skor mentah baru untuk sebuah wallet.
    ///         Nilai di atas MAX_SCORE di-cap ke MAX_SCORE. Penulisan
    ///         skor BUKAN aktivitas: lastActivityAt tidak berubah, kecuali
    ///         pendaftaran pertama (lastActivityAt masih 0) yang
    ///         menambatkan jam aktivitas ke saat ini supaya skor baru
    ///         tidak langsung terdecay dari epoch. Bila tidak ada
    ///         pemulihan yang sedang berjalan, skor efektif langsung
    ///         mengikuti skor mentah baru; bila ada pemulihan berjalan,
    ///         basis pemulihan hanya di-clamp ke bawah (pemulihan tidak
    ///         bisa diselesaikan seketika oleh penulisan skor — hanya
    ///         aktivitas + waktu yang memulihkan).
    function setScore(address wallet, uint256 newScore, uint8 reasonCode) external onlyUpdater whenWritingOpen {
        require(wallet != address(0), "wallet nol");
        ScoreRecord storage r = _records[wallet];
        uint256 oldScore = r.rawScore;
        uint256 capped = newScore > MAX_SCORE ? MAX_SCORE : newScore;
        r.rawScore = capped;
        if (capped > r.peakScore) r.peakScore = capped;
        if (r.recoveryStart == 0) {
            r.recoveryBase = capped;
        } else if (r.recoveryBase > capped) {
            r.recoveryBase = capped;
        }
        if (r.lastActivityAt == 0) {
            r.lastActivityAt = uint64(block.timestamp);
            r.recoveryBase = capped;
        }
        emit ScoreUpdated(wallet, oldScore, capped, reasonCode);
    }

    /// @notice Updater mencatat aktivitas sebuah wallet (check-in Hub,
    ///         partisipasi partner, dst.): jam aktivitas digeser ke
    ///         sekarang — inilah yang menghentikan decay. Bila skor
    ///         efektif saat ini di bawah skor mentah (sedang terdecay),
    ///         nilai efektif itu dibank sebagai recoveryBase dan
    ///         pemulihan bertahap 7 hari menuju skor mentah dimulai;
    ///         bila tidak ada decay, tidak ada pemulihan yang perlu
    ///         berjalan dan skor efektif tetap sama dengan skor mentah.
    function recordActivity(address wallet, uint8 reasonCode) external onlyUpdater whenWritingOpen {
        require(wallet != address(0), "wallet nol");
        ScoreRecord storage r = _records[wallet];
        uint256 eff = _effective(r, block.timestamp);
        if (eff < r.rawScore) {
            r.recoveryBase = eff;
            r.recoveryStart = uint64(block.timestamp);
        } else {
            r.recoveryBase = r.rawScore;
            r.recoveryStart = 0;
        }
        r.lastActivityAt = uint64(block.timestamp);
        emit ActivityRecorded(wallet, eff, reasonCode);
    }

    // ---------------- Baca (antarmuka proyek pemakai gate) ----------------

    /// @notice Skor efektif (setelah decay) — angka yang dipakai gate.
    function scoreOf(address wallet) public view returns (uint256) {
        return _effective(_records[wallet], block.timestamp);
    }

    /// @notice Skor mentah (sebelum decay).
    function rawScoreOf(address wallet) external view returns (uint256) {
        return _records[wallet].rawScore;
    }

    /// @notice Skor mentah tertinggi yang pernah dicapai wallet.
    function peakScoreOf(address wallet) external view returns (uint256) {
        return _records[wallet].peakScore;
    }

    /// @notice Unix timestamp aktivitas tercatat terakhir (0 = belum pernah).
    function lastActivityOf(address wallet) external view returns (uint256) {
        return _records[wallet].lastActivityAt;
    }

    /// @notice Tier dari skor efektif: 0=Seed, 1=Bronze, 2=Silver,
    ///         3=Gold, 4=Diamond (ambang Bagian 6: 100/350/750/1300).
    function tierOf(address wallet) public view returns (uint8) {
        uint256 s = scoreOf(wallet);
        if (s >= 1300) return 4;
        if (s >= 750) return 3;
        if (s >= 350) return 2;
        if (s >= 100) return 1;
        return 0;
    }

    /// @notice Apakah tier wallet mencapai tier minimum tertentu.
    ///         Catatan: fungsi ini murni berbasis skor sesuai Bagian 8;
    ///         proyek yang ingin gate khusus pemegang passport menggabungkan
    ///         dengan passportIdOf(wallet) > 0.
    function hasTier(address wallet, uint8 minTier) external view returns (bool) {
        return tierOf(wallet) >= minTier;
    }

    /// @notice Nomor passport milik sebuah wallet; 0 bila tidak punya.
    function passportIdOf(address wallet) external view returns (uint256) {
        return passport.passportIdOf(wallet);
    }

    // ---------------- Kelola updater (owner, lewat timelock) ----------------

    /// @notice Owner mengusulkan updater baru. Usulan baru menimpa usulan
    ///         yang belum diaktifkan. Updater yang diusulkan BARU bisa
    ///         diaktifkan setelah TIMELOCK lewat (lihat activateUpdater).
    function proposeUpdater(address newUpdater) external onlyOwner {
        require(newUpdater != address(0), "updater nol");
        require(!isUpdater[newUpdater], "sudah updater");
        pendingUpdater = newUpdater;
        pendingUpdaterAt = block.timestamp + TIMELOCK;
        emit UpdaterProposed(newUpdater, pendingUpdaterAt);
    }

    /// @notice Owner membatalkan usulan updater yang belum aktif.
    function cancelProposedUpdater() external onlyOwner {
        require(pendingUpdater != address(0), "tidak ada usulan");
        address cancelled = pendingUpdater;
        pendingUpdater = address(0);
        pendingUpdaterAt = 0;
        emit UpdaterProposalCancelled(cancelled);
    }

    /// @notice Owner mengaktifkan updater yang diusulkan setelah jeda
    ///         timelock lewat.
    function activateUpdater() external onlyOwner {
        require(pendingUpdater != address(0), "tidak ada usulan");
        require(block.timestamp >= pendingUpdaterAt, "timelock belum lewat");
        address activated = pendingUpdater;
        pendingUpdater = address(0);
        pendingUpdaterAt = 0;
        isUpdater[activated] = true;
        emit UpdaterActivated(activated);
    }

    /// @notice Owner mencabut updater seketika (tanpa timelock — mencabut
    ///         akses yang dikompromikan tidak boleh menunggu).
    function removeUpdater(address updater) external onlyOwner {
        require(isUpdater[updater], "bukan updater");
        isUpdater[updater] = false;
        emit UpdaterRemoved(updater);
    }

    // ---------------- Daftar partner resmi (owner, lewat event) ----------------

    /// @notice Owner memasukkan kontrak proyek ke daftar partner resmi
    ///         (sumber poin sinyal 5 pada Bagian 5).
    function addPartner(address partner) external onlyOwner {
        require(partner != address(0), "partner nol");
        require(!isPartner[partner], "sudah partner");
        isPartner[partner] = true;
        emit PartnerAdded(partner);
    }

    /// @notice Owner mengeluarkan kontrak dari daftar partner resmi.
    function removePartner(address partner) external onlyOwner {
        require(isPartner[partner], "bukan partner");
        isPartner[partner] = false;
        emit PartnerRemoved(partner);
    }

    // ---------------- Pause darurat (owner) ----------------

    /// @notice Owner menghentikan penulisan skor (setScore/recordActivity)
    ///         saat darurat. Fungsi baca tidak pernah ikut terpause.
    function pauseScoreWriting() external onlyOwner {
        require(!scoreWritingPaused, "sudah di-pause");
        scoreWritingPaused = true;
        emit ScoreWritingPaused(msg.sender);
    }

    /// @notice Owner membuka kembali penulisan skor.
    function unpauseScoreWriting() external onlyOwner {
        require(scoreWritingPaused, "tidak sedang di-pause");
        scoreWritingPaused = false;
        emit ScoreWritingUnpaused(msg.sender);
    }

    // ---------------- Internal: hitung skor efektif ----------------

    /// @dev Hitung skor efektif dari sebuah record pada waktu `nowTs`.
    ///      Murni fungsi dari (rawScore, peakScore, recoveryBase,
    ///      lastActivityAt) — transparan dan bisa diaudit dari event.
    function _effective(ScoreRecord storage r, uint256 nowTs) internal view returns (uint256) {
        if (r.rawScore == 0) return 0;
        if (r.lastActivityAt == 0) return r.rawScore;
        // Pemulihan berjalan: interpolasi linear dari recoveryBase
        // menuju rawScore selama RECOVERY_PERIOD sejak recoveryStart.
        if (r.recoveryStart != 0 && r.recoveryBase < r.rawScore) {
            uint256 recElapsed = nowTs - uint256(r.recoveryStart);
            if (recElapsed < RECOVERY_PERIOD) {
                return r.recoveryBase + (r.rawScore - r.recoveryBase) * recElapsed / RECOVERY_PERIOD;
            }
        }
        uint256 inactive = nowTs - uint256(r.lastActivityAt);
        if (inactive <= GRACE_PERIOD) {
            return r.rawScore;
        }
        // Lewat masa tenggang: decay majemuk 5% per minggu penuh,
        // berhenti di lantai 50% dari peakScore (maks. rawScore).
        uint256 weeksPassed = (inactive - GRACE_PERIOD) / WEEK;
        uint256 floorScore = r.peakScore / 2;
        if (floorScore > r.rawScore) floorScore = r.rawScore;
        uint256 eff = r.rawScore;
        for (uint256 i = 0; i < weeksPassed && eff > floorScore; i++) {
            eff = eff * 95 / 100;
        }
        if (eff < floorScore) eff = floorScore;
        return eff;
    }
}
