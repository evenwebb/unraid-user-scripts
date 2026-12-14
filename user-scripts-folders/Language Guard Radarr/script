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
ALLOW_MULTI_RELEASES="0" # 1 = consider eligible MULTi releases
ALLOW_EXISTING_QUALITY_OVERRIDE="0" # 1 = allow existing-file quality override for TARGET_MOVIE_ID in keep mode
AUTO_EXISTING_QUALITY_OVERRIDE="0" # 1 = override existing-file quality only for confirmed wrong-language originals
TARGET_MOVIE_ID="" # Optional Radarr movie ID for a single-movie run
# keep: Leave the current file in the library until a verified replacement is imported.
# quarantine: Move it out of the library first; requires a same-filesystem QUARANTINE_DIR.
FILE_POLICY="keep"
SCAN_MODE="recent" # recent = recent imports; backfill = monitored library; resume = saved jobs only
LOOKBACK_DAYS="7" # Days of import history to check in recent mode
MAX_ATTEMPTS="3" # Limit on distinct replacement candidates per file
MAX_DOWNLOADS_PER_RUN="3" # Limit on new staging jobs per run
RETRY_MINUTES="60" # Minimum wait before another replacement search
STALL_MINUTES="60" # Pause and retry after this long without download progress; 0 disables
FFMPEG_BIN="ffmpeg" # Host command used to decode staged audio and video before import
DECODE_TIMEOUT_MINUTES="30" # Maximum time for a full staged decode
TMDB_LANGUAGE_CACHE_DAYS="30" # Refresh successful metadata after this long
ORIGINAL_LANGUAGE_OVERRIDES="" # Optional TMDb ID=audio code(s), e.g. 1579=may;615=lat,arc,he
STATE_DIR="/mnt/user/appdata/radarr-language-guard"
RECOVERY_DIR="" # Blank = STATE_DIR/recovery; keep outside library paths
QUARANTINE_DIR="" # Outside every Plex and Radarr library, on the same filesystem
RADARR_MEDIA_PREFIX="" # Container path for the library
HOST_MEDIA_PREFIX="" # Corresponding Unraid path
RADARR_MEDIA_PREFIX_2="" # Optional second library path inside Radarr
HOST_MEDIA_PREFIX_2="" # Corresponding Unraid path
NZBGET_STAGING_PREFIX="" # Completed path reported by NZBGet
HOST_STAGING_PREFIX="" # Same completed path on Unraid
RADARR_STAGING_PREFIX="" # Same completed path inside Radarr
STAGING_CATEGORY="radarr-language-staging"
###############################################################################

export RADARR_URL RADARR_API_KEY NZBGET_URL NZBGET_USERNAME NZBGET_PASSWORD
export DRY_RUN FILE_POLICY SCAN_MODE LOOKBACK_DAYS MAX_ATTEMPTS MAX_DOWNLOADS_PER_RUN
export RETRY_MINUTES STATE_DIR QUARANTINE_DIR RADARR_MEDIA_PREFIX HOST_MEDIA_PREFIX
export NZBGET_STAGING_PREFIX HOST_STAGING_PREFIX RADARR_STAGING_PREFIX STAGING_CATEGORY
export STALL_MINUTES FFMPEG_BIN DECODE_TIMEOUT_MINUTES RECOVERY_DIR
export ALLOW_MULTI_RELEASES ALLOW_EXISTING_QUALITY_OVERRIDE AUTO_EXISTING_QUALITY_OVERRIDE TARGET_MOVIE_ID
export RADARR_MEDIA_PREFIX_2 HOST_MEDIA_PREFIX_2
export TMDB_LANGUAGE_CACHE_DAYS ORIGINAL_LANGUAGE_OVERRIDES
umask 077
exec python3 - <<'PYTHON'
import base64
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import time
import tempfile
import unicodedata
from collections import Counter
from datetime import datetime
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

cfg = os.environ
dry = cfg["DRY_RUN"] == "1"
target_movie = cfg["TARGET_MOVIE_ID"]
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
    "yoruba": "yo yor", "latin": "la lat", "aramaic": "arc",
    "mayan": "myn may yua", "catalan": "ca cat", "lithuanian": "lt lit",
    "irish": "ga gle", "scottish gaelic": "gd gla", "welsh": "cy cym wel",
}


