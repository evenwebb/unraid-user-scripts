#!/bin/bash
# language-guard-radarr.sh
set -eu

###############################################################################
# EDIT FOR YOUR SETUP
###############################################################################
RADARR_URL=""
RADARR_API_KEY=""
NZBGET_URL=""
NZBGET_USERNAME=""
NZBGET_PASSWORD=""
DRY_RUN="1" # 1 = preview only; 0 = allow downloads and imports
# keep: Leave the current file in the library until a verified replacement is imported.
# quarantine: Move it out of the library first; requires a same-filesystem QUARANTINE_DIR.
FILE_POLICY="keep"
SCAN_MODE="recent" # recent = recent imports only; backfill = scan monitored library files
LOOKBACK_DAYS="7" # Days of import history to check in recent mode
MAX_ATTEMPTS="3" # Limit on distinct replacement candidates per file
MAX_DOWNLOADS_PER_RUN="3" # Limit on new staging jobs per run
RETRY_MINUTES="60" # Minimum wait before another replacement search
STATE_DIR="/mnt/user/appdata/radarr-language-guard"
QUARANTINE_DIR="" # Outside every Plex and Radarr library, on the same filesystem
RADARR_MEDIA_PREFIX="" # Container path for the library
HOST_MEDIA_PREFIX="" # Corresponding Unraid path
NZBGET_STAGING_PREFIX="" # Completed path reported by NZBGet
HOST_STAGING_PREFIX="" # Same completed path on Unraid
RADARR_STAGING_PREFIX="" # Same completed path inside Radarr
STAGING_CATEGORY="radarr-language-staging"
###############################################################################

export RADARR_URL RADARR_API_KEY NZBGET_URL NZBGET_USERNAME NZBGET_PASSWORD
export DRY_RUN FILE_POLICY SCAN_MODE LOOKBACK_DAYS MAX_ATTEMPTS MAX_DOWNLOADS_PER_RUN
export RETRY_MINUTES STATE_DIR QUARANTINE_DIR RADARR_MEDIA_PREFIX HOST_MEDIA_PREFIX
export NZBGET_STAGING_PREFIX HOST_STAGING_PREFIX RADARR_STAGING_PREFIX STAGING_CATEGORY
umask 077
exec python3 - <<'PYTHON'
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
language_aliases = {
    "english": "en eng", "french": "fr fra fre", "german": "de deu ger",
    "spanish": "es spa", "italian": "it ita", "portuguese": "pt por",
    "japanese": "ja jpn", "korean": "ko kor", "chinese": "zh zho chi cmn yue",
    "mandarin": "zh zho chi cmn", "cantonese": "yue",
    "hindi": "hi hin", "russian": "ru rus", "arabic": "ar ara",
    "dutch": "nl nld dut", "polish": "pl pol", "swedish": "sv swe",
    "danish": "da dan", "norwegian": "no nor nob nno", "finnish": "fi fin",
    "icelandic": "is isl ice", "turkish": "tr tur", "thai": "th tha",
    "czech": "cs ces cze", "hungarian": "hu hun", "greek": "el ell gre",
    "ukrainian": "uk ukr", "romanian": "ro ron rum", "persian": "fa fas per",
    "hebrew": "he heb", "tamil": "ta tam", "telugu": "te tel",
    "malayalam": "ml mal", "bengali": "bn ben", "indonesian": "id ind",
    "vietnamese": "vi vie", "filipino": "fil tl tgl",
}


def language_tags(name):
    name = name.strip().lower()
    return {name, *language_aliases.get(name, "").split()}


def current_file(movie):
    return (movie.get("movieFile") or {}).get("id") or movie.get("movieFileId") or 0
unknown = {"", "und", "unk", "unknown", "zxx", "mul", "mis"}
state_dir = Path(cfg["STATE_DIR"])
state_file = state_dir / "radarr-jobs.json"
jobs = {}
exhausted_jobs = []


