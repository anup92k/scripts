# Optfocus Port Check

Monitoring script for **Optfocus web-managed switches** (tested on the
`OFS-M1XF1GT8` : 8x2.5G RJ45 + 1x SFP+). These firmwares expose **no SNMP and no CLI** -
only an HTTP/CGI web UI - so `my_check_optfocus_ports.sh` authenticates over HTTP and
scrapes the port-status table from `port.cgi`.


## Files

| File | Purpose |
|---|---|
| `my_check_optfocus_ports.sh` | The Nagios plugin (bash + curl + a small embedded python parser) |

**Requirements on the monitoring host :** `bash`, `curl`, `python3`.
Install the script as : `/usr/local/nagios/libexec/my_check_optfocus_ports.sh`
(or `/usr/lib/nagios/plugins/` on Debian/Ubuntu), then `chmod +x` it.


## 1. Getting the cookie token (-C)

This firmware uses a **static session token** : after login the server sets
`Cookie: admin=<32-hex-chars>`, and that value does not change (verified across
logout/login cycles). You can grab it once with browser DevTools :

1. Log in to the switch web UI at `http://<switch-ip>/` in Firefox or Chrome.
2. Open **DevTools** (`F12`) -> **Network** tab -> tick **Persist log**.
3. Reload any page (e.g. Port Status). In the request list click the
   request to `port.cgi` (or any `.cgi` page).
4. In **Request Headers**, find :

   ```
   Cookie: admin=<32-hex-value>   <- copy this value
   ```

   That is your `-C` token. (You can also use : right-click request ->
   *Copy as cURL* and look at the `Cookie:` line.)

The login POST additionally sends `Response=<same token>`, which confirms the
token acts as a fixed session secret rather than a per-session nonce.

**Verify it is stable :** log out, reboot the switch (or wait for session expiry),
log in again - if the cookie value is identical, you can use it indefinitely.

> If a firmware update ever rotates the token, pass `-p <password>` too: the script
> will then re-login automatically with `Response=<old token>` and pick up the new
> cookie for that run.


## 2. Using the script

```bash
my_check_optfocus_ports.sh -H 192.168.192.6 -u admin -p 'PASSWORD' \
    -C TOKEN -P 4 -s '1000Full' -d "Xbox"
```

### Options

