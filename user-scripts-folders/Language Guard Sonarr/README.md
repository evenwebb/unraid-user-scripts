# Language Guard Sonarr

Install the matching User Scripts folder and start with `DRY_RUN="1"`. It
probes recent monitored imports without changing the library or queuing jobs.
Set `SCAN_MODE="backfill"` for a manual library scan, then return it to
`recent` for scheduled runs. Requires Python 3.9+ and ffprobe on the Unraid
host. Live mode also needs ffmpeg on the host or a configured `FFMPEG_BIN`.
Credentials belong in the installed script's local configuration.

Set the library and completed-download path mappings for both containers.
Use `SONARR_MEDIA_PREFIX_2` and `HOST_MEDIA_PREFIX_2` for a second library.
Set both to the same path if Sonarr sees the library at its Unraid host path.
Files outside the configured mappings are logged and skipped.
Set `ALLOW_MULTI_RELEASES="1"` to consider eligible releases marked MULTi.
It defaults to `0`. The guard still checks for an English audio track in
the staged file before requesting an import, and honors Sonarr's rejections.
Set `TARGET_EPISODE_ID` in a manual test copy to check one Sonarr episode.
Both discovery and pending job processing are restricted to that episode.
Leave this setting blank in the scheduled copy.
For a targeted live run, `ALLOW_EXISTING_QUALITY_OVERRIDE="1"` in
`FILE_POLICY="keep"` mode allows staging when the only rejection is that
the existing file has equal or higher quality preference. It defaults to
`0`. If the manual import preview reports only that the staged file is
not a quality upgrade, the same setting permits import after the staged
English audio check and only while the original file is still registered.
All other rejections still apply.

For scheduled runs, `AUTO_EXISTING_QUALITY_OVERRIDE="1"` applies the
same quality exception in keep mode without a target episode. The guard
checks that the registered original file has no English track and has
conclusive language tags before staging and again before importing.
The staged replacement still needs a verified English track. Automatic
override defaults to `0`, and dry run defaults to `1`.
Create a dedicated NZBGet category and ensure it is outside all Sonarr
download-client categories and category filters. Both Sonarr and the Unraid
host must see the completed staging files. The default `FILE_POLICY="keep"`
leaves the original in place until Sonarr imports a verified replacement.
If you opt into quarantine, set a quarantine directory outside all Plex
and Sonarr libraries on the same filesystem as the original file.

After reviewing the dry run, set `DRY_RUN="0"` and schedule the script. If
updating through the repo's config-merging updater, check the installed
`DRY_RUN` value since the updater can preserve a previous live setting.
Each run checks prior NZBGet jobs and advances pending imports. The script
keeps state under appdata, tries at most three distinct alternatives by
default, and limits download submissions per run. Shared episode files
need manual review. Untagged staged candidates are
skipped and count toward the retry limit. Exhausted jobs are grouped into
one notification per run. An English audio tag is metadata,
so verification depends on the track being correctly tagged.

In keep mode, a staged candidate must finish a full audio and video decode
within `DECODE_TIMEOUT_MINUTES` before import. The guard creates a checksum
verified copy of the original under `RECOVERY_DIR` (default: `STATE_DIR/recovery`)
before submitting the import. Pick a location outside Plex and Sonarr with
enough free space. Copies stay available for manual recovery and cleanup.
If an import fails, look for `recovery_path` in `jobs.json`. Restore only
after checking Sonarr's current file and confirming no import is active.

An actively downloading staging job that makes no progress for
`STALL_MINUTES` is paused on its own and counted as a failed attempt.
The guard excludes queued and intentionally paused jobs from the stall timer.
Set `STALL_MINUTES="0"` to disable this check. Each job retains its recent
failure codes and details in `failures` and its parked reason in
`review_reason`. Earlier parked jobs may lack a reason.

Quarantined originals and completed staged files are retained for recovery
and manual cleanup. Quarantined files are under a subdirectory named for the
original Sonarr file ID. If an episode becomes missing after quarantine,
Sonarr's independent RSS or search activity can still import a release.
The guard checks for a different library file before submitting its own import.
