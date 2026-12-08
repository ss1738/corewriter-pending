// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Tracks CoreWriter actions while you wait to observe their effects on HyperCore.
// The caller handles state checks and access control.
library PendingActions {
    enum Status {
        None,
        Pending,
        Settled,
        Expired // No effect observed within the timeout; not a confirmed failure.
    }

    struct Action {
        Status status;
        uint64 sentAt;
    }

    struct Tracker {
        uint256 lastId;
        mapping(uint256 => Action) actions;
    }

    error NotPending(uint256 id);
    error TooEarlyToExpire(uint256 id, uint256 expirableAt);

    event ActionRecorded(uint256 indexed id);
    event ActionSettled(uint256 indexed id);
    event ActionExpired(uint256 indexed id);

    // call this in the same tx as the send
    function record(Tracker storage t) internal returns (uint256 id) {
        id = ++t.lastId; // ids start at 1, so 0 can mean "none"
        t.actions[id] = Action(Status.Pending, uint64(block.timestamp));
        emit ActionRecorded(id);
    }

    // only once you've actually seen the effect
    function markSettled(Tracker storage t, uint256 id) internal {
        _requirePending(t, id);
        t.actions[id].status = Status.Settled;
        emit ActionSettled(id);
    }

    // Call when the timeout passed without observing the effect. This only checks the age.
    // The action may still land or your check may have missed it.
    // Don't retry or refund based on this alone. The caller chooses minAge; 0 allows immediate expiry.
    function markExpired(Tracker storage t, uint256 id, uint256 minAge) internal {
        _requirePending(t, id);
        uint256 expirableAt = t.actions[id].sentAt + minAge;
        if (block.timestamp < expirableAt) revert TooEarlyToExpire(id, expirableAt);
        t.actions[id].status = Status.Expired;
        emit ActionExpired(id);
    }

    function isPending(Tracker storage t, uint256 id) internal view returns (bool) {
        return t.actions[id].status == Status.Pending;
    }

    function _requirePending(Tracker storage t, uint256 id) private view {
        if (!isPending(t, id)) revert NotPending(id);
    }
}
