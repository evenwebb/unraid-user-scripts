#!/bin/bash
# language-guard-sonarr.sh
set -eu

###############################################################################
# EDIT FOR YOUR SETUP
###############################################################################
SONARR_URL=""
SONARR_API_KEY=""
NZBGET_URL=""
NZBGET_USERNAME=""
NZBGET_PASSWORD=""
DRY_RUN="1" # 1 = preview only; 0 = allow downloads and imports
ALLOW_MULTI_RELEASES="0" # 0 = skip MULTi titles; 1 = stage eligible MULTi titles for audio verification
ALLOW_EXISTING_QUALITY_OVERRIDE="0" # 1 = allow the existing-file quality rejection for TARGET_EPISODE_ID in keep mode
AUTO_EXISTING_QUALITY_OVERRIDE="0" # 1 = allow that rejection automatically only for verified non-English files in keep mode
TARGET_EPISODE_ID="" # Optional Sonarr episode ID for a single-episode run
# keep: Leave the current file in the library until a verified replacement is imported.
# quarantine: Move it out of the library first; requires a same-filesystem QUARANTINE_DIR.
FILE_POLICY="keep"
SCAN_MODE="recent" # recent = recent imports; backfill = monitored library; resume = saved jobs only
LOOKBACK_DAYS="7" # Days of import history to check in recent mode
MAX_ATTEMPTS="3" # Limit on distinct replacement candidates per file
MAX_DOWNLOADS_PER_RUN="3" # Limit on new staging jobs per run
RETRY_MINUTES="60" # Minimum wait before another replacement search
STATE_DIR="/mnt/user/appdata/sonarr-language-guard"
QUARANTINE_DIR="" # Outside every Plex and Sonarr library, on the same filesystem
SONARR_MEDIA_PREFIX="" # Container path for the library
HOST_MEDIA_PREFIX="" # Corresponding Unraid path
SONARR_MEDIA_PREFIX_2="" # Optional second library path inside Sonarr
HOST_MEDIA_PREFIX_2="" # Corresponding Unraid path
NZBGET_STAGING_PREFIX="" # Completed path reported by NZBGet
HOST_STAGING_PREFIX="" # Same completed path on Unraid
SONARR_STAGING_PREFIX="" # Same completed path inside Sonarr
STAGING_CATEGORY="language-staging"
###############################################################################

export SONARR_URL SONARR_API_KEY NZBGET_URL NZBGET_USERNAME NZBGET_PASSWORD
export DRY_RUN FILE_POLICY SCAN_MODE LOOKBACK_DAYS MAX_ATTEMPTS MAX_DOWNLOADS_PER_RUN
export ALLOW_MULTI_RELEASES
export ALLOW_EXISTING_QUALITY_OVERRIDE AUTO_EXISTING_QUALITY_OVERRIDE
export TARGET_EPISODE_ID
export RETRY_MINUTES STATE_DIR QUARANTINE_DIR SONARR_MEDIA_PREFIX HOST_MEDIA_PREFIX
export SONARR_MEDIA_PREFIX_2 HOST_MEDIA_PREFIX_2
export NZBGET_STAGING_PREFIX HOST_STAGING_PREFIX SONARR_STAGING_PREFIX STAGING_CATEGORY
umask 077
exec python3 -u - <<'PYTHON'
import base64
import fcntl
import json
import os
import re
import subprocess
import time
from datetime import datetime
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

cfg = os.environ
dry = cfg["DRY_RUN"] == "1"
target_episode = cfg["TARGET_EPISODE_ID"]
english = {"en", "eng", "english"}
unknown = {"", "und", "unk", "unknown", "zxx", "mul", "mis"}
state_dir = Path(cfg["STATE_DIR"])
state_file = state_dir / "jobs.json"
jobs = {}
exhausted_jobs = []


