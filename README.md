# corewriter-pending

CoreWriter actions run on HyperCore after the HyperEVM transaction succeeds. A failure there doesn't come back to your contract. This library tracks what you've sent while you wait to check the result.

Record an action as `Pending`, then mark it `Settled` when you observe its effect. `Rejected` means you stopped waiting, not that HyperCore confirmed a failure. Both are final states.

```solidity
using PendingActions for PendingActions.Tracker;

PendingActions.Tracker private tracker;

// In the transaction that sends the action:
uint256 id = tracker.record();
CoreWriterLib.spotSend(to, token, amount);

// In a later transaction:
if (effectObserved) tracker.markSettled(id);
else tracker.markRejected(id, 60); // reverts if it's younger than 60s
```

You supply `effectObserved` and access control. The `SpotSender` example in [the test file](test/PendingActions.t.sol) checks its spot balance before and after a send.

## Run the tests

Needs Foundry.

```sh
git clone --recurse-submodules https://github.com/hyperliquid-dev/hyper-evm-lib lib/hyper-evm-lib
git -C lib/hyper-evm-lib checkout e3cc676
forge test
```

## Limitations

Not audited. Tested only with the offline hyper-evm-lib simulator, not on testnet or mainnet. The example's 60-second timeout is arbitrary; the library doesn't choose a safe timeout for you.

Balance changes don't prove which action ran. Incoming transfers can hide a debit, and an expired send can land late and make the next send look settled (`test_lateDebitFoolsNextSend`). Don't use rejection alone to trigger a retry or refund.

MIT licensed.
