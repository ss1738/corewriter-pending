# corewriter-pending

CoreWriter actions run on HyperCore after the HyperEVM transaction succeeds. A failure there doesn't come back to your contract. This library tracks what you've sent while you wait to check the result.

Record an action as `Pending`, then mark it `Settled` when you observe its effect. `Expired` means no effect was observed within the timeout, not confirmed failure. Both are final states in this tracker; expiry doesn't cancel the action.

```solidity
using PendingActions for PendingActions.Tracker;

PendingActions.Tracker private tracker;

// In the transaction that sends the action:
uint256 id = tracker.record();
CoreWriterLib.spotSend(to, token, amount);

// In a later transaction:
if (effectObserved) tracker.markSettled(id);
else if (timeoutReached) tracker.markExpired(id, 60); // also enforces a minimum age of 60s
```

You supply `effectObserved` and access control. The `SpotSender` example in [the test file](test/PendingActions.t.sol) checks its spot balance before and after a send.

The library emits `ActionRecorded`, `ActionSettled` and `ActionExpired`, each with an indexed `id`. They come from the calling contract's address and report local tracking changes, not confirmation from HyperCore. IDs are local to each tracker; if a contract uses several trackers, it needs its own events to distinguish them.

After expiry, the example keeps an `unresolvedId` and blocks all new sends. There is no reset, even if a debit appears later. A real integration needs a way to reconcile the old action with stronger evidence before resuming.

## Run the tests

Needs Foundry. CI uses Foundry 1.10.1, and `foundry.toml` pins Solc 0.8.39.

```sh
git clone https://github.com/hyperliquid-dev/hyper-evm-lib lib/hyper-evm-lib
git -C lib/hyper-evm-lib checkout e3cc676b9cb4b3b28f4ca02b9ce1ebdbee74f320
git -C lib/hyper-evm-lib submodule update --init --recursive
forge test
```

## Limitations

Not audited. Tested only with the offline hyper-evm-lib simulator, not on testnet or mainnet. The example's 60-second timeout is arbitrary; the library doesn't choose a safe timeout for you.

Balance checks are weak evidence. An unrelated debit can make an unprocessed send look settled. An incoming transfer can hide a completed send and make it expire. The tests demonstrate both by injecting balance changes in the simulator.

Don't treat `Settled` or `Expired` as ground truth for releasing collateral, crediting accounts, refunding or retrying. They record the caller's observation, not a receipt from HyperCore. Quarantine prevents reuse after expiry, but a false settlement still clears the pending slot. The balance check in this example is not safe for production accounting.

`expire()` checks the balance first, so a failed precompile read also blocks expiry. The library takes the minimum age at expiry time, not when recording the action; integrations must enforce their own timeout policy. Expired actions cannot later be marked settled through this API.

The timeout API is now `markExpired` / `TooEarlyToExpire` / `Status.Expired`. The enum value stays in the same position, but callers using the old names must update.

MIT licensed.
