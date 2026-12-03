// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import "forge-std/Test.sol";
import {IERC721} from "openzeppelin-contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "openzeppelin-contracts/token/ERC721/IERC721Receiver.sol";
import {SovereignBatchMint} from "../../../../../v2/token/ERC721/sovereign/SovereignBatchMint.sol";
import {LazySovereignBatchMint} from "../../../../../v2/token/ERC721/sovereign/LazySovereignBatchMint.sol";

contract CallbackTokenDelegate {
  function forward(IERC721 token, address recipient, uint256 tokenId) external {
    token.transferFrom(msg.sender, recipient, tokenId);
  }
}

contract ForwardingBatchReceiver is IERC721Receiver {
  CallbackTokenDelegate private delegate;
  address private recipient;
  bool public received;
  address public ownerDuringCallback;
  address public approvalDuringCallback;

  constructor(CallbackTokenDelegate _delegate, address _recipient) {
    delegate = _delegate;
    recipient = _recipient;
  }

  function onERC721Received(address, address, uint256 tokenId, bytes calldata) external returns (bytes4) {
    IERC721 token = IERC721(msg.sender);
    ownerDuringCallback = token.ownerOf(tokenId);
    approvalDuringCallback = token.getApproved(tokenId);
    received = true;
    token.approve(address(delegate), tokenId);
    delegate.forward(token, recipient, tokenId);
    return IERC721Receiver.onERC721Received.selector;
  }
}

contract RejectingBatchReceiver is IERC721Receiver {
  error ReceiverRejected();

  function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
    revert ReceiverRejected();
  }
}

