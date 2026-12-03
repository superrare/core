// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Test} from "forge-std/Test.sol";
import {SovereignBatchMint} from "../../../../../v2/token/ERC721/sovereign/SovereignBatchMint.sol";
import {LazySovereignBatchMint} from "../../../../../v2/token/ERC721/sovereign/LazySovereignBatchMint.sol";

interface IV2SovereignModelToken {
  function owner() external view returns (address);
  function ownerOf(uint256 id) external view returns (address);
  function balanceOf(address account) external view returns (uint256);
  function getApproved(uint256 id) external view returns (address);
  function isApprovedForAll(address holder, address operator) external view returns (bool);
  function approve(address operator, uint256 id) external;
  function setApprovalForAll(address operator, bool approved) external;
  function transferFrom(address from, address to, uint256 id) external;
  function transferOwnership(address nextOwner) external;
  function burn(uint256 id) external;
  function totalSupply() external view returns (uint256);
  function getBatchCount() external view returns (uint256);
  function getBatchInfo(uint256 index) external view returns (uint256, uint256, string memory);
}

contract SovereignV2ModelHandler is Test {
  struct TokenState {
    address holder;
    address approval;
    uint256 approvalEpoch;
    bool alive;
    bool materialized;
    bool batch;
    uint8 firstTransfers;
  }

  uint256 public constant TOKEN_CAP = 16;
  uint256 private constant BATCH_CAP = 8;
  address private constant TOKEN_DELEGATE = address(0x201);
  address private constant BLANKET_OPERATOR = address(0x202);
  address private constant OUTSIDER = address(0xDEAD);

  IV2SovereignModelToken public immutable token;
  bool public immutable lazy;
  address[4] private holders = [address(0x101), address(0x102), address(0x103), address(0x104)];
  mapping(uint256 => TokenState) private model;
  mapping(address => bool) private blanketApproval;
  uint256[] private batchStarts;
  uint256[] private batchEnds;
  address public collectionOwner = address(0x101);
  uint256 public collectionEpoch;
  uint256 public issued;
  bool public unexpectedCallResult;
  bool public transitionMismatch;
  bytes4 public firstUnexpectedSelector;

  constructor(IV2SovereignModelToken _token, bool _lazy) {
    token = _token;
    lazy = _lazy;
  }

  function issueBatch(uint256 quantitySeed) external {
    if (issued == TOKEN_CAP || batchStarts.length == BATCH_CAP) return;
    uint256 quantity = 1 + quantitySeed % 4;
    if (quantity > TOKEN_CAP - issued) quantity = TOKEN_CAP - issued;
    if (!_call(collectionOwner, _issueData(quantity), true)) return;
    batchStarts.push(issued + 1);
    batchEnds.push(issued + quantity);
    for (uint256 i = 0; i < quantity; i++) {
      issued++;
      model[issued] = TokenState(collectionOwner, address(0), collectionEpoch, true, false, true, 0);
    }
  }

  function issueZeroRoyalty(uint256 receiverSeed) external {
    if (lazy || issued == TOKEN_CAP) return;
    address receiver = holders[receiverSeed % holders.length];
    bytes memory data = abi.encodeCall(SovereignBatchMint.mintTo, ("ipfs://single", receiver, address(0)));
    if (!_call(collectionOwner, data, true)) return;
    issued++;
    model[issued] = TokenState(receiver, address(0), collectionEpoch, true, true, false, 0);
  }

  function transfer(uint256 tokenSeed, uint256 receiverSeed, uint256 modeSeed) external {
    uint256 id = _liveId(tokenSeed);
    if (id == 0) return;
    TokenState storage state = model[id];
    address from = state.holder;
    address to = _differentHolder(from, receiverSeed);
    address caller = _authorize(id, modeSeed % 3);
    uint256 supplyBefore = token.totalSupply();
    bool firstTransfer = !state.materialized;
    if (!_call(caller, abi.encodeCall(token.transferFrom, (from, to, id)), true)) return;
    state.holder = to;
    state.approval = address(0);
    state.approvalEpoch = collectionEpoch;
    if (firstTransfer) {
      state.materialized = true;
      state.firstTransfers++;
    }
    uint256 expectedIncrease = lazy && firstTransfer ? 1 : 0;
    if (token.totalSupply() != supplyBefore + expectedIncrease) transitionMismatch = true;
    (bool approvalQuerySucceeded, bytes memory approvalResult) =
      address(token).staticcall(abi.encodeCall(token.getApproved, (id)));
    if (!approvalQuerySucceeded || approvalResult.length != 32 || abi.decode(approvalResult, (address)) != address(0)) {
      transitionMismatch = true;
    }
  }

  function approval(uint256 tokenSeed, bool blanket, bool revoke) external {
    uint256 id = _liveId(tokenSeed);
    if (id == 0) return;
    address holder = model[id].holder;
    address operator = blanket ? BLANKET_OPERATOR : TOKEN_DELEGATE;
    bool success = blanket ? _setBlanket(holder, !revoke) : _setTokenApproval(id, revoke ? address(0) : operator);
    if (!success || !revoke) return;
    // The two delegate roles are disjoint, so the other approval mode cannot authorize this call.
    _call(operator, abi.encodeCall(token.transferFrom, (holder, _differentHolder(holder, 0), id)), false);
  }

  function burn(uint256 tokenSeed, uint256 modeSeed) external {
    uint256 id = _liveId(tokenSeed);
    if (id == 0) return;
    TokenState storage state = model[id];
    uint256 mode = modeSeed % 3;
    address caller = _authorize(id, mode);
    if ((!lazy || !state.materialized) && mode != 0) {
      _call(caller, abi.encodeCall(token.burn, (id)), false);
      caller = state.holder;
    }
    if (!_call(caller, abi.encodeCall(token.burn, (id)), true)) return;
    state.alive = false;
    state.approval = address(0);
  }

  function handoff(uint256 ownerSeed) external {
    address previousOwner = collectionOwner;
    address nextOwner = _differentHolder(previousOwner, ownerSeed);
    if (!_call(previousOwner, abi.encodeCall(token.transferOwnership, (nextOwner)), true)) return;
    collectionOwner = nextOwner;
    collectionEpoch++;
    for (uint256 id = 1; id <= issued; id++) {
      TokenState storage state = model[id];
      if (!state.alive || state.materialized) continue;
      state.holder = nextOwner;
      _call(previousOwner, abi.encodeCall(token.transferFrom, (nextOwner, previousOwner, id)), false);
      _call(previousOwner, abi.encodeCall(token.burn, (id)), false);
      if (lazy && state.approval != address(0)) {
        _call(state.approval, abi.encodeCall(token.transferFrom, (nextOwner, previousOwner, id)), false);
      }
    }
  }

  function probeOutsider(uint256 tokenSeed) external {
    uint256 id = _liveId(tokenSeed);
    if (id != 0) {
      _call(OUTSIDER, abi.encodeCall(token.approve, (OUTSIDER, id)), false);
      _call(OUTSIDER, abi.encodeCall(token.transferFrom, (model[id].holder, OUTSIDER, id)), false);
      _call(OUTSIDER, abi.encodeCall(token.burn, (id)), false);
    }
    _call(OUTSIDER, _issueData(1), false);
    _call(OUTSIDER, abi.encodeCall(token.transferOwnership, (OUTSIDER)), false);
  }

  function probeMissing(uint256 tokenSeed) external {
    _probeMissing(0);
    _probeMissing(issued + 1);
    if (issued == 0) return;
    uint256 start = tokenSeed % issued;
    for (uint256 offset = 0; offset < issued; offset++) {
      uint256 id = 1 + (start + offset) % issued;
      if (!model[id].alive) {
        _probeMissing(id);
        return;
      }
    }
  }

  function assertModel() external {
    assertFalse(unexpectedCallResult, "handler call had unexpected success/revert");
    assertFalse(transitionMismatch, "transfer did not clear approval or materialized twice");
    assertEq(token.owner(), collectionOwner, "collection owner");
    assertEq(token.getBatchCount(), batchStarts.length, "batch count");
    uint256 supply;
    uint256[4] memory balances;
    for (uint256 id = 1; id <= issued; id++) {
      TokenState storage state = model[id];
      if (!state.alive) {
        _assertMissing(id);
        continue;
      }
      assertEq(token.ownerOf(id), state.holder, "independent owner model");
      address expectedApproval = state.approval;
      if (lazy && !state.materialized && state.approvalEpoch != collectionEpoch) expectedApproval = address(0);
      assertEq(token.getApproved(id), expectedApproval, "approval epoch/model");
      assertLe(state.firstTransfers, 1, "first transfer at most once");
      if (state.batch) assertEq(uint256(state.firstTransfers), state.materialized ? 1 : 0);
      if (!lazy || state.materialized) supply++;
      if (state.materialized) {
        for (uint256 i = 0; i < holders.length; i++) {
          if (state.holder == holders[i]) balances[i]++;
        }
      }
    }
    assertEq(token.totalSupply(), supply, "live issued/materialized supply");
    // ERC721 balances count materialized ownership, not virtual batch ownership.
    for (uint256 i = 0; i < holders.length; i++) {
      assertEq(token.balanceOf(holders[i]), balances[i], "materialized holder balance");
      assertEq(token.isApprovedForAll(holders[i], BLANKET_OPERATOR), blanketApproval[holders[i]]);
      assertFalse(token.isApprovedForAll(holders[i], OUTSIDER));
    }
    assertEq(token.balanceOf(TOKEN_DELEGATE), 0);
    assertEq(token.balanceOf(BLANKET_OPERATOR), 0);
    assertEq(token.balanceOf(OUTSIDER), 0);
    for (uint256 i = 0; i < batchStarts.length; i++) {
      (uint256 start, uint256 end, ) = token.getBatchInfo(i);
      assertEq(start, batchStarts[i]);
      assertEq(end, batchEnds[i]);
    }
    _assertMissing(0);
    _assertMissing(issued + 1);
  }

  function _authorize(uint256 id, uint256 mode) private returns (address) {
    if (mode == 1) {
      _setTokenApproval(id, TOKEN_DELEGATE);
      return TOKEN_DELEGATE;
    }
    if (mode == 2) {
      _setBlanket(model[id].holder, true);
      return BLANKET_OPERATOR;
    }
    return model[id].holder;
  }

  function _setTokenApproval(uint256 id, address operator) private returns (bool) {
    if (!_call(model[id].holder, abi.encodeCall(token.approve, (operator, id)), true)) return false;
    model[id].approval = operator;
    model[id].approvalEpoch = collectionEpoch;
    return true;
  }

  function _setBlanket(address holder, bool approved) private returns (bool) {
    if (!_call(holder, abi.encodeCall(token.setApprovalForAll, (BLANKET_OPERATOR, approved)), true)) return false;
    blanketApproval[holder] = approved;
    return true;
  }

  function _probeMissing(uint256 id) private {
    _call(collectionOwner, abi.encodeCall(token.approve, (TOKEN_DELEGATE, id)), false);
    _call(collectionOwner, abi.encodeCall(token.transferFrom, (collectionOwner, holders[1], id)), false);
    // Lazy cancellation is idempotent for an already canceled/burned batch ID.
    bool canCancelAgain = lazy && id > 0 && id <= issued && model[id].batch && !model[id].alive;
    uint256 supplyBefore = token.totalSupply();
    _call(collectionOwner, abi.encodeCall(token.burn, (id)), canCancelAgain);
    if (token.totalSupply() != supplyBefore) transitionMismatch = true;
    _call(TOKEN_DELEGATE, abi.encodeCall(token.transferFrom, (collectionOwner, holders[1], id)), false);
    _call(BLANKET_OPERATOR, abi.encodeCall(token.burn, (id)), false);
  }

  function _assertMissing(uint256 id) private {
    (bool ownerExists, ) = address(token).staticcall(abi.encodeCall(token.ownerOf, (id)));
    (bool approvalExists, ) = address(token).staticcall(abi.encodeCall(token.getApproved, (id)));
    assertFalse(ownerExists, "missing/burned owner query succeeded");
    assertFalse(approvalExists, "missing/burned approval query succeeded");
  }

  function _liveId(uint256 seed) private view returns (uint256) {
    if (issued == 0) return 0;
    uint256 start = seed % issued;
    for (uint256 offset = 0; offset < issued; offset++) {
      uint256 id = 1 + (start + offset) % issued;
      if (model[id].alive) return id;
    }
    return 0;
  }

  function _differentHolder(address from, uint256 seed) private view returns (address) {
    uint256 index = seed % holders.length;
    if (holders[index] == from) index = (index + 1) % holders.length;
    return holders[index];
  }

  function _issueData(uint256 quantity) private view returns (bytes memory) {
    return lazy
      ? abi.encodeCall(LazySovereignBatchMint.prepareMint, ("ipfs://batch", quantity))
      : abi.encodeCall(SovereignBatchMint.batchMint, ("ipfs://batch", quantity));
  }

  function _call(address caller, bytes memory data, bool shouldSucceed) private returns (bool success) {
    vm.prank(caller);
    (success, ) = address(token).call(data);
    // Keep the failure outside the reverted call. Default invariant fail_on_revert=false must not hide it.
    if (success != shouldSucceed) {
      if (!unexpectedCallResult) {
        bytes4 selector;
        assembly {
          selector := mload(add(data, 32))
        }
        firstUnexpectedSelector = selector;
      }
      unexpectedCallResult = true;
    }
  }
}

