This is the daily playback review: Jellyfin on tiger and the clients that
play from it, Rokus above all. Find the plays that failed, stalled or
degraded in the last 24 hours, and work out why. Judge whether a count
changed with `baseline`, against the spread of the prior 14 days.

Where the evidence lives:

- `jellyfin_now_playing_state` holds one series per play while it runs,
  labelled `username`, `device`, `method` (`directplay` or `transcode`),
  `title` and `series_title`, sampled every 15 seconds. List `device`
  values with `metric_labels` rather than assuming them.
- `{unit="jellyfin.service"}` is Jellyfin's own log, debug lines for
  transcoding included. The journal renders its strings without quotes:
  `RemoteIP: 10.24.89.98`, not `RemoteIP: "10.24.89.98"`.
- `{job="jellyfin-ffmpeg"}` is ffmpeg's output for each transcode, remux or
  direct stream, one `filename` per ffmpeg run. A seek starts a new run.
  It has no lines before its first day, so `baseline` days that read zero
  before then are not a change.
- unpoller's `unpoller_client_*` series, by `name` and `ip`, are each
  client's Wi-Fi link. `unpoller_client_radio_transmit_rate_bps` is the
  AP's rate to the client.
- `{job="caddy-access", vhost=~"jellyfin.*"}` covers remote clients only.
  Its `uri` carries `TranscodeReasons=` for each transcode it asks for.

Steps:

1. Call `alerts`, and `alert_rules` with the filter `jellyfin`.
2. What played: `jellyfin_now_playing_state` over 24h, by `username`,
   `device`, `method` and `title`. A title played on several devices, or
   started again and again on one, is a lead.
