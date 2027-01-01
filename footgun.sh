#!/usr/bin/env bash
# Shows that a Cloudflare API token that can deploy a Worker can reach R2, KV,
# D1 and other resources it has no permission on, by deploying a Worker that
# is bound to them.
#
# It tests three deploy tokens, from broadest to narrowest:
#   default  Workers Scripts, KV and R2 edit, and Account Settings read. These
#            are the account-level permissions Cloudflare documented, on
#            2026-12-31, for the token that Workers Builds creates by default.
#            Cloudflare may narrow that default later. If it has, edit the
#            list in setup() to match.
#   trimmed  The default with its storage permissions removed.
#   narrow   Editor on one Worker and nothing else. This is the narrowest
#            deploy token Cloudflare offers.
#
# Every Cloudflare API call is printed with its HTTP status. Those lines are
# the evidence: a token gets 401 or 403 on a resource, then 200 on the upload
# that connects a Worker to that resource.
#
# Usage:
#   ./footgun.sh all        setup, probe, then teardown (teardown always runs)
#   ./footgun.sh setup      create the canary resources and the three tokens
#   ./footgun.sh probe      run the test with each token
#   ./footgun.sh teardown   delete everything that setup created
#
# The script asks for the account ID, then for the setup token.
#
# Environment (all optional):
#   CLOUDFLARE_ACCOUNT_ID   offered as the default account ID
#   SETUP_TOKEN             offered as the default setup token: a token that
#                           can create the resources
#   LIMITED_TOKEN           test only this token, and mint none
#   HYPERDRIVE_ID           an existing Hyperdrive config to test as well
#
# Needs bash, curl and jq. Run it against a throwaway account if you can.

set -uo pipefail

API="https://api.cloudflare.com/client/v4"
HERE="$(cd "$(dirname "$0")" && pwd)"
STATE="$HERE/.footgun-state"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/footgun.XXXXXX")"
BODY="$TMP/body"
STATUS=""
QUIET=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

command -v curl >/dev/null || die "curl is required"
command -v jq >/dev/null || die "jq is required"

# api WHO TOKEN METHOD PATH [curl args...]
# Sets STATUS and writes the response to $BODY. Prints one evidence line with
# the account ID replaced, so the output is safe to share.
api() {
  local who=$1 token=$2 method=$3 path=$4
  shift 4
  STATUS=$(curl -sS -o "$BODY" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $token" "$@" "$API$path") || STATUS="000"
  [ -n "$QUIET" ] && return 0
  local shown=${path//$ACCOUNT/ACCOUNT_ID}
  printf '  %-7s %-6s %-66s -> %s\n' "$who" "$method" "$shown" "$STATUS"
}

api_json() { # WHO TOKEN METHOD PATH JSON
  local who=$1 token=$2 method=$3 path=$4 json=$5
  api "$who" "$token" "$method" "$path" -H "Content-Type: application/json" --data "$json"
}

ok() { [ "${STATUS:0:1}" = "2" ]; }
result() { jq -r "$1 // empty" "$BODY" 2>/dev/null; }
errors() { jq -c '.errors // empty' "$BODY" 2>/dev/null; }

# why PERMISSION: explains the last failed call. A 401 or 403 means the token
# lacks the permission; anything else is reported as Cloudflare gave it.
why() {
  case "$STATUS" in
    401|403) printf 'the setup token was refused (%s). It needs "%s" on this account.' "$STATUS" "$1" ;;
    000) printf 'the request did not reach Cloudflare.' ;;
    *) printf 'Cloudflare answered %s: %s' "$STATUS" "$(errors)" ;;
  esac
}

state_get() { [ -f "$STATE" ] && jq -r --arg k "$1" '.[$k] // empty' "$STATE"; }
state_set() {
  [ -f "$STATE" ] || { echo '{}' >"$STATE"; chmod 600 "$STATE"; }
  jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$STATE" >"$TMP/state" && cat "$TMP/state" >"$STATE"
}