def request(url, headers, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req = Request(url, data, {**headers, "Content-Type": "application/json"})
    with urlopen(req, timeout=40) as response:
        body = response.read()
    return json.loads(body) if body else None


def radarr(endpoint, payload=None):
    return request(cfg["RADARR_URL"].rstrip("/") + "/api/v3/" + endpoint,
                   {"X-Api-Key": cfg["RADARR_API_KEY"]}, payload)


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


def audio(path, accepted):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
         "stream=index:stream_tags=language", "-of", "json", str(path)],
        check=True, capture_output=True, timeout=60,
    )
    tags = [track.get("tags", {}).get("language", "").lower()
            for track in json.loads(result.stdout)["streams"]]
    matched = [language for language in accepted
               if language_tags(language["name"]).intersection(tags)]
    if matched:
        return "acceptable", matched
    unsupported_original = any(language["name"].lower() not in language_aliases for language in accepted)
    if unsupported_original:
        return "unknown", []
    return ("mismatch" if tags and not any(tag in unknown for tag in tags) else "unknown"), []


def alert(job, reason, *, notify_user=True):
    print(f"Movie {job['movie']}: {reason}", flush=True)
    notify = Path("/usr/local/emhttp/webGui/scripts/notify")
    if notify_user and not dry and notify.is_file():
        subprocess.run([str(notify), "-e", "Radarr Language Guard", "-s",
                        "Replacement needs review", "-d",
                        f"Movie {job['movie']}: {reason}", "-i", "warning"],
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
        radarr("command", {"name": "RescanMovie", "movieId": job["movie"]})
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() or not original.is_file() or original.is_symlink():
        raise RuntimeError("Quarantine source or destination changed")
    # rename fails across filesystems instead of copying or deleting the original.
    original.rename(target)
    radarr("command", {"name": "RescanMovie", "movieId": job["movie"]})


def discover():
    if cfg["SCAN_MODE"] == "backfill":
        yield from radarr("movie")
        return
    cutoff = time.time() - int(cfg["LOOKBACK_DAYS"]) * 86400
    page = 1
    seen = set()
    while True:
        history = radarr(f"history?page={page}&pageSize=100&sortKey=date&sortDirection=descending")
        for event in history["records"]:
            if datetime.fromisoformat(event["date"].replace("Z", "+00:00")).timestamp() < cutoff:
                return
            movie_id = event.get("movieId")
            if event["eventType"] == "downloadFolderImported" and movie_id and movie_id not in seen:
                seen.add(movie_id)
                yield radarr(f"movie/{movie_id}")
        if page * 100 >= history["totalRecords"]:
            return
        page += 1

def release_key(title):
    return re.sub(r"[^a-z0-9]+", "", title.lower())


def queue(job):
    accepted_names = {lang["name"].lower() for lang in job["languages"]}
    for release in radarr(f"release?movieId={job['movie']}"):
        title = release["title"]
        key = release_key(title)
        if (release.get("protocol") != "usenet" or release.get("rejections")
                or re.search(r"\bmulti\b", title, re.I) or key in job["attempts"]
                or not accepted_names.intersection(lang["name"].lower() for lang in release.get("languages", []))):
            continue
        job["attempts"].append(key)
        job["retry_after"] = time.time() + int(cfg["RETRY_MINUTES"]) * 60
        job["download_key"] = f"radarr-language-guard-{job['movie']}-{len(job['attempts'])}"
        job["status"] = "submitting"
        save()
        try:
            with urlopen(Request(release["downloadUrl"], headers={"User-Agent": "Radarr"}), timeout=20) as response:
                nzb = response.read(16 * 1024 * 1024 + 1)
            if len(nzb) > 16 * 1024 * 1024 or b"<nzb" not in nzb[:2048]:
                raise ValueError("Invalid NZB payload")
        except (OSError, ValueError):
            job["status"] = "waiting"
            save()
            print(f"Movie {job['movie']}: candidate NZB unavailable")
            return False
        job_id = nzbget("append", title + ".nzb", base64.b64encode(nzb).decode(),
                        cfg["STAGING_CATEGORY"], 0, False, False, job["download_key"],
                        0, "SCORE", [])
        if not isinstance(job_id, int) or job_id <= 0:
            raise RuntimeError("NZBGet did not return a job ID")
        job.update(status="downloading", nzbid=job_id)
        save()
        print(f"Movie {job['movie']}: staged NZBGet job {job_id}")
        return True
    job["search_misses"] = job.get("search_misses", 0) + 1
    job["retry_after"] = time.time() + int(cfg["RETRY_MINUTES"]) * 60
    save()
    return False


def import_verified(job, download):
    from urllib.parse import urlencode

    dest = download["DestDir"]
    host = mapped(dest, cfg["NZBGET_STAGING_PREFIX"], cfg["HOST_STAGING_PREFIX"])
    container = mapped(dest, cfg["NZBGET_STAGING_PREFIX"], cfg["RADARR_STAGING_PREFIX"])
    params = urlencode({"folder": str(container), "filterExistingFiles": "false"})
    candidates = radarr("manualimport?" + params)
    matches = [item for item in candidates
               if (item.get("movie") or {}).get("id") == job["movie"]]
    if len(matches) != 1:
        review(job, "Staged files did not map uniquely to the exact movie")
        return
    item = matches[0]
    path = mapped(item["path"], str(container), str(host))
    if not path.resolve().is_relative_to(host.resolve()) or not path.is_file():
        review(job, "Staged media path is unavailable or outside staging")
        return
    language, verified = audio(path, job["languages"])
    if language == "unknown":
        print(f"Movie {job['movie']}: skipping staged candidate with untagged or inconclusive audio")
        job.update(status="waiting", nzbid=None)
        save()
        return
    if language != "acceptable":
        job.update(status="waiting", nzbid=None)
        save()
        return
    if item.get("rejections"):
        review(job, "Radarr rejected the verified import")
        return
    if current_file(radarr(f"movie/{job['movie']}")) not in (0, None, job["file"]):
        review(job, "Radarr already has a different file for this movie")
        return
    file = {key: item[key] for key in ("path", "quality", "releaseGroup") if key in item}
    file.update(movieId=job["movie"], languages=verified)
    job["status"] = "import_submitting"
    save()
    command = radarr("command", {"name": "ManualImport", "files": [file], "importMode": "copy"})
    job.update(status="importing", command=command["id"])
    save()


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
            import_verified(job, entry)
        elif entry["Status"].startswith(("FAILURE/", "DELETED/")):
            job.update(status="waiting", nzbid=None)
            save()
        return 0
    if status == "import_submitting":
        review(job, "Check Radarr before retrying the prior import submission")
        return 0
    if status == "importing":
        command = radarr(f"command/{job['command']}")
        if command["status"] in ("failed", "aborted"):
            review(job, "Radarr import did not complete")
        elif command["status"] == "completed":
            file_id = current_file(radarr(f"movie/{job['movie']}"))
            if not file_id or file_id == job["file"]:
                review(job, "Radarr did not register the replacement")
            else:
                file = radarr(f"moviefile/{file_id}")
                path = mapped(file["path"], cfg["RADARR_MEDIA_PREFIX"], cfg["HOST_MEDIA_PREFIX"])
                if audio(path, job["languages"])[0] != "acceptable":
                    review(job, "Could not verify the imported library file")
                else:
                    job["status"] = "done"
                    save()
                    print(f"Movie {job['movie']}: Verified replacement imported")
        return 0
    if time.time() < job.get("retry_after", 0):
        return 0
    if max(len(job["attempts"]) - 1, job.get("search_misses", 0)) >= int(cfg["MAX_ATTEMPTS"]):
        review(job, "Retry limit reached; no verified replacement", notify_user=False)
        exhausted_jobs.append(job["movie"])
    elif budget > 0:
        return int(queue(job))
    return 0


def run():
    required = ["RADARR_URL", "RADARR_API_KEY", "RADARR_MEDIA_PREFIX", "HOST_MEDIA_PREFIX"]
    if not dry:
        required += ["NZBGET_URL", "NZBGET_USERNAME", "NZBGET_PASSWORD", "NZBGET_STAGING_PREFIX",
                     "HOST_STAGING_PREFIX", "RADARR_STAGING_PREFIX"]
    if cfg["FILE_POLICY"] == "quarantine":
        required.append("QUARANTINE_DIR")
    if missing := [name for name in required if not cfg.get(name)]:
        raise ValueError("Configure: " + ", ".join(missing))
    if cfg["DRY_RUN"] not in ("0", "1") or cfg["FILE_POLICY"] not in ("quarantine", "keep") or cfg["SCAN_MODE"] not in ("recent", "backfill"):
        raise ValueError("Invalid DRY_RUN, FILE_POLICY or SCAN_MODE")
    if cfg["FILE_POLICY"] == "quarantine" and Path(cfg["QUARANTINE_DIR"]).resolve().is_relative_to(Path(cfg["HOST_MEDIA_PREFIX"]).resolve()):
        raise ValueError("Quarantine must be outside the mapped library")
    if not dry:
        state_dir.mkdir(parents=True, exist_ok=True)
    with open("/tmp/radarr-radarr-language-guard-workflow.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if state_file.exists():
            jobs.update(json.loads(state_file.read_text()))
        downloads = []
        if not dry:
            downloads = nzbget("listgroups") + nzbget("history")
        unknown_language_count = 0
        for movie in discover():
            movie_id = movie["id"]
            file_id = current_file(movie)
            if not movie["monitored"] or not file_id or str(file_id) in jobs:
                continue
            accepted = [{"id": 1, "name": "English"}]
            original = movie.get("originalLanguage") or {}
            original_name = original.get("name", "").lower()
            if original_name and original_name not in unknown and original.get("id", 0) > 1:
                accepted.append({"id": original["id"], "name": original["name"]})
            file = radarr(f"moviefile/{file_id}")
            path = mapped(file["path"], cfg["RADARR_MEDIA_PREFIX"], cfg["HOST_MEDIA_PREFIX"])
            if not path.resolve().is_relative_to(Path(cfg["HOST_MEDIA_PREFIX"]).resolve()):
                alert({"movie": movie_id}, "Library file resolves outside the mapped library")
                continue
            try:
                language, _ = audio(path, accepted)
            except (OSError, subprocess.SubprocessError):
                alert({"movie": movie_id}, "Could not probe library audio")
                continue
            if language == "acceptable":
                continue
            if language == "unknown" or not original_name or original_name in unknown:
                unknown_language_count += 1
                continue
            print(f"{'DRY RUN: would ' if dry else ''}{cfg['FILE_POLICY']} wrong-language file {file_id} and search for movie {movie_id}")
            if dry:
                continue
            target = None
            if cfg["FILE_POLICY"] == "quarantine":
                target = str(Path(cfg["QUARANTINE_DIR"]) / str(file_id) / path.name)
            original_title = file.get("sceneName") or path.stem
            jobs[str(file_id)] = {"movie": movie_id, "file": file_id, "languages": accepted,
                                  "original": str(path), "quarantine": target,
                                  "status": "quarantine_pending", "attempts": [release_key(original_title)]}
            save()

        if unknown_language_count:
            print(f"Skipped {unknown_language_count} movies with inconclusive audio or original language")
        if dry:
            print("DRY RUN: no media changes or download submissions")
            return
        budget = int(cfg["MAX_DOWNLOADS_PER_RUN"])
        for job in jobs.values():
            try:
                budget -= advance(job, downloads, budget)
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                detail = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
                print(f"Movie {job['movie']}: step failed ({detail}); state kept for next run")

        if exhausted_jobs:
            ids = ", ".join(str(item) for item in exhausted_jobs[:20])
            if len(exhausted_jobs) > 20:
                ids += f", and {len(exhausted_jobs) - 20} more"
            message = f"No verified replacement for {len(exhausted_jobs)} movie(s). IDs: {ids}"
            print(message, flush=True)
            notify = Path("/usr/local/emhttp/webGui/scripts/notify")
            if notify.is_file():
                subprocess.run([str(notify), "-e", "Radarr Language Guard", "-s",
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
