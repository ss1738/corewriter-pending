// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Keeps track of CoreWriter actions you haven't seen the result of yet.
//
// sendRawAction going through only means the action was emitted. HyperCore runs it later,
// and if it fails there nothing comes back to your contract. So note it down when you send,
// and go look at HyperCore state afterwards.
//
// This doesn't check anything for you and has no access control, that's on the caller.
library PendingActions {
    enum Status {
        None,
        Pending,
        Settled,
        Rejected // really "never saw it happen". HyperCore didn't tell us it failed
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
    error TooEarlyToReject(uint256 id, uint256 rejectableAt);

    // call this in the same tx as the send
    function record(Tracker storage t) internal returns (uint256 id) {
        id = ++t.lastId; // ids start at 1, so 0 can mean "none"
        t.actions[id] = Action(Status.Pending, uint64(block.timestamp));
    }

    // only once you've actually seen the effect
    function markSettled(Tracker storage t, uint256 id) internal {
        _requirePending(t, id);
        t.actions[id].status = Status.Settled;
    }

    // Stop waiting. Careful: this isn't proof the action failed. It could still land later,
    // or it already did and your check missed it. Don't auto resend or refund off the back of it.
    // No going back to Settled afterwards. Pick minAge yourself, I don't know a safe number
    // (0 lets you reject straight away).
    function markRejected(Tracker storage t, uint256 id, uint256 minAge) internal {
        _requirePending(t, id);
        uint256 rejectableAt = t.actions[id].sentAt + minAge;
        if (block.timestamp < rejectableAt) revert TooEarlyToReject(id, rejectableAt);
        t.actions[id].status = Status.Rejected;
    }

    function isPending(Tracker storage t, uint256 id) internal view returns (bool) {
        return t.actions[id].status == Status.Pending;
    }

    function _requirePending(Tracker storage t, uint256 id) private view {
        if (!isPending(t, id)) revert NotPending(id);
    }
}
