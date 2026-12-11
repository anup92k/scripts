#!/usr/bin/env bash
# my_check_optfocus_ports.sh - Nagios check for one port on an Optfocus switch
set -u

PROGNAME="$(basename "$0")"
VERSION="1.3"
CURL_TIMEOUT=10
RETRIES="${OPTFOCUS_RETRIES:-3}"          # GET/login retries before giving up
SLEEP_BETWEEN="${OPTFOCUS_RETRY_DELAY:-2}" # seconds between retry attempts
VERBOSE=0

usage() {
cat <<EOF
$PROGNAME v$VERSION - check link speed/duplex of one port on an Optfocus
web-managed switch (OFS-M1XF1GT8 class: HTTP CGI web UI, no SNMP).

Usage:
  $PROGNAME -H HOST -P PORT [-s EXPECTED] [-d DESC] [-u USER] [-p PASS] [-C COOKIE]

Options:
  -H HOST        Switch IP address or hostname ('http://' prefix optional)   [required]
  -P PORT        Port number as shown in the web UI (1-9), NOT the internal id [required]
  -s EXPECTED    Expected "Speed/Duplex" value for OK, e.g. '1000Full', '2500Full'.
                 Pass 'Link Down' to check the opposite: port down => OK (speed=0),
                 port up => WARNING. Use this to alert if an unused/unplugged port
                 unexpectedly comes back up.
                 Omit it to only report state: any link-up counts as OK.
  -d DESC        Human description shown in the check output, e.g. "Xbox"
  -u USER        Login user (default: admin)
  -p PASS        Login password. Only needed if the cookie token is rejected.
  -C COOKIE      Static session token sent as 'Cookie: admin=<value>'.
                 Grab it from browser DevTools - see OPTFOCUS_nagios_guide.md.
                 On this firmware the token never rotates, so it works long-term.
  -h             Show this help and exit
  -v             Verbose debug trace to stderr: curl exits, HTTP status codes,
                 and response-body dumps when a page looks wrong. Stdout stays clean.

Robustness:
  The switch's embedded web server occasionally drops requests or serves them late.
  The script retries up to RETRIES times before failing, and re-logs in only when a
  token really looks rejected. Tune via env vars, e.g.:
      OPTFOCUS_RETRIES=5 OPTFOCUS_RETRY_DELAY=3 $PROGNAME ...

Exit codes (Nagios plugin status):
  0 OK         actual speed/duplex equals -s, or port is up when -s is omitted,
               or -s is 'Link Down' and the port is indeed down
  1 WARNING    port is up but its speed/duplex differs from -s, or up while
               -s 'Link Down' expects it to stay down
  2 CRITICAL   port reports "Link Down" while -s expects a link-up speed
  3 UNKNOWN    host unreachable, authentication failed, or port not found in table

Performance data:
  |speed=<N>  actual link speed in Mb, digits only (duplex stripped):
              '1000Full' -> speed=1000 ; a downed port reports speed=0.

Examples:
  $PROGNAME -H 192.168.192.6 -u admin -p 'PASSWORD' \\
            -C SESSIONTOKEN -P 4 -s 1000Full -d "Xbox"
  -> OK: Port 4 (Xbox) state is 1000Full |speed=1000

  $PROGNAME -H 192.168.192.6 -u admin -p 'PASSWORD' \
            -C SESSIONTOKEN -P 2 -s Link Down -d "Unused"
  -> OK: Port 2 (Unused) state is Link Down |speed=0
     (unplugged port = expected; if it comes back up => WARNING)
EOF
}
# ---- argument parsing --------------------------------------------------
HOST="" PORT="" EXPECTED="" DESC="" USER="admin" PASS="" COOKIE=""

while getopts "hvH:P:s:d:u:p:C:" opt; do
    case "$opt" in
        h) usage; exit 0 ;;
        v) VERBOSE=1 ;;
        H) HOST="$OPTARG" ;;
        P) PORT="$OPTARG" ;;
        s) EXPECTED="$OPTARG" ;;
        d) DESC="$OPTARG" ;;
        u) USER="$OPTARG" ;;
        p) PASS="$OPTARG" ;;
        C) COOKIE="$OPTARG" ;;
        ?) echo "Usage: $PROGNAME -h"; exit 3 ;;
    esac
done

if [[ -z "$HOST" || -z "$PORT" ]]; then
    echo "Error: -H and -P are required (see -h)"; exit 3