def language_tags(name):
    name = name.strip().lower()
    return {name, *language_aliases.get(name, "").split()}


def current_file(movie):
    return (movie.get("movieFile") or {}).get("id") or movie.get("movieFileId") or 0
unknown = {"", "und", "unk", "unknown", "zxx", "mul", "mis"}
state_dir = Path(cfg["STATE_DIR"])
state_file = state_dir / "radarr-jobs.json"
recovery_dir = Path(cfg["RECOVERY_DIR"]) if cfg["RECOVERY_DIR"] else state_dir / "recovery"
jobs = {}
exhausted_jobs = []
language_cache_dir = state_dir / "tmdb-original-language"
resolved_languages = {}
language_overrides = {}
radarr_languages = None
english = {"id": 1, "name": "English"}



def request(url, headers, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    req = Request(url, data, {**headers, "Content-Type": "application/json"})
    with urlopen(req, timeout=40) as response:
        body = response.read()
    return json.loads(body) if body else None


def radarr(endpoint, payload=None):
    return request(cfg["RADARR_URL"].rstrip("/") + "/api/v3/" + endpoint,
                   {"X-Api-Key": cfg["RADARR_API_KEY"]}, payload)


def load_language_config():
    if int(cfg["TMDB_LANGUAGE_CACHE_DAYS"]) < 1:
        raise ValueError("TMDB_LANGUAGE_CACHE_DAYS must be positive")
    for entry in cfg["ORIGINAL_LANGUAGE_OVERRIDES"].lower().split(";"):
        if not entry.strip():
            continue
        match = re.fullmatch(r"([1-9][0-9]*)=([a-z]{2,3}(?:,[a-z]{2,3})*)", entry.strip())
        if not match:
            raise ValueError("Use TMDb ID=language code(s) for ORIGINAL_LANGUAGE_OVERRIDES")
        key, codes = match.groups()
        languages = codes.split(",")
        if key in language_overrides or any(code in unknown for code in languages):
            raise ValueError("Duplicate TMDb ID or unknown audio code in ORIGINAL_LANGUAGE_OVERRIDES")
        language_overrides[key] = languages


def lookup_original_language(tmdb_id):
    cache_path = language_cache_dir / (tmdb_id + ".json")
    cached_code = None
    try:
        cached = json.loads(cache_path.read_text())
        code = cached["code"]
        if re.fullmatch(r"[a-z]{2,3}", code) and code not in unknown:
            if 0 <= time.time() - cached["fetched"] < int(cfg["TMDB_LANGUAGE_CACHE_DAYS"]) * 86400:
                return code
            cached_code = code
    except (OSError, ValueError, KeyError, TypeError):
        pass
    try:
        # Servarr exposes TMDb-backed metadata without requiring a separate API key.
        url = f"https://api.radarr.video/v1/movie/{tmdb_id}"
        with urlopen(Request(url, headers={"Accept": "application/json"}), timeout=8) as response:
            metadata = json.load(response)
        code = metadata["OriginalLanguage"].lower()
        if (str(metadata["TmdbId"]) != tmdb_id
                or not re.fullmatch(r"[a-z]{2,3}", code) or code in unknown):
            return None
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return cached_code
    if not dry:
        language_cache_dir.mkdir(exist_ok=True)
        temporary = cache_path.with_suffix(".tmp")
        temporary.write_text(json.dumps({"code": code, "fetched": time.time()}))
        temporary.replace(cache_path)
    return code


def accepted_languages(movie):
    global radarr_languages
    tmdb_id = str(movie.get("tmdbId", ""))
    accepted = [english]
    if not re.fullmatch(r"[1-9][0-9]*", tmdb_id):
        return accepted, False
    if tmdb_id in resolved_languages:
        return resolved_languages[tmdb_id]
    manual_codes = language_overrides.get(tmdb_id)
    codes = manual_codes or [lookup_original_language(tmdb_id)]
    complete = True
    for code in codes:
        if code is None:
            complete = False
            continue
        name = next((name for name, tags in language_aliases.items() if code in tags.split()), code)
        if name == "english":
            continue
        if radarr_languages is None:
            radarr_languages = {item["name"].lower(): item["id"]
                                for item in radarr("language") if item["id"] > 0}
        accepted.append({"id": radarr_languages.get(name, 0), "name": name})
        if name == code and len(code) == 2 and not manual_codes:
            # An unmapped two-letter code may be stored as a three-letter audio tag.
            complete = False
    result = accepted, complete
    resolved_languages[tmdb_id] = result
    return result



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
    pairs = [(cfg["RADARR_MEDIA_PREFIX"], cfg["HOST_MEDIA_PREFIX"]),
             (cfg["RADARR_MEDIA_PREFIX_2"], cfg["HOST_MEDIA_PREFIX_2"])]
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


def probe_audio_tags(path):
    result = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
         "stream=index:stream_tags=language,title:stream_disposition=comment,visual_impaired,descriptions",
         "-of", "json", str(path)],
        check=True, capture_output=True, timeout=60,
    )
    tags = set()
    for track in json.loads(result.stdout).get("streams", []):
        disposition = track.get("disposition", {})
        metadata = track.get("tags", {})
        title = metadata.get("title", "").casefold()
        if (any(disposition.get(flag) for flag in ("comment", "visual_impaired", "descriptions"))
                or re.search(r"\b(?:commentary|audio descriptions?|descriptive audio)\b", title)):
            continue
        tag = re.split(r"[-_]", metadata.get("language", "").strip().lower(), maxsplit=1)[0]
        if re.fullmatch(r"[a-z]{2,3}", tag) and not ("qaa" <= tag <= "qtz"):
            tags.add(tag)
        elif tag in language_aliases:
            tags.add(tag)
        else:
            tags.add("")
    return tags


