// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {PendingActions} from "../src/PendingActions.sol";

contract PendingActionsHarness {
    using PendingActions for PendingActions.Tracker;
    PendingActions.Tracker private tracker;

    function record() external returns (uint256) {
        return tracker.record();
    }

    function settle(uint256 id) external {
        tracker.markSettled(id);
    }

    function expire(uint256 id, uint256 minAge) external {
        tracker.markExpired(id, minAge);
    }

    function action(uint256 id) external view returns (PendingActions.Status, uint64) {
        PendingActions.Action storage a = tracker.actions[id];
        return (a.status, a.sentAt);
    }

    // Include the counter and neighbouring records when checking failed calls.
    function stateHash(uint256 id) external view returns (bytes32) {
        return keccak256(abi.encode(tracker.lastId, tracker.actions[id], tracker.actions[1], tracker.actions[2]));
    }
}

contract PendingActionsDirectTest is Test {
    PendingActionsHarness private harness;

    function setUp() public {
        vm.warp(1000);
        harness = new PendingActionsHarness();
        assertEq(harness.record(), 1);
    }

    function test_unknownIds() public {
        _assertTerminalCallsFail(0);
        _assertTerminalCallsFail(2);
        _assertTerminalCallsFail(99);
        _assertAction(99, PendingActions.Status.None, 0);
        _assertAction(1, PendingActions.Status.Pending, 1000);
    }

    function test_settledIsFinal() public {
        harness.settle(1);
        _assertTerminalCallsFail(1);
        _assertAction(1, PendingActions.Status.Settled, 1000);
    }

    function test_expiredIsFinal() public {
        harness.expire(1, 0);
        _assertTerminalCallsFail(1);
        _assertAction(1, PendingActions.Status.Expired, 1000);
    }

    function test_expiryBoundary() public {
        vm.warp(1059);
        bytes32 beforeCall = harness.stateHash(1);
        vm.expectRevert(abi.encodeWithSelector(PendingActions.TooEarlyToExpire.selector, 1, 1060));
        harness.expire(1, 60);
        assertEq(harness.stateHash(1), beforeCall);
        _assertAction(1, PendingActions.Status.Pending, 1000);

        vm.warp(1060);
        harness.expire(1, 60);
        _assertAction(1, PendingActions.Status.Expired, 1000);
    }

    function test_zeroAgeExpiry() public {
        harness.expire(1, 0);
        _assertAction(1, PendingActions.Status.Expired, 1000);
    }

    function test_recordsAreIndependent() public {
        vm.warp(1001);
        assertEq(harness.record(), 2);
        harness.settle(2);
        _assertAction(1, PendingActions.Status.Pending, 1000);
        _assertAction(2, PendingActions.Status.Settled, 1001);
        assertEq(harness.record(), 3);
    }

    function _assertTerminalCallsFail(uint256 id) private {
        bytes32 beforeCall = harness.stateHash(id);
        vm.expectRevert(abi.encodeWithSelector(PendingActions.NotPending.selector, id));
        harness.settle(id);
        assertEq(harness.stateHash(id), beforeCall);

        vm.expectRevert(abi.encodeWithSelector(PendingActions.NotPending.selector, id));
        harness.expire(id, 0);
        assertEq(harness.stateHash(id), beforeCall);
    }

    function _assertAction(uint256 id, PendingActions.Status expected, uint64 sentAt) private view {
        (PendingActions.Status actual, uint64 actualSentAt) = harness.action(id);
        assertEq(uint8(actual), uint8(expected));
        assertEq(actualSentAt, sentAt);
    }
}
