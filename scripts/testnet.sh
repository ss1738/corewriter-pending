#!/usr/bin/env bash
# Testnet smoke test for SpotSender. See docs/testnet-smoke-test.md.
# Nothing is signed or sent unless you pass --broadcast. Never takes a private key.
# Exit codes: 1 error, 3 observation incomplete, 4 transaction outcome unknown.
set -euo pipefail

RPC_URL="${RPC_URL:-https://rpc.hyperliquid-testnet.xyz/evm}"
API_URL="${API_URL:-https://api.hyperliquid-testnet.xyz/info}"
RUN_DIR="${RUN_DIR:-$HOME/corewriter-testnet-runs}"
RECEIPT_TRIES="${RECEIPT_TRIES:-60}"
RECEIPT_WAIT="${RECEIPT_WAIT:-2}"        # seconds between receipt polls
PRECOMPILE_WAIT="${PRECOMPILE_WAIT:-2}"  # seconds before re-reading the L1 block in observe

CHAIN_ID=998
USDC=0                  # HyperCore token index, 8 wei decimals
MAX_AMOUNT=100000000    # 1 USDC
SPOT_BALANCE=0x0000000000000000000000000000000000000801
TOKEN_INFO=0x000000000000000000000000000000000000080C
USER_EXISTS=0x0000000000000000000000000000000000000810
L1_BLOCK=0x0000000000000000000000000000000000000809
NUMBER_PROBE=0x4360005260206000f3   # initcode that returns block.number
MULTICALL3=0xcA11bde05977b3631167028862bE2a173976CA11
MULTICALL3_CODEHASH=0xd5c15df687b16f2ff992fc8d767b4216323184a2bbc6ee2f9c398c318e770891 # see docs
NOTHING_PENDING=0x175c1aea          # SpotSender.NothingPending()
TARGET=test/PendingActions.t.sol:SpotSender

usage() {
  cat <<'U'
usage: scripts/testnet.sh <command> [--broadcast]
       scripts/testnet.sh observe LABEL --mode=single-call|historical

  preflight       read-only: network, token, owner and recipient checks
  deploy          deploy a new SpotSender
  send            send AMOUNT raw USDC from CONTRACT to RECIPIENT (one per contract)
  observe LABEL   read-only EVM observation plus info API responses. --mode is required:
                    single-call  one eth_call on latest state through Multicall3
                    historical   reads pinned to a captured block (incomplete on the public RPC)
  receipt [HASH]  read-only: fetch receipts for saved transactions (all unresolved if no HASH)
  check           call checkSettled()
  expire          call expire()

public inputs (environment):
  OWNER           your EVM address
  CONTRACT        deployed SpotSender
  RECIPIENT       HyperCore address that already exists
  AMOUNT          raw units, 10000000 = 0.1 USDC
  RPC_URL API_URL RUN_DIR   optional

signing, only with --broadcast (pick one):
  ACCOUNT=<name>  foundry keystore in ~/.foundry/keystores, prompts for the password
  LEDGER=1        ledger device

  EXPECT_REJECT=1 for send: use a contract that does NOT exist on HyperCore
U
}

die() { echo "error: $*" >&2; exit 1; }