def classify_audio(tags, accepted):
    matched = [language for language in accepted
               if language_tags(language["name"]).intersection(tags)]
    if matched:
        return "acceptable", matched
    return ("mismatch" if tags and not any(tag in unknown for tag in tags) else "unknown"), []


def audio(path, accepted):
    return classify_audio(probe_audio_tags(path), accepted)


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
    job["review_reason"] = reason
    record_failure(job, "review", reason)
    save()
    alert(job, reason, notify_user=notify_user)


def record_failure(job, code, detail):
    history = job.setdefault("failures", [])
    history.append({"code": code, "detail": detail, "time": int(time.time()),
                    "nzbid": job.get("nzbid"), "release": job.get("candidate_title")})
    del history[:-30]


def retry_candidate(job, code, detail):
    record_failure(job, code, detail)
    job.update(status="waiting", nzbid=None,
               retry_after=time.time() + int(cfg["RETRY_MINUTES"]) * 60)
    job.pop("download_progress", None)
    save()
    print(f"Movie {job['movie']}: {detail}; will consider another release")


def decode_candidate(path):
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", str(path)],
        check=True, capture_output=True, text=True, timeout=30,
    )
    duration = float(probe.stdout.strip())
    if not 0 < duration < float("inf"):
        raise ValueError("Unknown staged duration")
    decoded = subprocess.run(
        [cfg["FFMPEG_BIN"], "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode",
         "-i", str(path), "-map", "0:v:0", "-map", "0:a", "-nostats",
         "-progress", "pipe:1", "-f", "null", "-"],
        check=True, capture_output=True, text=True,
        timeout=int(cfg["DECODE_TIMEOUT_MINUTES"]) * 60,
    )
    position = max((int(t) for t in re.findall(r"^out_time_us=(\d+)$", decoded.stdout, re.M)), default=0)
    if decoded.stderr.strip() or position / 1_000_000 < duration - min(2, duration * 0.05):
        raise ValueError("Staged decode reported errors or ended early")


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def protect_original(job, current_file_id):
    if current_file_id != job["file"]:
        return
    current = radarr(f"moviefile/{current_file_id}")
    original = mapped_media(current["path"])
    if original is None or not original.is_file() or original.is_symlink():
        raise RuntimeError("Original file is unavailable for recovery copy")
    folder = recovery_dir / str(job["movie"]) / str(current_file_id)
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / original.name
    before = original.stat()
    signature = lambda st: (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)
    if not target.exists():
        if shutil.disk_usage(folder).free < before.st_size:
            raise RuntimeError("Insufficient space for recovery copy")
        with tempfile.NamedTemporaryFile(dir=folder, delete=False) as tmp:
            temporary = Path(tmp.name)
        try:
            shutil.copy2(original, temporary)
            if digest(temporary) != digest(original) or signature(original.stat()) != signature(before):
                raise RuntimeError("Recovery copy verification failed")
            temporary.replace(target)
        finally:
            temporary.unlink(missing_ok=True)
    elif target.is_symlink() or digest(target) != digest(original) or signature(original.stat()) != signature(before):
        raise RuntimeError("Existing recovery copy does not match original")
    job["recovery_path"] = str(target)
    save()


