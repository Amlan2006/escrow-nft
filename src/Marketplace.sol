// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
  SFT Marketplace - Escrow Based
  - OpenZeppelin v4.9 compatible
  - Contract HOLDS SFTs while listed
*/

import "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

contract SFTMarketplace is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    // ---------------- ERRORS ----------------
    error Frozen();
    error Banned();
    error NotActive();
    error NotSeller();
    error ZeroAmount();
    error ERC20NotAllowed();
    error WrongERC20();
    error InsufficientCredits();
    error CommissionTooHigh();
    error NoFees();
    error ZeroAddress();

    // ---------------- STATE ----------------
    IERC1155 public immutable sft;

    uint256 public commissionBps = 250; // 2.5%
    address public feeRecipient;

    mapping(address => bool) public frozen;
    mapping(address => bool) public banned;

    mapping(address => uint256) public credits;

    mapping(address => bool) public allowedERC20;
    bool public erc20WhitelistEnabled;

    uint256 public nextListingId = 1;
    uint256 public nextOfferId = 1;

    struct Listing {
        address seller;
        uint256 tokenId;
        uint256 amount;
        address paymentERC20;
        uint256 paymentAmount;
        bool creditBased;
        bool active;
    }

    struct Offer {
        address offerer;
        uint256 listingId;
        address paymentERC20;
        uint256 paymentAmount;
        bool active;
    }

    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Offer) public offers;

    mapping(address => uint256) public accumulatedFees;

    // ---------------- EVENTS ----------------
    event ListingCreated(uint256 indexed id, address indexed seller);
    event ListingCancelled(uint256 indexed id);
    event ListingRemoved(uint256 indexed id);
    event ListingPurchased(uint256 indexed id, address buyer);
    event OfferCreated(uint256 indexed id, uint256 listingId);
    event OfferCancelled(uint256 indexed id);
    event OfferAccepted(uint256 indexed id);

    event AccountFrozen(address user, bool frozen);
    event AccountBanned(address user, bool banned);
    event CommissionUpdated(uint256 bps);
    event ERC20Allowed(address token, bool allowed);

    // ---------------- MODIFIERS ----------------
    modifier notFrozen() {
        if (frozen[msg.sender]) revert Frozen();
        _;
    }

    modifier notBanned() {
        if (banned[msg.sender]) revert Banned();
        _;
    }

    modifier onlyAllowedERC20(address token) {
        if (erc20WhitelistEnabled && !allowedERC20[token]) {
            revert ERC20NotAllowed();
        }
        _;
    }

    // ---------------- CONSTRUCTOR ----------------
    constructor(address _sft, address _feeRecipient) Ownable(msg.sender) {
        if (_sft == address(0)) revert ZeroAddress();
        sft = IERC1155(_sft);
        feeRecipient = _feeRecipient == address(0)
            ? msg.sender
            : _feeRecipient;
    }

    // =====================================================
    // LISTINGS (ESCROW)
    // =====================================================

    function createListing(
        uint256 tokenId,
        uint256 amount,
        address paymentERC20,
        uint256 paymentAmount,
        bool creditBased
    )
        external
        notFrozen
        notBanned
        onlyAllowedERC20(paymentERC20)
        returns (uint256 id)
    {
        if (amount == 0) revert ZeroAmount();

        // escrow SFT
        sft.safeTransferFrom(
            msg.sender,
            address(this),
            tokenId,
            amount,
            ""
        );

        id = nextListingId++;
        listings[id] = Listing({
            seller: msg.sender,
            tokenId: tokenId,
            amount: amount,
            paymentERC20: paymentERC20,
            paymentAmount: paymentAmount,
            creditBased: creditBased,
            active: true
        });

        emit ListingCreated(id, msg.sender);
    }

    function cancelListing(uint256 id) external {
        Listing storage L = listings[id];
        if (!L.active) revert NotActive();
        if (L.seller != msg.sender) revert NotSeller();

        L.active = false;

        // return escrowed SFT
        sft.safeTransferFrom(
            address(this),
            L.seller,
            L.tokenId,
            L.amount,
            ""
        );

        emit ListingCancelled(id);
    }

    function removeListing(uint256 id) external onlyOwner {
        Listing storage L = listings[id];
        if (!L.active) revert NotActive();

        L.active = false;

        sft.safeTransferFrom(
            address(this),
            L.seller,
            L.tokenId,
            L.amount,
            ""
        );

        emit ListingRemoved(id);
    }

    // =====================================================
    // BUYING
    // =====================================================

    function buyWithERC20(
        uint256 id
    )
        external
        nonReentrant
        notFrozen
        notBanned
    {
        Listing storage L = listings[id];
        if (!L.active) revert NotActive();
        if (L.creditBased) revert WrongERC20();

        uint256 fee = (L.paymentAmount * commissionBps) / 10_000;
        uint256 net = L.paymentAmount - fee;

        IERC20(L.paymentERC20).safeTransferFrom(
            msg.sender,
            L.seller,
            net
        );

        IERC20(L.paymentERC20).safeTransferFrom(
            msg.sender,
            address(this),
            fee
        );

        accumulatedFees[L.paymentERC20] += fee;

        // transfer escrowed SFT
        sft.safeTransferFrom(
            address(this),
            msg.sender,
            L.tokenId,
            L.amount,
            ""
        );

        L.active = false;
        emit ListingPurchased(id, msg.sender);
    }

    function buyWithCredits(uint256 id) external nonReentrant {
        Listing storage L = listings[id];
        if (!L.active) revert NotActive();
        if (!L.creditBased) revert WrongERC20();

        if (credits[msg.sender] < L.paymentAmount)
            revert InsufficientCredits();

        credits[msg.sender] -= L.paymentAmount;
        credits[L.seller] += L.paymentAmount;

        sft.safeTransferFrom(
            address(this),
            msg.sender,
            L.tokenId,
            L.amount,
            ""
        );

        L.active = false;
        emit ListingPurchased(id, msg.sender);
    }

    // =====================================================
    // OFFERS (LISTING BASED)
    // =====================================================

    function createOffer(
        uint256 listingId,
        address paymentERC20,
        uint256 paymentAmount
    )
        external
        notFrozen
        notBanned
        onlyAllowedERC20(paymentERC20)
        returns (uint256 id)
    {
        Listing storage L = listings[listingId];
        if (!L.active) revert NotActive();

        id = nextOfferId++;
        offers[id] = Offer({
            offerer: msg.sender,
            listingId: listingId,
            paymentERC20: paymentERC20,
            paymentAmount: paymentAmount,
            active: true
        });

        emit OfferCreated(id, listingId);
    }

    function cancelOffer(uint256 id) external {
        Offer storage O = offers[id];
        if (!O.active) revert NotActive();
        if (O.offerer != msg.sender) revert NotSeller();

        O.active = false;
        emit OfferCancelled(id);
    }

    function acceptOffer(uint256 id) external nonReentrant {
        Offer storage O = offers[id];
        if (!O.active) revert NotActive();

        Listing storage L = listings[O.listingId];
        if (!L.active) revert NotActive();
        if (L.seller != msg.sender) revert NotSeller();

        uint256 fee = (O.paymentAmount * commissionBps) / 10_000;
        uint256 net = O.paymentAmount - fee;

        IERC20(O.paymentERC20).safeTransferFrom(
            O.offerer,
            msg.sender,
            net
        );

        IERC20(O.paymentERC20).safeTransferFrom(
            O.offerer,
            address(this),
            fee
        );

        accumulatedFees[O.paymentERC20] += fee;

        // escrow → offerer
        sft.safeTransferFrom(
            address(this),
            O.offerer,
            L.tokenId,
            L.amount,
            ""
        );

        O.active = false;
        L.active = false;

        emit OfferAccepted(id);
    }

    // =====================================================
    // ADMIN
    // =====================================================

    function setCommissionBps(uint256 bps) external onlyOwner {
        if (bps > 2000) revert CommissionTooHigh();
        commissionBps = bps;
        emit CommissionUpdated(bps);
    }

    function freeze(address user, bool f) external onlyOwner {
        frozen[user] = f;
        emit AccountFrozen(user, f);
    }

    function ban(address user, bool b) external onlyOwner {
        banned[user] = b;
        emit AccountBanned(user, b);
    }

    function setAllowedERC20(address token, bool allowed) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        allowedERC20[token] = allowed;
        emit ERC20Allowed(token, allowed);
    }

    function setERC20WhitelistEnabled(bool enabled) external onlyOwner {
        erc20WhitelistEnabled = enabled;
    }

    function adjustCredits(address user, int256 delta) external onlyOwner {
        if (delta >= 0) {
            credits[user] += uint256(delta);
        } else {
            uint256 d = uint256(-delta);
            if (credits[user] < d) revert InsufficientCredits();
            credits[user] -= d;
        }
    }

    function withdrawFees(address token, address to) external onlyOwner {
        uint256 bal = accumulatedFees[token];
        if (bal == 0) revert NoFees();
        accumulatedFees[token] = 0;
        IERC20(token).safeTransfer(to, bal);
    }

    // =====================================================
    // ERC1155 RECEIVER
    // =====================================================

    function onERC1155Received(
        address,
        address,
        uint256,
        uint256,
        bytes calldata
    ) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        return this.onERC1155BatchReceived.selector;
    }
}