contract SovereignBatchMintCallbacksTest is Test {
  address private constant CREATOR = address(0x101);
  address private constant HOLDER = address(0x102);
  address private constant BUYER = address(0x103);
  address private constant NEW_CREATOR = address(0x104);
  address private constant SPENDER = address(0x105);

  SovereignBatchMint private standard;
  LazySovereignBatchMint private lazy;
  ForwardingBatchReceiver private receiver;
  RejectingBatchReceiver private rejectingReceiver;

  function setUp() public {
    standard = new SovereignBatchMint();
    standard.init("Standard", "STD", CREATOR, 100);
    lazy = new LazySovereignBatchMint();
    lazy.init("Lazy", "LAZY", CREATOR, 100);
    receiver = new ForwardingBatchReceiver(new CallbackTokenDelegate(), BUYER);
    rejectingReceiver = new RejectingBatchReceiver();
  }

  function test_StandardHandoffMovesOnlyUnmaterializedTokens() public {
    vm.startPrank(CREATOR);
    standard.batchMint("ipfs://batch", 2);
    standard.transferFrom(CREATOR, HOLDER, 1);
    standard.transferOwnership(NEW_CREATOR);
    vm.stopPrank();

    assertEq(standard.ownerOf(1), HOLDER);
    assertEq(standard.ownerOf(2), NEW_CREATOR);
    assertEq(standard.totalSupply(), 2);
    vm.prank(CREATOR);
    vm.expectRevert();
    standard.transferFrom(NEW_CREATOR, CREATOR, 2);
    vm.prank(NEW_CREATOR);
    standard.transferFrom(NEW_CREATOR, BUYER, 2);
    assertEq(standard.ownerOf(2), BUYER);
    vm.prank(HOLDER);
    standard.transferFrom(HOLDER, BUYER, 1);
    assertEq(standard.ownerOf(1), BUYER);
  }

  function test_StandardHandoffPreservesMaterializedHolderApproval() public {
    vm.startPrank(CREATOR);
    standard.batchMint("ipfs://batch", 1);
    standard.transferFrom(CREATOR, HOLDER, 1);
    vm.stopPrank();
    vm.prank(HOLDER);
    standard.approve(SPENDER, 1);
    vm.prank(CREATOR);
    standard.transferOwnership(NEW_CREATOR);
    vm.prank(SPENDER);
    standard.transferFrom(HOLDER, BUYER, 1);
    assertEq(standard.ownerOf(1), BUYER);
    assertEq(standard.getApproved(1), address(0));
  }

  function test_StandardSafeMintAllowsApprovedTransferDuringReceiverCallback() public {
    vm.prank(CREATOR);
    standard.mintTo("ipfs://single", address(receiver), address(0));
    assertTrue(receiver.received());
    assertEq(receiver.ownerDuringCallback(), address(receiver));
    assertEq(receiver.approvalDuringCallback(), address(0));
    assertEq(standard.ownerOf(1), BUYER);
    assertEq(standard.getApproved(1), address(0));
    assertEq(standard.totalSupply(), 1);
    (address royaltyReceiver, uint256 amount) = standard.royaltyInfo(1, 100);
    assertEq(royaltyReceiver, CREATOR);
    assertEq(amount, 10);
  }

  function test_StandardSafeBatchTransferClearsOldApprovalBeforeCallback() public {
    vm.startPrank(CREATOR);
    standard.batchMint("ipfs://batch", 1);
    standard.approve(SPENDER, 1);
    vm.stopPrank();
    vm.prank(SPENDER);
    standard.safeTransferFrom(CREATOR, address(receiver), 1);
    assertEq(receiver.ownerDuringCallback(), address(receiver));
    assertEq(receiver.approvalDuringCallback(), address(0));
    assertEq(standard.ownerOf(1), BUYER);
    assertEq(standard.totalSupply(), 1);
  }

  function test_LazySafeFirstTransferMaterializesOnlyOnceAcrossCallbackTransfer() public {
    vm.startPrank(CREATOR);
    lazy.prepareMint("ipfs://batch", 1);
    lazy.setApprovalForAll(SPENDER, true);
    vm.stopPrank();
    vm.prank(SPENDER);
    lazy.safeTransferFrom(CREATOR, address(receiver), 1);
    assertTrue(receiver.received());
    assertEq(receiver.ownerDuringCallback(), address(receiver));
    assertEq(receiver.approvalDuringCallback(), address(0));
    assertEq(lazy.ownerOf(1), BUYER);
    assertEq(lazy.getApproved(1), address(0));
    assertEq(lazy.totalSupply(), 1);
  }

  function test_RejectedStandardMintRollsBackOwnershipSupplyAndTokenId() public {
    vm.prank(CREATOR);
    vm.expectRevert(RejectingBatchReceiver.ReceiverRejected.selector);
    standard.mintTo("ipfs://single", address(rejectingReceiver), address(0));
    assertEq(standard.totalSupply(), 0);
    vm.expectRevert();
    standard.ownerOf(1);
    vm.prank(CREATOR);
    standard.mintTo("ipfs://retry", BUYER, address(0));
    assertEq(standard.ownerOf(1), BUYER);
    assertEq(standard.totalSupply(), 1);
  }

  function test_RejectedLazyFirstTransferRollsBackMaterializationAndApproval() public {
    vm.startPrank(CREATOR);
    lazy.prepareMint("ipfs://batch", 1);
    lazy.approve(SPENDER, 1);
    vm.stopPrank();
    vm.prank(SPENDER);
    vm.expectRevert(RejectingBatchReceiver.ReceiverRejected.selector);
    lazy.safeTransferFrom(CREATOR, address(rejectingReceiver), 1);
    assertEq(lazy.ownerOf(1), CREATOR);
    assertEq(lazy.totalSupply(), 0);
    assertEq(lazy.getApproved(1), SPENDER);
    vm.prank(SPENDER);
    lazy.safeTransferFrom(CREATOR, BUYER, 1);
    assertEq(lazy.ownerOf(1), BUYER);
    assertEq(lazy.getApproved(1), address(0));
    assertEq(lazy.totalSupply(), 1);
  }

  function test_LazyRenunciationInvalidatesOnlyReservedApprovals() public {
    vm.startPrank(CREATOR);
    lazy.prepareMint("ipfs://batch", 2);
    lazy.transferFrom(CREATOR, HOLDER, 1);
    lazy.approve(SPENDER, 2);
    vm.stopPrank();
    vm.prank(HOLDER);
    lazy.approve(SPENDER, 1);
    vm.prank(CREATOR);
    lazy.renounceOwnership();

    assertEq(lazy.owner(), address(0));
    assertEq(lazy.ownerOf(2), address(0));
    assertEq(lazy.getApproved(2), address(0));
    vm.prank(SPENDER);
    vm.expectRevert();
    lazy.transferFrom(CREATOR, BUYER, 2);
    assertEq(lazy.getApproved(1), SPENDER);
    vm.prank(SPENDER);
    lazy.transferFrom(HOLDER, BUYER, 1);
    assertEq(lazy.ownerOf(1), BUYER);
    assertEq(lazy.totalSupply(), 1);
  }
}
