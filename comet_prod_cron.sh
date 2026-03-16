#!/usr/bin/env bash
# Comet production cron: creates jams, appends, withdraws, and deposit-mints on L1.
# Requires: bash, cast (Foundry), jq. Run from repo root or same dir as cronjob.env.
set -euo pipefail

# Log failing commands with line number and exit status before the script aborts.
err_handler() {
  local exit_code=$?
  local cmd=${BASH_COMMAND:-"<unknown>"}
  echo "[ERROR] Command failed (exit=$exit_code) at line ${BASH_LINENO[0]}: $cmd" >&2
}
set -o errtrace
trap err_handler ERR

# --- Load env from cronjob.env for local/dev runs (optional) ---
# In production (e.g. fly.io), configure all required variables via the process environment
# instead of using a cronjob.env file. If cronjob.env is missing, we simply rely on env vars.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/cronjob.env" ]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/cronjob.env"
elif [ -f "$SCRIPT_DIR/../cronjob.env" ]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/../cronjob.env"
fi

: "${RPC_URL:?RPC_URL is required}"
: "${INPUT_BOX_ADDRESS:?INPUT_BOX_ADDRESS is required}"
: "${APPLICATION_ADDRESS:?APPLICATION_ADDRESS is required}"
: "${ETHER_PORTAL_ADDRESS:?ETHER_PORTAL_ADDRESS is required}"
: "${ACCOUNT1_PK:?ACCOUNT1_PK is required}"
: "${ACCOUNT2_PK:?ACCOUNT2_PK is required}"
: "${ACCOUNT3_PK:?ACCOUNT3_PK is required}"

JAM_COUNT="${JAM_COUNT:-5}"
# If START_JAM_ID is not provided, it will be derived from inspect (max existing jam id + 1).
START_JAM_ID="${START_JAM_ID:-}"
# Seconds to wait after create before first append, and after first append before second append (e.g. 1800 = 30 min)
SLEEP_BETWEEN_STEPS="${SLEEP_BETWEEN_STEPS:-1800}"
# Seconds between starting one jam and the next (e.g. 900 = 15 min). Jams are created every CREATE_INTERVAL.
CREATE_INTERVAL="${CREATE_INTERVAL:-900}"

# Number of 15-min slots to wait before first append and before second append (must divide evenly: APPEND_WINDOW / CREATE_INTERVAL)
APPEND_WINDOW="${SLEEP_BETWEEN_STEPS}"
APPEND_SLOTS=$((APPEND_WINDOW / CREATE_INTERVAL))
if [ "$APPEND_SLOTS" -lt 1 ]; then
  echo "APPEND_WINDOW ($APPEND_WINDOW) must be >= CREATE_INTERVAL ($CREATE_INTERVAL)." >&2
  exit 1
fi

# Normalize private keys: cast expects 0x-prefixed hex; allow without prefix in env
normalize_pk() { if [[ "$1" != 0x* ]]; then echo "0x$1"; else echo "$1"; fi; }
ACCOUNTS=("$(normalize_pk "$ACCOUNT1_PK")" "$(normalize_pk "$ACCOUNT2_PK")" "$(normalize_pk "$ACCOUNT3_PK")")

# --- Inspect helpers: get next jam ID from backend state ---
# INSPECT_URL can be provided explicitly; if not, default to base-sepolia rollups endpoint.
INSPECT_URL="${INSPECT_URL:-https://base-sepolia.rollups.cartesi.io/v2/inspect/comet}"

