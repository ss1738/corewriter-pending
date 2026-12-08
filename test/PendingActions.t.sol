// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {CoreWriterLib} from "@hyper-evm-lib/src/CoreWriterLib.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";
import {CoreSimulatorLib} from "@hyper-evm-lib/test/simulation/CoreSimulatorLib.sol";
import {PendingActions} from "../src/PendingActions.sol";

// Example only: check for a spot send by watching our balance, one send at a time.
// Incoming transfers can hide a debit. A late send can look like the current one.
// Don't use this balance check in production.
contract SpotSender {
    using PendingActions for PendingActions.Tracker;

    // Arbitrary timeout, not a HyperCore guarantee.
    uint256 public constant TIMEOUT = 60;

    error NotOwner();
    error ZeroAmount();
    error SendAlreadyPending(uint256 id);
    error NothingPending();
    error UnresolvedAction(uint256 id);

    address public immutable owner = msg.sender;
    PendingActions.Tracker private tracker;
    uint256 public pendingId;
    // No reset: a timeout doesn't cancel the send or make this balance safe to reuse.
    uint256 public unresolvedId;
    uint64 private token;
    uint64 private amount;
    uint64 private balBefore;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function send(address to, uint64 _token, uint64 _amount) external onlyOwner returns (uint256 id) {
        if (unresolvedId != 0) revert UnresolvedAction(unresolvedId);
        if (pendingId != 0) revert SendAlreadyPending(pendingId);
        if (_amount == 0) revert ZeroAmount(); // 0 would "settle" instantly
        token = _token;
        amount = _amount;
        balBefore = _spotBal(_token);
        id = pendingId = tracker.record();
        // HyperCore processes the send later.
        CoreWriterLib.spotSend(to, _token, _amount);
    }

    // False means no debit observed yet.
    function checkSettled() public returns (bool settled) {
        if (pendingId == 0) revert NothingPending();
        settled = uint256(_spotBal(token)) + amount <= balBefore;
        if (settled) {
            tracker.markSettled(pendingId);
            pendingId = 0;
        }
    }

    function expire() external onlyOwner {
        if (checkSettled()) return; // one last look
        tracker.markExpired(pendingId, TIMEOUT);
        unresolvedId = pendingId;
        pendingId = 0;
    }

    function isPending(uint256 id) external view returns (bool) {
        return tracker.isPending(id);
    }

    function status(uint256 id) external view returns (PendingActions.Status) {
        return tracker.actions[id].status;
    }

    function _spotBal(uint64 _token) private view returns (uint64) {
        return PrecompileLib.spotBalance(address(this), _token).total;
    }
}