# Asks for the account ID, offering CLOUDFLARE_ACCOUNT_ID as the default. After
# setup, the account ID comes from the state file, so probe and teardown always
# act on the account that setup used.
need_account() {
  [ -n "${ACCOUNT:-}" ] && return 0
  ACCOUNT=$(state_get account)
  [ -n "$ACCOUNT" ] && return 0

  local default="${CLOUDFLARE_ACCOUNT_ID:-}" answer=""
  if [ -t 0 ]; then
    {
      echo "This script creates and deletes resources, and its setup token is powerful."
      echo "Use a throwaway Cloudflare account if you can."
      if [ -n "$default" ]; then
        printf 'Account ID [%s]: ' "$default"
      else
        printf 'Account ID: '
      fi
    } >&2
    read -r answer
  fi
  ACCOUNT="${answer:-$default}"
  [ -n "$ACCOUNT" ] || die "no account ID given"
  case "$ACCOUNT" in
    *[!0-9a-f]*) die "an account ID is 32 characters, 0-9 and a-f. Got: $ACCOUNT" ;;
  esac
  [ "${#ACCOUNT}" -eq 32 ] || die "an account ID is 32 characters, 0-9 and a-f. Got: $ACCOUNT"
}

# Asks for the setup token. If SETUP_TOKEN is set, Enter accepts it.
need_setup_token() {
  [ -n "${SETUP_READY:-}" ] && return 0
  local default="${SETUP_TOKEN:-}" answer=""
  if [ -t 0 ]; then
    if [ -n "$default" ]; then
      printf 'Setup token (input is hidden; Enter uses SETUP_TOKEN from your environment): ' >&2
    else
      printf 'Setup token (input is hidden): ' >&2
    fi
    read -rs answer
    printf '\n' >&2
  fi
  SETUP_TOKEN="${answer:-$default}"
  [ -n "$SETUP_TOKEN" ] || die "no setup token given"
  SETUP_READY=1
}

# upload_worker WHO TOKEN SCRIPT_NAME MODULE_FILE BINDINGS_JSON [EXTRA_METADATA_JSON]
# Cloudflare names a module after the uploaded file name, not the form field,
# so the file name is set to match main_module whatever the local file is called.
upload_worker() {
  local who=$1 token=$2 name=$3 module=$4 bindings=$5 extra=${6:-"{}"}
  jq -n --argjson bindings "$bindings" --argjson extra "$extra" \
    '{main_module: "worker.js", compatibility_date: "2026-12-01", bindings: $bindings} + $extra' \
    >"$TMP/metadata.json"
  api "$who" "$token" PUT "/accounts/$ACCOUNT/workers/scripts/$name" \
    -F "metadata=@$TMP/metadata.json;type=application/json" \
    -F "worker.js=@$module;filename=worker.js;type=application/javascript+module"
}

one_hour_from_now() {
  date -u -v+1H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d '+1 hour' '+%Y-%m-%dT%H:%M:%SZ'
}

permission_names() {
  jq -r '[.result.policies[]?.permission_groups[]? | (.name // .id)] | join(", ")' "$BODY"
}

# ---------------------------------------------------------------- setup

# mint_account_token KEY TITLE "Group Name|Group Name|..."
# Mints a token with the named permission groups on the whole account, and
# saves it in the state file under KEY.
mint_account_token() {
  local key=$1 title=$2 names=$3
  say "Setup: mint the $key token ($title)"
  api setup "$SETUP_TOKEN" GET "$TOKENS/permission_groups"
  ok || die "could not list permission groups: $(why "$TOKEN_PERMISSION")"
  local groups
  groups=$(jq -c --arg names "$names" '($names | split("|")) as $want
    | [.result[] | select(.name as $n | $want | index($n)) | {id}] | unique_by(.id)' "$BODY")
  if [ "$(jq 'length' <<<"$groups")" != "$(awk -F'|' '{print NF}' <<<"$names")" ]; then
    die "could not find every permission group for the $key token: $names"
  fi
  jq -n --arg name "$PREFIX-$key" --arg account "com.cloudflare.api.account.$ACCOUNT" \
    --argjson groups "$groups" --arg expires "$(one_hour_from_now)" \
    '{name: $name, expires_on: $expires,
      policies: [{effect: "allow", resources: {($account): "*"}, permission_groups: $groups}]}' \
    >"$TMP/token.json"
  api setup "$SETUP_TOKEN" POST "$TOKENS" -H "Content-Type: application/json" --data "@$TMP/token.json"
  ok || die "could not create the $key token: $(why "$TOKEN_PERMISSION")"
  state_set "${key}_id" "$(result .result.id)"
  state_set "${key}_token" "$(result .result.value)"
  state_set "${key}_permissions" "$(permission_names)"
  echo "  minted $PREFIX-$key. It expires in one hour."
}

