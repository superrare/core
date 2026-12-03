// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {Test} from "forge-std/Test.sol";
import {IERC721} from "openzeppelin-contracts/token/ERC721/IERC721.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {RoyaltyEngineV1} from "royalty-registry/RoyaltyEngineV1.sol";
import {RoyaltyRegistry} from "royalty-registry/RoyaltyRegistry.sol";
import {MarketplaceSettingsV1} from "../../../marketplace/MarketplaceSettingsV1.sol";
import {MarketplaceSettingsV2} from "../../../marketplace/MarketplaceSettingsV2.sol";
import {MarketplaceSettingsV3} from "../../../marketplace/MarketplaceSettingsV3.sol";
import {Payments} from "../../../payments/Payments.sol";
import {ApprovedTokenRegistry} from "../../../registry/ApprovedTokenRegistry.sol";
import {SpaceOperatorRegistry} from "../../../registry/SpaceOperatorRegistry.sol";
import {RareStakingRegistry} from "../../../staking/registry/RareStakingRegistry.sol";
import {ERC20ApprovalManager} from "../../../v2/approver/ERC20/ERC20ApprovalManager.sol";
import {ERC721ApprovalManager} from "../../../v2/approver/ERC721/ERC721ApprovalManager.sol";
import {RareBatchListingMarketplace} from "../../../v2/marketplace/RareBatchListingMarketplace.sol";
import {SovereignBatchMint} from "../../../v2/token/ERC721/sovereign/SovereignBatchMint.sol";
import {SovereignBatchMintFactory} from "../../../v2/token/ERC721/sovereign/SovereignBatchMintFactory.sol";
import {LazySovereignBatchMint} from "../../../v2/token/ERC721/sovereign/LazySovereignBatchMint.sol";
import {LazySovereignBatchMintFactory} from "../../../v2/token/ERC721/sovereign/LazySovereignBatchMintFactory.sol";
import {TestToken} from "../utils/TestToken.sol";