def request(url, headers, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req = Request(url, data, {**headers, "Content-Type": "application/json"})
    with urlopen(req, timeout=40) as response:
        body = response.read()
    return json.loads(body) if body else None


def sonarr(endpoint, payload=None):
    return request(cfg["SONARR_URL"].rstrip("/") + "/api/v3/" + endpoint,
                   {"X-Api-Key": cfg["SONARR_API_KEY"]}, payload)


def nzbget(method, *params):
    credentials = cfg["NZBGET_USERNAME"] + ":" + cfg["NZBGET_PASSWORD"]
    auth = base64.b64encode(credentials.encode()).decode()
    result = request(cfg["NZBGET_URL"].rstrip("/") + "/jsonrpc",
                     {"Authorization": "Basic " + auth},
                     {"method": method, "params": params, "id": 1})
    if result.get("error"):
        raise RuntimeError("NZBGet RPC failed: " + method)
    return result["result"]


def save():
    if not dry:
        temporary = state_file.with_suffix(".tmp")
        temporary.write_text(json.dumps(jobs, indent=2))
        temporary.replace(state_file)


def mapped(path, source, destination):
    if not Path(path).is_absolute():
        raise ValueError("Expected an absolute media path")
    relative = Path(path).relative_to(source)
    if ".." in relative.parts:
        raise ValueError("Unexpected parent directory in media path")
    return Path(destination) / relative


def media_mappings():
    pairs = [(cfg["SONARR_MEDIA_PREFIX"], cfg["HOST_MEDIA_PREFIX"]),
             (cfg["SONARR_MEDIA_PREFIX_2"], cfg["HOST_MEDIA_PREFIX_2"])]
    for source, destination in pairs:
        if (source or destination) and not all(Path(path).is_absolute() for path in (source, destination)):
            raise ValueError("Each configured media mapping needs two absolute paths")
    return sorted((pair for pair in pairs if pair[0]),
                  key=lambda pair: len(Path(pair[0]).parts), reverse=True)


def mapped_media(path):
    candidate = Path(path)
    if not candidate.is_absolute() or ".." in candidate.parts:
        return None
    for source, destination in media_mappings():
        if candidate.is_relative_to(source):
            host = mapped(path, source, destination)
            if host.resolve().is_relative_to(Path(destination).resolve()):
                return host
            break
    return None


def audio(path):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
         "stream=index:stream_tags=language", "-of", "json", str(path)],
        check=True, capture_output=True, timeout=60,
    )
    tags = [track.get("tags", {}).get("language", "").lower()
            for track in json.loads(result.stdout)["streams"]]
    if any(tag in english for tag in tags):
        return "english"
    return "non-english" if tags and not any(tag in unknown for tag in tags) else "unknown"


def alert(job, reason, *, notify_user=True):
    print(f"Episode {job['episode']}: {reason}", flush=True)
    notify = Path("/usr/local/emhttp/webGui/scripts/notify")
    if notify_user and not dry and notify.is_file():
        subprocess.run([str(notify), "-e", "Sonarr Language Guard", "-s",
                        "Replacement needs review", "-d",
                        f"Episode {job['episode']}: {reason}", "-i", "warning"],
                       check=False, timeout=15)


def review(job, reason, *, notify_user=True):
    job["status"] = "review"
    save()
    alert(job, reason, notify_user=notify_user)


def quarantine(job):
    if not job.get("quarantine"):
        return
    original, target = Path(job["original"]), Path(job["quarantine"])
    if target.exists() and not original.exists():
        sonarr("command", {"name": "RescanSeries", "seriesId": job["series"]})
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() or not original.is_file() or original.is_symlink():
        raise RuntimeError("Quarantine source or destination changed")
    # rename fails across filesystems instead of copying or deleting the original.
    original.rename(target)
    sonarr("command", {"name": "RescanSeries", "seriesId": job["series"]})