def check_stall(job, entry, globally_paused):
    if (globally_paused or entry["Status"] != "DOWNLOADING"
            or not int(cfg["STALL_MINUTES"])):
        if job.pop("download_progress", None) is not None:
            save()
        return
    remaining = entry.get("RemainingSizeLo", entry.get("RemainingSizeMB"))
    if remaining is None:
        return
    if "RemainingSizeHi" in entry and "RemainingSizeLo" in entry:
        remaining += entry["RemainingSizeHi"] << 32
    now = time.time()
    prior = job.get("download_progress")
    if not prior or prior["remaining"] != remaining or now < prior["since"]:
        job["download_progress"] = {"remaining": remaining, "since": now}
        save()
        return
    if now - prior["since"] >= int(cfg["STALL_MINUTES"]) * 60:
        if not nzbget("editqueue", "GroupPause", "", [job["nzbid"]]):
            raise RuntimeError("NZBGet did not pause stalled job")
        retry_candidate(job, "download_stalled", "Paused stalled NZBGet download")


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
    if target_movie:
        yield radarr(f"movie/{target_movie}")
        return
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


def manual_quality_override(job):
    return (cfg["ALLOW_EXISTING_QUALITY_OVERRIDE"] == "1" and cfg["FILE_POLICY"] == "keep"
            and str(job["movie"]) == target_movie)


def automatic_quality_override():
    return cfg["AUTO_EXISTING_QUALITY_OVERRIDE"] == "1" and cfg["FILE_POLICY"] == "keep"


def original_audio_is_mismatch(job):
    movie = radarr(f"movie/{job['movie']}")
    accepted, complete = accepted_languages(movie)
    if current_file(movie) != job["file"] or not complete:
        return False
    media = radarr(f"moviefile/{job['file']}")
    path = mapped_media(media["path"])
    if path is None or not path.is_file():
        return False
    try:
        return audio(path, accepted)[0] == "mismatch"
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def quality_only(rejections, prefixes):
    return (len(rejections) == 1 and isinstance(rejections[0], str)
            and rejections[0].startswith(prefixes))


def movie_title_key(title):
    return "".join(char for char in unicodedata.normalize("NFKD", title.casefold()) if char.isalnum())


def release_matches_movie(release, movie):
    if release.get("mappedMovieId") != movie["id"]:
        return False
    titles = [movie.get("title"), movie.get("originalTitle")]
    titles.extend(item.get("title") for item in movie.get("alternateTitles") or [])
    known = {movie_title_key(title) for title in titles if title}
    return any(movie_title_key(title) in known for title in release.get("movieTitles") or [] if title)


