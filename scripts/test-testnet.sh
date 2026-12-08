#!/usr/bin/env bash
# Tests for scripts/testnet.sh. cast, forge and curl are mocked: no wallet, signer, RPC or network.
# Needs bash and jq.
set -uo pipefail

SCRIPT=$(cd "$(dirname "$0")" && pwd -P)/testnet.sh
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
mkdir "$TMP/bin" "$TMP/home"

cat >"$TMP/bin/cast" <<'MOCK'
#!/usr/bin/env bash
echo "cast $*" >>"$MOCK_LOG"
HASH=0x$(printf 'a%.0s' {1..64})
cmd=$1
shift
block= create=0 prev=
for a in "$@"; do
  [[ $prev == --block ]] && block=$a
  [[ $a == --create ]] && create=1
  prev=$a
done
last=${prev}
case $cmd in
  chain-id) echo "${MOCK_CHAIN:-998}" ;;
  to-dec) printf '%d\n' "$1" ;;
  abi-encode) echo "0xenc$last" ;;
  abi-decode)
    if [[ $1 == *string* ]]; then echo '("USDC", [], 0, 0x0, 0x0, 8, 8, -2)'; else echo '100000000 [1e8]'; fi ;;
  sig-event) case $1 in *Recorded*) echo 0xaa ;; *Settled*) echo 0xbb ;; *) echo 0xcc ;; esac ;;
  keccak) echo "$HASH" ;;
  balance) echo 1 ;;
  estimate) echo 100 ;;
  block)
    h=0xb10c
    [[ $1 != latest && -n ${MOCK_HASH_CHANGES:-} ]] && h=0xother
    j='{"number":"0x64","hash":"'$h'","timestamp":"0x1"}'
    if [[ -n ${MOCK_ENVELOPE:-} ]]; then echo "{\"schema_version\":1,\"data\":$j}"; else echo "$j"; fi ;;
  code) echo "${MOCK_CODE:-0x6000}" ;;
  call)
    if ((create)); then # block.number probe
      [[ ${MOCK_RPC:-} == errors ]] && { echo 'Error: historical state unsupported' >&2; exit 1; }
      if [[ ${MOCK_RPC:-} == ignores ]]; then printf '0x%x\n' 101; else printf '0x%x\n' "$block"; fi
      exit
    fi
    case "$*" in
      *0000000809*)
        if [[ -n ${MOCK_L1_MOVES:-} ]]; then echo x >>"$MOCK_LOG.l1"; echo "0x$(wc -l <"$MOCK_LOG.l1" | tr -d ' ')"; else echo 0x07; fi ;;
      *'owner()'*) echo "$OWNER" ;;
      *'status('*) echo "${MOCK_USED:-0}" ;;
      *'pendingId'* | *'unresolvedId'*) echo 0 ;;
      *'checkSettled'*)
        case ${MOCK_SIM:-} in
          revert) echo 'Error: execution reverted: NothingPending' >&2; exit 1 ;;
          rpcerror) echo 'Error: request timed out' >&2; exit 1 ;;
          *) echo true ;;
        esac ;;
      *0000000810*) echo 0x01 ;;
      *0000000801*) [[ -n ${MOCK_NO_BALANCE:-} ]] && exit 1; echo 0x00 ;;
      *) echo 0x00 ;;
    esac ;;
  mktx)
    [[ -n ${MOCK_MKTX_FAILS:-} ]] && exit 1
    echo 0x02c0ffee ;;
  publish)
    ls "$RUN_DIR"/*.tx.json >"$MOCK_LOG.at-publish" 2>/dev/null
    [[ -n ${MOCK_PUBLISH_FAILS:-} ]] && { echo 'Error: connection reset' >&2; exit 1; }
    echo "$HASH" ;;
  receipt)
    h=$HASH
    case ${MOCK_RECEIPT:-} in
      missing) echo '{"schema_version":1,"success":false,"data":null}'; exit 1 ;;
      wrong) h=0x$(printf 'b%.0s' {1..64}) ;;
    esac
    echo "{\"transactionHash\":\"$h\",\"blockNumber\":\"0x65\",\"status\":\"${MOCK_STATUS:-0x1}\",\"to\":\"0xc\",\"contractAddress\":null,\"logs\":[{\"topics\":[\"0xaa\",\"0x01\"]}]}" ;;
  *) echo "mock cast: unexpected command $cmd" >&2; exit 99 ;;
esac
MOCK
cat >"$TMP/bin/forge" <<'MOCK'
#!/usr/bin/env bash
echo "forge $*" >>"$MOCK_LOG"
[[ $1 == inspect ]] || { echo "mock forge: unexpected command $1" >&2; exit 99; }
echo 0x6000
MOCK
cat >"$TMP/bin/curl" <<'MOCK'
#!/usr/bin/env bash
echo "curl $*" >>"$MOCK_LOG"
[[ -n ${MOCK_API_FAILS:-} ]] && { echo 'curl: (22) 500' >&2; exit 22; }
echo '{"balances":[]}'
MOCK
chmod +x "$TMP"/bin/*

export PATH="$TMP/bin:$PATH" HOME="$TMP/home" MOCK_LOG="$TMP/log"
export RPC_URL=http://rpc.invalid API_URL=http://api.invalid
export RECEIPT_TRIES=2 RECEIPT_WAIT=0 PRECOMPILE_WAIT=0
export OWNER=0x2222222222222222222222222222222222222221
export CONTRACT=0x1111111111111111111111111111111111111111
export RECIPIENT=0x000000000000000000000000000000000000dEaD
export AMOUNT=10000000
unset ACCOUNT LEDGER EXPECT_REJECT
KEY=0x$(printf 'ab%.0s' {1..32})
HASH=0x$(printf 'a%.0s' {1..64})
for t in cast forge curl; do
  [[ "$(command -v $t)" == "$TMP/bin/$t" ]] || { echo "refusing to run: real $t would be used"; exit 1; }
done

PASS=0 FAIL=0 RC=0 OUT='' N=0
fresh() { N=$((N + 1)); export RUN_DIR="$TMP/run$N"; }
run() { # [VAR=value ...] args...
  : >"$MOCK_LOG"
  rm -f "$MOCK_LOG.l1" "$MOCK_LOG.at-publish"
  local vars=()
  while [[ ${1:-} == *=* ]]; do vars+=("$1"); shift; done
  OUT=$(env ${vars[@]+"${vars[@]}"} "$BASH" "$SCRIPT" "$@" 2>&1)
  RC=$?
}
ok() { # description, command that must succeed
  local d=$1
  shift
  if "$@" >/dev/null 2>&1; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s (rc=%s)\n%s\n' "$d" "$RC" "$OUT"
  fi
}
rc() { [[ $RC == "$1" ]]; }
logged() { grep -qE -- "$1" "$MOCK_LOG"; }
count() { grep -cE -- "$1" "$MOCK_LOG"; }
said() { grep -qF -- "$1" <<<"$OUT"; }
not() { ! "$@"; }
wrote_nothing() { ! logged '^cast (mktx|publish|send)'; }
has_file() { compgen -G "$RUN_DIR/$1" >/dev/null; }
field() { jq -r "$1" "$RUN_DIR"/*observe*.json; }
is() { [[ "$(field "$1")" == "$2" ]]; }

# --- nothing is signed or sent without --broadcast
for c in deploy send check expire; do
  fresh; run $c
  ok "$c dry run succeeds" rc 0
  ok "$c dry run writes nothing" wrote_nothing
  ok "$c dry run saves no record" not has_file '*.tx.json'
done

# --- invalid input stops before signing
bad() { # description [VAR=value ...] args...
  local d=$1
  shift
  fresh; run "$@"
  ok "$d: rejected" not rc 0
  ok "$d: nothing signed or sent" wrote_nothing
  ok "$d: key not echoed" not said "$KEY"
  ok "$d: key not passed to any tool" not logged "$KEY"
}
bad "--private-key flag" send --private-key "$KEY"
bad "key as argument" send "$KEY"
bad "broadcast without signer" send --broadcast
bad "two signers" ACCOUNT=a LEDGER=1 send --broadcast
bad "key as ACCOUNT" ACCOUNT="$KEY" send --broadcast
bad "option as ACCOUNT" ACCOUNT=--private-key send --broadcast
bad "key as RECIPIENT" RECIPIENT="$KEY" send
for a in 0 100000001 0.1 1+1 ''; do bad "AMOUNT '$a'" AMOUNT="$a" send; done
bad "contract already sent" MOCK_USED=2 send
bad "recipient is contract" RECIPIENT="$CONTRACT" send
bad "no code at contract" MOCK_CODE=0x ACCOUNT=a check --broadcast
bad "unknown command" drain
bad "bad observe label" observe ../x

# --- wrong chain: nothing after the chain id check
for c in preflight deploy send check expire receipt "observe x"; do
  fresh
  # shellcheck disable=SC2086 # "observe x" is two arguments
  run MOCK_CHAIN=999 ACCOUNT=a $c
  ok "chain 999 $c: refused" not rc 0
  ok "chain 999 $c: only asked for chain id" test "$(grep -cvE '^cast chain-id' "$MOCK_LOG")" = 0
done

# --- bad output paths are refused before signing
touch "$TMP/afile"
mkdir "$TMP/readonly"
chmod 500 "$TMP/readonly"
paths=("$REPO/tmp-testnet-run" relative-dir "$TMP/afile/sub")
[[ $(id -u) == 0 ]] || paths+=("$TMP/readonly")
for p in "${paths[@]}"; do
  run RUN_DIR="$p" ACCOUNT=a send --broadcast
  ok "RUN_DIR $p: refused" not rc 0
  ok "RUN_DIR $p: nothing signed or sent" wrote_nothing
done
ok "nothing created inside the repository" test ! -e "$REPO/tmp-testnet-run"

# --- broadcast helpers (mocked): hash is saved before publishing
for c in deploy send check expire; do
  fresh; run ACCOUNT=testnet-owner $c --broadcast
  ok "$c: succeeds" rc 0
  ok "$c: published once" test "$(count '^cast publish --async')" = 1
  ok "$c: record existed when publishing" grep -q 'tx.json' "$MOCK_LOG.at-publish"
  ok "$c: record has the hash" test "$(jq -r .hash "$RUN_DIR"/*.tx.json)" = "$HASH"
  ok "$c: receipt saved" has_file '*.receipt.json'
  ok "$c: signed for chain 998 with the keystore" logged '^cast mktx .*--chain 998 .*--account testnet-owner'
done
fresh; run ACCOUNT=a deploy --broadcast
ok "deploy uses --create" logged '^cast mktx .*--create 0x6000'
ok "event labelled" said "ActionRecorded id=0x01"
fresh; run LEDGER=1 check --broadcast
ok "ledger signer" logged '^cast mktx .*--ledger'

fresh; run MOCK_MKTX_FAILS=1 ACCOUNT=a send --broadcast
ok "signing failure: rc 1" rc 1
ok "signing failure: not published" not logged '^cast publish'
ok "signing failure: no record" not has_file '*.tx.json'

# --- submission error: outcome unknown, no retry, recoverable
fresh; run MOCK_PUBLISH_FAILS=1 ACCOUNT=a send --broadcast
ok "publish error: rc 4" rc 4
ok "publish error: one attempt only" test "$(count '^cast publish')" = 1
ok "publish error: record kept" has_file '*.tx.json'
ok "publish error: says it may have been broadcast" said "may or may not have been broadcast"
ok "publish error: does not claim nothing was sent" not said "published nothing"
run ACCOUNT=a send --broadcast
ok "unresolved record blocks another send" rc 1
ok "unresolved record: nothing signed or sent" wrote_nothing
run MOCK_RECEIPT=missing receipt
ok "recovery without receipt: rc 4" rc 4
ok "recovery without receipt: no claim either way" said "does not show that it was never broadcast"
ok "recovery is read only" wrote_nothing
run MOCK_RECEIPT=wrong receipt "$HASH"
ok "receipt for another hash is not accepted" rc 4
ok "receipt for another hash is not saved" not has_file '*.receipt.json'
run receipt "$HASH"
ok "recovery succeeds" rc 0
ok "recovery saves receipt" has_file '*.receipt.json'
ok "recovery is read only (success)" wrote_nothing
run receipt
ok "nothing left unresolved" said "no unresolved transactions"
run ACCOUNT=a check --broadcast
ok "sending allowed again after recovery" rc 0

# --- no receipt in time
fresh; run MOCK_RECEIPT=missing ACCOUNT=a deploy --broadcast
ok "receipt timeout: rc 4" rc 4
ok "receipt timeout: published once" test "$(count '^cast publish')" = 1
ok "receipt timeout: record kept" has_file '*.tx.json'
ok "receipt timeout: points to recovery" said "scripts/testnet.sh receipt $HASH"

fresh; run MOCK_STATUS=0x0 ACCOUNT=a check --broadcast
ok "reverted: rc 1" rc 1
ok "reverted: receipt saved" has_file '*.receipt.json'

fresh; run receipt "$KEY"
ok "unknown hash refused" rc 1
ok "unknown hash never queried" not logged "$KEY"

# --- observations are pinned to one block
fresh; run observe good
ok "observe: complete" rc 0
ok "observe: status" is .status complete
ok "observe: block number and hash" is '"\(.evmSnapshot.blockNumber) \(.evmSnapshot.blockHash)"' "100 0xb10c"
ok "observe: not atomic is recorded" is .atomic false
ok "observe: api responses timestamped" is '[.api[] | .requestedAtMs <= .receivedAtMs] | length' 3
ok "observe: no state read without --block" test "$(grep -E '^cast (call|code)' "$MOCK_LOG" | grep -cvE -- '--block (100|90) ')" = 0
ok "observe: older block probed" logged '^cast call .*--block 90 --create'
ok "observe: writes nothing" wrote_nothing

fresh; run MOCK_ENVELOPE=1 observe wrapped
ok "observe: wrapped block JSON" rc 0

fresh; run MOCK_SIM=revert observe reverted
ok "observe: a revert is a result" rc 0

incomplete() { # description VAR=value
  fresh; run "$2" observe bad
  ok "$1: rc 3" rc 3
  ok "$1: marked incomplete" is .status incomplete
  ok "$1: no EVM values kept" is .evmSnapshot.values null
  ok "$1: reason recorded" not is .evmSnapshot.reason null
  ok "$1: api still recorded" is .api.contractLedger.ok true
}
incomplete "RPC ignores block" MOCK_RPC=ignores
ok "ignoring RPC: no state read at all" not logged '^cast (code|call .*0x1111)'
incomplete "RPC errors on old block" MOCK_RPC=errors
incomplete "precompile not pinned" MOCK_L1_MOVES=1
incomplete "balance read fails" MOCK_NO_BALANCE=1
incomplete "simulation RPC error" MOCK_SIM=rpcerror
incomplete "block hash changes" MOCK_HASH_CHANGES=1
incomplete "no code in block" MOCK_CODE=0x

fresh; run MOCK_API_FAILS=1 observe noapi
ok "api failure: rc 3" rc 3
ok "api failure: EVM part still complete" is .evmSnapshot.status complete
ok "api failure: error recorded" is .api.contractSpot.ok false

echo "passed=$PASS failed=$FAIL"
((FAIL == 0))
