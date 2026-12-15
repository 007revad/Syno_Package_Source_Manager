#!/bin/bash
#----------------------------------------------------------
# Package Source Manager API - CGI API
#----------------------------------------------------------

# --------- 1. Common variables and path calculations -------------

PKG_NAME="SourceManager"
PKG_ROOT="/var/packages/${PKG_NAME}"
#PKG_VERSION=$(synopkg version "$PKG_NAME")  # 0.3 seconds slower
PKG_VERSION=$(/usr/syno/bin/synogetkeyvalue "${PKG_ROOT}/INFO" version)
TARGET_DIR="${PKG_ROOT}/target"
BIN_DIR="${TARGET_DIR}/bin"
DSM=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION majorversion)
if [[ "$DSM" -gt "6" ]]; then
    LOG_DIR="/var/packages/$PKG_NAME/var"
else
    LOG_DIR="/var/packages/$PKG_NAME/etc"
fi
LOG_FILE="${LOG_DIR}/api.log"

if ! : >> "${LOG_FILE}" 2>/dev/null; then
    LOG_FILE="/dev/null"
fi

LIVE_FILE="/usr/syno/etc/packages/feeds"
MASTER_FILE="${LOG_DIR}/feeds"
FEED_API_SCRIPT="${BIN_DIR}/feed_api.sh"
HELPER_BIN="${BIN_DIR}/helper/sourcemanager-helper"

# SCRIPT_DIR resolves to wherever api.cgi itself is running from, so
# feeds_list (shipped alongside index.html/main.js/api.cgi in the ui
# folder) is found without hard-coding a package path.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# feeds_list source info: https://synopackage.com/sources
FEEDS_LIST_FILE="${SCRIPT_DIR}/feeds_list"

mkdir -p "${LOG_DIR}"
touch "${LOG_FILE}"
chmod 644 "${LOG_FILE}"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "${LOG_FILE}"
}

# DSM6: the package process itself already runs as root under the
# old privilege model, so api.cgi can call feed_api.sh directly -
# there's no setuid helper built/installed for DSM6, and none is
# needed. DSM7+: api.cgi runs as the unprivileged SourceManager
# account, so privileged actions must go through the setuid helper.
run_privileged() {
    if [[ "$DSM" -ge 7 ]]; then
        "${HELPER_BIN}" "$@"
    else
        "${FEED_API_SCRIPT}" "$@"
    fi
}

# --------- 2. HTTP header output --------------------------------

echo "Content-Type: application/json; charset=utf-8"
echo "Access-Control-Allow-Origin: *"
echo "Access-Control-Allow-Methods: GET, POST"
echo "Access-Control-Allow-Headers: Content-Type"
echo "" # Header/body separator blank line

# --------- 3. Parsing URL-encoded parameters --------------------

urldecode() { : "${*//+/ }"; echo -e "${_//%/\\x}"; }
declare -A PARAM
parse_kv() {
    local kv_pair key val
    IFS='&' read -ra kv_pair <<< "$1"
    for pair in "${kv_pair[@]}"; do
        IFS='=' read -r key val <<< "${pair}"
        key="$(urldecode "${key}")"
        val="$(urldecode "${val}")"
        PARAM["${key}"]="${val}"
    done
}

case "$REQUEST_METHOD" in
POST)
    CONTENT_LENGTH=${CONTENT_LENGTH:-0}
    if [ "$CONTENT_LENGTH" -gt 0 ]; then
        read -r -n "$CONTENT_LENGTH" POST_DATA
    else
        POST_DATA=""
    fi
    parse_kv "${POST_DATA}"
    ;;
GET)
    parse_kv "${QUERY_STRING}"
    ;;
*)
    log "Unsupported METHOD: ${REQUEST_METHOD}"
    echo '{"success":false,"message":"Unsupported METHOD","result":null}'
    exit 0
    ;;
esac

ACTION="${PARAM[action]}"
log "Request: ACTION=${ACTION}"

# --------- 4. Find python binary ---------------------------------

# SRM has no python3 in PATH but does have python2.
# All the python code below runs on both python 2.7 and python 3.
PYTHON=""
for _py in python3 /bin/python3 /usr/bin/python3 /usr/local/bin/python3 \
        /bin/python2 /usr/bin/python2 /usr/local/bin/python2 \
        /bin/python /usr/bin/python; do
    if command -v "$_py" >/dev/null 2>&1; then
        PYTHON="$_py"
        break
    fi