def discover():
    if target_episode:
        yield sonarr(f"episode/{target_episode}")
        return
    if cfg["SCAN_MODE"] == "backfill":
        for series in sonarr("series"):
            if series["monitored"]:
                yield from sonarr(f"episode?seriesId={series['id']}")
        return
    cutoff = time.time() - int(cfg["LOOKBACK_DAYS"]) * 86400
    page = 1
    seen = set()
    while True:
        history = sonarr(f"history?page={page}&pageSize=100&sortKey=date&sortDirection=descending")
        for event in history["records"]:
            if datetime.fromisoformat(event["date"].replace("Z", "+00:00")).timestamp() < cutoff:
                return
            episode_id = event.get("episodeId")
            if event["eventType"] == "downloadFolderImported" and episode_id and episode_id not in seen:
                seen.add(episode_id)
                yield sonarr(f"episode/{episode_id}")
        if page * 100 >= history["totalRecords"]:
            return
        page += 1


def release_key(title):
    return re.sub(r"[^a-z0-9]+", "", title.lower())


def quality_override_enabled(job):
    return (
        cfg["ALLOW_EXISTING_QUALITY_OVERRIDE"] == "1"
        and cfg["FILE_POLICY"] == "keep"
        and str(job["episode"]) == target_episode
    )


def automatic_quality_override_enabled():
    return cfg["AUTO_EXISTING_QUALITY_OVERRIDE"] == "1" and cfg["FILE_POLICY"] == "keep"


def existing_file_has_no_english(job):
    if sonarr(f"episode/{job['episode']}").get("episodeFileId") != job["file"]:
        return False
    current = sonarr(f"episodefile/{job['file']}")
    path = mapped_media(current["path"])
    if path is None or not path.is_file():
        return False
    try:
        return audio(path) == "non-english"
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def existing_quality_override(rejections):
    return (
        len(rejections) == 1
        and isinstance(rejections[0], str)
        and rejections[0].startswith("Existing file on disk is of equal or higher preference:")
    )


def queue(job):
    auto_override = None
    for release in sonarr(f"release?episodeId={job['episode']}"):
        title = release["title"]
        key = release_key(title)
        rejections = release.get("rejections") or []
        if (release.get("protocol") != "usenet"
                or (cfg["ALLOW_MULTI_RELEASES"] == "0" and re.search(r"\bmulti\b", title, re.I))
                or key in job["attempts"]
                or not any(lang["name"].lower() in english for lang in release.get("languages", []))):
            continue
        override = False
        if rejections:
            if not existing_quality_override(rejections):
                continue
            if not quality_override_enabled(job):
                if auto_override is None:
                    auto_override = automatic_quality_override_enabled() and existing_file_has_no_english(job)
                if not auto_override:
                    continue
            override = True
        if override:
            print(f"Episode {job['episode']}: staging candidate with existing-file quality override")
        job["attempts"].append(key)
        job["automatic_quality_override_used"] = override and not quality_override_enabled(job)
        job["retry_after"] = time.time() + int(cfg["RETRY_MINUTES"]) * 60
        job["download_key"] = f"language-guard-{job['episode']}-{len(job['attempts'])}"
        job["status"] = "submitting"
        save()
        try:
            with urlopen(Request(release["downloadUrl"], headers={"User-Agent": "Sonarr"}), timeout=20) as response:
                nzb = response.read(16 * 1024 * 1024 + 1)
            if len(nzb) > 16 * 1024 * 1024 or b"<nzb" not in nzb[:2048]:
                raise ValueError("Invalid NZB payload")
        except (OSError, ValueError):
            job["status"] = "waiting"
            save()
            print(f"Episode {job['episode']}: candidate NZB unavailable")
            return False
        job_id = nzbget("append", title + ".nzb", base64.b64encode(nzb).decode(),
                        cfg["STAGING_CATEGORY"], 0, False, False, job["download_key"],
                        0, "SCORE", [])
        if not isinstance(job_id, int) or job_id <= 0:
            raise RuntimeError("NZBGet did not return a job ID")
        job.update(status="downloading", nzbid=job_id)
        save()
        print(f"Episode {job['episode']}: staged NZBGet job {job_id}")
        return True
    job["search_misses"] = job.get("search_misses", 0) + 1
    job["retry_after"] = time.time() + int(cfg["RETRY_MINUTES"]) * 60
    save()
    return False