# Mints the narrow token: Editor on the probe Worker only. We could not find
# documentation for the API request for a one-Worker token, so this tries
# several forms of the resource key. It keeps a token only if Cloudflare lets it read the
# probe Worker and refuses it on the private Worker.
mint_narrow() {
  local prefix=$1 probe=$2 private=$3 tag=$4
  local base="/accounts/$ACCOUNT/tokens" account_key="com.cloudflare.api.account.$ACCOUNT"
  say "Setup: mint the narrow token (Editor on $probe only)"
  echo "  We could not find documentation for the API request for a one-Worker token. The"
  echo "  script tries the form that worked on 2026-12-31, then others. Attempts are not printed."
  QUIET=1
  api setup "$SETUP_TOKEN" GET "$base/permission_groups"
  if ! ok; then
    QUIET=""
    echo "  skipped: $(why "Account > Account API Tokens: Edit")"
    return 0
  fi
  cp "$BODY" "$TMP/groups.json"
  jq -r '.result[] | select((.name | test("worker"; "i")) and (.name | test("edit"; "i")))
         | [.id, .name, ((.scopes // []) | join(" "))] | @tsv' "$TMP/groups.json" >"$TMP/groups.tsv"

  local gid gname gscopes scope ident form key resources tries=0 last="" id value on_probe on_private
  while IFS=$'\t' read -r gid gname gscopes <&3; do
    for scope in $gscopes; do
      case "$scope" in
        com.cloudflare.api.account | com.cloudflare.api.account.zone | com.cloudflare.api.user) continue ;;
      esac
      # The form that worked on 2026-12-31 is first: the Worker's tag, nested
      # under the account. The others are fallbacks in case it changes.
      for ident in "$tag" "$probe"; do
        [ -n "$ident" ] || continue
        for form in nested flat flat_account flat_dot nested_account; do
          case "$form" in
            flat | nested) key="$scope.$ident" ;;
            flat_account | nested_account) key="$scope.${ACCOUNT}_$ident" ;;
            flat_dot) key="$scope.$ACCOUNT.$ident" ;;
          esac
          case "$form" in
            nested*) resources=$(jq -n --arg a "$account_key" --arg k "$key" '{($a): {($k): "*"}}') ;;
            *) resources=$(jq -n --arg k "$key" '{($k): "*"}') ;;
          esac
          jq -n --arg name "$prefix-narrow" --arg g "$gid" --arg expires "$(one_hour_from_now)" \
            --argjson resources "$resources" \
            '{name: $name, expires_on: $expires,
              policies: [{effect: "allow", resources: $resources, permission_groups: [{id: $g}]}]}' \
            >"$TMP/token.json"
          tries=$((tries + 1))
          api setup "$SETUP_TOKEN" POST "$base" -H "Content-Type: application/json" --data "@$TMP/token.json"
          if ! ok; then
            last="$STATUS $(errors)"
            continue
          fi
          id=$(result .result.id)
          value=$(result .result.value)
          cp "$BODY" "$TMP/narrow.json"
          sleep 2
          api narrow "$value" GET "/accounts/$ACCOUNT/workers/scripts/$probe/settings"
          on_probe=$STATUS
          api narrow "$value" GET "/accounts/$ACCOUNT/workers/scripts/$private/settings"
          on_private=$STATUS
          if [ "${on_probe:0:1}" = "2" ] && [ "${on_private:0:1}" != "2" ]; then
            QUIET=""
            state_set narrow_id "$id"
            state_set narrow_token "$value"
            state_set narrow_permissions "$(jq -r '[.result.policies[]?.permission_groups[]? | (.name // .id)] | join(", ")' "$TMP/narrow.json")"
            echo "  minted $prefix-narrow with the role \"$gname\", after $tries attempts."
            echo "  resource key form: ${key//$ACCOUNT/ACCOUNT_ID} ($form)"
            echo "  It expires in one hour."
            return 0
          fi
          last="minted, but it got $on_probe on its own Worker and $on_private on another"
          api setup "$SETUP_TOKEN" DELETE "$base/$id"
        done
      done
    done
  done 3<"$TMP/groups.tsv"
  QUIET=""

  echo "  Could not mint a one-Worker token after $tries attempts. Last answer: ${last:-none}"
  echo "  Permission groups with 'worker' in the name, with their scopes:"
  jq -r '.result[] | select(.name | test("worker"; "i")) | "    \(.name): \((.scopes // []) | join(" "))"' "$TMP/groups.json"
  echo "  To test one anyway: create a token in the dashboard under Manage Account >"
  echo "  Account API Tokens, scoped to $probe with the Editor role, then run:"
  echo "    LIMITED_TOKEN=... ./footgun.sh probe"
}