done
if [[ -z "$PYTHON" ]]; then
    echo '{"success":false,"error":{"message":"no python interpreter found"}}' >&2
    exit 1
fi

# --------- 5. JSON utility functions -----------------------------

json_escape() {
    echo "$1" | "$PYTHON" -c 'import json,sys; print(json.dumps(sys.stdin.read()))'
}

json_response() {
    local ok="$1" msg="$2" data="$3"
    local msg_json
    msg_json=$(echo "$msg" | "$PYTHON" -c 'import json,sys; print(json.dumps(sys.stdin.read().strip()))')
    if [ -z "$data" ]; then
        echo "{\"success\":$ok, \"message\":$msg_json, \"result\":null}"
    else
        echo "{\"success\":$ok, \"message\":$msg_json, \"result\":$data}"
    fi
}

# Bootstraps MASTER_FILE from LIVE_FILE if it doesn't exist yet
# (belt-and-braces alongside postinst, in case api.cgi runs first)
ensure_master_file() {
    if [ ! -f "$MASTER_FILE" ] && [ -f "$LIVE_FILE" ]; then
        "$PYTHON" -c "
import json
with open('$LIVE_FILE') as f:
    data = json.load(f)
for entry in data:
    entry['enabled'] = True
with open('$MASTER_FILE', 'w') as f:
    json.dump(data, f, indent=2)
" 2>>"${LOG_FILE}"
        chmod 644 "$MASTER_FILE" 2>/dev/null
    fi
}

# Reconciles MASTER_FILE against the live DSM feed list. Handles feeds
# added/renamed/re-pointed directly in Package Center > Settings, so
# the master copy (and its enabled/disabled memory) doesn't drift out
# of sync with reality. Best-effort: if the live read fails (e.g.
# sudoers not set up yet), falls back to whatever the master file
# already has rather than blocking the UI.
reconcile_master_file() {
    LIVE_LIST="$(run_privileged list 2>>"${LOG_FILE}")"
    NEW_MASTER="$(MASTER_FILE="${MASTER_FILE}" LIVE_LIST="${LIVE_LIST}" "$PYTHON" -c "
import json, os

master_file = os.environ['MASTER_FILE']

try:
    with open(master_file) as f:
        master = json.load(f)
except Exception:
    master = []

try:
    listing = json.loads(os.environ['LIVE_LIST'])
except Exception:
    listing = {'success': False}

# Best-effort: if the live read fails, leave master file untouched
# rather than blocking the UI.
if not listing.get('success'):
    raise SystemExit(0)

live_items = listing.get('data', {}).get('items', [])
updated = list(master)
consumed = set()

for live in live_items:
    lf, ln = live['feed'], live['name']
    idx = next((i for i, m in enumerate(updated)
                if i not in consumed and m.get('feed') == lf), None)
    if idx is not None:
        if updated[idx].get('name') != ln:
            updated[idx]['name'] = ln
        updated[idx]['enabled'] = True
        consumed.add(idx)
        continue
    idx = next((i for i, m in enumerate(updated)
                if i not in consumed and m.get('name') == ln), None)
    if idx is not None:
        updated[idx]['feed'] = lf
        updated[idx]['enabled'] = True
        consumed.add(idx)
        continue
    updated.append({'feed': lf, 'name': ln, 'enabled': True})
    consumed.add(len(updated) - 1)

for i, m in enumerate(updated):
    if i not in consumed and m.get('enabled', True):
        m['enabled'] = False

# Only emit when something changed; the caller writes it as root.
if updated != master:
    print(json.dumps(updated))
" 2>>"${LOG_FILE}")"

    if [ -n "$NEW_MASTER" ]; then
        echo "$NEW_MASTER" | run_privileged save >/dev/null 2>>"${LOG_FILE}"
    fi
}

# --------- 5. Action processing ---------------------------------

case "${ACTION}" in
init)
    log "----------------------------------------"
    log "Web UI opened/refreshed"
    echo '{"success":true,"message":"init"}'
    ;;