def import_verified(job, download):
    from urllib.parse import urlencode

    dest = download["DestDir"]
    host = mapped(dest, cfg["NZBGET_STAGING_PREFIX"], cfg["HOST_STAGING_PREFIX"])
    container = mapped(dest, cfg["NZBGET_STAGING_PREFIX"], cfg["SONARR_STAGING_PREFIX"])
    params = urlencode({"folder": str(container), "filterExistingFiles": "false"})
    candidates = sonarr("manualimport?" + params)
    matches = [item for item in candidates
               if (item.get("series") or {}).get("id") == job["series"]
               and [ep["id"] for ep in item.get("episodes", [])] == [job["episode"]]]
    if len(matches) != 1:
        review(job, "Staged files did not map uniquely to the exact episode")
        return
    item = matches[0]
    path = mapped(item["path"], str(container), str(host))
    if not path.resolve().is_relative_to(host.resolve()) or not path.is_file():
        review(job, "Staged media path is unavailable or outside staging")
        return
    language = audio(path)
    if language == "unknown":
        print(f"Episode {job['episode']}: skipping staged candidate with untagged or inconclusive audio")
        job.update(status="waiting", nzbid=None)
        save()
        return
    if language != "english":
        job.update(status="waiting", nzbid=None)
        save()
        return
    rejections = item.get("rejections") or []
    override = (
        (quality_override_enabled(job) or automatic_quality_override_enabled())
        and len(rejections) == 1
        and isinstance(rejections[0], dict)
        and rejections[0].get("reason", "").startswith(
            "Not an upgrade for existing episode file(s). Existing quality:"
        )
    )
    if rejections and not override:
        review(job, "Sonarr rejected the verified import")
        return
    current_file_id = sonarr(f"episode/{job['episode']}").get("episodeFileId")
    if current_file_id not in (0, None, job["file"]) or (override and current_file_id != job["file"]):
        review(job, "Sonarr already has a different file for this episode")
        return
    requires_audio_recheck = job.get("automatic_quality_override_used") or (
        override and not quality_override_enabled(job)
    )
    if requires_audio_recheck and not (
        automatic_quality_override_enabled() and existing_file_has_no_english(job)
    ):
        review(job, "Automatic quality override requires the same confirmed non-English library file")
        return
    if override:
        print(f"Episode {job['episode']}: importing verified English audio with existing-file quality override")
    file = {key: item[key] for key in ("path", "quality", "releaseGroup") if key in item}
    file.update(seriesId=job["series"], episodeIds=[job["episode"]],
                languages=[{"id": 1, "name": "English"}])
    job["status"] = "import_submitting"
    save()
    command = sonarr("command", {"name": "ManualImport", "files": [file], "importMode": "copy"})
    job.update(status="importing", command=command["id"])
    save()
    print(f"Episode {job['episode']}: submitted Sonarr import command {command['id']}")


