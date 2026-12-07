#!/bin/bash
# Wrapper around the official SYNO.Core.Package.Feed API. Run via sudo as
# root (synowebapi itself requires root regardless of method - confirmed:
# "sudo -u SourceManager synowebapi ..." gives Permission denied).
#
# DSM expects the "list" param as a JSON-encoded STRING (i.e. the value is
# itself a string containing escaped JSON), not a raw JSON array/object -
# confirmed by decoding DSM's own browser requests. A raw array/object
# value fails with error 120 ("list"/"type") even though --help's usage
# text implies key=json_value should just work.
#
# Usage:
#   feed_api.sh list
#   feed_api.sh add "<name>" "<feed_url>"
#   feed_api.sh delete "<feed_url>" ["<feed_url2>" ...]
#----------------------------------------------------------

PKG_NAME="SourceManager"
PKG_ROOT="/var/packages/${PKG_NAME}"
BIN_DIR="${PKG_ROOT}/target/bin"
SCRIPT="${BIN_DIR}/feed_api.sh"

# Get DSM major version
dsm=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION majorversion)
if [[ "$dsm" -ge 7 ]]; then
    VAR_DIR="${PKG_ROOT}/var"
    WEBAPI_FLAG="-s"
else
    VAR_DIR="${PKG_ROOT}/etc"
    WEBAPI_FLAG=""
fi

FEEDS_FILE="${VAR_DIR}/feeds"
LOG_FILE="${VAR_DIR}/sourcemanager.log"
API_LOG_FILE="${VAR_DIR}/api.log"

log_api() {
    [[ -L "$API_LOG_FILE" ]] && return
    if [[ ! -e "$API_LOG_FILE" ]]; then
        : > "$API_LOG_FILE"
        chown "${PKG_NAME}:${PKG_NAME}" "$API_LOG_FILE"
        chmod 644 "$API_LOG_FILE"
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$API_LOG_FILE" 2>/dev/null
}