list)
    ensure_master_file
    reconcile_master_file
    if [ -f "$MASTER_FILE" ]; then
        DATA="$(cat "$MASTER_FILE")"
        json_response true "Feeds loaded" "${DATA}"
    else
        json_response false "No feeds file found on this NAS" "[]"
    fi
    ;;

catalog)
    # Returns the bundled feeds_list, filtered to entries that are
    # actually relevant to add right now:
    #  - dsmver:"5" entries dropped on DSM 6+
    #  - dsmver:"6" entries dropped on DSM 7+
    #  - dsmver:"7" entries dropped on DSM <7
    #  - entries whose feed URL already exists in MASTER_FILE (i.e.
    #    already known to this package, enabled or not)
    if [ ! -f "$FEEDS_LIST_FILE" ]; then
        log "[ERROR] Bundled feeds_list not found at ${FEEDS_LIST_FILE}"
        json_response false "Bundled feeds_list not found" "[]"
        exit 0
    fi

    # DSM major version, read from the standard Synology VERSION file
    # (sourced rather than parsed, so no extra tooling is required).
    DSM_MAJOR=""
    if [ -f /etc.defaults/VERSION ]; then
        DSM_MAJOR="$(. /etc.defaults/VERSION 2>/dev/null; echo "$majorversion")"
    fi
    log "catalog: detected DSM majorversion='${DSM_MAJOR}'"

    RESULT_JSON=$(DSM_MAJOR="${DSM_MAJOR}" FEEDS_LIST_FILE="${FEEDS_LIST_FILE}" MASTER_FILE="${MASTER_FILE}" "$PYTHON" -c "
import json, os

def to_int(s):
    try:
        return int(s)
    except Exception:
        return None

def normalize_feed(url):
    # Trailing-slash-insensitive comparison - the same feed is often
    # listed with and without one (e.g. 'nas' vs 'nas/') depending on
    # source.
    return (url or '').strip().rstrip('/')

dsm_major = to_int(os.environ.get('DSM_MAJOR', ''))

with open(os.environ['FEEDS_LIST_FILE']) as f:
    catalog = json.load(f)

existing_feeds = set()
master_file = os.environ.get('MASTER_FILE', '')
if master_file and os.path.exists(master_file):
    with open(master_file) as f:
        existing_feeds = {normalize_feed(m.get('feed')) for m in json.load(f)}

available = []
for entry in catalog:
    dsmver = entry.get('dsmver')
    if dsmver == '5' and (dsm_major is None or dsm_major >= 6):
        continue
    if dsmver == '6' and (dsm_major is None or dsm_major >= 7):
        continue
    if dsmver == '7' and (dsm_major is not None and dsm_major < 7):
        continue
    if normalize_feed(entry.get('feed')) in existing_feeds:
        continue
    available.append(entry)

print(json.dumps(available))
" 2>>"${LOG_FILE}")

    if [ -z "$RESULT_JSON" ]; then
        log "[ERROR] catalog filtering produced no output"
        json_response false "Failed to build available source list" ""
    else
        json_response true "Available sources loaded" "${RESULT_JSON}"
    fi
    ;;

save)
    RAW_DATA="${PARAM[data]}"

    if [ -z "$RAW_DATA" ]; then
        json_response false "No data supplied" ""
        exit 0
    fi

    if ! echo "$RAW_DATA" | "$PYTHON" -c "import json,sys; json.load(sys.stdin)" 2>>"${LOG_FILE}"; then
        log "[ERROR] Failed to parse incoming feeds data"
        json_response false "Invalid feeds data" ""
        exit 0
    fi

    # Both the write to $MASTER_FILE (root:root 644 - api.cgi runs as
    # the unprivileged SourceManager account) and the live DSM
    # reconciliation now happen inside feed_api.sh's own 'save' case,
    # run as root via the setuid helper.
    RESULT_JSON="$(echo "$RAW_DATA" | run_privileged save 2>>"${LOG_FILE}")"

    if [ -z "$RESULT_JSON" ]; then
        log "[ERROR] feed save/reconciliation produced no output"
        json_response false "Save failed unexpectedly. Check api.log" ""
    else
        log "Live feed reconciliation result: ${RESULT_JSON}"
        echo "$RESULT_JSON"
    fi
    ;;

*)
    log "[ERROR] Invalid action: ${ACTION}"
    json_response false "Invalid action: ${ACTION}" ""
    ;;
esac

exit 0