contract SovereignBatchMintSettlementTest is Test {
  struct Balances {
    uint256 buyer;
    uint256 seller;
    uint256 royalty;
    uint256 beneficiary;
  }

  RareBatchListingMarketplace private marketplace;
  MarketplaceSettingsV3 private settings;
  Payments private payments;
  ERC20ApprovalManager private erc20ApprovalManager;
  ERC721ApprovalManager private erc721ApprovalManager;
  SovereignBatchMint private standard;
  LazySovereignBatchMint private lazy;
  TestToken private currency;

  address private creator;
  address private buyer;
  address private secondBuyer;
  address private royaltyReceiver;
  address private beneficiary;

  function setUp() public {
    creator = makeAddr("creator");
    buyer = makeAddr("buyer");
    secondBuyer = makeAddr("secondBuyer");
    royaltyReceiver = makeAddr("royaltyReceiver");
    beneficiary = makeAddr("beneficiary");

    MarketplaceSettingsV1 settingsV1 = new MarketplaceSettingsV1();
    MarketplaceSettingsV2 settingsV2 = new MarketplaceSettingsV2(address(this), address(settingsV1));
    settings = new MarketplaceSettingsV3(address(this), address(settingsV2));
    settingsV1.grantMarketplaceAccess(address(settingsV2));
    settingsV2.grantMarketplaceAccess(address(settings));

    RoyaltyRegistry royaltyRegistry = new RoyaltyRegistry(address(0));
    royaltyRegistry.initialize(address(this));
    RoyaltyEngineV1 royaltyEngine = new RoyaltyEngineV1(address(0));
    royaltyEngine.initialize(address(this), address(royaltyRegistry));

    SpaceOperatorRegistry spaceRegistry = new SpaceOperatorRegistry();
    spaceRegistry.initialize();
    ApprovedTokenRegistry tokenRegistry = new ApprovedTokenRegistry();
    payments = new Payments();
    erc20ApprovalManager = new ERC20ApprovalManager();
    erc721ApprovalManager = new ERC721ApprovalManager();

    // Only the empty pool lookup is used. No staking pools or ENS services are configured.
    RareStakingRegistry stakingRegistry = new RareStakingRegistry();
    marketplace = RareBatchListingMarketplace(address(new ERC1967Proxy(
      address(new RareBatchListingMarketplace()),
      abi.encodeCall(RareBatchListingMarketplace.initialize, (
        address(settings),
        address(royaltyEngine),
        address(spaceRegistry),
        address(tokenRegistry),
        address(payments),
        address(stakingRegistry),
        address(settings),
        beneficiary,
        address(erc20ApprovalManager),
        address(erc721ApprovalManager)
      ))
    )));
    settings.grantMarketplaceAccess(address(marketplace));
    erc20ApprovalManager.grantRole(erc20ApprovalManager.OPERATOR_ROLE(), address(marketplace));
    erc721ApprovalManager.grantRole(erc721ApprovalManager.OPERATOR_ROLE(), address(marketplace));

    SovereignBatchMintFactory standardFactory = new SovereignBatchMintFactory(address(new SovereignBatchMint()));
    LazySovereignBatchMintFactory lazyFactory = new LazySovereignBatchMintFactory(address(new LazySovereignBatchMint()));
    vm.startPrank(creator);
    standard = SovereignBatchMint(standardFactory.createSovereignBatchMint("Standard", "STD", 10));
    lazy = LazySovereignBatchMint(lazyFactory.createLazySovereignBatchMint("Lazy", "LAZY", 10));
    standard.batchMint("ipfs://standard", 2);
    lazy.prepareMint("ipfs://lazy", 2);
    standard.setDefaultRoyaltyReceiver(royaltyReceiver);
    lazy.setDefaultRoyaltyReceiver(royaltyReceiver);
    standard.setApprovalForAll(address(erc721ApprovalManager), true);
    lazy.setApprovalForAll(address(erc721ApprovalManager), true);
    vm.stopPrank();

    currency = new TestToken();
    tokenRegistry.addApprovedToken(address(currency));
    currency.mint(buyer, 100 ether);
    currency.mint(secondBuyer, 100 ether);
    vm.prank(buyer);
    currency.approve(address(erc20ApprovalManager), type(uint256).max);
    vm.prank(secondBuyer);
    currency.approve(address(erc20ApprovalManager), type(uint256).max);
    vm.deal(buyer, 100 ether);
    vm.deal(secondBuyer, 100 ether);
  }

  function testStandardBatchFirstSaleAndRoyaltyResaleETH() public {
    _roundTrip(IERC721(address(standard)), 1, false, address(0));
  }

  function testLazyBatchFirstSaleAndRoyaltyResaleETH() public {
    _roundTrip(IERC721(address(lazy)), 1, true, address(0));
  }

  function testStandardBatchFirstSaleAndRoyaltyResaleERC20() public {
    _roundTrip(IERC721(address(standard)), 1, false, address(currency));
  }

  function testLazyBatchFirstSaleAndRoyaltyResaleERC20() public {
    _roundTrip(IERC721(address(lazy)), 1, true, address(currency));
  }

  function testStandardZeroTokenRoyaltyReceiverUsesDefaultOnResale() public {
    vm.startPrank(creator);
    standard.mintTo("ipfs://zero-token-royalty-receiver", creator, address(0));
    vm.stopPrank();
    (address receiver, uint256 amount) = standard.royaltyInfo(3, 20 ether);
    assertEq(receiver, royaltyReceiver);
    assertEq(amount, 2 ether);
    _roundTrip(IERC721(address(standard)), 3, false, address(0));
  }

  function testRevokedApprovalPreservesETHAndCanBeRestored() public {
    _revokedApproval(IERC721(address(standard)), false, address(0));
    _revokedApproval(IERC721(address(lazy)), true, address(0));
  }

  function testRevokedApprovalPreservesERC20AndCanBeRestored() public {
    _revokedApproval(IERC721(address(standard)), false, address(currency));
    _revokedApproval(IERC721(address(lazy)), true, address(currency));
  }

  function _roundTrip(IERC721 nft, uint256 tokenId, bool isLazy, address settlementCurrency) private {
    uint256 initialSupply = _supply(nft, isLazy);
    uint256 creatorBalance = nft.balanceOf(creator);
    assertEq(nft.ownerOf(tokenId), creator);
    assertFalse(settings.hasERC721TokenSold(address(nft), tokenId));
    if (tokenId == 1) {
      assertEq(creatorBalance, 0);
      assertEq(initialSupply, isLazy ? 0 : 2);
    }

    (bytes32 root, bytes32[] memory proof) = _list(nft, tokenId, creator, settlementCurrency, 10 ether);
    Balances memory beforeFirstSale = _balances(settlementCurrency, buyer, creator);
    _buy(nft, tokenId, creator, buyer, settlementCurrency, 10 ether, 10.3 ether, root, proof);
    _assertCredits(settlementCurrency, buyer, creator, beforeFirstSale, 10.3 ether, 8.5 ether, 0, 1.8 ether);
    assertEq(nft.ownerOf(tokenId), buyer);
    assertEq(nft.balanceOf(buyer), 1);
    assertEq(nft.balanceOf(creator), tokenId == 1 ? 0 : creatorBalance - 1);
    assertEq(_supply(nft, isLazy), initialSupply + (isLazy ? 1 : 0));
    assertEq(nft.getApproved(tokenId), address(0));
    assertTrue(settings.hasERC721TokenSold(address(nft), tokenId));
    assertFalse(settings.hasERC721TokenSold(address(nft), 2));
    assertEq(nft.ownerOf(2), creator);
    _assertNoSettlementFunds(settlementCurrency, nft);

    vm.prank(buyer);
    nft.setApprovalForAll(address(erc721ApprovalManager), true);
    (root, proof) = _list(nft, tokenId, buyer, settlementCurrency, 20 ether);
    Balances memory beforeResale = _balances(settlementCurrency, secondBuyer, buyer);
    uint256 creatorFunds = _balance(settlementCurrency, creator);
    _buy(nft, tokenId, buyer, secondBuyer, settlementCurrency, 20 ether, 20.6 ether, root, proof);
    _assertCredits(settlementCurrency, secondBuyer, buyer, beforeResale, 20.6 ether, 18 ether, 2 ether, 0.6 ether);
    assertEq(_balance(settlementCurrency, creator), creatorFunds);
    assertEq(nft.ownerOf(tokenId), secondBuyer);
    assertEq(nft.balanceOf(buyer), 0);
    assertEq(nft.balanceOf(secondBuyer), 1);
    assertEq(_supply(nft, isLazy), initialSupply + (isLazy ? 1 : 0));
    assertEq(nft.getApproved(tokenId), address(0));
    _assertNoSettlementFunds(settlementCurrency, nft);
  }

  function _revokedApproval(IERC721 nft, bool isLazy, address settlementCurrency) private {
    (bytes32 root, bytes32[] memory proof) = _list(nft, 1, creator, settlementCurrency, 10 ether);
    vm.prank(creator);
    nft.setApprovalForAll(address(erc721ApprovalManager), false);
    Balances memory beforeAttempt = _balances(settlementCurrency, buyer, creator);
    uint256 initialSupply = _supply(nft, isLazy);
    uint256 allowance = currency.allowance(buyer, address(erc20ApprovalManager));

    vm.expectRevert("owner must have approved token");
    _buy(nft, 1, creator, buyer, settlementCurrency, 10 ether, 10.3 ether, root, proof);
    _assertCredits(settlementCurrency, buyer, creator, beforeAttempt, 0, 0, 0, 0);
    assertEq(currency.allowance(buyer, address(erc20ApprovalManager)), allowance);
    assertEq(nft.ownerOf(1), creator);
    assertEq(nft.balanceOf(buyer), 0);
    assertEq(nft.balanceOf(creator), 0);
    assertEq(_supply(nft, isLazy), initialSupply);
    assertFalse(settings.hasERC721TokenSold(address(nft), 1));
    _assertNoSettlementFunds(settlementCurrency, nft);

    vm.prank(creator);
    nft.setApprovalForAll(address(erc721ApprovalManager), true);
    // The same listing and proof remain usable because the failed purchase consumed nothing.
    _buy(nft, 1, creator, buyer, settlementCurrency, 10 ether, 10.3 ether, root, proof);
    _assertCredits(settlementCurrency, buyer, creator, beforeAttempt, 10.3 ether, 8.5 ether, 0, 1.8 ether);
    assertEq(nft.ownerOf(1), buyer);
    assertEq(nft.balanceOf(buyer), 1);
    assertEq(_supply(nft, isLazy), initialSupply + (isLazy ? 1 : 0));
    assertTrue(settings.hasERC721TokenSold(address(nft), 1));
    _assertNoSettlementFunds(settlementCurrency, nft);
  }

  function _list(
    IERC721 nft,
    uint256 tokenId,
    address seller,
    address settlementCurrency,
    uint256 price
  ) private returns (bytes32 root, bytes32[] memory proof) {
    bytes32 leaf = keccak256(abi.encodePacked(address(nft), tokenId));
    bytes32 sibling = keccak256(abi.encodePacked(address(nft), uint256(2)));
    root = leaf < sibling ? keccak256(abi.encodePacked(leaf, sibling)) : keccak256(abi.encodePacked(sibling, leaf));
    proof = new bytes32[](1);
    proof[0] = sibling;
    address payable[] memory recipients = new address payable[](1);
    recipients[0] = payable(seller);
    uint8[] memory ratios = new uint8[](1);
    ratios[0] = 100;
    vm.prank(seller);
    marketplace.registerSalePriceMerkleRoot(root, settlementCurrency, price, recipients, ratios);
  }

  function _buy(
    IERC721 nft,
    uint256 tokenId,
    address seller,
    address purchaser,
    address settlementCurrency,
    uint256 price,
    uint256 total,
    bytes32 root,
    bytes32[] memory proof
  ) private {
    vm.prank(purchaser);
    marketplace.buyWithMerkleProof{value: settlementCurrency == address(0) ? total : 0}(
      address(nft), tokenId, settlementCurrency, price, seller, root, proof, new bytes32[](0)
    );
  }

  function _balances(address settlementCurrency, address purchaser, address seller) private view returns (Balances memory) {
    return Balances({
      buyer: _balance(settlementCurrency, purchaser),
      seller: _balance(settlementCurrency, seller),
      royalty: _balance(settlementCurrency, royaltyReceiver),
      beneficiary: _balance(settlementCurrency, beneficiary)
    });
  }

  function _assertCredits(
    address settlementCurrency,
    address purchaser,
    address seller,
    Balances memory beforeSale,
    uint256 debit,
    uint256 sellerCredit,
    uint256 royaltyCredit,
    uint256 beneficiaryCredit
  ) private {
    assertEq(_balance(settlementCurrency, purchaser), beforeSale.buyer - debit, "buyer debit");
    assertEq(_balance(settlementCurrency, seller), beforeSale.seller + sellerCredit, "seller credit");
    assertEq(_balance(settlementCurrency, royaltyReceiver), beforeSale.royalty + royaltyCredit, "royalty credit");
    assertEq(_balance(settlementCurrency, beneficiary), beforeSale.beneficiary + beneficiaryCredit, "beneficiary credit");
  }

  function _assertNoSettlementFunds(address settlementCurrency, IERC721 nft) private {
    assertEq(_balance(settlementCurrency, address(marketplace)), 0, "marketplace retained funds");
    assertEq(_balance(settlementCurrency, address(payments)), 0, "payments retained funds");
    assertEq(_balance(settlementCurrency, address(erc20ApprovalManager)), 0, "currency manager retained funds");
    assertEq(_balance(settlementCurrency, address(erc721ApprovalManager)), 0, "NFT manager retained funds");
    assertEq(_balance(settlementCurrency, address(nft)), 0, "NFT retained funds");
    assertEq(address(marketplace).balance, 0);
    assertEq(address(payments).balance, 0);
    assertEq(payments.payments(creator), 0);
    assertEq(payments.payments(buyer), 0);
    assertEq(payments.payments(royaltyReceiver), 0);
    assertEq(payments.payments(beneficiary), 0);
  }

  function _balance(address settlementCurrency, address account) private view returns (uint256) {
    return settlementCurrency == address(0) ? account.balance : IERC20(settlementCurrency).balanceOf(account);
  }

  function _supply(IERC721 nft, bool isLazy) private view returns (uint256) {
    return isLazy ? LazySovereignBatchMint(address(nft)).totalSupply() : SovereignBatchMint(address(nft)).totalSupply();
  }
}