contract PendingActionsTest is Test {
    uint64 constant HYPE = 150; // token index
    uint64 constant START_BAL = 10e8;

    SpotSender sender;
    address bob = makeAddr("bob");

    function setUp() public {
        CoreSimulatorLib.init().setUseRealL1Read(false); // offline
        sender = new SpotSender();
        CoreSimulatorLib.forceAccountActivation(address(sender));
        CoreSimulatorLib.forceAccountActivation(bob);
        CoreSimulatorLib.forceSpotBalance(address(sender), HYPE, START_BAL);
    }

    function test_settles() public {
        vm.expectEmit(true, false, false, true, address(sender));
        emit PendingActions.ActionRecorded(1);
        uint256 id = sender.send(bob, HYPE, 1e8);

        // nothing has run on core yet
        assertTrue(sender.isPending(id));
        assertFalse(sender.checkSettled());

        CoreSimulatorLib.nextBlock();

        vm.expectEmit(true, false, false, true, address(sender));
        emit PendingActions.ActionSettled(id);
        assertTrue(sender.checkSettled());
        assertFalse(sender.isPending(id));
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Settled));
        assertEq(PrecompileLib.spotBalance(bob, HYPE).total, 1e8);
    }

    function test_silentFailThenTimeout() public {
        // more than we have. the evm call still goes through fine
        uint256 id = sender.send(bob, HYPE, START_BAL + 1);
        CoreSimulatorLib.nextBlock();

        assertEq(PrecompileLib.spotBalance(bob, HYPE).total, 0);
        assertFalse(sender.checkSettled());
        assertTrue(sender.isPending(id));

        vm.expectPartialRevert(PendingActions.TooEarlyToExpire.selector);
        sender.expire();

        vm.warp(block.timestamp + sender.TIMEOUT());
        vm.expectEmit(true, false, false, true, address(sender));
        emit PendingActions.ActionExpired(id);
        sender.expire();

        assertFalse(sender.isPending(id));
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Expired));
        assertEq(sender.unresolvedId(), id);
    }

    // Expiry leaves the old send unresolved, even if a debit appears later.
    function test_lateDebitCannotReopenSender() public {
        uint256 id = sender.send(bob, HYPE, START_BAL + 1);
        vm.warp(block.timestamp + sender.TIMEOUT());
        sender.expire();

        vm.expectRevert(abi.encodeWithSelector(SpotSender.UnresolvedAction.selector, id));
        sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.forceSpotBalance(address(sender), HYPE, START_BAL - 1e8);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(abi.encodeWithSelector(SpotSender.UnresolvedAction.selector, id));
        sender.send(bob, HYPE, 1e8);
        vm.expectRevert(SpotSender.NothingPending.selector);
        sender.checkSettled();
        assertEq(sender.unresolvedId(), id);
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Expired));
    }

    function test_reverts() public {
        vm.expectRevert(SpotSender.NothingPending.selector);
        sender.checkSettled();

        vm.expectRevert(SpotSender.ZeroAmount.selector);
        sender.send(bob, HYPE, 0);

        vm.prank(bob);
        vm.expectRevert(SpotSender.NotOwner.selector);
        sender.send(bob, HYPE, 1e8);

        uint256 id = sender.send(bob, HYPE, 1e8);
        vm.expectRevert(abi.encodeWithSelector(SpotSender.SendAlreadyPending.selector, id));
        sender.send(bob, HYPE, 1e8);

        vm.prank(bob);
        vm.expectRevert(SpotSender.NotOwner.selector);
        sender.expire();
    }

    function test_expireChecksFirst() public {
        uint256 id = sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.nextBlock();
        vm.warp(block.timestamp + sender.TIMEOUT());

        vm.expectEmit(true, false, false, true, address(sender));
        emit PendingActions.ActionSettled(id);
        sender.expire();

        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Settled));
        assertEq(sender.unresolvedId(), 0);
    }

    function test_noEventWhileWaiting() public {
        sender.send(bob, HYPE, 1e8);
        vm.recordLogs();
        assertFalse(sender.checkSettled());
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_nextRecordUsesNextId() public {
        sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.nextBlock();
        assertTrue(sender.checkSettled());
        vm.expectEmit(true, false, false, true, address(sender));
        emit PendingActions.ActionRecorded(2);
        assertEq(sender.send(bob, HYPE, 1e8), 2);
    }

    function test_incomingTransferHidesCompletedSend() public {
        uint256 id = sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.nextBlock();
        assertEq(PrecompileLib.spotBalance(bob, HYPE).total, 1e8);
        CoreSimulatorLib.forceSpotBalance(address(sender), HYPE, START_BAL);
        assertFalse(sender.checkSettled());
        vm.warp(block.timestamp + sender.TIMEOUT());
        sender.expire();
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Expired));
        assertEq(sender.unresolvedId(), id);
    }

    function test_unrelatedDebitFalselySettlesSend() public {
        uint256 id = sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.forceSpotBalance(address(sender), HYPE, START_BAL - 1e8);
        vm.prank(bob);
        assertTrue(sender.checkSettled());
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Settled));
        assertEq(PrecompileLib.spotBalance(bob, HYPE).total, 0);
        assertEq(sender.unresolvedId(), 0);
    }
}
