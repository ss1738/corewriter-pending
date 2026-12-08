// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {CoreWriterLib} from "@hyper-evm-lib/src/CoreWriterLib.sol";
import {PrecompileLib} from "@hyper-evm-lib/src/PrecompileLib.sol";
import {CoreSimulatorLib} from "@hyper-evm-lib/test/simulation/CoreSimulatorLib.sol";
import {PendingActions} from "../src/PendingActions.sol";

// Example: send spot tokens, then watch our own balance to see if it went.
// Only one send at a time, otherwise you can't tell which one moved the balance.
// Even then it's a guess. Money coming in can hide the debit, and an old send that lands
// late looks the same as the new one. It's an example, don't ship it.
contract SpotSender {
    using PendingActions for PendingActions.Tracker;

    // 60s is made up, nothing in HyperCore promises it
    uint256 public constant TIMEOUT = 60;

    error NotOwner();
    error ZeroAmount();
    error SendAlreadyPending(uint256 id);
    error NothingPending();

    address public immutable owner = msg.sender;
    PendingActions.Tracker private tracker;
    uint256 public pendingId;
    uint64 private token;
    uint64 private amount;
    uint64 private balBefore;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function send(address to, uint64 _token, uint64 _amount) external onlyOwner returns (uint256 id) {
        if (pendingId != 0) revert SendAlreadyPending(pendingId);
        if (_amount == 0) revert ZeroAmount(); // 0 would "settle" instantly
        token = _token;
        amount = _amount;
        balBefore = _spotBal(_token);
        id = pendingId = tracker.record();
        // not reverting here doesn't mean it was sent
        CoreWriterLib.spotSend(to, _token, _amount);
    }

    // false = haven't seen it yet, which isn't the same as failed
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
        tracker.markRejected(pendingId, TIMEOUT);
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
        uint256 id = sender.send(bob, HYPE, 1e8);

        // nothing has run on core yet
        assertTrue(sender.isPending(id));
        assertFalse(sender.checkSettled());

        CoreSimulatorLib.nextBlock();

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

        vm.expectPartialRevert(PendingActions.TooEarlyToReject.selector);
        sender.expire();

        vm.warp(block.timestamp + sender.TIMEOUT());
        sender.expire();

        assertFalse(sender.isPending(id));
        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Rejected));
    }

    // the catch: giving up on a send doesn't stop it landing later
    function test_lateDebitFoolsNextSend() public {
        sender.send(bob, HYPE, START_BAL + 1);
        vm.warp(block.timestamp + sender.TIMEOUT());
        sender.expire();

        uint256 next = sender.send(bob, HYPE, 1e8);
        CoreSimulatorLib.forceSpotBalance(address(sender), HYPE, START_BAL - 1e8); // fake the late one

        assertTrue(sender.checkSettled()); // wrong! the second send never ran
        assertEq(uint8(sender.status(next)), uint8(PendingActions.Status.Settled));
        assertEq(PrecompileLib.spotBalance(bob, HYPE).total, 0);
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

        sender.expire();

        assertEq(uint8(sender.status(id)), uint8(PendingActions.Status.Settled));
    }
}
