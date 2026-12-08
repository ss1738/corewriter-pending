# Testnet results

Copy this file outside the repository before filling it in. Public data only: no keys, passwords or seed phrases.

## Setup

| Field | Value |
|---|---|
| Date (UTC) | |
| Network, chain ID | |
| RPC and info API URLs | |
| Repository commit | |
| `forge --version` | |
| Solc | |
| hyper-evm-lib commit | |
| Owner (sender of EVM transactions) | |
| Contract | |
| Recipient | |
| Token ID | |
| Funded amount (human / raw) | |
| Send amount (human / raw) | |

## Transactions

| Step | EVM tx hash or HyperCore ledger hash | Block | Time (UTC) | Events | Record and receipt files |
|---|---|---|---|---|---|
| deploy | | | | | |
| fund contract (HyperCore) | | n/a | | n/a | n/a |
| send | | | | | |
| check / expire | | | | | |

Any exit code 4, and how it was resolved:

## Observations

The EVM result and the API responses are not atomic.

Mode: `single-call-latest` is one call on latest state (block number and timestamp are the execution context, with no hash). `historical-pinned` relies on heuristic checks.

| Label | Mode | Block number / timestamp / hash | EVM result (complete, or reason) | status1 / pendingId | simulatedCheckSettled | File |
|---|---|---|---|---|---|---|
| funded | | | | | | |
| immediate | | | | | | |
| later | | | | | | |
| final | | | | | | |

| Label | API request / receive times (ms) | contract USDC | recipient USDC | ledger entries |
|---|---|---|---|---|
| funded | | | | |
| immediate | | | | |
| later | | | | |
| final | | | | |

Raw ledger entries for the contract:

```json

```

## Expected and actual

| Case | Expected | Actual | Pass / fail / inconclusive |
|---|---|---|---|
| 1 one send | | | |
| 2 immediate observation | | | |
| 3 timeout (optional) | | | |
| 4 incoming transfer (optional) | | | |

## Conclusions

What was observed:

What is inferred, and from what:

What remains ambiguous:
