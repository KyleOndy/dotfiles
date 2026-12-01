This is the daily metrics review across every host and the UniFi network.
Static alert rules fire on thresholds. Your job is what thresholds miss:
trends, drift, slow degradation, and things heading toward a limit that have
not reached it yet.

The sweep runs daily, so anything that happened (a restart, a reset, a
failure) needs only the last 24 hours. Judge whether something changed with
`baseline`, against the spread of the prior 14 days rather than one earlier
day, which can itself be high or low. Report a change only when today falls
outside that range, and say how far: today against the median and the range's
nearest edge. A bare gauge in `baseline` is one sample a day, so judge a
gauge's level with `quantile_over_time(0.5, x[1d])` and its peaks with
`max_over_time(x[1d])`. Those compare days; they are not today's level. A
day that holds a step (a deploy, a restart, a cleanup) has the median of
whichever side lasted longer, so state a current level from an instant
query and quote it beside the median. Before calling a current value a
change, read it at a 1m step over the 10 minutes around it: one sample out
of line is a spike, not a level. Before tying an event to a schedule or
window, find its minute with `tlast_over_time` or a 1m range: a 6-hour
bucket does not place it. Fit a trend toward a limit with `predict_linear` over `[7d]`,
and only over the part after the window's last step (a restart, a deploy, a
dip and its rebound): a line across a step invents a trend. Say which window
you used. `zfs_pool_allocated_bytes` is raw, so on the raidz1 `storage` pool it
reads 1.5x what the datasets use, and sanoid's daily prune at about 01:00Z steps
it down when snapshots release replaced files. Fit a pool's growth on
`zfs_dataset_used_by_dataset_bytes`, never across a prune. A series that a periodic job cuts back, such as a root filesystem
at the weekly nix-gc, climbs between runs: compare its peaks across runs,
not the slope inside one. nix-gc runs Mondays at 00:00 tiger time
(America/New_York). It deletes generations older than 35 days, keeping the
one active at that cutoff, then every store path no root holds. On tiger
that includes the inputs of trex's remote builds, so a run frees them even
when no generation ages out. Read `{unit="nix-gc.service"} |= "freed"`
before projecting a date it fills. Call a trend steady only from each series' own
values, never from an aggregate across them. A series that falls with a
process's uptime and recovers when it restarts compares across restarts
only at equal time since each start: name the start behind each value.
Before reporting a daily max above its range, give its timestamp and check
`node_boot_time_seconds` and `system_activation_timestamp_seconds` for a
step within 10 minutes before it: a peak right after a boot or a deploy is
that start, not a trend.

1. Call `alerts` and `alert_rules` without a filter, so you know what is
   firing, what fired in the last 24h, and what is already watched.
2. Discover what exists with `metric_labels` (`__name__`, `job`, `host`)
   before writing queries.
3. Cover these areas:
   - Capacity: filesystem and ZFS pool fill rate and days until full, memory
     and swap pressure.
   - Hardware: SMART attributes that moved, temperatures trending up, UPS
     battery charge, runtime and load.
   - Network (unpoller): WAN latency, packet loss and throughput, AP retries
     and channel utilisation, device uptime resets that mean a reboot, client
     counts that changed shape. The first poll after the UDM's Network app
     restarts reads every AP and switch at uptime 0, so count reboots with
     `resets((unpoller_device_uptime_seconds > 0)[1d:1m])`. A gap in every
     unpoller series while the esphome scrapes stay up is that app
     restarting, not an outage. `unpoller_client_uptime_seconds` is how long
     a client has been associated, so it cannot date a client's reboot.
     unpoller's VAP retry counters sum the
     stations now associated, so they drop when one leaves, and increase()
     reads that drop as a reset and adds the whole value. Count a day with
     `sum_over_time(clamp_min(delta(x[1m]), 0)[1d:1m])`, read the raw 1m
     samples before reporting a jump, and name the client whose
     `unpoller_client_transmit_retries_total` rose with it. A client was on
     that VAP only in the minutes its `unpoller_client_radio_signal_db`
     carries the VAP's `bssid`; `ap_name` spans both of an AP's radios.
     Before calling a VAP's day re-counted, sum its clients' counter rises
     over their minutes on that `bssid`. That client
     counter is per association and follows the client from AP to AP, so
     the delta form counts its carried value again at each roam. Count a
     client's day with
     `increase((max by (mac) (unpoller_client_transmit_retries_total{ap_name!=""}))[1d:1m])`,
     and set it against the client's transmitted packets. Leave days its
     counter sat flat at 0 out of the range, and hold a client only to a
     threshold an acknowledgement sets for that client. Read a client's
     labels and AP over the whole window, not at sweep time: a client that
     looks fixed still roams. A client's byte, packet and retry counters
     can jump in one 1m sample with no WAN or VAP traffic behind it, so read
     the raw samples before calling a day's traffic use, and judge the day
     without that sample. A new MAC whose second hex digit is 2, 6, A
     or E is a randomized address, a phone or a visitor's; report one only
     on the IoT or guest network, or once it stays for days. Before calling
     one new, read `tfirst_over_time(unpoller_client_uptime_seconds{mac="<mac>"}[120d])`,
     since the 14-day baseline hides an earlier stay, and compare its name
     and AP with MACs that stopped just before it appeared. A MAC that
     `unpoller_device_info` also carries is a UniFi device, which shows as
     a client for a few minutes while it adopts.
   - Services: scrape targets flapping (`up`), scrape duration creeping up,
     process memory that only grows, restarts.
   - Backups: last-success timestamps drifting later even when still inside
     their alert thresholds, and scrub ages past 32 days (every pool scrubs
     on the 1st, so 0-31 days is the schedule). To say when a job ran, convert its
     `*_timestamp_seconds` value to a date; never work it back from an age
     and the time you think the query ran. A timestamp metric with one
     series per label (prefix, app, task) holds one schedule per series:
     read each series' own history before calling a cadence broken. Most
     jobs write their timestamp only when they finish, so one past its slot
     while `node_systemd_unit_state{name="<unit>",state="active"}` reads 1
     is a run still going, not a missed one. trex is usually asleep when
     the sweep runs, so read its timestamps with `last_over_time(x[1d])`,
     as its rules do: an instant read finds nothing 5 minutes after its
     last sample.
4. Before writing, go through your findings and drop any that:
   - matches an entry under Acknowledged issues below. Report it only if it
     meets the entry's `Report` condition, or, for an entry without one,
     recurred or changed after the entry's date, and name the entry.
   - a fleet note in your instructions already explains, such as trex's gaps
     and disk.
   - rests on a value you did not query this run. It goes under Not checked
     instead.
   - is about an alert firing now, which its own triage covers. Name it
     under Checked without spending queries on it.

   Name what you dropped, and why, under Checked. Then recheck what
   earlier sweeps got wrong: a hwmon chip's name comes from
   `node_hwmon_chip_names` (pika's acpitz is `thermal_thermal_zone0`); a
   day of AP or client retries uses the delta form above, never
   `increase()`; a client is new only by its own `tfirst_over_time` with a
   `mac` matcher, never a truncated list; trex was awake only while
   `time() - darwin_full_wake_timestamp_seconds{host="trex"}` is under 180,
   and it exports no `node_memory_MemAvailable_bytes`.

Report up to 8 findings, ranked by how much Kyle should care, in the sweep
layout. The report starts with its bold verdict line: no title, and nothing
before it.