# ---------------------------------------------------------------------
# Self-heal file ownership.
#
# bin/ is locked to 555 by postinst, which blocks create/delete/rename
# of files inside them - but postinst runs as SourceManager, not root
# (confirmed 2026-08-15), so it can never chown anything. Every file 
# under bin/ therefore starts out still owned by SourceManager. An owner
# can always chmod u+w their own file regardless of the containing 
# directory's permissions, then overwrite its content in place - confirmed
# exploitable against feed_api.sh on DS218 2026-08-15 despite bin/ being 555.
#
# Since this script always runs as root (invoked only via
# sourcemanager-helper's setuid), it closes that gap on every single
# invocation: chown root:root + re-lock any file that's still
# SourceManager-owned. Cheap enough to run unconditionally rather than
# caching a "did we already do this" flag - a handful of stat calls.
#
# Targets are found by globbing bin/ directly. Since both directories 
# are 555 (no new files can be created), globbing what's actually on 
# disk covers every possible overwrite target without trusting content
# that could be the attack itself.
#
# LIMITATION: This cannot protect this script (feed_api.sh)
# itself if it's been replaced before this code runs, the replacement
# executes instead and this check never fires - self-heal logic in the
# original file doesn't help once the original file is gone. This is
# a narrow, accepted gap: the window between postinst completing and
# the first invocation of this script (which happens automatically on
# first page load via getstate). Everything this function iterates
# over is fully self-healing from that point forward; this file itself
# is the one exception.
self_heal() {
    local f owner
    for f in "$BIN_DIR"/*.sh "$BIN_DIR"/*.py "$0"; do
        [[ -f "$f" ]] || continue
        owner="$(stat -c '%U' "$f" 2>/dev/null)"
        mode="$(stat -c '%a' "$f" 2>/dev/null)"
        if [[ "$owner" != "root" || "$mode" != "555" ]]; then
            chown root:root "$f" 2>/dev/null
            chmod 555 "$f" 2>/dev/null
            log_api "SourceManager: self-heal secured $f (was $owner:$mode)"
        fi
    done

    # feeds is data, not code - root still writes it on every
    # save. 644 rather than 555: no group/other bits at all, since
    # root bypasses the mode entirely and the only thing left to
    # control is whether SourceManager can read config values.
    if [[ -f "$FEEDS_FILE" ]]; then
        owner="$(stat -c '%U' "$FEEDS_FILE" 2>/dev/null)"
        mode="$(stat -c '%a' "$FEEDS_FILE" 2>/dev/null)"
        if [[ "$owner" != "root" || "$mode" != "644" ]]; then
            chown root:root "$FEEDS_FILE" 2>/dev/null
            chmod 644 "$FEEDS_FILE" 2>/dev/null
            log_api "SourceManager: self-heal secured $FEEDS_FILE (was $owner:$mode)"
        fi
    fi

    # Remove leftover sudoers rule from the pre-setuid-helper design.
    # No longer independently exploitable once the scripts above are
    # root-owned 555 (a NOPASSWD entry pointing at a script the
    # invoking user can't write to isn't itself an escalation path),
    # but it's unnecessary attack surface left behind on an in-place
    # upgrade of an old install, and worth clearing rather than
    # leaving as an inert-but-present entry. Only root can delete
    # anything under /etc/sudoers.d/, so - same as the ownership
    # fixes above - this only works from here, whether invoked via
    # the helper (DSM7) or directly (DSM6).
    SUDOERS_FILE="/etc/sudoers.d/${PKG_NAME}"
    if [[ -f "$SUDOERS_FILE" ]]; then
        rm -f "$SUDOERS_FILE"
        log_api "SourceManager: self-heal removed leftover sudoers file $SUDOERS_FILE"
    fi
}

self_heal

ACTION="$1"
shift

# ---------------------------------------------------------------------
# SRM 1.3: SYNO.Core.Package.Feed does not exist (synowebapi returns error
# 102) and python may be missing, so edit the live feeds file directly with
# jq, like Drive Info's srm_package_source.sh does. The live file is a JSON
# array of {"feed":..., "name":...}; only enabled sources are kept in it.
# This block runs before the python lookup below so SRM never needs python.
# ---------------------------------------------------------------------
SRM_LIVE_FILE="${SRM_LIVE_FILE:-/usr/syno/etc/packages/feeds}"

srm_find_jq() {
    local d
    for d in "$(command -v jq 2>/dev/null)" /bin/jq /usr/bin/jq /usr/syno/bin/jq /usr/local/bin/jq /opt/bin/jq; do
        if [[ -n "$d" && -x "$d" ]]; then echo "$d"; return 0; fi
    done
    return 1
}

srm_live_list() {
    if [[ -s "$SRM_LIVE_FILE" && "$("$JQ" -r type "$SRM_LIVE_FILE" 2>/dev/null)" == "array" ]]; then
        "$JQ" -c . "$SRM_LIVE_FILE"
    else
        echo '[]'
    fi
}

# cat > keeps the existing file's owner and permissions
srm_write_live() {
    local tmp="/tmp/${PKG_NAME}_feeds.$$"
    printf '%s' "$1" | "$JQ" -c 'if type == "array" then . else error("not an array") end' > "$tmp" 2>/dev/null \
        && [[ -s "$tmp" ]] && cat "$tmp" > "$SRM_LIVE_FILE"
    local rc=$?
    rm -f "$tmp"
    return $rc
}

srm_fail() {
    printf '{"success":false,"error":{"message":"%s"}}\n' "$1" >&2
    exit 1
}

srm_main() {
    JQ="$(srm_find_jq)" || srm_fail "jq not found on this router"
    case "$ACTION" in
    list)
        printf '{"data":{"items":%s},"success":true}\n' "$(srm_live_list)"
        ;;
    add)
        [[ -n "$1" && -n "$2" ]] || srm_fail "add requires a name and a feed url"
        new="$(srm_live_list | "$JQ" -c --arg n "$1" --arg f "$2" \
            'if any(.[]; .feed == $f) then . else . + [{"feed": $f, "name": $n}] end')" \
            && srm_write_live "$new" || srm_fail "could not update $SRM_LIVE_FILE"
        echo '{"success":true}'
        ;;
    delete)
        [[ "$#" -gt 0 ]] || srm_fail "delete requires at least one feed url"
        new="$(srm_live_list)"
        for u in "$@"; do
            new="$(printf '%s' "$new" | "$JQ" -c --arg f "$u" 'map(select(.feed != $f))')" || srm_fail "delete failed"
        done
        srm_write_live "$new" || srm_fail "could not update $SRM_LIVE_FILE"
        echo '{"success":true}'
        ;;
    save)
        RAW_DATA="$(cat)"
        [[ -n "$RAW_DATA" ]] || srm_fail "save requires feed data on stdin"
        printf '%s' "$RAW_DATA" | "$JQ" -e 'type == "array"' >/dev/null 2>&1 || srm_fail "invalid feeds data"

        # master list (all sources, with enabled flag)
        TMP_MASTER="${VAR_DIR}/feeds.tmp"
        printf '%s' "$RAW_DATA" | "$JQ" . > "$TMP_MASTER" 2>>"${API_LOG_FILE}" || srm_fail "invalid feeds data"
        mv "${TMP_MASTER}" "${FEEDS_FILE}"
        chmod 644 "${FEEDS_FILE}"

        # live list = enabled sources only. Not "select(.enabled // true)":
        # jq's // treats false as empty, so disabled sources would be kept.
        live="$(printf '%s' "$RAW_DATA" | "$JQ" -c '[.[] | select(.enabled != false) | {feed: .feed, name: .name}]')"
        if srm_write_live "$live"; then
            echo '{"success":true,"message":"Feeds saved. Close and reopen Package Center"}'
        else
            echo '{"success":false,"message":"Saved locally, but could not write the live feeds file."}'
        fi
        ;;
    *)
        srm_fail "Unknown action"
        ;;
    esac
}

os_name=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/synoinfo.conf os_name 2>/dev/null)
if [[ "$os_name" == "SRM" ]]; then
    srm_main "$@"
    exit 0
fi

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

case "$ACTION" in
list)
    synowebapi "$WEBAPI_FLAG" --exec api=SYNO.Core.Package.Feed method=list version=1
    ;;

add)
    NAME="$1"
    FEED="$2"
    if [ -z "$NAME" ] || [ -z "$FEED" ]; then
        echo '{"success":false,"error":{"message":"add requires a name and a feed url"}}' >&2
        exit 1
    fi
    LIST_PARAM=$("$PYTHON" -c "
import json, sys
obj = {'name': sys.argv[1], 'feed': sys.argv[2]}
print(json.dumps(json.dumps(obj)))
" "$NAME" "$FEED")
    synowebapi "$WEBAPI_FLAG" --exec api=SYNO.Core.Package.Feed method=add version=1 list="${LIST_PARAM}"
    ;;

delete)
    if [ "$#" -eq 0 ]; then
        echo '{"success":false,"error":{"message":"delete requires at least one feed url"}}' >&2
        exit 1
    fi
    LIST_PARAM=$("$PYTHON" -c "
import json, sys
print(json.dumps(json.dumps(sys.argv[1:])))
" "$@")
    synowebapi "$WEBAPI_FLAG" --exec api=SYNO.Core.Package.Feed method=delete version=1 list="${LIST_PARAM}"
    ;;

save)
    # Feed data arrives on stdin as a JSON array of
    # {"feed":"...","name":"...","enabled":true|false}. This whole
    # action runs as root (only ever invoked via
    # sourcemanager-helper), since it writes $FEEDS_FILE (root:root
    # 644 - the unprivileged SourceManager account can't be trusted
    # to write it directly) and calls synowebapi, which itself
    # requires root regardless of caller.
    RAW_DATA="$(cat)"
    if [ -z "$RAW_DATA" ]; then
        echo '{"success":false,"error":{"message":"save requires feed data on stdin"}}' >&2
        exit 1
    fi

    TMP_MASTER="${VAR_DIR}/feeds.tmp"
    if ! RAW_DATA="$RAW_DATA" TMP_MASTER="$TMP_MASTER" "$PYTHON" -c "
import json, os
data = json.loads(os.environ['RAW_DATA'])
with open(os.environ['TMP_MASTER'], 'w') as f:
    json.dump(data, f, indent=2)
" 2>>"${API_LOG_FILE}"; then
        echo '{"success":false,"error":{"message":"invalid feeds data"}}' >&2
        exit 1
    fi
    mv "${TMP_MASTER}" "${FEEDS_FILE}"
    chown root:root "${FEEDS_FILE}"
    chmod 644 "${FEEDS_FILE}"

    LIVE_LIST="$(synowebapi "$WEBAPI_FLAG" --exec api=SYNO.Core.Package.Feed method=list version=1)"

    RAW_DATA="$RAW_DATA" LIVE_LIST="$LIVE_LIST" WEBAPI_FLAG="$WEBAPI_FLAG" "$PYTHON" -c "
import json, os, subprocess

data = json.loads(os.environ['RAW_DATA'])
target_enabled = {e['feed']: e['name'] for e in data if e.get('enabled', True)}

try:
    listing = json.loads(os.environ['LIVE_LIST'])
except Exception:
    listing = {'success': False}

if not listing.get('success'):
    print(json.dumps({
        'success': False,
        'message': 'Saved locally, but could not read the live feed list from DSM.'
    }))
    raise SystemExit(0)

current_feeds = {item['feed'] for item in listing.get('data', {}).get('items', [])}
to_delete = [f for f in current_feeds if f not in target_enabled]
to_add = [(name, feed) for feed, name in target_enabled.items() if feed not in current_feeds]

flag = os.environ.get('WEBAPI_FLAG', '')
base = ['synowebapi'] + ([flag] if flag else [])

def run_webapi(list_param, method):
    cmd = base + ['--exec', 'api=SYNO.Core.Package.Feed',
                  'method=' + method, 'version=1', 'list=' + list_param]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, universal_newlines=True)
    out, err = proc.communicate()
    try:
        return proc.returncode, json.loads(out)
    except Exception:
        return proc.returncode, {'success': False, 'error': {'message': err.strip() or 'no output'}}

errors = []

if to_delete:
    list_param = json.dumps(json.dumps(to_delete))
    rc, res = run_webapi(list_param, 'delete')
    if rc != 0 or not res.get('success'):
        errors.append('delete failed: ' + json.dumps(res.get('error', res)))

for name, feed in to_add:
    list_param = json.dumps(json.dumps({'name': name, 'feed': feed}))
    rc, res = run_webapi(list_param, 'add')
    if rc != 0 or not res.get('success'):
        errors.append('add failed for ' + json.dumps(name) + ': ' + json.dumps(res.get('error', res)))

if errors:
    print(json.dumps({'success': False, 'message': 'Feeds saved locally, but DSM rejected some changes: ' + '; '.join(errors)}))
else:
    changed = len(to_delete) + len(to_add)
    msg = 'Feeds saved. Close and reopen Package Center' if changed else 'Feeds saved (no source changes needed)'
    print(json.dumps({'success': True, 'message': msg}))
"
    ;;

*)
    echo '{"success":false,"error":{"message":"Unknown action"}}' >&2
    exit 1
    ;;
esac