get_next_jam_id() {
  local payload="alljams"

  echo "[INFO] Inspecting jams from: $INSPECT_URL"

  local response
  response="$(curl -sS -X POST \
    -H "Accept: application/json" \
    -d "$payload" \
    "$INSPECT_URL")"

  echo "[DEBUG] Raw inspect response:"
  echo "$response" | jq '.'

  local status
  status="$(echo "$response" | jq -r '.status // empty')"
  if [[ "$status" == "Exception" ]]; then
    local exception_payload
    exception_payload="$(echo "$response" | jq -r '.exception_payload // ""')"
    if [[ -n "$exception_payload" && "$exception_payload" != "0x" ]]; then
      local decoded_exception
      decoded_exception="$(printf '%s' "${exception_payload#0x}" | xxd -r -p || true)"
      echo "[ERROR] Inspect returned exception: $decoded_exception" >&2
    else
      echo "[ERROR] Inspect returned exception (no payload)" >&2
    fi
    return 1
  fi

  local payload_hex
  payload_hex="$(echo "$response" | jq -r '.reports[0].payload // ""')"
  if [[ -z "$payload_hex" || "$payload_hex" == "null" || "$payload_hex" == "0x" ]]; then
    echo "[INFO] No jams found in inspect response. Next jam ID: 0"
    echo "0"
    return 0
  fi

  local payload_json
  payload_json="$(printf '%s' "${payload_hex#0x}" | xxd -r -p)"

  echo "[DEBUG] Decoded jams JSON:"
  echo "$payload_json" | jq '.' || {
    echo "[ERROR] Failed to parse decoded payload as JSON." >&2
    return 1
  }

  # Compute next jam id = max(existing ids) + 1, or 0 if empty
  local next_jam_id
  next_jam_id="$(
    echo "$payload_json" | jq -r '
      if (type != "array") or (. | length == 0) then
        0
      else
        (map( ( .id // -1 ) | tonumber? // -1 ) | max + 1)
      end
    '
  )"

  echo "[INFO] Next jam ID from inspect: $next_jam_id"
  echo "$next_jam_id"
}

# --- Helpers: encode JSON as hex and send to InputBox ---
hex_encode_json() {
  local json="$1"
  printf '%s' "$json" | xxd -p -c 99999 | tr -d '\n'
}

# Send a JSON payload as L1 input to the Cartesi app (InputBox.addInput).
send_input() {
  local json_payload="$1"
  local pk="$2"
  local hex="0x$(hex_encode_json "$json_payload")"

  echo "[INFO] addInput (payload: $json_payload)"
  cast send \
    --private-key "$pk" \
    --rpc-url "$RPC_URL" \
    "$INPUT_BOX_ADDRESS" \
    "addInput(address,bytes)(bytes32)" \
    "$APPLICATION_ADDRESS" \
    "$hex"
}

# Deposit ETH via EtherPortal with jam.mint exec payload; backend creates mint voucher for the jam.
deposit_eth_mint_jam() {
  local pk="$1"
  local jam_id="$2"
  local value_eth="$3"

  local json
  json=$(jq -nc --arg id "$jam_id" '{action:"jam.mint", jamID: ($id|tonumber)}')
  local hex="0x$(hex_encode_json "$json")"

  echo "[INFO] depositEther for mint jamID=${jam_id}, value=${value_eth} ETH"
  cast send \
    --private-key "$pk" \
    --rpc-url "$RPC_URL" \
    "$ETHER_PORTAL_ADDRESS" \
    "depositEther(address,bytes)" \
    "$APPLICATION_ADDRESS" \
    "$hex" \
    --value "${value_eth}ether"
}

# Request L2 withdraw for the given account (amount in wei). Withdraw is from append1 account, not the minter.
withdraw_eth() {
  local pk="$1"
  local amount_wei="$2"

  local json
  json=$(jq -nc --arg amt "$amount_wei" '{action:"eth.withdraw", amount: $amt}')
  send_input "$json" "$pk"
}

# Create a new jam (backend assigns ID). backend_jam_id used for naming only; first create gets START_JAM_ID.
create_jam() {
  local backend_jam_id="$1"
  local pk="$2"

  local name="Comet #${backend_jam_id}"
  local description="Automated test Comet ${backend_jam_id} (prod check)."
  local mint_price="0.001"
  local max_entries=4
  local genesis="This is the genesis entry for Comet ${backend_jam_id}."

  local json
  json=$(jq -nc \
    --arg name "$name" \
    --arg desc "$description" \
    --arg mp "$mint_price" \
    --arg ge "$genesis" \
    --argjson max "$max_entries" \
    '{action:"jam.create", name:$name, description:$desc, mintPrice:$mp, maxEntries:$max, genesisEntry:$ge}')

  send_input "$json" "$pk"
}

# Append an entry to an existing jam (backend jam ID).
append_to_jam() {
  local jam_id="$1"
  local pk="$2"
  local entry="$3"

  local json
  json=$(jq -nc --arg id "$jam_id" --arg e "$entry" '{action:"jam.append", jamID: ($id|tonumber), entry:$e}')
  send_input "$json" "$pk"
}

main() {
  # If START_JAM_ID was not provided via env, derive it from inspect.
  if [ -z "${START_JAM_ID}" ]; then
    START_JAM_ID="$(get_next_jam_id)"
  else
    echo "[INFO] Using START_JAM_ID from env: $START_JAM_ID (inspect skipped)"
  fi

  echo "[INFO] Starting Comet prod cron at $(date -Is)"
  # RPC_URL may contain an API key; omit or redact in shared logs if needed
  echo "[INFO] RPC_URL=$RPC_URL"
  echo "[INFO] APP=$APPLICATION_ADDRESS INPUT_BOX=$INPUT_BOX_ADDRESS ETHER_PORTAL=$ETHER_PORTAL_ADDRESS"
  echo "[INFO] JAM_COUNT=$JAM_COUNT START_JAM_ID=$START_JAM_ID CREATE_INTERVAL=${CREATE_INTERVAL}s APPEND_WINDOW=${APPEND_WINDOW}s (APPEND_SLOTS=$APPEND_SLOTS)"

  # Time slots every CREATE_INTERVAL. Per jam: create at slot S, append1 at S+APPEND_SLOTS, append2+withdraw+mint at S+2*APPEND_SLOTS.
  # Total slots = JAM_COUNT + 2*APPEND_SLOTS. Script runs that many slots then exits (does not run forever).
  TOTAL_SLOTS=$((JAM_COUNT + 2 * APPEND_SLOTS))

  for ((slot=0; slot < TOTAL_SLOTS; slot++)); do
    echo "============================================================"
    echo "[SLOT $slot] t=$((slot * CREATE_INTERVAL))s"

    # Create new jam at this slot if we haven't created all (backend assigns next ID)
    if [ "$slot" -lt "$JAM_COUNT" ]; then
      backend_jam_id=$((START_JAM_ID + slot))
      creator_index=$((slot % 3))
      creator_pk="${ACCOUNTS[$creator_index]}"
      echo "[JAM $backend_jam_id] Create (account $creator_index)"
      create_jam "$backend_jam_id" "$creator_pk"
    fi

    # First append: APPEND_SLOTS after create (respects APPEND_WINDOW)
    if [ "$slot" -ge "$APPEND_SLOTS" ]; then
      jam_slot=$((slot - APPEND_SLOTS))
      if [ "$jam_slot" -lt "$JAM_COUNT" ]; then
        backend_jam_id=$((START_JAM_ID + jam_slot))
        append_index1=$(((jam_slot + 1) % 3))
        a1_pk="${ACCOUNTS[$append_index1]}"
        echo "[JAM $backend_jam_id] Append 1 (account $append_index1)"
        append_to_jam "$backend_jam_id" "$a1_pk" "Second entry for Comet #${backend_jam_id}."
      fi
    fi

    # Second append + withdraw + deposit-mint: 2*APPEND_SLOTS after create
    if [ "$slot" -ge $((2 * APPEND_SLOTS)) ]; then
      jam_slot=$((slot - 2 * APPEND_SLOTS))
      if [ "$jam_slot" -lt "$JAM_COUNT" ]; then
        backend_jam_id=$((START_JAM_ID + jam_slot))
        append_index1=$(((jam_slot + 1) % 3))
        append_index2=$(((jam_slot + 2) % 3))
        creator_index=$((jam_slot % 3))
        a2_pk="${ACCOUNTS[$append_index2]}"
        creator_pk="${ACCOUNTS[$creator_index]}"
        withdraw_pk="${ACCOUNTS[$append_index1]}"
        echo "[JAM $backend_jam_id] Append 2 (account $append_index2)"
        append_to_jam "$backend_jam_id" "$a2_pk" "Third entry for Comet #${backend_jam_id}."
        echo "[JAM $backend_jam_id] Withdraw 0.1 ETH (account $append_index1, not minter)"
        withdraw_eth "$withdraw_pk" "100000000000000000"
        echo "[JAM $backend_jam_id] Deposit-mint 0.2 ETH (creator $creator_index)"
        deposit_eth_mint_jam "$creator_pk" "$backend_jam_id" "0.2"
      fi
    fi

    if [ "$slot" -lt $((TOTAL_SLOTS - 1)) ]; then
      echo "[SLOT $slot] Sleeping ${CREATE_INTERVAL}s until next slot"
      sleep "$CREATE_INTERVAL"
    fi
  done

  echo "[INFO] Finished Comet prod cron at $(date -Is)"
}

main "$@"