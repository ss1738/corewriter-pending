# Testnet smoke test

Checks that the `SpotSender` example works against Hyperliquid testnet, and records what we can and can't tell from it. It has not been run yet.

It is a smoke test of an example. A pass doesn't make the balance check safe, and says nothing about mainnet.

## Facts this relies on

| What | Value | Source |
|---|---|---|
| Chain ID, RPC | 998, `https://rpc.hyperliquid-testnet.xyz/evm` | [HyperEVM] |
| CoreWriter | `0x3333333333333333333333333333333333333333`, spot send is action 6 `(destination, token, wei)` | [Core] |
| Spot balance precompile | `0x…0801` | pinned lib, `HLConstants.sol` |
| Core user exists precompile | `0x…0810` | pinned lib, `HLConstants.sol` |
| Token info precompile | `0x…080C` | pinned lib, `HLConstants.sol` |
| USDC | token index 0, 8 wei decimals, so 0.1 USDC = `10000000` | `spotMeta` and precompile, queried 2026-12-08 |
| HYPE on testnet | token index **1105**. Index 150 is mainnet HYPE; on testnet it is an unrelated token | pinned lib `hypeTokenIndex()`, `spotMeta` |
| Precompile reads | HyperCore state at the time the EVM block was built | [Core] |
| Ordering | CoreWriter actions are processed after the EVM block is built | [Timings] |
| Rejection | The sending account must exist on HyperCore before the EVM block is built, or the action is rejected | [Timings], [Activation] |
| Activation | The first transfer to a new account costs the sender 1 quote token (1 USDC) | [Activation] |
| Faucet | Needs a mainnet deposit from the same address; gives 1,000 mock USDC | [Faucet] |
| Block gas | Small blocks have a 3M limit; this deploy estimates about 1.04M | [Blocks], `deploy` dry run |
| Historical state | The default RPC supports `eth_call`, `eth_getCode` and similar at the latest block only. Queried 2026-12-08, it **accepted an older block and answered from current state** instead of failing | [RPC], direct query |
| Mempool | Accepts the next 8 nonces; drops transactions older than 1 day | [Blocks] |

[HyperEVM]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm
[Core]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interacting-with-hypercore
[Timings]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interaction-timings
[Activation]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/activation-gas-fee
[Faucet]: https://hyperliquid.gitbook.io/hyperliquid-docs/onboarding/testnet-faucet
[Blocks]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/dual-block-architecture
[Transfers]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/hypercore-less-than-greater-than-hyperevm-transfers
[Ledger]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/info-endpoint/perpetuals
[RPC]: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/json-rpc

## What can identify a send

Nothing gives a receipt for a particular CoreWriter action. We found no documented link from an EVM transaction to a HyperCore ledger entry.

The `userNonFundingLedgerUpdates` info request ([Ledger]) lists an account's transfers with a time, a HyperCore hash, the destination, token and amount. That hash is not the EVM transaction hash.

This test narrows it down by construction: each contract is new, sends exactly once (the script refuses a second send), has no private key, and its only outgoing path is that `send`. So one matching outgoing entry can reasonably be attributed to it. That is an inference from who controls the account, not confirmation from the protocol, and it doesn't carry over to a contract that sends more than once.

We haven't seen what a CoreWriter spot send looks like in that ledger. Ordinary transfers show up with type `send`. Keep the raw response.

## Observations

`observe LABEL --mode=...` is read-only. The mode must be given, and the script never switches from one to the other. A failed or partial read makes the result `incomplete`, with no EVM values, and the command exits 3.

**Use `--mode=single-call` for the run.** It checks the code at the Multicall3 address, then makes one `eth_call` to `aggregate3` on latest state, which returns together: chain id, block number, timestamp, `owner`, `pendingId`, `unresolvedId`, `status(1)`, whether the contract exists on HyperCore, both USDC balances, the L1 block number, and what `checkSettled()` would return.

- It is a **single-call latest-state observation**. It is not historical, and you can't choose the block.
- `blockNumber` and `blockTimestamp` are the node's execution context. On 2026-12-08 the public testnet RPC ran such calls with a number 1 or 2 above `eth_blockNumber`, and the block later produced with that number could have a different timestamp. Don't match them to a block. **No block hash is recorded**, and `blockhash(block.number)` wouldn't give one.
- `checkSettled()` writes storage inside the simulation, so it is the last call in the batch. The recorded `status1` and `pendingId` are from before it. Nothing is persisted.
- Any failed getter or precompile read, or any result of the wrong shape, makes the whole observation incomplete. The one accepted revert is `NothingPending` while `pendingId` is 0.