def advance(job, downloads, budget):
    status = job["status"]
    if status == "quarantine_pending":
        quarantine(job)
        job["status"] = "waiting"
        save()
        status = "waiting"
    if status in ("review", "done"):
        return 0
    if status == "submitting":
        matches = [entry for entry in downloads if entry.get("DupeKey") == job.get("download_key")]
        if len(matches) != 1:
            review(job, "Could not reconcile the prior NZBGet submission")
            return 0
        job.update(status="downloading", nzbid=matches[0]["NZBID"])
        save()
        status = "downloading"
    if status == "downloading":
        entry = next((entry for entry in downloads if entry["NZBID"] == job["nzbid"]), None)
        if entry is None:
            review(job, "Staged NZBGet job is missing")
        elif entry["Status"].startswith("SUCCESS/"):
            print(f"Episode {job['episode']}: NZBGet job {job['nzbid']} completed; checking staged audio")
            import_verified(job, entry)
        elif entry["Status"].startswith(("FAILURE/", "DELETED/")):
            print(f"Episode {job['episode']}: NZBGet job {job['nzbid']} ended with {entry['Status']}; will consider another release")
            job.update(status="waiting", nzbid=None)
            save()
        else:
            print(f"Episode {job['episode']}: NZBGet job {job['nzbid']} is {entry['Status']}")
        return 0
    if status == "import_submitting":
        review(job, "Check Sonarr before retrying the prior import submission")
        return 0
    if status == "importing":
        command = sonarr(f"command/{job['command']}")
        if command["status"] in ("failed", "aborted"):
            review(job, "Sonarr import did not complete")
        elif command["status"] == "completed":
            file_id = sonarr(f"episode/{job['episode']}").get("episodeFileId")
            if not file_id or file_id == job["file"]:
                review(job, "Sonarr did not register the replacement")
            else:
                file = sonarr(f"episodefile/{file_id}")
                path = mapped_media(file["path"])
                if path is None:
                    review(job, "Imported library file has no safe media mapping")
                    return 0
                if audio(path) != "english":
                    review(job, "Could not verify the imported library file")
                else:
                    job["status"] = "done"
                    save()
                    print(f"Episode {job['episode']}: English replacement imported")
        return 0
    if time.time() < job.get("retry_after", 0):
        return 0
    if max(len(job["attempts"]) - 1, job.get("search_misses", 0)) >= int(cfg["MAX_ATTEMPTS"]):
        review(job, "Retry limit reached; no verified replacement", notify_user=False)
        exhausted_jobs.append(job["episode"])
    elif budget > 0:
        return int(queue(job))
    return 0