fi
[[ "$HOST" =~ ^https?:// ]] || HOST="http://${HOST}"
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "Error: -P must be a number"; exit 3; }

DESC_LABEL=""
[[ -n "$DESC" ]] && DESC_LABEL=" (${DESC})"
# ---- python helper: pull one row out of the port table -----------------
PARSER="$(mktemp /tmp/optfocus_parser.XXXXXX.py)"
TMPBODY="$(mktemp)"
trap 'rm -f "$PARSER" "$TMPBODY"' EXIT
cat > "$PARSER" <<'PYEOF'
import re, sys
port = sys.argv[1]
html = sys.stdin.read()
want = "Port " + port
for r in re.findall(r"<tr>(.*?)</tr>", html, flags=re.S):
    if "<select" in r:
        continue
    cells = [re.sub(r"\s+", " ", c).strip()
             for c in re.findall(r"<t[dh][^>]*>(.*?)</t[dh]>", r, flags=re.S)]
    if len(cells) == 6 and cells[0] == want:
        print(cells[3])          # speed/duplex actual, e.g. "1000Full" or "Link Down"
        sys.exit(0)
print("NONE")
sys.exit(1)
PYEOF

log() { [[ "${VERBOSE:-0}" == 1 ]] && printf '[debug] %s\n' "$*" >&2; return 0; }

HTTP_CODE="000"

fetch_page() {   # $1=URL ; on success sets html, HTTP_CODE; returns curl exit code
    local rc=0 out=""
    out="$(curl -sSL --compressed --max-time "${CURL_TIMEOUT}" \
                -H "Cookie: admin=${COOKIE}" -o "$TMPBODY" -w '%{http_code}' "$1")" || { rc=$?; log "request to $1 failed (curl exit ${rc})"; return 1; }
    HTTP_CODE="${out:-000}"
    html="$(cat -- "$TMPBODY" 2>/dev/null)"
    log "HTTP ${HTTP_CODE}, $(wc -c <<<"$html") bytes from $1"
    return 0
}

page_is_port_table() { grep -q "Port Setting" <<<"$html"; }   # authenticated-page marker

fetch_with_retry() {   # retry GET until the authenticated port table page shows up
    local i
    for ((i=1; i<=RETRIES; i++)); do
        fetch_page "${HOST}/port.cgi" || {
            log "attempt ${i}/${RETRIES}: curl failed"
            (( i < RETRIES )) && sleep "${SLEEP_BETWEEN}"
            continue
        }
        if page_is_port_table; then return 0; fi
        # got a body but it isn't the port table: dump it in verbose mode to see WHY
        log "attempt ${i}/${RETRIES}: HTTP ${HTTP_CODE}, not the port table (body: $(head -c 200 "$TMPBODY" | tr '\n' ' '))"
        (( i < RETRIES )) && sleep "${SLEEP_BETWEEN}"
    done
    return 1
}

do_login() {   # POST /login.cgi -> 0: new session cookie issued, 1: network failure, 2: no cookie issued
    local jar rc=0 i
    jar="$(mktemp)" || { log "mktemp failed"; return 1; }
    for ((i=1; i<=RETRIES; i++)); do
        rc=0
        curl -sS --compressed --max-time "${CURL_TIMEOUT}" \
             -c "$jar" -o /dev/null \
             -d "username=${USER}&password=${PASS}&language=EN&Response=${COOKIE}" \
             "${HOST}/login.cgi" >/dev/null 2>&1 \
            || { rc=$?; log "login attempt ${i}/${RETRIES} failed (curl exit ${rc})"; sleep "${SLEEP_BETWEEN}"; }
        (( rc == 0 )) && break
    done
    if (( rc != 0 )); then rm -f "$jar"; return 1; fi
    COOKIE="$(awk '$6=="admin"{print $7}' "$jar" | tail -n1)"
    rm -f "$jar"
    [[ -n "$COOKIE" ]] && { log "re-login OK, new session cookie issued"; return 0; }
    log "login.cgi answered but issued no session cookie (credentials/token rejected?)"
    return 2
}

# ---- fetch the port page (with retry + clear error classification) ----
if fetch_with_retry; then
    : # token accepted directly
else
    # Did the server explicitly ask for credentials (auth challenge), or just fail to serve?
    if [[ "$HTTP_CODE" == 401 || "$HTTP_CODE" == 403 ]] || grep -qi 'type="password"\|password' <<<"$html"; then
        if [[ -z "$PASS" ]]; then
            echo "UNKNOWN: switch asked for credentials after ${RETRIES} tries and no -p was given (token rejected or expired?)"
            exit 3
        fi
        log "server asks for login; attempting re-login with password (token may have rotated)"
    else
        echo "UNKNOWN: switch did not serve the port page (HTTP ${HTTP_CODE}) after ${RETRIES} tries - switch busy or firmware hiccup? Retry later or use -v to see the body"
        exit 3
    fi
    do_login; rc=$?
    case "$rc" in
        0) fetch_with_retry || { echo "UNKNOWN: logged in but port page is still not served"; exit 3; } ;;
        1) echo "UNKNOWN: cannot reach login.cgi on ${HOST} (network/timeout)"; exit 3 ;;
        2) echo "UNKNOWN: switch rejected credentials or token (check -u/-p and current session)"; exit 3 ;;
    esac
fi

# ---- parse the row for our port ----------------------------------------
if ! actual="$(python3 "$PARSER" "$PORT" <<<"$html")"; then
    echo "UNKNOWN: port ${PORT} not found in port table (bad -P value?)"
    exit 3
fi

# strip duplex suffix -> performance number ("1000Full" -> 1000)
speed_num="${actual%%[!0-9]*}"
[[ "$actual" == "Link Down" ]] && speed_num=0

# ---- verdict -----------------------------------------------------------
if [[ "$actual" == "Link Down" ]]; then
    if [[ "$EXPECTED" == "Link Down" ]]; then
        # port down and that's expected -> OK (speed=0 already handled above)
        echo "OK: Port ${PORT}${DESC_LABEL} state is Link Down |speed=${speed_num}"
        exit 0
    fi
    echo "CRITICAL: Port ${PORT}${DESC_LABEL} state is Link Down |speed=${speed_num}"
    exit 2
fi

if [[ -z "$EXPECTED" || "$actual" == "$EXPECTED" ]]; then
    echo "OK: Port ${PORT}${DESC_LABEL} state is ${actual} |speed=${speed_num}"
    exit 0
fi

echo "WARNING: Port ${PORT}${DESC_LABEL} state is ${actual}, expected ${EXPECTED} |speed=${speed_num}"
exit 1