abstract contract SovereignV2InvariantBase is StdInvariant, Test {
  SovereignV2ModelHandler internal handler;

  function _lazy() internal pure virtual returns (bool);

  function setUp() public {
    bool lazy = _lazy();
    address deployed;
    if (lazy) {
      LazySovereignBatchMint instance = new LazySovereignBatchMint();
      instance.init("Lazy model", "LM", address(0x101), 16);
      deployed = address(instance);
    } else {
      SovereignBatchMint instance = new SovereignBatchMint();
      instance.init("Standard model", "SM", address(0x101), 16);
      deployed = address(instance);
    }
    handler = new SovereignV2ModelHandler(IV2SovereignModelToken(deployed), lazy);
    // Seed live virtual, materialized and burned IDs before randomized transitions.
    handler.issueBatch(3);
    handler.issueBatch(1);
    handler.transfer(0, 1, 1);
    handler.transfer(0, 2, 2);
    handler.transfer(1, 3, 2);
    handler.burn(1, 1);
    handler.approval(3, false, false);
    handler.approval(0, false, false);
    handler.handoff(1);
    handler.handoff(0);
    handler.burn(2, 2);
    handler.approval(4, false, false);
    handler.approval(4, false, true);
    handler.approval(0, true, false);
    handler.approval(0, true, true);
    if (!lazy) handler.issueZeroRoyalty(2);
    handler.probeMissing(2);
    handler.probeOutsider(0);
    handler.assertModel();

    targetContract(address(handler));
    bytes4[] memory selectors = new bytes4[](lazy ? 7 : 8);
    selectors[0] = SovereignV2ModelHandler.issueBatch.selector;
    selectors[1] = SovereignV2ModelHandler.transfer.selector;
    selectors[2] = SovereignV2ModelHandler.approval.selector;
    selectors[3] = SovereignV2ModelHandler.burn.selector;
    selectors[4] = SovereignV2ModelHandler.handoff.selector;
    selectors[5] = SovereignV2ModelHandler.probeOutsider.selector;
    selectors[6] = SovereignV2ModelHandler.probeMissing.selector;
    if (!lazy) selectors[7] = SovereignV2ModelHandler.issueZeroRoyalty.selector;
    targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
  }

  function invariant_ownershipSupplyApprovalsAndBurnsMatchIndependentModel() public {
    handler.assertModel();
  }
}