def queue(job):
    accepted_names = {lang["name"].lower() for lang in job["languages"]}
    auto_allowed = None
    try:
        movie = radarr(f"movie/{job['movie']}")
        releases = radarr(f"release?movieId={job['movie']}")
    except OSError as error:
        detail = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
        record_failure(job, "search_failed", detail)
        job["retry_after"] = time.time() + int(cfg["RETRY_MINUTES"]) * 60
        save()
        print(f"Movie {job['movie']}: Radarr release search failed ({detail})")
        return False
    for release in releases:
        title = release["title"]
        key = release_key(title)
        if (release.get("protocol") != "usenet" or not release_matches_movie(release, movie)
                or (cfg["ALLOW_MULTI_RELEASES"] == "0" and re.search(r"\bmulti\b", title, re.I))
                or key in job["attempts"]
                or not accepted_names.intersection(lang["name"].lower() for lang in release.get("languages", []))):
            continue
        rejections = release.get("rejections") or []
        if rejections:
            if not quality_only(rejections, ("Existing file meets cutoff:",
                                              "Quality for existing file on disk is of equal or higher preference:",
                                              "Existing file on disk is of equal or higher preference:")):
                continue
            if not manual_quality_override(job):
                if auto_allowed is None:
                    auto_allowed = automatic_quality_override() and original_audio_is_mismatch(job)
                if not auto_allowed:
                    continue
            print(f"Movie {job['movie']}: staging candidate with existing-file quality override")
        job["automatic_quality_override_used"] = bool(rejections) and not manual_quality_override(job)
        job["attempts"].append(key)
        job["candidate_title"] = title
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
            retry_candidate(job, "nzb_unavailable", "Candidate NZB unavailable")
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
    record_failure(job, "no_eligible_release", "No untried release passed the search filters")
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
    if path is None or not path.resolve().is_relative_to(host.resolve()) or not path.is_file():
        review(job, "Staged media path is unavailable or outside staging")
        return
    try:
        language, verified = audio(path, job["languages"])
    except (ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        retry_candidate(job, "audio_probe_failed", "Could not probe staged audio")
        return
    if language != "acceptable":
        retry_candidate(job, "staged_audio_" + language, "Staged audio did not verify as English or original")
        return
    rejections = item.get("rejections") or []
    override = (
        (manual_quality_override(job) or automatic_quality_override())
        and len(rejections) == 1 and isinstance(rejections[0], dict)
        and (
            rejections[0].get("reason", "").rstrip(".") in (
                "Not an upgrade for existing movie file", "Not an upgrade for existing movie file(s)"
            )
            or rejections[0].get("reason", "").startswith(
                "Not an upgrade for existing movie file. Existing quality:"
            )
        )
    )
    if rejections and not override:
        review(job, "Radarr rejected the verified import")
        return
    current_file_id = current_file(radarr(f"movie/{job['movie']}"))
    if current_file_id not in (0, None, job["file"]) or (override and current_file_id != job["file"]):
        review(job, "Radarr already has a different file for this movie")
        return
    if job.get("automatic_quality_override_used") or (override and not manual_quality_override(job)):
        if not (automatic_quality_override() and original_audio_is_mismatch(job)):
            review(job, "Automatic quality override requires the same confirmed wrong-language movie file")
            return
    try:
        decode_candidate(path)
    except (ValueError, subprocess.CalledProcessError):
        retry_candidate(job, "decode_failed", "Staged file failed full audio/video decode")
        return
    except subprocess.TimeoutExpired:
        retry_candidate(job, "decode_timeout", "Staged file exceeded decode time limit")
        return
    if current_file(radarr(f"movie/{job['movie']}")) != current_file_id:
        review(job, "Library file changed during staged verification")
        return
    if current_file_id == job["file"]:
        try:
            protect_original(job, current_file_id)
        except (OSError, RuntimeError):
            review(job, "Could not create or verify the original recovery copy")
            return
        if current_file(radarr(f"movie/{job['movie']}")) != current_file_id:
            review(job, "Library file changed while making the recovery copy")
            return
    elif job.get("quarantine") and Path(job["quarantine"]).is_file():
        job["recovery_path"] = job["quarantine"]
    else:
        review(job, "The original file is missing and no quarantine copy is available")
        return
    file = {key: item[key] for key in ("path", "quality", "releaseGroup") if key in item}
    import_languages = [{"id": item["id"], "name": item["name"].title() if item["id"] else "Unknown"}
                        for item in verified]
    file.update(movieId=job["movie"], languages=import_languages)
    job["status"] = "import_submitting"
    save()
    command = radarr("command", {"name": "ManualImport", "files": [file], "importMode": "copy"})
    job.update(status="importing", command=command["id"])
    save()


def advance(job, downloads, budget, globally_paused=False):
    status = job["status"]
    if status == "submitting":
        matches = [entry for entry in downloads if entry.get("DupeKey") == job.get("download_key")]
        if len(matches) != 1:
            review(job, "Could not reconcile the prior NZBGet submission")
            return 0
        job.update(status="downloading", nzbid=matches[0]["NZBID"])
        save()
        status = "downloading"
    entry = None
    if status == "downloading":
        entry = next((item for item in downloads if item["NZBID"] == job["nzbid"]), None)
    completed_download = entry is not None and entry["Status"].startswith("SUCCESS/")
    if status in ("quarantine_pending", "waiting") or completed_download:
        movie = radarr(f"movie/{job['movie']}")
        file_id = current_file(movie)
        if file_id != job["file"] and (file_id or not job.get("quarantine")):
            review(job, "Original library file changed before replacement", notify_user=False)
            return 0
        accepted, complete = accepted_languages(movie)
        if not complete:
            print(f"Movie {job['movie']}: waiting for conclusive original-language metadata")
            return 0
        original_path = Path(job["quarantine"] or job["original"])
        if not original_path.is_file() and job["quarantine"]:
            original_path = Path(job["original"])
        if not original_path.is_file():
            review(job, "Original audio cannot be verified because the file is missing", notify_user=False)
            return 0
        if audio(original_path, accepted)[0] != "mismatch":
            review(job, "Original audio is acceptable or inconclusive under the current language policy",
                   notify_user=False)
            return 0
        job["languages"] = accepted
    if status == "quarantine_pending":
        quarantine(job)
        job["status"] = "waiting"
        save()
        status = "waiting"
    if status in ("review", "done"):
        return 0
    if status == "downloading":
        if entry is None:
            review(job, "Staged NZBGet job is missing")
        elif entry["Status"].startswith("SUCCESS/"):
            import_verified(job, entry)
        elif entry["Status"].startswith(("FAILURE/", "DELETED/")):
            retry_candidate(job, "download_failed", f"NZBGet finished with {entry['Status']}")
        else:
            check_stall(job, entry, globally_paused)
        return 0
    if status == "import_submitting":
        review(job, "Check Radarr before retrying the prior import submission")
        return 0
    if status == "importing":
        command = radarr(f"command/{job['command']}")
        if command["status"] in ("failed", "aborted") or command.get("result") == "unsuccessful":
            review(job, "Radarr import did not complete; check recovery_path for the original")
        elif command["status"] == "completed":
            file_id = current_file(radarr(f"movie/{job['movie']}"))
            if not file_id or file_id == job["file"]:
                review(job, "Radarr did not register the replacement")
            else:
                file = radarr(f"moviefile/{file_id}")
                path = mapped_media(file["path"])
                if path is None:
                    review(job, "Imported library file has no safe media mapping")
                    return 0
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
    load_language_config()
    if target_movie and (not target_movie.isascii() or not target_movie.isdecimal() or int(target_movie) < 1):
        raise ValueError("TARGET_MOVIE_ID must be a positive Radarr movie ID")
    for flag in ("ALLOW_MULTI_RELEASES", "ALLOW_EXISTING_QUALITY_OVERRIDE", "AUTO_EXISTING_QUALITY_OVERRIDE"):
        if cfg[flag] not in ("0", "1"):
            raise ValueError(flag + " must be 0 or 1")
    if cfg["ALLOW_EXISTING_QUALITY_OVERRIDE"] == "1" and (not target_movie or cfg["FILE_POLICY"] != "keep"):
        raise ValueError("The existing-file quality override requires TARGET_MOVIE_ID and FILE_POLICY=keep")
    if cfg["AUTO_EXISTING_QUALITY_OVERRIDE"] == "1" and cfg["FILE_POLICY"] != "keep":
        raise ValueError("Automatic quality override requires FILE_POLICY=keep")
    required = ["RADARR_URL", "RADARR_API_KEY", "RADARR_MEDIA_PREFIX", "HOST_MEDIA_PREFIX"]
    if not dry:
        required += ["NZBGET_URL", "NZBGET_USERNAME", "NZBGET_PASSWORD", "NZBGET_STAGING_PREFIX",
                     "HOST_STAGING_PREFIX", "RADARR_STAGING_PREFIX"]
    if cfg["FILE_POLICY"] == "quarantine":
        required.append("QUARANTINE_DIR")
    if missing := [name for name in required if not cfg.get(name)]:
        raise ValueError("Configure: " + ", ".join(missing))
    if cfg["DRY_RUN"] not in ("0", "1") or cfg["FILE_POLICY"] not in ("quarantine", "keep") or cfg["SCAN_MODE"] not in ("recent", "backfill", "resume"):
        raise ValueError("Invalid DRY_RUN, FILE_POLICY or SCAN_MODE")
    mappings = media_mappings()
    if cfg["FILE_POLICY"] == "quarantine" and any(
        Path(cfg["QUARANTINE_DIR"]).resolve().is_relative_to(Path(destination).resolve()) for _, destination in mappings
    ):
        raise ValueError("Quarantine must be outside the mapped library")
    if int(cfg["STALL_MINUTES"]) < 0 or int(cfg["DECODE_TIMEOUT_MINUTES"]) < 1:
        raise ValueError("STALL_MINUTES must be non-negative and DECODE_TIMEOUT_MINUTES must be positive")
    if any(recovery_dir.resolve().is_relative_to(Path(destination).resolve()) for _, destination in mappings):
        raise ValueError("Recovery must be outside the mapped library")
    if not dry and not shutil.which(cfg["FFMPEG_BIN"]):
        raise ValueError("FFmpeg is required for live mode. Configure FFMPEG_BIN on Unraid.")
    if not dry:
        state_dir.mkdir(parents=True, exist_ok=True)
    with open("/tmp/radarr-radarr-language-guard-workflow.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if state_file.exists():
            jobs.update(json.loads(state_file.read_text()))
        pending = [job for job in jobs.values() if job["status"] not in ("review", "done")
                   and (not target_movie or job["movie"] == int(target_movie))]
        print(f"{'DRY RUN' if dry else 'LIVE'}: {len(pending)} pending job(s) in {state_file}")
        if cfg["SCAN_MODE"] == "resume" and not pending:
            print("No matching pending jobs to resume. Check STATE_DIR and TARGET_MOVIE_ID.")
            return
        downloads = []
        globally_paused = False
        if not dry:
            status = nzbget("status")
            globally_paused = bool(status.get("DownloadPaused") or status.get("Download2Paused"))
            downloads = nzbget("listgroups") + nzbget("history")
        outcomes = Counter()
        for movie in (() if cfg["SCAN_MODE"] == "resume" else discover()):
            movie_id = movie["id"]
            file_id = current_file(movie)
            if not movie["monitored"] or not file_id or str(file_id) in jobs:
                outcomes["skipped"] += 1
                continue
            file = movie.get("movieFile") or {}
            if file.get("id") != file_id or not file.get("path"):
                file = radarr(f"moviefile/{file_id}")
            path = mapped_media(file["path"])
            if path is None:
                outcomes["unmapped"] += 1
                print(f"Movie {movie_id}: skipping unmapped library path {file['path']}")
                continue
            try:
                tags = probe_audio_tags(path)
            except (OSError, ValueError, subprocess.SubprocessError):
                outcomes["probe_failed"] += 1
                alert({"movie": movie_id}, "Could not probe library audio")
                continue
            if classify_audio(tags, [english])[0] == "acceptable":
                outcomes["acceptable"] += 1
                continue
            if not tags.difference(unknown):
                outcomes["inconclusive"] += 1
                continue
            accepted, complete = accepted_languages(movie)
            language, _ = classify_audio(tags, accepted)
            if language == "acceptable":
                outcomes["acceptable"] += 1
                continue
            if language == "unknown" or not complete:
                outcomes["inconclusive"] += 1
                continue
            outcomes["mismatch"] += 1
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

        if cfg["SCAN_MODE"] != "resume":
            print(f"Scan summary: {sum(outcomes.values())} entries, {outcomes['acceptable']} acceptable, "
                  f"{outcomes['mismatch']} wrong-language tags, {outcomes['inconclusive']} inconclusive, "
                  f"{outcomes['unmapped']} unmapped, {outcomes['probe_failed']} probe failures, "
                  f"{outcomes['skipped']} skipped (unmonitored, no file or already tracked)")
        if dry:
            print("DRY RUN: no media changes or download submissions")
            return
        budget = int(cfg["MAX_DOWNLOADS_PER_RUN"])
        for job in jobs.values():
            if target_movie and job["movie"] != int(target_movie):
                continue
            try:
                budget -= advance(job, downloads, budget, globally_paused)
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                detail = f"HTTP {error.code}" if isinstance(error, HTTPError) else type(error).__name__
                record_failure(job, "step_error", detail)
                save()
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