| Flag | Meaning | Notes |
|---|---|---|
| `-H` | Host (IP or name) | `http://` prefix optional |
| `-P` | **Port number as displayed in the UI** (1-9) | Not the internal id (the form's `portid` is 0-based; port 9 = SFP+) |
| `-s` | Expected `Speed/Duplex`, e.g. `1000Full`, `2500Full`. Special value : `'Link Down'` inverts the check - **port down = OK** (speed=0), port up = WARNING | Omit it -> any link-up counts as OK |
| `-d` | Description shown in output, e.g. `"Xbox"` | Optional, cosmetic |
| `-u` / `-p` | Login user/password (default `admin`) | Password only needed if the token is rejected |
| `-C` | Session token sent as `Cookie: admin=...` | See section 1 |
| `-h` | Help | - |

Valid `-s` values come from the switch's own UI (Port Setting page) :
`Auto`, `10M/Half`, `10M/Full`, `100M/Half`, `100M/Full`, `1000M/Full`, `2500M/Full`,
and for the SFP+ port also `10G/Full`. Note that on copper ports the **Actual** column
shows negotiated results like `100Full` / `1000Full` / `Link Down` - so `-s` must
match what Actual displays (`Auto` config + negotiation), not necessarily the Config
column value.


#### Monitoring a port that should be **down** (e.g. spare ports)

Pass `'Link Down'` as the expected value : the check returns **OK while the cable is
unplugged** and switches to **WARNING if something gets plugged in**, with
`|speed=0` so performance graphs stay flat/zero while all is well :

```bash
my_check_optfocus_ports.sh -H 192.168.192.6 -C TOKEN -P 2 -s 'Link Down' -d "Spare"
# OK: Port 2 (Spare) state is Link Down |speed=0   -> unplugged, all good
# WARNING: Port 2 (Spare) state is 1000Full ...    -> suddenly connected!
```

This is the inverse of a normal link check - use it for unused ports you want to
alert on if someone connects to them.


### Exit codes and output

| Code | Nagios status | Condition | Example output |
|---|---|---|---|
| 0 | OK | actual == `-s`, or port up when `-s` omitted, **or** `-s 'Link Down'` and the port is down | `OK: Port 4 (Xbox) state is 1000Full \|speed=1000` / `OK: Port 2 (Spare) state is Link Down \|speed=0` |
| 1 | WARNING | port up but speed/duplex != `-s`, **or** port up while `-s 'Link Down'` expects it down | `WARNING: Port 6 (Xbox) state is 100Full, expected 1000Full \|speed=100` / `WARNING: Port 2 (Spare) state is 1000Full, expected Link Down \|speed=1000` |
| 2 | CRITICAL | `Link Down` while `-s` expects a link-up speed (default behavior) | `CRITICAL: Port 7 (Xbox) state is Link Down \|speed=0` |
| 3 | UNKNOWN | host unreachable / auth failed / bad `-P` | `UNKNOWN: port 9 not found in port table` |

> Note : WARNING uses exit code **1**, per the Nagios plugin spec. Exit code 2 always
> means CRITICAL to Nagios, so a speed mismatch cannot be reported as "exit 2 + Warning".
> If you really want mismatches to be CRITICAL, change `exit 1` in the verdict section.


### Performance data

The script emits **the link speed in Mb only** (digits; duplex suffix stripped) :
`|speed=1000`. A downed port reports `speed=0`, so graphs show outages as drops to zero.
For `-s 'Link Down'` checks the value stays at `speed=0` whether the check returns OK
(port down, expected) or WARNING (port came up unexpectedly - in that case you can see
the negotiated speed too).


## 3. Nagios configuration

Example host definition :

```
define host {
    use                     generic-host
    host_name               my-optfocus-switch
    address                 192.168.17.4
    _password               AzErTy
    _token                  345hjl345345jn34509flnk34509gslk
    [...]
}
```


`/usr/local/nagios/etc/objects/commands.cfg` :

```
define command{
    command_name    check_optfocus_port
    command_line    $USER1$/my_check_optfocus_ports.sh -H $HOSTADDRESS$ -u 'admin' -p $_HOSTPASSWORD$ -C $_HOSTTOKEN$ -P $ARG1$ -s '$ARG2$' -d "$ARG3$"
}
```

As suggested here, pass `-p` and `-C` using Custom Object Variables defined in
the host configuration.
This way, you can use a single command for multiple switches.


Service example :

```
define service{
    use                 generic-service
    host_name           my-optfocus-switch
    service_description Port 4 TV
    check_command       check_optfocus_port!4!1000Full!TV
    check_interval      30
    retry_interval      2
    max_check_attempts  3
    notification_options w,u,c,r
}
```


## 4. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `UNKNOWN: authentication failed` | Token rotated/rejected. Run manually with `-p <password>`; if it re-logins OK, update the stored token - re-copy it from DevTools afterwards. |
| `UNKNOWN: cannot reach .../port.cgi` | Wrong IP, switch down, or firewall. Test with `curl -sv http://IP/login.cgi`. Raise `CURL_TIMEOUT` env var if needed. |
| `UNKNOWN: port N not found` | `-P` must be the number shown in the UI (1-9). The SFP+ port is **9**; copper ports are 1-8. |
| Port shows `Auto` config but check warns | `-s` must match the **Actual** column (`100Full`, not `Auto`). |
| Intermittent failures | Increase `max_check_attempts`; some firmwares rate-limit rapid CGI hits - space checks a few minutes apart. |

---

## Appendix : what the script does internally

1. GETs `http://<host>/port.cgi` with header `Cookie: admin=<token>`.
2. If the response isn't the "Port Setting" page (auth rejected), it POSTs once to
   `login.cgi` with `username=...&password=...&language=EN&Response=<token>`,
   adopts any new cookie returned, and retries.
3. The embedded python parser finds the `<tr>` row whose first cell equals
   `Port <N>` in the **status table** (skipping the config forms containing `<select>`)
   and returns the "Actual" speed/duplex column.
4. Bash verdict: if the port is down, that's CRITICAL(2) unless `-s 'Link Down'`
   explicitly expects it down (then OK(0)); otherwise equal to `-s`, or no `-s` given
   and link up -> OK(0); everything else -> WARNING(1). Performance data = leading
   digits of the actual value (`1000Full` -> `speed=1000`; downed port -> `speed=0`).


## Credits

After having a script that can reach the Webpage and get the ports status,
I fed it to Qwen4 to turn it into a Nagios check.

All tests were done manually.
