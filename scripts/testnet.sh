#!/usr/bin/env bash
# Testnet smoke test for SpotSender. See docs/testnet-smoke-test.md.
# Nothing is signed or sent unless you pass --broadcast. Never takes a private key.
set -euo pipefail

RPC_URL="${RPC_URL:-https://rpc.hyperliquid-testnet.xyz/evm}"
API_URL="${API_URL:-https://api.hyperliquid-testnet.xyz/info}"
RUN_DIR="${RUN_DIR:-$HOME/corewriter-testnet-runs}"

CHAIN_ID=998
USDC=0                  # HyperCore token index, 8 wei decimals
MAX_AMOUNT=100000000    # 1 USDC
SPOT_BALANCE=0x0000000000000000000000000000000000000801
TOKEN_INFO=0x000000000000000000000000000000000000080C
USER_EXISTS=0x0000000000000000000000000000000000000810
TARGET=test/PendingActions.t.sol:SpotSender

usage() {
  cat <<'U'
usage: scripts/testnet.sh <command> [--broadcast]

  preflight       read-only: network, token, owner and recipient checks
  deploy          deploy a new SpotSender
  send            send AMOUNT raw USDC from CONTRACT to RECIPIENT (one per contract)
  observe LABEL   read-only snapshot of contract, precompiles and info API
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

call() { cast call "$@" --rpc-url "$RPC_URL"; }
word() { awk '{print $1; exit}'; }
read_uint() { call "$CONTRACT" "$1" "${@:2}" | word; }
exists_on_core() { call "$USER_EXISTS" "$(cast abi-encode 'f(address)' "$1")"; }
is_true() { [[ "$1" =~ 1$ ]]; }
core_usdc() { # total, raw
  local r
  r=$(call "$SPOT_BALANCE" "$(cast abi-encode 'f(address,uint64)' "$1" "$USDC")")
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

save_receipt() { # label receipt-json
  local f
  f=$(out_file "$1")
  printf '%s\n' "$2" >"$f" || { printf '%s\n' "$2"; die "could not save the receipt, copy it from above"; }
  jq -r '"tx:     \(.transactionHash)\nblock:  \(.blockNumber)\nstatus: \(.status)\ncontract: \(.contractAddress // .to)"' "$f"
  local rec stl exp
  rec=$(cast sig-event 'ActionRecorded(uint256)')
  stl=$(cast sig-event 'ActionSettled(uint256)')
  exp=$(cast sig-event 'ActionExpired(uint256)')
  jq -r --arg r "$rec" --arg s "$stl" --arg e "$exp" '
    .logs[] | (if .topics[0]==$r then "ActionRecorded" elif .topics[0]==$s then "ActionSettled"
               elif .topics[0]==$e then "ActionExpired" else empty end) + " id=" + .topics[1]' "$f"
  echo "saved:  $f"
  [[ "$(jq -r .status "$f")" == 0x1 ]] || die "EVM transaction reverted"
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
  signer_args
  local receipt
  receipt=$(cast send "$CONTRACT" "$@" --rpc-url "$RPC_URL" --from "$OWNER" "${SIGNER[@]}" --json)
  save_receipt "$label" "$receipt"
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
  signer_args
  local out hash
  out=$(forge create "$TARGET" --rpc-url "$RPC_URL" --from "$OWNER" "${SIGNER[@]}" --broadcast --json)
  hash=$(jq -er .transactionHash <<<"$out") || die "no transaction hash in forge output: $out"
  save_receipt deploy "$(cast receipt "$hash" --rpc-url "$RPC_URL" --json)"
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

cmd_observe() {
  local label=${1:-}
  [[ "$label" =~ ^[a-z0-9-]+$ ]] || die "observe needs a LABEL (lowercase, digits, dashes)"
  need_contract
  need_owner
  need_address RECIPIENT
  local f sim head pending unresolved status1 c_exists c_bal r_bal c_state r_state ledger
  head=$(cast block latest --rpc-url "$RPC_URL" --json | jq -c '.data // .') # newer cast wraps this in .data
  # eth_call only: what checkSettled() would return, without changing anything
  sim=$(call --from "$OWNER" "$CONTRACT" 'checkSettled()(bool)' 2>&1) || sim="call reverted: $sim"
  pending=$(read_uint 'pendingId()(uint256)')
  unresolved=$(read_uint 'unresolvedId()(uint256)')
  status1=$(read_uint 'status(uint256)(uint8)' 1)
  c_exists=$(exists_on_core "$CONTRACT")
  c_bal=$(core_usdc "$CONTRACT")
  r_bal=$(core_usdc "$RECIPIENT")
  c_state=$(info "{\"type\":\"spotClearinghouseState\",\"user\":\"$CONTRACT\"}")
  r_state=$(info "{\"type\":\"spotClearinghouseState\",\"user\":\"$RECIPIENT\"}")
  ledger=$(info "{\"type\":\"userNonFundingLedgerUpdates\",\"user\":\"$CONTRACT\",\"startTime\":0}")
  f=$(out_file "observe-$label")
  jq -n \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg block "$(jq -r .number <<<"$head")" \
    --arg blockTime "$(jq -r .timestamp <<<"$head")" \
    --arg contract "$CONTRACT" --arg recipient "$RECIPIENT" \
    --arg pendingId "$pending" --arg unresolvedId "$unresolved" --arg status1 "$status1" --arg sim "$sim" \
    --arg cExists "$c_exists" --arg cBal "$c_bal" --arg rBal "$r_bal" \
    --argjson cState "$c_state" --argjson rState "$r_state" --argjson ledger "$ledger" \
    '{observedAt:$at, evmBlock:$block, evmBlockTime:$blockTime, contract:$contract, recipient:$recipient,
      pendingId:$pendingId, unresolvedId:$unresolvedId, status1:$status1, simulatedCheckSettled:$sim,
      precompile:{contractExists:$cExists, contractUsdcRaw:$cBal, recipientUsdcRaw:$rBal},
      api:{contractSpot:$cState, recipientSpot:$rState, contractLedger:$ledger}}' >"$f"
  jq 'del(.api.recipientSpot)' "$f"
  echo "saved: $f"
}

BROADCAST=0
ARGS=()
for a in "$@"; do
  case "$a" in
    --broadcast) BROADCAST=1 ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option. This script takes no key or signer flags, see --help" ;;
    *) ARGS+=("$a") ;;
  esac
done
CMD=${ARGS[0]:-}
case "$CMD" in
  preflight | deploy | send | check | expire) ((${#ARGS[@]} == 1)) || die "unexpected extra argument" ;;
  observe) ((${#ARGS[@]} == 2)) || die "usage: observe LABEL" ;;
  *) usage >&2; exit 1 ;;
esac
cd "$(dirname "$0")/.."
prepare_run_dir
for t in cast forge jq curl; do command -v "$t" >/dev/null || die "$t not found"; done
check_chain

case "$CMD" in
  preflight) cmd_preflight ;;
  deploy) cmd_deploy ;;
  send) cmd_send ;;
  observe) cmd_observe "${ARGS[1]}" ;;
  check) need_contract; need_owner; transact check 'checkSettled()' ;;
  expire) need_contract; need_owner; transact expire 'expire()' ;;
esac