def run():
    if cfg["ALLOW_MULTI_RELEASES"] not in ("0", "1"):
        raise ValueError("ALLOW_MULTI_RELEASES must be 0 or 1")
    if target_episode and (not target_episode.isascii() or not target_episode.isdecimal() or int(target_episode) < 1):
        raise ValueError("TARGET_EPISODE_ID must be a positive Sonarr episode ID")
    if cfg["ALLOW_EXISTING_QUALITY_OVERRIDE"] not in ("0", "1"):
        raise ValueError("ALLOW_EXISTING_QUALITY_OVERRIDE must be 0 or 1")
    if cfg["AUTO_EXISTING_QUALITY_OVERRIDE"] not in ("0", "1"):
        raise ValueError("AUTO_EXISTING_QUALITY_OVERRIDE must be 0 or 1")
    if cfg["AUTO_EXISTING_QUALITY_OVERRIDE"] == "1" and cfg["FILE_POLICY"] != "keep":
        raise ValueError("Automatic quality override requires FILE_POLICY=keep")
    if cfg["ALLOW_EXISTING_QUALITY_OVERRIDE"] == "1" and (not target_episode or cfg["FILE_POLICY"] != "keep"):
        raise ValueError("The existing-file quality override requires TARGET_EPISODE_ID and FILE_POLICY=keep")
    required = ["SONARR_URL", "SONARR_API_KEY", "SONARR_MEDIA_PREFIX", "HOST_MEDIA_PREFIX"]
    if not dry:
        required += ["NZBGET_URL", "NZBGET_USERNAME", "NZBGET_PASSWORD", "NZBGET_STAGING_PREFIX",
                     "HOST_STAGING_PREFIX", "SONARR_STAGING_PREFIX"]
    if cfg["FILE_POLICY"] == "quarantine":
        required.append("QUARANTINE_DIR")
    if missing := [name for name in required if not cfg.get(name)]:
        raise ValueError("Configure: " + ", ".join(missing))
    if cfg["DRY_RUN"] not in ("0", "1") or cfg["FILE_POLICY"] not in ("quarantine", "keep") or cfg["SCAN_MODE"] not in ("recent", "backfill", "resume"):
        raise ValueError("Invalid DRY_RUN, FILE_POLICY or SCAN_MODE")
    mappings = media_mappings()
    if cfg["FILE_POLICY"] == "quarantine" and any(
        Path(cfg["QUARANTINE_DIR"]).resolve().is_relative_to(Path(destination).resolve())
        for _, destination in mappings
    ):
        raise ValueError("Quarantine must be outside the mapped library")
    if not dry:
        state_dir.mkdir(parents=True, exist_ok=True)
    with open("/tmp/sonarr-language-guard-workflow.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if state_file.exists():
            jobs.update(json.loads(state_file.read_text()))
        selected = [job for job in jobs.values()
                    if not target_episode or job["episode"] == int(target_episode)]
        pending = [job for job in selected if job["status"] not in ("review", "done")]
        print(f"{'DRY RUN' if dry else 'LIVE'}: {len(pending)} pending job(s) in {state_file}")
        if cfg["SCAN_MODE"] == "resume" and not pending:
            print("No matching pending jobs to resume. Check STATE_DIR and TARGET_EPISODE_ID.")
            return
        downloads = []
        if not dry:
            downloads = nzbget("listgroups") + nzbget("history")
        unknown_language_count = 0
        for ep in (() if cfg["SCAN_MODE"] == "resume" else discover()):
            file_id = ep.get("episodeFileId")
            if not ep["monitored"] or not file_id or str(file_id) in jobs:
                continue
            file = sonarr(f"episodefile/{file_id}")
            path = mapped_media(file["path"])
            if path is None:
                print(f"Episode {ep['id']}: skipping unmapped library path {file['path']}")
                continue
            try:
                language = audio(path)
            except (OSError, subprocess.SubprocessError):
                alert({"episode": ep["id"]}, "Could not probe library audio")
                continue
            if language == "unknown":
                unknown_language_count += 1
                continue
            if language != "non-english":
                continue
            siblings = sonarr(f"episode?seriesId={ep['seriesId']}")
            if sum(other.get("episodeFileId") == file_id for other in siblings) != 1:
                alert({"episode": ep["id"]}, "Shared episode file needs manual review")
                continue
            print(f"{'DRY RUN: would ' if dry else ''}{cfg['FILE_POLICY']} non-English file {file_id} and search for episode {ep['id']}")
            if dry:
                continue
            target = None
            if cfg["FILE_POLICY"] == "quarantine":
                target = str(Path(cfg["QUARANTINE_DIR"]) / str(file_id) / path.name)
            original_title = file.get("sceneName") or path.stem
            jobs[str(file_id)] = {"episode": ep["id"], "series": ep["seriesId"], "file": file_id,
                                  "original": str(path), "quarantine": target,
                                  "status": "quarantine_pending", "attempts": [release_key(original_title)]}
            save()
        if unknown_language_count:
            print(f"Skipped {unknown_language_count} episode files with unknown audio language")
        if dry:
            print("DRY RUN: no media changes or download submissions")
            return
        budget = int(cfg["MAX_DOWNLOADS_PER_RUN"])
        for job in jobs.values():
            if target_episode and job["episode"] != int(target_episode):
                continue
            try:
                budget -= advance(job, downloads, budget)
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                detail = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
                print(f"Episode {job['episode']}: step failed ({detail}); state kept for next run")

        if exhausted_jobs:
            ids = ", ".join(str(item) for item in exhausted_jobs[:20])
            if len(exhausted_jobs) > 20:
                ids += f", and {len(exhausted_jobs) - 20} more"
            message = f"No verified replacement for {len(exhausted_jobs)} episode(s). IDs: {ids}"
            print(message, flush=True)
            notify = Path("/usr/local/emhttp/webGui/scripts/notify")
            if notify.is_file():
                subprocess.run([str(notify), "-e", "Sonarr Language Guard", "-s",
                                "Replacement retries exhausted", "-d", message, "-i", "warning"],
                               check=False, timeout=15)


try:
    run()
except ValueError as error:
    raise SystemExit(str(error)) from None
except (OSError, RuntimeError, subprocess.SubprocessError) as error:
    detail = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
    raise SystemExit(f"Language guard stopped ({detail})") from None
PYTHON