contract StandardSovereignV2InvariantTest is SovereignV2InvariantBase {
  function _lazy() internal pure override returns (bool) {
    return false;
  }
}

contract LazySovereignV2InvariantTest is SovereignV2InvariantBase {
  function _lazy() internal pure override returns (bool) {
    return true;
  }
}

contract SovereignV2BatchFuzzTest is Test {
  address private constant CREATOR = address(0x101);
  address private constant NEXT_OWNER = address(0x102);
  address private constant HOLDER = address(0x103);
  address private constant RECEIVER = address(0x104);
  address private constant DELEGATE = address(0x201);

  SovereignBatchMint private standardToken;
  LazySovereignBatchMint private lazyToken;

  function setUp() public {
    standardToken = new SovereignBatchMint();
    lazyToken = new LazySovereignBatchMint();
  }

  function testFuzz_BoundedBatchQuantitiesAndApprovalModes(
    bool lazy,
    uint8 batchSeed,
    uint8 quantitySeed,
    uint8 modeSeed
  ) public {
    uint256 batches = 1 + uint256(batchSeed) % 4;
    uint256 quantity = 1 + uint256(quantitySeed) % 4;
    uint256 cap = batches * quantity;
    IV2SovereignModelToken token = _deploy(lazy, cap);
    for (uint256 i = 0; i < batches; i++) {
      _issue(token, lazy, quantity);
      (uint256 start, uint256 end, ) = token.getBatchInfo(i);
      assertEq(start, i * quantity + 1);
      assertEq(end, (i + 1) * quantity);
      assertEq(token.ownerOf(start), CREATOR);
      assertEq(token.ownerOf(end), CREATOR);
    }
    assertEq(token.getBatchCount(), batches);
    assertEq(token.totalSupply(), lazy ? 0 : cap);
    _expectIssueRevert(token, lazy, 1);
    if (lazy) _expectIssueRevert(token, true, 0);

    uint256 id = 1 + uint256(quantitySeed) % cap;
    address caller = _approveMode(token, CREATOR, id, uint256(modeSeed) % 3);
    vm.prank(caller);
    token.transferFrom(CREATOR, HOLDER, id);
    assertEq(token.ownerOf(id), HOLDER);
    assertEq(token.getApproved(id), address(0));
    assertEq(token.balanceOf(HOLDER), 1);
    assertEq(token.balanceOf(CREATOR), 0);
    assertEq(token.totalSupply(), lazy ? 1 : cap);

    caller = _approveMode(token, HOLDER, id, (uint256(modeSeed) + 1) % 3);
    vm.prank(caller);
    token.transferFrom(HOLDER, RECEIVER, id);
    assertEq(token.ownerOf(id), RECEIVER);
    assertEq(token.getApproved(id), address(0));
    assertEq(token.balanceOf(HOLDER), 0);
    assertEq(token.balanceOf(RECEIVER), 1);
    assertEq(token.totalSupply(), lazy ? 1 : cap, "second transfer must not mint again");
  }

  function testFuzz_BatchCountBoundaryAndReservedTransfers(bool lazy, uint8 batchSeed, uint8 modeSeed) public {
    uint256 batches = 99 + uint256(batchSeed) % 2;
    IV2SovereignModelToken token = _deploy(lazy, 104);
    for (uint256 i = 0; i < batches; i++) _issue(token, lazy, 1);
    assertEq(token.getBatchCount(), batches);
    assertEq(token.ownerOf(1), CREATOR);
    assertEq(token.ownerOf(batches), CREATOR);
    address caller = _approveMode(token, CREATOR, batches, uint256(modeSeed) % 3);
    vm.prank(caller);
    token.transferFrom(CREATOR, HOLDER, batches);
    assertEq(token.ownerOf(batches), HOLDER);
    assertEq(token.getApproved(batches), address(0));
    assertEq(token.balanceOf(HOLDER), 1);
    assertEq(token.totalSupply(), lazy ? 1 : batches);
    if (batches == 99) _issue(token, lazy, 1);
    assertEq(token.getBatchCount(), 100);
    _expectIssueRevert(token, lazy, 1);
    assertEq(token.totalSupply(), lazy ? 1 : 100);
    assertEq(token.ownerOf(batches), HOLDER);
    vm.expectRevert();
    token.ownerOf(101);
    vm.expectRevert();
    token.getApproved(101);
  }

  function testFuzz_ZeroRoyaltyMintTransfersAndBurns(uint8 modeSeed, uint8 holderSeed) public {
    IV2SovereignModelToken token = _deploy(false, 2);
    address holder = holderSeed % 2 == 0 ? HOLDER : NEXT_OWNER;
    vm.prank(CREATOR);
    SovereignBatchMint(address(token)).mintTo("ipfs://zero-royalty", holder, address(0));
    assertEq(token.ownerOf(1), holder);
    address caller = _approveMode(token, holder, 1, uint256(modeSeed) % 3);
    vm.prank(caller);
    token.transferFrom(holder, RECEIVER, 1);
    assertEq(token.ownerOf(1), RECEIVER);
    assertEq(token.getApproved(1), address(0));
    vm.prank(RECEIVER);
    token.burn(1);
    assertEq(token.totalSupply(), 0);
    vm.prank(CREATOR);
    SovereignBatchMint(address(token)).mintTo("ipfs://next", holder, address(0));
    assertEq(token.ownerOf(2), holder);
    vm.expectRevert();
    token.ownerOf(1);
    vm.expectRevert();
    token.getApproved(1);
  }

  function _deploy(bool lazy, uint256 cap) private returns (IV2SovereignModelToken token) {
    if (lazy) {
      lazyToken.init("Lazy fuzz", "LF", CREATOR, cap);
      token = IV2SovereignModelToken(address(lazyToken));
    } else {
      standardToken.init("Standard fuzz", "SF", CREATOR, cap);
      token = IV2SovereignModelToken(address(standardToken));
    }
  }

  function _issue(IV2SovereignModelToken token, bool lazy, uint256 quantity) private {
    vm.prank(CREATOR);
    if (lazy) LazySovereignBatchMint(address(token)).prepareMint("ipfs://batch", quantity);
    else SovereignBatchMint(address(token)).batchMint("ipfs://batch", quantity);
  }

  function _expectIssueRevert(IV2SovereignModelToken token, bool lazy, uint256 quantity) private {
    vm.prank(CREATOR);
    vm.expectRevert();
    if (lazy) LazySovereignBatchMint(address(token)).prepareMint("ipfs://batch", quantity);
    else SovereignBatchMint(address(token)).batchMint("ipfs://batch", quantity);
  }

  function _approveMode(
    IV2SovereignModelToken token,
    address holder,
    uint256 id,
    uint256 mode
  ) private returns (address) {
    if (mode == 0) return holder;
    vm.prank(holder);
    if (mode == 1) token.approve(DELEGATE, id);
    else token.setApprovalForAll(DELEGATE, true);
    return DELEGATE;
  }
}