# error messages never echo the bad value, in case someone pastes a key
need_address() {
  local v="${!1:-}"
  [[ "$v" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "$1 must be set to a 20 byte 0x address"
}

signer_args() {
  if [[ "${LEDGER:-}" == 1 && -z "${ACCOUNT:-}" ]]; then
    SIGNER=(--ledger)
  elif [[ -n "${ACCOUNT:-}" && -z "${LEDGER:-}" ]]; then
    [[ "$ACCOUNT" =~ ^[A-Za-z0-9_.][A-Za-z0-9_.-]*$ ]] || die "ACCOUNT must be a keystore name"
    [[ ! "$ACCOUNT" =~ ^(0x)?[0-9a-fA-F]{64}$ ]] || die "ACCOUNT looks like a private key. Use a keystore name"
    SIGNER=(--account "$ACCOUNT")
  else
    die "--broadcast needs exactly one of ACCOUNT=<keystore name> or LEDGER=1"
  fi
}

check_chain() {
  local id
  id=$(cast chain-id --rpc-url "$RPC_URL")
  [[ "$id" == "$CHAIN_ID" ]] || die "RPC chain id is $id, expected testnet $CHAIN_ID"
}

# PIN is only set while observing. Otherwise reads are against latest
PIN=
call() { cast call --rpc-url "$RPC_URL" ${PIN:+--block "$PIN"} "$@"; }
word() { awk '{print $1; exit}'; }
read_uint() { call "$CONTRACT" "$1" "${@:2}" | word; }
exists_on_core() { call "$USER_EXISTS" "$(cast abi-encode 'f(address)' "$1")"; }
is_true() { [[ "$1" =~ 1$ ]]; }
core_usdc() { # total, raw
  local r
  r=$(call "$SPOT_BALANCE" "$(cast abi-encode 'f(address,uint64)' "$1" "$USDC")") || return 1
  cast abi-decode 'f()(uint64,uint64,uint64)' "$r" | word
}
info() { curl -sS --fail "$API_URL" -H 'Content-Type: application/json' -d "$1"; }

need_contract() {
  need_address CONTRACT
  local code
  code=$(cast code "$CONTRACT" --rpc-url "$RPC_URL")
  [[ "$code" != 0x ]] || die "no code at CONTRACT"
}

need_owner() {
  need_address OWNER
  local on_chain
  on_chain=$(call "$CONTRACT" 'owner()(address)')
  [[ "$(tr 'A-F' 'a-f' <<<"$on_chain")" == "$(tr 'A-F' 'a-f' <<<"$OWNER")" ]] || die "OWNER is not the contract owner"
}

# runs before anything is sent, so a bad RUN_DIR can't lose a receipt
prepare_run_dir() {
  local root probe
  root=$(pwd -P)
  # resolve the closest existing parent first, so nothing gets created inside the repo
  [[ "$RUN_DIR" == /* ]] || die "RUN_DIR must be an absolute path"
  probe=$RUN_DIR
  while [[ ! -d "$probe" ]]; do probe=$(dirname "$probe"); done
  probe=$(cd "$probe" && pwd -P)
  [[ "$probe/" != "$root/"* ]] || die "RUN_DIR must be outside the repository"
  mkdir -p "$RUN_DIR"
  RUN_DIR=$(cd "$RUN_DIR" && pwd -P)
  [[ "$RUN_DIR/" != "$root/"* ]] || die "RUN_DIR must be outside the repository"
  [[ -w "$RUN_DIR" ]] || die "RUN_DIR is not writable"
}

out_file() { echo "$RUN_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$$-$1.json"; }

write_atomic() { printf '%s\n' "$2" >"$1.tmp" && mv "$1.tmp" "$1"; }

print_receipt() { # receipt file
  jq -r '"block:  \(.blockNumber)\nstatus: \(.status)\ncontract: \(.contractAddress // .to)"' "$1"
  local rec stl exp
  rec=$(cast sig-event 'ActionRecorded(uint256)')
  stl=$(cast sig-event 'ActionSettled(uint256)')
  exp=$(cast sig-event 'ActionExpired(uint256)')
  jq -r --arg r "$rec" --arg s "$stl" --arg e "$exp" '
    .logs[] | (if .topics[0]==$r then "ActionRecorded" elif .topics[0]==$s then "ActionSettled"
               elif .topics[0]==$e then "ActionExpired" else empty end) + " id=" + .topics[1]' "$1"
  echo "saved:  $1"
}

# prints the receipt for exactly this hash, or fails. A failure says nothing about the transaction
fetch_receipt() {
  local out
  out=$(cast receipt --async "$1" --rpc-url "$RPC_URL" --json 2>/dev/null) || return 1
  out=$(jq -ec 'if has("schema_version") then .data else . end' <<<"$out" 2>/dev/null) || return 1
  jq -e --arg h "$1" '(.transactionHash | ascii_downcase) == $h and (.status == "0x1" or .status == "0x0")' \
    <<<"$out" >/dev/null 2>&1 || return 1
  printf '%s\n' "$out"
}

store_receipt() { # record-file receipt-json
  local f=${1%.tx.json}.receipt.json
  write_atomic "$f" "$2" || { printf '%s\n' "$2"; die "could not save the receipt, copy it from above"; }
  print_receipt "$f"
}

unknown_outcome() { # reason hash
  echo "outcome unknown: $1" >&2
  echo "The transaction may or may not have been broadcast. Do not run the command again." >&2
  echo "Check with: scripts/testnet.sh receipt $2" >&2
  exit 4
}

require_no_unresolved() {
  local f
  for f in "$RUN_DIR"/*.tx.json; do
    [[ ! -e "$f" || -e "${f%.tx.json}.receipt.json" ]] ||
      die "no saved receipt for $f. Run 'scripts/testnet.sh receipt' and find out what happened before sending anything else"
  done
}

# sign, save the hash, then publish, so the hash is on disk before anything can reach the network
submit() { # label, then cast mktx target arguments
  local label=$1
  shift
  signer_args
  require_no_unresolved
  local raw hash record body out receipt i
  raw=$(cast mktx --rpc-url "$RPC_URL" --chain "$CHAIN_ID" --from "$OWNER" "${SIGNER[@]}" "$@") ||
    die "signing failed. This script published nothing"
  [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]] || die "cast mktx returned no raw transaction. This script published nothing"
  hash=$(cast keccak "$raw")
  [[ "$hash" =~ ^0x[0-9a-f]{64}$ ]] || die "could not hash the transaction. This script published nothing"
  record=$(out_file "$label")
  record=${record%.json}.tx.json
  body=$(jq -n --arg hash "$hash" --arg label "$label" --arg from "$OWNER" --arg raw "$raw" \
    --argjson chain "$CHAIN_ID" --argjson at "$(now_ms)" \
    '{hash:$hash, label:$label, from:$from, chainId:$chain, signedAtMs:$at, rawTx:$raw}')
  write_atomic "$record" "$body" || die "could not save the transaction record. This script published nothing"
  echo "tx:     $hash"
  echo "record: $record"

  # one attempt. never resubmitted automatically
  out=$(cast publish --async --rpc-url "$RPC_URL" "$raw" 2>&1) || unknown_outcome "submission returned an error: $out" "$hash"

  for ((i = 0; i < RECEIPT_TRIES; i++)); do
    if receipt=$(fetch_receipt "$hash"); then
      store_receipt "$record" "$receipt"
      [[ "$(jq -r .status <<<"$receipt")" == 0x1 ]] || die "EVM transaction reverted"
      return
    fi
    sleep "$RECEIPT_WAIT"
  done
  unknown_outcome "no receipt yet" "$hash"
}

# state changing call. dry run is an eth_call from OWNER
transact() { # label signature args...
  local label=$1
  shift
  if [[ $BROADCAST == 0 ]]; then
    call --from "$OWNER" "$CONTRACT" "$@" >/dev/null
    echo "dry run ok: $1 would not revert right now. Nothing was signed or sent."
    return
  fi
  submit "$label" "$CONTRACT" "$@"
}

cmd_receipt() {
  local want=${1:-} f hash receipt found=0 missing=0
  [[ -z "$want" || "$want" =~ ^0x[0-9a-f]{64}$ ]] || die "HASH must be a 0x transaction hash"
  for f in "$RUN_DIR"/*.tx.json; do
    [[ -e "$f" ]] || continue
    hash=$(jq -er .hash "$f")
    if [[ -n "$want" ]]; then
      [[ "$hash" == "$want" ]] || continue
    elif [[ -e "${f%.tx.json}.receipt.json" ]]; then
      continue
    fi
    found=1
    echo "tx:     $hash"
    if receipt=$(fetch_receipt "$hash"); then
      store_receipt "$f" "$receipt"
    else
      missing=1
      echo "no receipt available. This does not show that it was never broadcast, or that it won't be mined."
    fi
  done
  if [[ $found == 0 ]]; then
    # never query a value we didn't write ourselves, it could be a pasted key
    [[ -z "$want" ]] || die "no saved record for that hash in RUN_DIR. Nothing was queried"
    echo "no unresolved transactions"
  fi
  [[ $missing == 0 ]] || exit 4
}

cmd_preflight() {
  need_address OWNER
  need_address RECIPIENT
  local info_usdc
  info_usdc=$(cast abi-decode 'f()((string,uint64[],uint64,address,address,uint8,uint8,int8))' \
    "$(call "$TOKEN_INFO" "$(cast abi-encode 'f(uint64)' $USDC)")")
  [[ "$info_usdc" == '("USDC",'*', 8, 8, -2)' ]] || die "token $USDC is not the expected USDC: $info_usdc"
  echo "chain id:            $CHAIN_ID"
  echo "token $USDC:             USDC, 8 wei decimals"
  echo "owner gas (wei):     $(cast balance "$OWNER" --rpc-url "$RPC_URL")"
  echo "owner on core:       $(exists_on_core "$OWNER")"
  echo "owner core USDC raw: $(core_usdc "$OWNER")"
  echo "recipient on core:   $(exists_on_core "$RECIPIENT")"
}

cmd_deploy() {
  need_address OWNER
  if [[ $BROADCAST == 0 ]]; then
    local code
    code=$(forge inspect "$TARGET" bytecode)
    echo "dry run: estimated deploy gas $(cast estimate --rpc-url "$RPC_URL" --from "$OWNER" --create "$code")"
    echo "nothing was signed or sent."
    return
  fi
  local code
  code=$(forge inspect "$TARGET" bytecode)
  [[ "$code" =~ ^0x[0-9a-fA-F]+$ ]] || die "could not get SpotSender bytecode"
  submit deploy --create "$code"
}

cmd_send() {
  need_contract
  need_owner
  need_address RECIPIENT
  if [[ ! "${AMOUNT:-}" =~ ^[1-9][0-9]{0,8}$ ]] || ((AMOUNT > MAX_AMOUNT)); then
    die "AMOUNT must be 1..$MAX_AMOUNT raw units"
  fi
  [[ "$(tr 'A-F' 'a-f' <<<"$RECIPIENT")" != "$(tr 'A-F' 'a-f' <<<"$CONTRACT")" ]] || die "RECIPIENT is the contract"
  [[ "$(read_uint 'status(uint256)(uint8)' 1)" == 0 ]] || die "this contract already sent once. Deploy a new one"
  local r_exists c_exists
  r_exists=$(exists_on_core "$RECIPIENT")
  c_exists=$(exists_on_core "$CONTRACT")
  is_true "$r_exists" || die "RECIPIENT does not exist on HyperCore (would add an activation fee)"
  if [[ "${EXPECT_REJECT:-}" == 1 ]]; then
    ! is_true "$c_exists" || die "EXPECT_REJECT needs a contract that is not on HyperCore"
  else
    is_true "$c_exists" || die "contract is not on HyperCore yet. Fund it first"
    local bal
    bal=$(core_usdc "$CONTRACT")
    ((bal >= AMOUNT)) || die "contract holds $bal raw USDC, less than AMOUNT"
  fi
  transact send 'send(address,uint64,uint64)' "$RECIPIENT" "$USDC" "$AMOUNT"
}

now_ms() { jq -n 'now * 1000 | floor'; }

# does an eth_call at an older block really run there? the public RPC accepts it and answers from latest
block_honoured() { # block
  local r v
  r=$(cast call --rpc-url "$RPC_URL" --block "$1" --create "$NUMBER_PROBE") || return 1
  v=$(cast to-dec "$r") || return 1
  [[ "$v" == "$1" ]]
}

no_result() { echo "$1"; return 1; }

# prints the EVM values at block $1 as JSON, or the reason they can't be trusted and fails.
# runs inside `if`, where set -e is off, so every read checks its own result
snapshot() { # block hash
  local n=$1 want_hash=$2 l1a l1b code on_owner pending unresolved status1 sim c_exists c_bal r_bal again
  block_honoured $((n - 10)) || no_result "RPC did not execute an eth_call at an older block" || return 1
  PIN=$n
  l1a=$(call "$L1_BLOCK" 0x) || no_result "L1 block precompile unavailable at block $n" || return 1
  code=$(cast code --rpc-url "$RPC_URL" --block "$n" "$CONTRACT") || no_result "code unavailable at block $n" || return 1
  [[ "$code" != 0x ]] || no_result "no code at CONTRACT in block $n" || return 1
  on_owner=$(call "$CONTRACT" 'owner()(address)') || no_result "owner() unavailable" || return 1
  [[ "$(tr 'A-F' 'a-f' <<<"$on_owner")" == "$(tr 'A-F' 'a-f' <<<"$OWNER")" ]] || no_result "OWNER is not the contract owner" || return 1
  pending=$(read_uint 'pendingId()(uint256)') || no_result "pendingId() unavailable" || return 1
  unresolved=$(read_uint 'unresolvedId()(uint256)') || no_result "unresolvedId() unavailable" || return 1
  status1=$(read_uint 'status(uint256)(uint8)' 1) || no_result "status(1) unavailable" || return 1
  # eth_call only: what checkSettled() would return. a revert is a result, any other error is not
  if ! sim=$(call --from "$OWNER" "$CONTRACT" 'checkSettled()(bool)' 2>&1); then
    [[ "$sim" == *"execution reverted"* ]] || no_result "checkSettled() simulation failed" || return 1
    sim="call reverted: $sim"
  fi
  c_exists=$(exists_on_core "$CONTRACT") || no_result "user exists precompile unavailable" || return 1
  c_bal=$(core_usdc "$CONTRACT") || no_result "contract balance unavailable" || return 1
  r_bal=$(core_usdc "$RECIPIENT") || no_result "recipient balance unavailable" || return 1
  sleep "$PRECOMPILE_WAIT"
  l1b=$(call "$L1_BLOCK" 0x) || no_result "L1 block precompile unavailable on re-read" || return 1
  [[ "$l1a" == "$l1b" ]] || no_result "precompile values moved between reads, so they are not from block $n" || return 1
  block_honoured $((n - 10)) || no_result "RPC stopped executing at older blocks" || return 1
  again=$(cast block "$n" --rpc-url "$RPC_URL" --json | jq -er '(.data // .).hash') || no_result "could not re-read block $n" || return 1
  [[ "$again" == "$want_hash" ]] || no_result "block hash changed" || return 1
  jq -n --arg pendingId "$pending" --arg unresolvedId "$unresolved" --arg status1 "$status1" --arg sim "$sim" \
    --arg l1 "$l1a" --arg cExists "$c_exists" --arg cBal "$c_bal" --arg rBal "$r_bal" \
    '{pendingId:$pendingId, unresolvedId:$unresolvedId, status1:$status1, simulatedCheckSettled:$sim,
      l1BlockPrecompile:$l1, contractExists:$cExists, contractUsdcRaw:$cBal, recipientUsdcRaw:$rBal}'
}

api_read() { # request body -> response with its own timestamps
  local from body
  from=$(now_ms)
  if body=$(info "$1" 2>&1) && jq -e . >/dev/null 2>&1 <<<"$body"; then
    jq -n --argjson a "$from" --argjson b "$(now_ms)" --argjson body "$body" \
      '{requestedAtMs:$a, receivedAtMs:$b, ok:true, body:$body}'
  else
    jq -n --argjson a "$from" --argjson b "$(now_ms)" --arg err "$body" \
      '{requestedAtMs:$a, receivedAtMs:$b, ok:false, error:$err}'
  fi
}

# strict decoding: anything unexpected is a failure, never a default
uint64_of() { # one 32 byte word that fits uint64
  [[ "$1" =~ ^0x0{48}[0-9a-f]{16}$ ]] || return 1
  cast to-dec "0x${1:50}"
}
bool_of() {
  [[ "$1" =~ ^0x0{63}[01]$ ]] || return 1
  if [[ "$1" == *1 ]]; then echo true; else echo false; fi
}
address_of() {
  [[ "$1" =~ ^0x0{24}[0-9a-f]{40}$ ]] || return 1
  echo "0x${1:26}"
}
spot_total_of() { # (total, hold, entryNtl)
  [[ "$1" =~ ^0x[0-9a-f]{192}$ ]] || return 1
  uint64_of "0x${1:66:64}" >/dev/null || return 1
  uint64_of "0x${1:130:64}" >/dev/null || return 1
  uint64_of "0x${1:2:64}"
}

batch_add() { # target, then cast arguments that print the calldata
  local d
  d=$(cast "${@:2}") || return 1
  list="${list:+$list,}($1,true,$d)"
}

# one eth_call on latest state. prints the result as JSON, or the reason there is none and fails.
# runs inside `if`, where set -e is off, so every step checks its own result
single_call() {
  local code codehash list="" data out decoded entry re s d i
  local ok=() ret=()
  local names=(chainId blockNumber timestamp owner pendingId unresolvedId status1 contractExists contractSpot recipientSpot l1Block checkSettled)

  code=$(cast code --rpc-url "$RPC_URL" "$MULTICALL3") || no_result "could not read Multicall3 code" || return 1
  codehash=$(cast keccak "$code") || no_result "could not hash Multicall3 code" || return 1
  [[ "$codehash" == "$MULTICALL3_CODEHASH" ]] || no_result "code at the Multicall3 address is not the verified runtime" || return 1

  # checkSettled() writes storage inside the simulation, so it must stay LAST, after every getter
  batch_add "$MULTICALL3" calldata 'getChainId()' &&
    batch_add "$MULTICALL3" calldata 'getBlockNumber()' &&
    batch_add "$MULTICALL3" calldata 'getCurrentBlockTimestamp()' &&
    batch_add "$CONTRACT" calldata 'owner()' &&
    batch_add "$CONTRACT" calldata 'pendingId()' &&
    batch_add "$CONTRACT" calldata 'unresolvedId()' &&
    batch_add "$CONTRACT" calldata 'status(uint256)' 1 &&
    batch_add "$USER_EXISTS" abi-encode 'f(address)' "$CONTRACT" &&
    batch_add "$SPOT_BALANCE" abi-encode 'f(address,uint64)' "$CONTRACT" "$USDC" &&
    batch_add "$SPOT_BALANCE" abi-encode 'f(address,uint64)' "$RECIPIENT" "$USDC" &&
    list="$list,($L1_BLOCK,true,0x)" &&
    batch_add "$CONTRACT" calldata 'checkSettled()' || no_result "could not build the batch" || return 1

  data=$(cast calldata 'aggregate3((address,bool,bytes)[])' "[$list]") || no_result "could not encode the batch" || return 1
  out=$(cast call --rpc-url "$RPC_URL" "$MULTICALL3" "$data") || no_result "the batch eth_call failed" || return 1
  decoded=$(cast abi-decode 'f()((bool,bytes)[])' "$out") || no_result "could not decode the batch result" || return 1

  entry='\((true|false), 0x[0-9a-f]*\)'
  re="^\\[${entry}(, ${entry})*\\]\$"
  [[ "$decoded" =~ $re ]] || no_result "malformed batch result" || return 1
  while read -r s d; do
    ok+=("$s")
    ret+=("$d")
  done < <(grep -oE '(true|false), 0x[0-9a-f]*' <<<"$decoded" | tr -d ',')
  ((${#ret[@]} == ${#names[@]})) || no_result "expected ${#names[@]} results, got ${#ret[@]}" || return 1
  for ((i = 0; i < ${#names[@]} - 1; i++)); do
    [[ "${ok[i]}" == true ]] || no_result "subcall failed: ${names[i]}" || return 1
  done

  local chain number stamp on_owner pending unresolved status1 c_exists c_bal r_bal l1 sim
  chain=$(uint64_of "${ret[0]}") || no_result "malformed chainId" || return 1
  number=$(uint64_of "${ret[1]}") || no_result "malformed blockNumber" || return 1
  stamp=$(uint64_of "${ret[2]}") || no_result "malformed timestamp" || return 1
  on_owner=$(address_of "${ret[3]}") || no_result "malformed owner" || return 1
  pending=$(uint64_of "${ret[4]}") || no_result "malformed pendingId" || return 1
  unresolved=$(uint64_of "${ret[5]}") || no_result "malformed unresolvedId" || return 1
  status1=$(uint64_of "${ret[6]}") || no_result "malformed status1" || return 1
  c_exists=$(bool_of "${ret[7]}") || no_result "malformed contractExists" || return 1
  c_bal=$(spot_total_of "${ret[8]}") || no_result "malformed contractSpot" || return 1
  r_bal=$(spot_total_of "${ret[9]}") || no_result "malformed recipientSpot" || return 1
  l1=$(uint64_of "${ret[10]}") || no_result "malformed l1Block" || return 1

  [[ "$chain" == "$CHAIN_ID" ]] || no_result "batch ran on chain $chain" || return 1
  [[ "$on_owner" == "$(tr 'A-F' 'a-f' <<<"$OWNER")" ]] || no_result "OWNER is not the contract owner" || return 1
  ((status1 <= 3)) || no_result "status1 out of range" || return 1

  if [[ "${ok[11]}" == true ]]; then
    sim=$(bool_of "${ret[11]}") || no_result "malformed checkSettled result" || return 1
    [[ "$pending" != 0 ]] || no_result "checkSettled succeeded with nothing pending" || return 1
  else
    [[ "${ret[11]}" == "$NOTHING_PENDING" ]] || no_result "subcall failed: checkSettled" || return 1
    [[ "$pending" == 0 ]] || no_result "NothingPending although pendingId is $pending" || return 1
    sim="reverted: NothingPending"
  fi

  jq -n --argjson number "$number" --argjson stamp "$stamp" --arg pendingId "$pending" --arg unresolvedId "$unresolved" \
    --arg status1 "$status1" --arg sim "$sim" --arg l1 "$l1" --arg cExists "$c_exists" --arg cBal "$c_bal" --arg rBal "$r_bal" \
    '{blockNumber:$number, blockTimestamp:$stamp,
      values:{pendingId:$pendingId, unresolvedId:$unresolvedId, status1:$status1, simulatedCheckSettled:$sim,
              l1BlockPrecompile:$l1, contractExists:$cExists, contractUsdcRaw:$cBal, recipientUsdcRaw:$rBal}}'
}

# never falls back to the other mode
observe_single_call() {
  local result assurance
  assurance="one eth_call on latest state: EVM values share that call. blockNumber and blockTimestamp are the node's execution context, which may not be a produced block, so no hash is recorded"
  if result=$(single_call); then
    jq -n --arg a "$assurance" --argjson r "$result" \
      '{status:"complete", reason:null, assurance:$a, blockNumber:$r.blockNumber, blockTimestamp:$r.blockTimestamp,
        blockHash:null, values:$r.values}'
  else
    jq -n --arg a "$assurance" --arg reason "$result" \
      '{status:"incomplete", reason:$reason, assurance:$a, blockNumber:null, blockTimestamp:null, blockHash:null, values:null}'
  fi
}

observe_historical() {
  local head n hash stamp evm=complete reason="" values assurance
  assurance="heuristic: the RPC ran an eth_call at an older block number and the L1 block precompile did not move between reads. Neither proves that precompile values belong to this block"
  head=$(cast block latest --rpc-url "$RPC_URL" --json | jq -ec '.data // .') || die "could not capture a block" # newer cast wraps this in .data
  n=$(cast to-dec "$(jq -er .number <<<"$head")") || die "could not capture a block number"
  hash=$(jq -er .hash <<<"$head") || die "could not capture a block hash"
  stamp=$(jq -er .timestamp <<<"$head") || die "could not capture a block timestamp"
  if ! values=$(snapshot "$n" "$hash"); then evm=incomplete reason=$values values=null; fi
  jq -n --arg evm "$evm" --arg reason "$reason" --arg a "$assurance" --argjson n "$n" --arg hash "$hash" \
    --argjson stamp "$(cast to-dec "$stamp")" --argjson values "$values" \
    '{status:$evm, reason:(if $reason == "" then null else $reason end), assurance:$a,
      blockNumber:$n, blockTimestamp:$stamp, blockHash:$hash, values:$values}'
}

cmd_observe() {
  local label=${1:-}
  [[ "$label" =~ ^[a-z0-9-]+$ ]] || die "observe needs a LABEL (lowercase, digits, dashes)"
  need_address OWNER
  need_address CONTRACT
  need_address RECIPIENT
  local evm c_state r_state ledger f mode_name
  case "$MODE" in
    single-call) mode_name=single-call-latest; evm=$(observe_single_call) ;;
    historical) mode_name=historical-pinned; evm=$(observe_historical) ;;
  esac
  c_state=$(api_read "{\"type\":\"spotClearinghouseState\",\"user\":\"$CONTRACT\"}")
  r_state=$(api_read "{\"type\":\"spotClearinghouseState\",\"user\":\"$RECIPIENT\"}")
  ledger=$(api_read "{\"type\":\"userNonFundingLedgerUpdates\",\"user\":\"$CONTRACT\",\"startTime\":0}")
  f=$(out_file "observe-$label-$MODE")
  jq -n --arg mode "$mode_name" --arg contract "$CONTRACT" --arg recipient "$RECIPIENT" \
    --argjson evm "$evm" --argjson c "$c_state" --argjson r "$r_state" --argjson l "$ledger" \
    '{status: (if $evm.status == "complete" and $c.ok and $r.ok and $l.ok then "complete" else "incomplete" end),
      mode:$mode, atomic:false, contract:$contract, recipient:$recipient, evm:$evm,
      api:{contractSpot:$c, recipientSpot:$r, contractLedger:$l}}' >"$f"
  jq 'del(.api.recipientSpot)' "$f"
  echo "saved: $f"
  if [[ "$(jq -r .status "$f")" != complete ]]; then
    echo "OBSERVATION INCOMPLETE: $(jq -r '.evm.reason // "an info API request failed"' "$f")" >&2
    exit 3
  fi
}

BROADCAST=0
MODE=""
ARGS=()
for a in "$@"; do
  case "$a" in
    --broadcast) BROADCAST=1 ;;
    --mode=single-call | --mode=historical)
      [[ -z "$MODE" ]] || die "give --mode once"
      MODE=${a#--mode=}
      ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option. This script takes no key or signer flags, see --help" ;;
    *) ARGS+=("$a") ;;
  esac
done
CMD=${ARGS[0]:-}
case "$CMD" in
  preflight | deploy | send | check | expire) ((${#ARGS[@]} == 1)) || die "unexpected extra argument" ;;
  observe) ((${#ARGS[@]} == 2)) || die "usage: observe LABEL" ;;
  receipt) ((${#ARGS[@]} <= 2)) || die "usage: receipt [HASH]" ;;
  *) usage >&2; exit 1 ;;
esac
if [[ "$CMD" == observe ]]; then
  [[ -n "$MODE" ]] || die "observe needs --mode=single-call or --mode=historical"
else
  [[ -z "$MODE" ]] || die "--mode only applies to observe"
fi
cd "$(dirname "$0")/.."
prepare_run_dir
for t in cast forge jq curl; do command -v "$t" >/dev/null || die "$t not found"; done
check_chain

case "$CMD" in
  preflight) cmd_preflight ;;
  deploy) cmd_deploy ;;
  send) cmd_send ;;
  observe) cmd_observe "${ARGS[1]}" ;;
  receipt) cmd_receipt "${ARGS[1]:-}" ;;
  check) need_contract; need_owner; transact check 'checkSettled()' ;;
  expire) need_contract; need_owner; transact expire 'expire()' ;;
esac
