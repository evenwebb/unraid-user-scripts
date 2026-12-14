# Language Guard Radarr

Keep `DRY_RUN="1"` for the first run. Set the Radarr and NZBGet connection
settings in the installed copy. Python 3.9+ and ffprobe must be available
on the Unraid host. Live mode also requires ffmpeg or a configured
`FFMPEG_BIN`. Set the host and container path pairs for the library
and completed staging directory.

Use a dedicated NZBGet category, `radarr-language-staging` by default,
outside both Radarr and Sonarr's normal import categories. Radarr needs
access to the completed staging directory. The default `FILE_POLICY="keep"`
leaves the original in place until Radarr imports a verified replacement.
If you opt into quarantine, point `QUARANTINE_DIR` outside every Plex and
Arr library, on the same filesystem as the movie files.

The guard keeps movies with English audio or audio in Radarr's recorded
original language. Unknown original languages and inconclusive audio tags
require review. Language verification uses track tags, which can be wrong.
The guard uses Radarr's manual import preview to match a staged file to the
exact movie before requesting import.
Untagged staged candidates count toward the retry limit. Exhausted jobs
are grouped into one notification per run.

Use `SCAN_MODE="recent"` on a schedule and `backfill` for a manual full
scan. Live mode caps download attempts and keeps its state in a separate
appdata directory. Quarantined originals and staged copies remain available
for recovery and manual cleanup. Radarr can independently import a release
via RSS or search after a movie becomes missing.

The repo updater can preserve an older live setting. Confirm that the
installed script still has `DRY_RUN="1"` before its first run after updating.

Before a keep-mode import, the guard decodes the candidate within
`DECODE_TIMEOUT_MINUTES` and makes a checksum-verified recovery copy.
`RECOVERY_DIR` defaults to `STATE_DIR/recovery`; put it outside your media
library with enough free space for originals. Copies are retained for
manual recovery. Active staging downloads with no progress for
`STALL_MINUTES` are paused individually and retried within the attempt
limit. Saved jobs record recent failure details and their review reason.

`TARGET_MOVIE_ID` limits both discovery and saved job processing to one
movie. Use `SCAN_MODE="resume"` to process saved jobs only. A second library
can be mapped with `RADARR_MEDIA_PREFIX_2` and `HOST_MEDIA_PREFIX_2`.

`ALLOW_MULTI_RELEASES="1"` considers eligible MULTi releases, with the
same audio verification. `ALLOW_EXISTING_QUALITY_OVERRIDE="1"` allows a
single target movie to bypass an existing-file quality rejection in keep
mode. `AUTO_EXISTING_QUALITY_OVERRIDE="1"` applies that exception only
if the same original still lacks both English and the original language
Radarr reports. All three options default to off. Other rejections still
apply, and the staged audio and full decode checks still run.
