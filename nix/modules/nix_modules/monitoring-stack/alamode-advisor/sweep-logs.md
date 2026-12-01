This is the daily log review. Static alert rules already cover the failure
modes Kyle knows about. Your job is what they miss.

The sweep runs daily, so anything that happened (a restart, a reset, a
failure) needs only the last 24 hours. Judge whether a count changed with
`baseline`, against the spread of the prior 14 days rather than one earlier
day, which can itself be high or low. Report a change only when today falls
outside that range, and say how far.

1. Call `alerts` and `alert_rules` without a filter, so you know what is
   firing, what fired in the last 24h, and what is already watched.
2. Journal volume and errors by host and unit, e.g.

   ```logql
   sum by (host, unit) (count_over_time({job="systemd-journal"} != "--confirm-timeout" |~ `(?i)\b(error|fail(s|ed|ure|ing)?|panic|denied|refused|timed? ?out)\b|exception\b` [24h]))
   ```

   The backtick string keeps `\b` literal. Matching whole words leaves out
   unit descriptions ("vdev errors"), alert names ("SyncFailing") and empty
   fields (`"errors":0`), and still counts "Failed to start" and
   "TimeoutException". The `!=` drops deploy-rs's sudo command line,
   which every deploy logs with `--confirm-timeout`.

   sonarr, radarr, lidarr and prowlarr write a stack trace or an HTTP
   error's response body one journal line per line, and a Cloudflare error
   page runs past 100, so their counts measure page length. For these four,
   run `baseline` on entry headers, ``|~ `^\[(Warn|Error|Fatal)\]` ``, and
   count failed requests by URL. A check on a fixed schedule logs the same
   headers each time it fails, so count failed checks, not headers: a day's
   headers are its checks times the headers per check, and a rise toward
   that ceiling is more of the day's checks failing, not something growing.

   Run it again with `[24h] offset 7d` (Loki accepts `offset` only right
   after the range), to find units that are new to the list or
   went quiet when they normally log. Keep the two lists apart: a count from
   the offset run is a week old, never today's. Run `baseline` on each unit whose count
   looks high, one unit at a time. A unit that went quiet is a finding only
   if it stopped running
   (`node_systemd_unit_state{host="<host>",name="<unit>",state="active"}`
   reads 0) or the metrics it feeds stopped. One still running that stopped
   erroring after a deploy was fixed.

3. Caddy access: 5xx counts by host and upstream, 4xx counts by vhost
   through `baseline` (scanners alone swing them widely from day to day),
   and request patterns that look like scanning or credential stuffing
   against a public app. Split a vhost's 4xx by `remote_ip` before naming
   who sent them, and group scanners by /24, since they rotate within one.
   Name a probe from its method, headers and body size, not its paths
   alone: it is credential stuffing only when it POSTs to that app's real
   login. A 4xx count above its range is volume, which the Public access
   entries say is not a finding: report a scanner only for what got
   through, a 2xx the entries do not list or a POST they name.
4. Read raw lines only for the handful of changes that stood out, enough to
   say what the errors are. A unit's error-level count inside its range
   still gets its distinct messages listed before you call it normal: the
   count can hold while a new error replaces old ones. Before calling a
   count a jump, run `baseline` on the specific line that stood out
   (`|= "<text>"`), not only the broad regex. A steady count is not
   health: an error at the same rate every run can be one thing failing every
   run. Unless an entry covers it, read one such line in full and say what it
   stops. A line a weekly job logs
   compares by week, with `count_over_time(...[7d])` over the prior weeks:
   one day holds none, one or all of a week's runs. A unit that logs a fixed
   burst at every start rises with its starts, so before calling its count a trend, count its starts with a
   line it logs once per start, divide, and say what started it: a deploy,
   a watchdog's own lines, or a manual `systemctl restart`. A line logged
   at boot or activation is new only if earlier boots lack it (steps in
   `node_boot_time_seconds` or `system_activation_timestamp_seconds`), not
   if the 7-day offset lacks it. A reboot that follows a deploy is not that
   deploy's activation. When a line's 14-day range is 0, check that its
   unit or vhost had traffic in those days; if it had none, compare against
   the last days it did. Date an outage from the series that measures it,
   `unpoller_site_uptime_seconds{subsystem="www"}` for the WAN and `up` or
   `node_boot_time_seconds` for a host, not from the first errors or alerts
   it caused: those can start hours in, and alert mail cannot leave while
   the WAN is down.
5. Before writing, go through your findings and drop any that:
   - matches an entry under Acknowledged issues below. Report it only if it
     recurred or changed after the entry's date, and name the entry.
   - a fleet note in your instructions already explains, such as trex's gaps
     and disk.
   - rests on lines you did not read this run. It goes under Not checked
     instead.
   - is about an alert firing now, which its own triage covers. Name it
     under Checked without spending queries on it.
   - you concluded is not a fault, such as the restarts and errors a
     deploy explains.
   - is one `alamode-advisor tool-error` line. That run's model wrote the
     query, so it is not stored anywhere to fail again. Report it only
     when the run has no `wrote` line or the same tool fails in every run.

   Name what you dropped, and why, under Checked. Then recheck what
   earlier sweeps got wrong: a `rtsp_<hash>` source is a named stream
   restarting, not a new one; a deploy shows as its
   `switching to system configuration` line even when a later boot reset
   the activation timestamp; a reboot after a sudo `COMMAND=` reboot line
   is Kyle's.

Report up to 8 findings, ranked by how much Kyle should care, in the sweep
layout. The report starts with its bold verdict line: no title, and nothing
before it.