**`--mode=historical`** captures the latest block's number and hash and pins every read to it. Before and after, it checks that the RPC runs an `eth_call` at an older block, that the L1 block precompile doesn't move, and that the hash is unchanged. **These are heuristics.** An unchanged L1 block number doesn't prove that precompile values belong to that block: a node could serve them from some other fixed state. The default public RPC fails the first check, so there every historical observation is incomplete. An archive node may not be enough either, because the docs say precompile results are only recorded for calls actually made in each block ([RPC]). It has only completed against a local `anvil`.

In both modes the three info API responses are recorded separately, each with `requestedAtMs` and `receivedAtMs`. **They are not atomic** with each other or with the EVM result.

The checks `send` makes before signing, and every dry run, read latest state. They are guards, not observations.

### Why this Multicall3

The address is `0xcA11bde05977b3631167028862bE2a173976CA11`. The script requires the code there to hash to `0xd5c15df687b16f2ff992fc8d767b4216323184a2bbc6ee2f9c398c318e770891`. Checked on 2026-12-08:

- [mds1/multicall3](https://github.com/mds1/multicall3) (commit `b667d67ecfa5361a81e8f110234ce242613b0012`) lists chain 998 in `deployments.json`.
- Running the init code from the signed deployment transaction in its README produces runtime code with that hash.
- The code on testnet, and on Ethereum mainnet, has that hash.
- `src/Multicall3.sol` built with Solc 0.8.12 and 10,000,000 optimizer runs matches it except for the metadata trailer.

## Transactions and recovery

For each `--broadcast`, the script signs with `cast mktx`, writes the hash and signed transaction to `<name>.tx.json` in `RUN_DIR`, and only then calls `cast publish`, once. The receipt goes to `<name>.receipt.json`.

Exit code 4 means the outcome is unknown: submission returned an error, or no receipt arrived in time. **The transaction may have been broadcast. Don't run the command again.**

```sh
scripts/testnet.sh receipt            # all saved transactions without a receipt
scripts/testnet.sh receipt 0x...      # one of them
```

Recovery only reads. "No receipt available" doesn't show that the transaction was never broadcast. While any saved transaction lacks a receipt, the script refuses to sign another.

If it still has no receipt, check the hash and the owner's nonce in an explorer. You may choose to publish the *same* signed transaction again, which can't execute twice: `cast publish --rpc-url "$RPC_URL" "$(jq -r .rawTx FILE.tx.json)"`. If you conclude it will never land, move the `.tx.json` file out of `RUN_DIR` yourself.

The `.tx.json` file holds no key, but anyone who has it can broadcast that testnet transaction.

## Script tests

```sh
scripts/test-testnet.sh          # mocked, also run by CI
scripts/test-testnet-anvil.sh    # local anvil with the real SpotSender
```

The first needs only bash and `jq`: `cast`, `forge` and `curl` are mocked. The second also needs Foundry and the README dependency setup. It injects code and storage into `anvil`, uses stand-ins for the precompiles and sends no transactions. Neither uses a wallet, signer or outside network. `scripts/fixtures/multicall3.runtime.hex` is the Multicall3 runtime code (MIT, mds1/multicall3).

## Prerequisites

- Foundry 1.10.1 (what CI uses), `jq`, `curl`, and the dependency setup from the README.
- A testnet owner address in an encrypted keystore or on a Ledger. Suggested: a new address used only for this, funded from your faucet-eligible wallet inside the testnet app, so the key you handle here never holds real funds. To create a keystore: `mkdir -p ~/.foundry/keystores && cast wallet new ~/.foundry/keystores testnet-owner`, which prompts for a password.
- Owner has at least 2 testnet USDC in HyperCore **spot** (move it from perps if needed).
- Owner has a little testnet HYPE on HyperEVM for gas. 0.01 is far more than this needs at the 0.1 gwei seen on 2026-12-08. To get it: buy HYPE on testnet spot, then send it to `0x2222222222222222222222222222222222222222` ([Transfers]). We haven't checked testnet market liquidity.
- A recipient that already exists on HyperCore. The owner address is fine.

The script signs nothing unless given `--broadcast`, and takes no private key.

```sh
export OWNER=0x...        # public address
export RECIPIENT=$OWNER
export AMOUNT=10000000    # 0.1 USDC
export ACCOUNT=testnet-owner   # keystore name, or LEDGER=1
```

Responses are saved under `~/corewriter-testnet-runs` (`RUN_DIR`), outside the repository. Copy [the template](testnet-results-template.md) there and fill it in as you go.

A dry run (no `--broadcast`) only shows that the EVM call would not revert. It says nothing about whether HyperCore would accept the action.

## Case 1: one send

```sh
scripts/testnet.sh preflight
scripts/testnet.sh deploy                       # dry run
scripts/testnet.sh deploy --broadcast           # tx 1
export CONTRACT=0x...                           # "contract:" from the output
```

**Transfer 2, by hand:** send 1 USDC (spot) from the owner to `$CONTRACT` on testnet HyperCore, with the testnet app or another `spotSend` client you control. This activates the contract and costs the owner 1 more USDC. The script doesn't do this step.

```sh
scripts/testnet.sh observe funded --mode=single-call      # contract USDC 100000000
scripts/testnet.sh send                         # dry run
scripts/testnet.sh send --broadcast             # tx 3, expect ActionRecorded id=1
scripts/testnet.sh observe immediate --mode=single-call   # straight away
sleep 30
scripts/testnet.sh observe later --mode=single-call
scripts/testnet.sh check --broadcast            # tx 4
scripts/testnet.sh observe final --mode=single-call
```

Expected if the integration works:

- tx 3 succeeds and emits `ActionRecorded`. This shows only that the EVM side ran and the action was emitted.
- `immediate`: either result is acceptable. HyperCore may or may not have processed the action, and the info API may not be at the same point as the EVM.
- `later`: `contractUsdcRaw` is `90000000`, `simulatedCheckSettled` is `true`, `status1` is still `1`, and the ledger has one outgoing entry for 0.1 USDC to the recipient besides the incoming funding.
- tx 4 emits `ActionSettled id=1`.
- `final`: `status1` is `2`, `pendingId` is `0`, and `simulatedCheckSettled` is `reverted: NothingPending`.

If the recipient is the owner, compare the owner's balance only if nothing else touched it. The 0.9 USDC left in the contract stays there.

## Case 2: immediate observation

Covered by `observe immediate` above. Don't try to force a "still pending" result. If the debit is already visible, record that.

## Case 3: timeout and quarantine (optional)

Uses the documented rejection of an account that doesn't exist on HyperCore. Costs gas only.

```sh
scripts/testnet.sh deploy --broadcast           # new contract, do NOT fund it
export CONTRACT=0x...
EXPECT_REJECT=1 scripts/testnet.sh send --broadcast
scripts/testnet.sh observe rejected --mode=single-call
sleep 90                                        # TIMEOUT is 60s of block time
scripts/testnet.sh expire --broadcast
scripts/testnet.sh observe expired --mode=single-call
```

Expected: the `expire` receipt has `ActionExpired id=1`, `status1` is `3`, `unresolvedId` is `1`, and there is no outgoing ledger entry.

What it shows: the example expires and quarantines when it sees no debit. The balance was zero throughout, so the balance check can't show *why*. "HyperCore rejected it" rests on the documentation and the missing ledger entry. If an outgoing entry appears, record that: it contradicts the documented behaviour.

Other failing sends (such as sending more than the balance) are left to the simulator tests.

## Case 4: incoming transfer (optional, not in the default run)

Practical, because the status check is a manual step. Costs 2 USDC for activation and funding plus the 0.1 sent back, and the contract's remaining 1 USDC is stuck for good.

Run case 1 on a new contract up to tx 3. Before `check`, send 0.1 USDC from the owner to the contract by hand, then `observe topped-up --mode=single-call`, `check --broadcast`, wait 90 seconds, `expire --broadcast`, `observe expired --mode=single-call`.

Expected: `check` emits nothing and `expire` emits `ActionExpired`, although the ledger shows the outgoing 0.1. That demonstrates the false negative the README describes. If the incoming transfer lands after your check, the result is inconclusive.

## Inconclusive results

Record these as inconclusive, not as pass or fail:

- The balance dropped or `check` settled, but there is no matching ledger entry.
- There is a ledger entry, but balances don't match it.
- Any unexpected transfer or fee touched the contract during the run.
- `check` returns false: nothing seen yet, not a failure.
- `Expired`: no debit seen in time, not proof the send failed.
- An API error, or a transaction with unknown outcome (exit 4). Don't resend. Use `receipt` first.
- A claim that depends on EVM state, when that observation is incomplete.
- A claim that depends on knowing which block a single-call observation saw.

An EVM revert on `send`, `check` or `expire` that the dry run didn't predict is an integration finding. Record it and stop.
