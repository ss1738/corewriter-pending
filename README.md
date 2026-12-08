# corewriter-pending

CoreWriter actions on HyperEVM run later, on HyperCore. If one fails there, your transaction has already succeeded and you don't hear about it. This is a small library for noting down what you sent so you can check on it.

Each action is `Pending`, then `Settled` or `Rejected`. Note that `Rejected` only means you waited and never saw it happen. It's not HyperCore telling you it failed.

```solidity
using PendingActions for PendingActions.Tracker;

PendingActions.Tracker private tracker;

// when sending
uint256 id = tracker.record();
CoreWriterLib.spotSend(to, token, amount);

// some later tx
if (effectObserved) tracker.markSettled(id);
else tracker.markRejected(id, 60); // reverts if it's younger than 60s
```

Working out `effectObserved` is your job (normally a precompile read), and so is access control. `SpotSender` in the test file does it by comparing its own spot balance before and after.

## Running it

Needs Foundry.

```sh
git clone --recurse-submodules https://github.com/hyperliquid-dev/hyper-evm-lib lib/hyper-evm-lib
git -C lib/hyper-evm-lib checkout e3cc676
forge test
```

## Caveats

Not audited, and it doesn't prove your accounting is right. It's only been run against the offline simulator in hyper-evm-lib, not testnet or mainnet. The 60s in the example is arbitrary.

Balance checks are weak evidence. Incoming transfers can hide a debit, and a send you gave up on can land late and make the next one look settled (`test_lateDebitFoolsNextSend`).

MIT licensed.
