#!/usr/bin/env bash
# Runs the single-call observation against the real SpotSender on a local anvil.
# No transactions, wallet or network: code and storage are injected, precompiles are stand-ins,
# and curl is mocked. Needs anvil, cast, forge, jq and the README dependency setup.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
ANVIL=
trap '[[ -n "$ANVIL" ]] && kill "$ANVIL" 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir "$TMP/bin"
printf '#!/bin/sh\necho "{\\"balances\\":[]}"\n' >"$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"

C=0x1111111111111111111111111111111111111111
MC=0xcA11bde05977b3631167028862bE2a173976CA11
SPOT=0x0000000000000000000000000000000000000801
EXISTS=0x0000000000000000000000000000000000000810
L1=0x0000000000000000000000000000000000000809
export OWNER=0x0000000000000000000000000000000000000000 # immutable is zero in injected code
export CONTRACT=$C RECIPIENT=0x000000000000000000000000000000000000dEaD
export RUN_DIR="$TMP/runs" API_URL=http://api.invalid

PORT=$((20000 + RANDOM % 20000))
export RPC_URL=http://127.0.0.1:$PORT
anvil --chain-id 998 --port "$PORT" >"$TMP/anvil.log" 2>&1 &
ANVIL=$!
for _ in $(seq 1 50); do cast chain-id --rpc-url "$RPC_URL" >/dev/null 2>&1 && break; sleep 0.2; done
[[ "$(cast chain-id --rpc-url "$RPC_URL")" == 998 ]]

rpc() { cast rpc "$@" --rpc-url "$RPC_URL" >/dev/null; }
slot() { rpc anvil_setStorageAt "$C" "$1" "$(cast to-uint256 "$2")"; }
stored() { cast to-dec "$(cast storage "$C" "$1" --rpc-url "$RPC_URL")"; }
check() { # description actual expected
  if [[ "$2" == "$3" ]]; then echo "ok    $1"; else echo "FAIL  $1: got '$2', want '$3'"; exit 1; fi
}

rpc anvil_setCode "$MC" "$(cat scripts/fixtures/multicall3.runtime.hex)"
rpc anvil_setCode "$C" "$(forge inspect test/PendingActions.t.sol:SpotSender deployedBytecode)"
rpc anvil_setCode "$SPOT" 0x63055d4a8060005260606000f3 # total = 90000000
rpc anvil_setCode "$EXISTS" 0x600160005260206000f3
rpc anvil_setCode "$L1" 0x600760005260206000f3

# a pending send: lastId=1, actions[1]=Pending, pendingId=1, amount 10000000, balBefore 100000000
ACTION=$(cast index uint256 1 1)
slot 0 1
slot "$ACTION" 1
slot 2 1
slot 4 "$(printf '0x%016x%016x%016x%016x' 0 100000000 10000000 0)" # balBefore, amount, token

block=$(cast block-number --rpc-url "$RPC_URL")
scripts/testnet.sh observe pending --mode=single-call >/dev/null
f=$(echo "$RUN_DIR"/*observe-pending-*.json)
v() { jq -r "$1" "$f"; }
check "complete" "$(v .status)" complete
check "mode label" "$(v .mode)" single-call-latest
check "simulation saw the debit" "$(v .evm.values.simulatedCheckSettled)" true
check "pendingId is the pre-simulation value" "$(v .evm.values.pendingId)" 1
check "status1 is the pre-simulation value" "$(v .evm.values.status1)" 1
check "contract balance" "$(v .evm.values.contractUsdcRaw)" 90000000
check "block number from inside the batch" "$(v .evm.blockNumber)" "$block"
check "no block hash invented" "$(v .evm.blockHash)" null
check "pendingId not persisted" "$(stored 2)" 1
check "status not persisted" "$(stored "$ACTION")" 1
check "no block mined" "$(cast block-number --rpc-url "$RPC_URL")" "$block"

# why checkSettled() has to be last: put it first and the getters see its writes
first=$(cast calldata 'aggregate3((address,bool,bytes)[])' \
  "[($C,true,$(cast calldata 'checkSettled()')),($C,true,$(cast calldata 'pendingId()'))]")
seen=$(cast abi-decode 'f()((bool,bytes)[])' "$(cast call "$MC" "$first" --rpc-url "$RPC_URL")")
check "wrong order would report pendingId 0" "$(grep -oE '0x[0-9a-f]{64}' <<<"$seen" | tail -1)" "$(cast to-uint256 0)"

observe() { # label -> exit code
  local rc=0
  scripts/testnet.sh observe "$1" --mode=single-call >/dev/null 2>&1 || rc=$?
  echo "$rc"
}
slot 2 0
rc=$(observe idle); f=$(echo "$RUN_DIR"/*observe-idle-*.json)
check "nothing pending: exit code" "$rc" 0
check "nothing pending: recorded" "$(v .evm.values.simulatedCheckSettled)" "reverted: NothingPending"

rpc anvil_setCode "$SPOT" 0x60006000fd # precompile reverts
rc=$(observe broken); f=$(echo "$RUN_DIR"/*observe-broken-*.json)
check "failing precompile: exit code" "$rc" 3
check "failing precompile: reason" "$(v .evm.reason)" "subcall failed: contractSpot"
check "failing precompile: no values" "$(v .evm.values)" null
echo "all local single-call checks passed"
