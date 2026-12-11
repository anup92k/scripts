#!/usr/bin/env bash
# my_check_optfocus_ports.sh - Nagios check for one port on an Optfocus switch
set -u

PROGNAME="$(basename "$0")"
VERSION="1.1"
CURL_TIMEOUT=30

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
  $PROGNAME -H 192.168.17.4 -u admin -p 'PASSWORD' -C SESSIONTOKEN -P 4 -s 1000Full -d "Xbox"
  -> OK: Port 4 (Xbox) state is 1000Full |speed=1000

  $PROGNAME -H 192.168.17.4 -u admin -p 'PASSWORD' -C SESSIONTOKEN -P 2 -s Link Down -d "Unused"
  -> OK: Port 2 (Unused) state is Link Down |speed=0
     (unplugged port = expected; if it comes back up => WARNING)
EOF
}

# ---- argument parsing --------------------------------------------------
HOST="" PORT="" EXPECTED="" DESC="" USER="admin" PASS="" COOKIE=""

while getopts "hH:P:s:d:u:p:C:" opt; do
    case "$opt" in
        h) usage; exit 0 ;;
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
trap 'rm -f "$PARSER"' EXIT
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

switch_get() {   # authenticated GET using the session token
    curl -sS --compressed --max-time "${CURL_TIMEOUT:-10}" \
        -H "Cookie: admin=${COOKIE}" "$@"
}

login() {   # fallback: only when the stored token is rejected
    local jar; jar="$(mktemp)"
    curl -sS --compressed --max-time "${CURL_TIMEOUT:-10}" \
        -c "$jar" -o /dev/null \
        -d "username=${USER}&password=${PASS}&language=EN&Response=${COOKIE}" \
        "${HOST}/login.cgi" >/dev/null 2>&1 || { rm -f "$jar"; return 1; }
    COOKIE="$(awk '$6=="admin"{print $7}' "$jar" | tail -n1)"
    rm -f "$jar"
    [[ -n "$COOKIE" ]]
}

# ---- fetch the port page -----------------------------------------------
html="$(switch_get "${HOST}/port.cgi")" || {
    echo "UNKNOWN: cannot reach ${HOST}/port.cgi (curl failure or timeout)"; exit 3; }

if ! grep -q "Port Setting" <<<"$html"; then
    if [[ -z "$PASS" ]] || ! login; then
        echo "UNKNOWN: authentication failed (token rejected and no -p given, or login failed)"
        exit 3
    fi
    html="$(switch_get "${HOST}/port.cgi")" || {
        echo "UNKNOWN: authentication failed after re-login"; exit 3; }
    grep -q "Port Setting" <<<"$html" || {
        echo "UNKNOWN: authentication failed after re-login"; exit 3; }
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