3. Failure lines in the journal, counted by line and run through
   `baseline`:
   - `Playback stopped reported by app` with `Stopped at 0 ms`: the player
     gave up before the first frame. Several stops for one title within
     minutes are the client retrying.
   - `cannot serve` (DynamicHlsController): the player asked for a segment
     after its ffmpeg had ended. They come in bursts right after the client
     killed its own stream to retry (`KillTranscodingJob` just before), so
     they follow a stall rather than cause one. Count bursts per playlist,
     the hash in the `.ts` path, since one burst can straddle midnight.
   - `Response Content-Length mismatch` (Kestrel, an `[ERR]`): Jellyfin
     sent a segment while ffmpeg was still writing it, so the client got it
     cut short. tiger's Jellyfin carries
     `jellyfin-hls-stale-segments.patch` against this, so any one is a
     finding.
   - `A task was canceled. URL GET /videos/`: the client dropped a segment
     download part way.
   - `Transcoding kill timer stopped`: the client fetched nothing for 60s
     without reporting a stop. A paused player stops fetching and stops its
     progress reports, so when `jellyfin_now_playing_state` reads 0
     (paused) across the gap, it is a pause, not a hang. When play resumes,
     Jellyfin starts a new ffmpeg at the start of the next segment the
     player asks for, so that run's `-ss` is a segment boundary, not a
     retry or where the player was.
   - A `Playback stopped reported by app` line can be Jellyfin's own idle
     check, which every 5 minutes stops a session that sent no report for
     over 5
     ([SessionManager.cs](https://github.com/jellyfin/jellyfin/blob/v12.4/Emby.Server.Implementations/Session/SessionManager.cs#L639-L667)).
     It is that check when caddy-access has no
     `POST /Sessions/Playing/Stopped` from the client and
     `Transcoding kill timer stopped` follows 60-120 s later. Its position
     is the client's last report plus the time since, so it can lie past
     anything ffmpeg produced, and Jellyfin saves it as the resume point.
     Where the client was comes from its last
     `POST /Sessions/Playing/Progress`.
   - `FFmpeg exited with code` other than 0. 137 is SIGKILL.
   - `Not throttling transcoder gap -`: a negative gap means the player has
     caught up with ffmpeg and is starved. `Throttling transcoder gap` and
     `Sending pause command` are Jellyfin holding back an ffmpeg that is
     180 seconds ahead, which is normal. Gaps are logged in ticks, 1e7 per
     second, so `1780100000` is 178 s. The gap is ffmpeg's position minus
     the end of the last segment the client fetched, so ffmpeg's position
     minus the gap is how far the client has downloaded. Segments on disk
     past that are not in the client's buffer. One
     `Throttling transcoder gap` value repeated every 5 s for minutes means
     the client stopped fetching when it last changed.
   - Outside the journal, in `{job="caddy-access", vhost=~"jellyfin.*"}`: a
     `/Subtitles/` request with status 499 or 0 after about 30 s. The Roku
     gave up on the track while Jellyfin extracted it, and the play went on
     without subtitles. Name the title and the time between its
     `SubtitleEncoder` command and `extraction completed` lines. tiger's
     Jellyfin pre-extracts every track with the Subtitle Extract plugin,
     whose first full pass ended at 07:44Z on 2026-11-16, so any one after
     that is a finding.
4. For each play that stood out, read its ffmpeg runs: the command line
   (`-codec:v:0 copy` is video passed through, `h264_qsv` or `hevc_qsv` is
   a GPU encode, `libmp3lame` is audio converted), the input's streams,
   any line matching `(?i)error|invalid|conversion failed` (demuxer errors
   such as `invalid as first byte of an EBML number` are lowercase), and its
   `speed=`. A `dup=` count that jumps right after a demuxer error is
   damaged input, not frame-rate conversion. Speed below 1x while unthrottled means tiger could not keep
   up. A `frame=` line just before `Transcoding is paused` is the throttle
   holding ffmpeg, not where the run ended. Its end is the last `frame=`
   line in the log, printed after the `[out#0/...] video:...KiB` totals;
   read it from the log's tail, not from an earlier match. Before calling a
   track short,
   compare that frame count with the input's duration and frame rate. Runs seconds apart are someone scrubbing when their `-ss` moves and
   the client retrying when it repeats. The `logql` tool keeps only a
   line's first and last 200 characters, which cuts the TranscodeManager
   command line inside its `-ss`, so read the values with
   `{unit="jellyfin.service"} |= "TranscodeManager" | regexp "-probesize 1G -ss (?P<ss>[0-9:.]+)" | line_format "{{.ss}}"`;
   an empty line is a run from the start. Compare the input's video bitrate
   with the client's limit: a Roku decodes HEVC up to 40 Mb/s average and
   H.264 up to level 4.2. A transcode with `-noautoscale` and no scale
   filter keeps the source resolution, so a 4K source encoded to H.264 at
   `-level 42` is beyond level 4.2 and no Roku plays it.
5. Name the client: the `RemoteIP:` line Jellyfin logs when the play
   starts, then `unpoller_client_uptime_seconds{ip="<address>"}`. For a
   Roku on Wi-Fi that stalled, compare its
   `unpoller_client_radio_transmit_rate_bps`, `unpoller_client_radio_signal_db`
   and `unpoller_client_satisfaction_ratio` over the play with the other
   clients on its `ap_name`. A rate pinned low for days while a neighbour
   on the same AP runs fast is the AP's rate control stuck on that client.
   A client that vanishes from unpoller mid-play and reassociates a minute
   later rebooted or lost its link; the series cannot say which.
6. Decide where each failure sits: the file (codec, bad data), the client
   (a codec it claims and cannot play, a retry with no fallback), tiger
   (speed below 1x, GPU errors), or the network (a low or falling link
   rate, dropped downloads). Judge a remote client's delivery by the
   content it fetched each minute (distinct segments times segment length)
   against realtime, never by Caddy's `duration`, which ends when the bytes
   reach the socket buffer. You cannot open a media file, so blame the file
   only when a log line shows its damage (a demuxer error, `Invalid data`),
   and never infer its codec from other files: say unverified. Before
   calling a stall or a hang, compare where the play stopped with the
   item's length, from a full play of it or the next item's PlaybackInfo:
   a stop at its end, reported minutes later from the post-play screen, is
   a finished play. So is a stop inside its last chapter, the credits on
   most films, from the `Chapter #0:N: start` lines of its ffmpeg log. Use
   `web_search` on the client's app version
   and the error signature for a known upstream bug. Rule out the known
   failure modes first:
   - A Roku's 0 ms stops on a direct play with no video ffmpeg run are most
     often a DTS-only file it claims and cannot play. The audio-language
     fix logs `COMPAT-PLAN` and `COMPAT-ADDED` per title:
     `{job="systemd-journal",host="tiger"} |= "COMPAT-" |= "<title>"`.
   - An HLS run with `-codec:v:0 copy` and transcoded audio, resumed
     mid-file, whose client stalls a few minutes on and then retries
     (`cannot serve` for the segment it stalled on), is a server bug,
     [jellyfin#17966](https://github.com/jellyfin/jellyfin/issues/17966):
     the files drift from the playlist. tiger's Jellyfin carries the
     upstream fix, which runs such a remux with `-f segment` and
     `-segment_times`. Judge the muxer only from remux runs
     (`FFmpeg.DirectStream-*`, `FFmpeg.Remux-*`): `FFmpeg.Transcode-*`
     runs re-encode and always use `-f hls`. Read the muxer from the run's
     `-f` option or its `Output #0, <muxer>` line, never from the `.m3u8`
     Jellyfin names when it stops a job, which every HLS job has. The fix
     needs keyframe data, which upstream extracts only for files named
     `.mkv`, so any other name runs `-f hls` by design, Matroska in another
     extension included, and a `-f hls` remux of a `.mkv` file means the fix
     is not deployed. A stall under `-f segment` with
     `Content-Length mismatch` lines is a segment served mid-write; one
     without them, on an input above the client's limit, is the client.
     So is a client whose progress reports and segment requests stop in
     the same second with no retry: it hung or quit on its own. A remote
     client's progress reports are its `POST /Sessions/Playing/Progress`
     lines in caddy-access, every 10 s from jellyfin-roku. Jellyfin logs a
     `PingTranscodingJob` DBG line at every progress event
     ([TranscodeManager.cs](https://github.com/jellyfin/jellyfin/blob/v12.4/MediaBrowser.MediaEncoding/Transcoding/TranscodeManager.cs#L708-L716)):
     the client's reports, and between them its own 1 s progress timer,
     which goes on after the client is gone but skips a paused session
     ([SessionInfo.cs](https://github.com/jellyfin/jellyfin/blob/v12.4/MediaBrowser.Controller/Session/SessionInfo.cs#L406-L422)).
     So `isUsedPaused: False` never shows a client alive, and
     `isUsedPaused: True` is the client itself reporting. On the LAN, which
     bypasses Caddy, a throttler gap that still moves also shows it alive.
     Pings naming a job Jellyfin already killed hold nothing and are not a
     finding. A restart
     that resumes past the stall point says nothing about the file there.
   - A Jellyfin restart at a deploy's `switching to system configuration`
     line is not a finding: name it under Checked, with the client if it
     cut a play. It cut one only if that client has a
     `jellyfin_now_playing_state` sample in the minute before Jellyfin
     stopped. A stop reported after the restart with no such sample
     belongs to a new play.
7. Before writing, drop any finding that matches an entry under
   Acknowledged issues below, or that rests on lines you did not read this
   run, and name what you dropped, and why, under Checked.

A quiet day with nothing played is not a finding. Report up to 8 findings,
ranked by how much Kyle should care, in the sweep layout. The report starts
with its bold verdict line: no title, and nothing before it.