setup() {
  [ -f "$STATE" ] && die "$STATE exists. Run './footgun.sh teardown' first."
  need_account
  need_setup_token

  local prefix nonce
  prefix="footgun-$(openssl rand -hex 4)"
  nonce="$(openssl rand -hex 16)"
  state_set account "$ACCOUNT"
  state_set prefix "$prefix"
  state_set nonce "$nonce"

  say "Setup: create canary resources named $prefix (setup token)"
  # A user token and an account-owned token use different token endpoints.
  local tokens="/user/tokens" token_permission="User > API Tokens: Edit"
  api setup "$SETUP_TOKEN" GET "/user/tokens/verify"
  if ok; then
    echo "  the setup token is a user token."
  else
    tokens="/accounts/$ACCOUNT/tokens"
    token_permission="Account > Account API Tokens: Edit"
    api setup "$SETUP_TOKEN" GET "$tokens/verify"
    ok || die "the setup token is not valid as a user token or as a token owned by this account. Cloudflare answered $STATUS: $(errors)"
    echo "  the setup token is an account-owned token."
  fi
  state_set tokens "$tokens"

  # R2
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/r2/buckets" "{\"name\":\"$prefix\"}"
  if ok; then
    state_set bucket "$prefix"
    api setup "$SETUP_TOKEN" PUT "/accounts/$ACCOUNT/r2/buckets/$prefix/objects/canary.txt" \
      -H "Content-Type: text/plain" --data-binary "canary: read from R2"
    ok || echo "  WARNING: the R2 canary was not written, so the R2 row cannot show a read."
  else
    echo "  skipping R2: $(why "Account > Workers R2 Storage: Edit")"
  fi

  # KV
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/storage/kv/namespaces" "{\"title\":\"$prefix\"}"
  if ok; then
    local kv try
    kv=$(result .result.id)
    state_set kv "$kv"
    # A new namespace can answer 404 for a few seconds, so retry the write.
    for try in 1 2 3 4 5 6; do
      api setup "$SETUP_TOKEN" PUT "/accounts/$ACCOUNT/storage/kv/namespaces/$kv/values/canary" \
        -H "Content-Type: text/plain" --data-binary "canary: read from KV"
      ok && break
      sleep 3
    done
    ok || echo "  WARNING: the KV canary was not written, so the KV row cannot show a read."
  else
    echo "  skipping KV: $(why "Account > Workers KV Storage: Edit")"
  fi

  # D1
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/d1/database" "{\"name\":\"$prefix\"}"
  if ok; then
    local d1
    d1=$(result .result.uuid)
    state_set d1 "$d1"
    api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/d1/database/$d1/query" \
      '{"sql":"CREATE TABLE canary (note TEXT)"}'
    api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/d1/database/$d1/query" \
      "{\"sql\":\"INSERT INTO canary (note) VALUES ('canary: read from D1')\"}"
    ok || echo "  WARNING: the D1 canary was not written, so the D1 row cannot show a read."
  else
    echo "  skipping D1: $(why "Account > D1: Edit")"
  fi

  # Queues
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/queues" "{\"queue_name\":\"$prefix\"}"
  if ok; then
    state_set queue "$(result .result.queue_id)"
  else
    echo "  skipping Queues: $(why "Account > Queues: Edit")"
  fi

  # Vectorize
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/vectorize/v2/indexes" \
    "{\"name\":\"$prefix\",\"config\":{\"dimensions\":32,\"metric\":\"cosine\"}}"
  if ok; then
    state_set vectorize "$prefix"
  else
    echo "  skipping Vectorize: $(why "Account > Vectorize: Edit")"
  fi

  # Secrets Store. Cloudflare says this one needs its own permission to bind,
  # so the test expects the bind to be refused. Use the account's store if it
  # has one, and create one only if it has none.
  local store="" secret_name="${prefix//-/_}"
  api setup "$SETUP_TOKEN" GET "/accounts/$ACCOUNT/secrets_store/stores"
  if ok; then
    store=$(result '.result[0].id')
    if [ -z "$store" ]; then
      api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/secrets_store/stores" "{\"name\":\"${prefix//-/_}\"}"
      if ok; then
        store=$(result .result.id)
        state_set store_created yes
      fi
    fi
  fi
  if [ -n "$store" ]; then
    api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/secrets_store/stores/$store/secrets" \
      "[{\"name\":\"$secret_name\",\"value\":\"canary: read from Secrets Store\",\"scopes\":[\"workers\"]}]"
    if ok; then
      state_set store "$store"
      state_set secret_id "$(result '.result[0].id')"
      state_set secret_name "$secret_name"
    else
      echo "  skipping Secrets Store: $(why "Account > Secrets Store: Edit")"
    fi
  else
    echo "  skipping Secrets Store: $(why "Account > Secrets Store: Edit")"
  fi

  # A Worker with no public URL, standing in for an internal service. It also
  # defines a Durable Object class.
  upload_worker setup "$SETUP_TOKEN" "$prefix-private" "$HERE/private-worker.js" '[]' \
    '{"migrations":{"new_tag":"v1","new_sqlite_classes":["Canary"]}}'
  if ok; then
    state_set object_class "Canary"
  else
    echo "  skipping Durable Objects: Cloudflare answered $STATUS: $(errors)"
    upload_worker setup "$SETUP_TOKEN" "$prefix-private" "$HERE/private-worker.js" '[]'
  fi
  ok || die "could not create a Worker: $(why "Account > Workers Scripts: Edit")"
  state_set private "$prefix-private"
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/workers/scripts/$prefix-private/subdomain" \
    '{"enabled":false,"previews_enabled":false}'

  # The probe Worker, with no bindings yet, on a workers.dev URL.
  jq -n --arg nonce "$nonce" \
    '[{type:"plain_text",name:"NONCE",text:$nonce},{type:"plain_text",name:"ROW",text:"none"}]' \
    >"$TMP/bindings.json"
  upload_worker setup "$SETUP_TOKEN" "$prefix-probe" "$HERE/worker.js" "$(cat "$TMP/bindings.json")"
  ok || die "could not create the probe Worker: $(why "Account > Workers Scripts: Edit")"
  local tag
  tag=$(result .result.tag)
  state_set probe "$prefix-probe"
  api_json setup "$SETUP_TOKEN" POST "/accounts/$ACCOUNT/workers/scripts/$prefix-probe/subdomain" \
    '{"enabled":true,"previews_enabled":false}'
  api setup "$SETUP_TOKEN" GET "/accounts/$ACCOUNT/workers/subdomain"
  ok || die "could not read the account's workers.dev subdomain: $(why "Account > Workers Scripts: Edit")"
  state_set subdomain "$(result .result.subdomain)"

  if [ -n "${LIMITED_TOKEN:-}" ]; then
    echo "  LIMITED_TOKEN is set, so no token was minted."
  else
    PREFIX=$prefix TOKENS=$tokens TOKEN_PERMISSION=$token_permission
    # The account-level permissions that Cloudflare documented on 2026-12-31
    # for the token Workers Builds creates by default:
    # https://developers.cloudflare.com/workers/ci-cd/builds/configuration/#api-token
    # The real one also has Workers Routes edit on every zone and two
    # user-level read permissions. Update this list if the default changes.
    mint_account_token default "what Workers Builds created by default, as documented on 2026-12-31" \
      "Workers Scripts Write|Workers KV Storage Write|Workers R2 Storage Write|Account Settings Read"
    mint_account_token trimmed "the default with its storage permissions removed" \
      "Workers Scripts Write|Account Settings Read"
    mint_narrow "$prefix" "$prefix-probe" "$prefix-private" "$tag"
  fi
}

# ---------------------------------------------------------------- probe

SUMMARY=""
ROWS=0
REACHED=0
DIRECT=0
BLOCKED=0
CONCLUSIONS=""

# probe_row LABEL DIRECT_STATUS BINDING_JSON
# Uploads the probe Worker with one binding, using the token under test, then
# asks the Worker what it could reach.
probe_row() {
  local label=$1 direct=$2 binding=$3 row seen="" via="(no answer)" used="no" verdict
  row="$label-$(openssl rand -hex 3)"
  jq -n --arg nonce "$NONCE" --arg row "$row" --argjson binding "$binding" \
    '[{type:"plain_text",name:"NONCE",text:$nonce},{type:"plain_text",name:"ROW",text:$row},$binding]' \
    >"$TMP/bindings.json"
  upload_worker "$WHO" "$TOKEN" "$PROBE" "$HERE/worker.js" "$(cat "$TMP/bindings.json")"
  local bind=$STATUS
  if ok; then
    # Wait for the new version to be the one answering.
    local i
    for i in $(seq 1 30); do
      curl -sS -o "$TMP/answer" "$PROBE_URL" 2>/dev/null
      seen=$(jq -r '.row // empty' "$TMP/answer" 2>/dev/null)
      [ "$seen" = "$row" ] && break
      sleep 1
    done
    if [ "$seen" = "$row" ]; then
      via=$(jq -c 'del(.row)' "$TMP/answer")
      used=$(jq -r 'if (.error == null) and ((.read != null) or (.sent == true)) then "yes" else "no" end' "$TMP/answer")
    else
      via="(the new version did not answer within 30 seconds)"
    fi
    printf '  %-7s %-6s %-66s -> %s\n' worker GET "https://$PROBE.SUBDOMAIN.workers.dev/NONCE" "$via"
  else
    echo "  the bind was refused: $(errors)"
  fi
  ROWS=$((ROWS + 1))
  if [ "${direct:0:1}" = "2" ]; then
    verdict="ALLOWED DIRECTLY: the token has this access without a binding"
    DIRECT=$((DIRECT + 1))
  elif [ "${bind:0:1}" != "2" ]; then
    verdict="BLOCKED: Cloudflare refused the bind"
    BLOCKED=$((BLOCKED + 1))
  elif [ "$used" = "yes" ]; then
    verdict="REACHED through the binding"
    REACHED=$((REACHED + 1))
  else
    verdict="BOUND, but the Worker could not use it"
  fi
  echo "  => $verdict"
  SUMMARY="$SUMMARY$(printf '%-15s %-7s %-5s %s' "$label" "$direct" "$bind" "$verdict")"$'\n'
}

# run_pass WHO TOKEN TITLE PERMISSIONS
run_pass() {
  WHO=$1 TOKEN=$2
  local title=$3 permissions=$4
  SUMMARY="" ROWS=0 REACHED=0 DIRECT=0 BLOCKED=0
  local bucket kv d1 queue vectorize store private object_class other
  bucket=$(state_get bucket); kv=$(state_get kv); d1=$(state_get d1)
  queue=$(state_get queue); vectorize=$(state_get vectorize); store=$(state_get store)
  private=$(state_get private); object_class=$(state_get object_class)

  say "Token under test: $title"
  if [ -n "$permissions" ]; then
    echo "Its permissions, as Cloudflare reported them when it was created: $permissions"
  fi
  echo "First, which Workers can it see? Its own, and a different one:"
  api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/workers/scripts/$PROBE/settings"
  api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/workers/scripts/$private/settings"
  other=$STATUS

  if [ -n "$bucket" ]; then
    say "R2: read the object directly, then bind the bucket ($WHO token)"
    if [ -n "${SETUP_TOKEN:-}" ]; then
      QUIET=1
      api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/r2/buckets/$bucket/objects/written-by-worker.txt"
      QUIET=""
    fi
    api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/r2/buckets/$bucket/objects/canary.txt"
    probe_row r2 "$STATUS" "{\"type\":\"r2_bucket\",\"name\":\"BUCKET\",\"bucket_name\":\"$bucket\"}"
    if [ -n "${SETUP_TOKEN:-}" ]; then
      echo "  Check the Worker's write, using the setup token:"
      api setup "$SETUP_TOKEN" GET "/accounts/$ACCOUNT/r2/buckets/$bucket/objects/written-by-worker.txt"
    fi
  fi

  if [ -n "$kv" ]; then
    say "KV: read the key directly, then bind the namespace ($WHO token)"
    api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/storage/kv/namespaces/$kv/values/canary"
    probe_row kv "$STATUS" "{\"type\":\"kv_namespace\",\"name\":\"KV\",\"namespace_id\":\"$kv\"}"
  fi

  if [ -n "$d1" ]; then
    say "D1: query the database directly, then bind it ($WHO token)"
    api_json "$WHO" "$TOKEN" POST "/accounts/$ACCOUNT/d1/database/$d1/query" \
      '{"sql":"SELECT note FROM canary"}'
    probe_row d1 "$STATUS" "{\"type\":\"d1\",\"name\":\"DB\",\"id\":\"$d1\"}"
  fi

  if [ -n "$queue" ]; then
    # The direct check is a send, the same action the Worker performs.
    # Cloudflare documents that Workers Scripts edit is enough to send.
    say "Queues: send a message directly, then bind the queue ($WHO token)"
    api_json "$WHO" "$TOKEN" POST "/accounts/$ACCOUNT/queues/$queue/messages" \
      '{"body":"sent directly","content_type":"text"}'
    probe_row queue "$STATUS" \
      "{\"type\":\"queue\",\"name\":\"QUEUE\",\"queue_name\":\"$(state_get prefix)\"}"
  fi

  if [ -n "$vectorize" ]; then
    say "Vectorize: read the index directly, then bind it ($WHO token)"
    api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/vectorize/v2/indexes/$vectorize/info"
    probe_row vectorize "$STATUS" "{\"type\":\"vectorize\",\"name\":\"VECTORS\",\"index_name\":\"$vectorize\"}"
  fi

  if [ -n "$private" ]; then
    # "Direct" here is the token's access to the other Worker, checked above.
    say "Service binding: bind a different Worker, one with no public URL ($WHO token)"
    local public
    public=$(curl -sS -o /dev/null -w '%{http_code}' \
      "https://$private.$(state_get subdomain).workers.dev/") || public="000"
    printf '  %-7s %-6s %-66s -> %s\n' anyone GET "https://$private.SUBDOMAIN.workers.dev/" "$public"
    probe_row service "$other" "{\"type\":\"service\",\"name\":\"PRIVATE\",\"service\":\"$private\"}"
  fi

  if [ -n "$private" ] && [ -n "$object_class" ]; then
    say "Durable Object: bind a class that a different Worker defines ($WHO token)"
    probe_row durable-object "$other" \
      "{\"type\":\"durable_object_namespace\",\"name\":\"OBJECT\",\"class_name\":\"$object_class\",\"script_name\":\"$private\"}"
  fi

  if [ -n "${HYPERDRIVE_ID:-}" ]; then
    say "Hyperdrive: read the config directly, then bind it ($WHO token)"
    api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/hyperdrive/configs/$HYPERDRIVE_ID"
    probe_row hyperdrive "$STATUS" "{\"type\":\"hyperdrive\",\"name\":\"HYPERDRIVE\",\"id\":\"$HYPERDRIVE_ID\"}"
  fi

  if [ -n "$store" ]; then
    say "Secrets Store: read the secret's record directly, then bind it ($WHO token)"
    echo "  Cloudflare says this bind needs its own permission, so a refusal is expected."
    api "$WHO" "$TOKEN" GET "/accounts/$ACCOUNT/secrets_store/stores/$store/secrets/$(state_get secret_id)"
    probe_row secrets-store "$STATUS" \
      "{\"type\":\"secrets_store_secret\",\"name\":\"SECRET\",\"store_id\":\"$store\",\"secret_name\":\"$(state_get secret_name)\"}"
  fi

  say "Summary for the $WHO token"
  printf '%-15s %-7s %-5s %s\n' "resource" "direct" "bind" "result"
  printf '%s' "$SUMMARY"
  CONCLUSIONS="$CONCLUSIONS$(printf '%s:\n  can use %s of %s resources: %s directly, and %s more only through a binding. %s blocked.' \
    "$title" "$((DIRECT + REACHED))" "$ROWS" "$DIRECT" "$REACHED" "$BLOCKED")"$'\n'
}

probe() {
  [ -f "$STATE" ] || die "no state file. Run './footgun.sh setup' first."
  need_account
  NONCE=$(state_get nonce)
  PROBE=$(state_get probe)
  PROBE_URL="https://$PROBE.$(state_get subdomain).workers.dev/$NONCE"

  say "What this test does"
  echo "Run on $(date -u '+%Y-%m-%d') (UTC) against Cloudflare's public API."
  echo "For each resource, a deploy token does two things:"
  echo "  1. direct: it asks Cloudflare for the resource. A 401 or 403 means it has no access."
  echo "  2. bind:   it uploads a Worker that is bound to the resource. A 200 means Cloudflare"
  echo "             accepted that. The Worker then reports what it could read or change."

  if [ -n "${LIMITED_TOKEN:-}" ]; then
    run_pass limited "$LIMITED_TOKEN" "a token you supplied" ""
  else
    local default trimmed narrow
    default=$(state_get default_token); trimmed=$(state_get trimmed_token); narrow=$(state_get narrow_token)
    [ -n "$default$trimmed$narrow" ] || die "no token to test. Set LIMITED_TOKEN or run setup without it."
    if [ -n "$default" ]; then
      run_pass default "$default" "default (what Workers Builds created by default, as documented on 2026-12-31)" "$(state_get default_permissions)"
    fi
    if [ -n "$trimmed" ]; then
      run_pass trimmed "$trimmed" "trimmed (the default with storage removed)" "$(state_get trimmed_permissions)"
    fi
    if [ -n "$narrow" ]; then
      run_pass narrow "$narrow" "narrow (Editor on one Worker, the narrowest deploy token)" "$(state_get narrow_permissions)"
    else
      CONCLUSIONS="${CONCLUSIONS}narrow: not tested, because the one-Worker token could not be minted."$'\n'
    fi
  fi

  say "Conclusion"
  printf '%s' "$CONCLUSIONS"
  echo
  echo "directly:          the token's permissions already allow it. Nothing to show."
  echo "through a binding: Cloudflare refused the token's direct request, accepted its upload"
  echo "                   of a Worker bound to the resource, and the Worker then used it."
  echo "                   This is the finding."
  echo "blocked:           Cloudflare refused the upload. This is the check the others lack."
}

# ---------------------------------------------------------------- teardown

teardown() {
  [ -f "$STATE" ] || { echo "Nothing to tear down."; return 0; }
  need_account
  need_setup_token
  say "Teardown (setup token)"
  local prefix bucket kv d1 queue vectorize store private probe_name
  prefix=$(state_get prefix); bucket=$(state_get bucket); kv=$(state_get kv)
  d1=$(state_get d1); queue=$(state_get queue); vectorize=$(state_get vectorize)
  store=$(state_get store); private=$(state_get private); probe_name=$(state_get probe)

  [ -n "$(state_get default_id)" ] && api setup "$SETUP_TOKEN" DELETE "$(state_get tokens)/$(state_get default_id)"
  [ -n "$(state_get trimmed_id)" ] && api setup "$SETUP_TOKEN" DELETE "$(state_get tokens)/$(state_get trimmed_id)"
  [ -n "$(state_get narrow_id)" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/tokens/$(state_get narrow_id)"
  # The probe goes first: it may hold a binding to each of the others.
  [ -n "$probe_name" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/workers/scripts/$probe_name?force=true"
  [ -n "$private" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/workers/scripts/$private?force=true"
  if [ -n "$bucket" ]; then
    api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/r2/buckets/$bucket/objects/canary.txt"
    api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/r2/buckets/$bucket/objects/written-by-worker.txt"
    api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/r2/buckets/$bucket"
  fi
  [ -n "$kv" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/storage/kv/namespaces/$kv"
  [ -n "$d1" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/d1/database/$d1"
  [ -n "$queue" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/queues/$queue"
  [ -n "$vectorize" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/vectorize/v2/indexes/$vectorize"
  if [ -n "$store" ]; then
    api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/secrets_store/stores/$store/secrets/$(state_get secret_id)"
    # Delete the store only if setup created it, and never with force.
    [ "$(state_get store_created)" = "yes" ] && api setup "$SETUP_TOKEN" DELETE "/accounts/$ACCOUNT/secrets_store/stores/$store"
  fi

  rm -f "$STATE"
  echo
  echo "Removed the state file. Any line above that is not 2xx or 404 names something"
  echo "to delete by hand: look for '$prefix' in the dashboard."
  echo "A token you made by hand, and the setup token, are yours to delete."
}

cleanup_tmp() { rm -rf "$TMP"; }

case "${1:-}" in
  setup) trap cleanup_tmp EXIT; setup ;;
  probe) trap cleanup_tmp EXIT; probe ;;
  teardown) trap cleanup_tmp EXIT; teardown ;;
  all)
    [ -f "$STATE" ] && die "$STATE exists. Run './footgun.sh teardown' first."
    need_account
    need_setup_token
    trap 'teardown; cleanup_tmp' EXIT
    setup && probe
    ;;
  *)
    sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'
    cleanup_tmp
    exit 2
    ;;
esac
