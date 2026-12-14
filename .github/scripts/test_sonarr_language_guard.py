"""Exercise the guard's failure paths without writing to a media server."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


class GuardTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        source = (Path(__file__).resolve().parents[2] / "language-guard-sonarr.sh").read_text()
        body = source.split("<<'PYTHON'\n", 1)[1].rsplit("\ntry:\n    run()", 1)[0]
        settings = {"DRY_RUN": "1", "TARGET_EPISODE_ID": "", "STATE_DIR": str(self.root),
                    "ALLOW_EXISTING_QUALITY_OVERRIDE": "0", "AUTO_EXISTING_QUALITY_OVERRIDE": "0",
                    "RECOVERY_DIR": "", "STALL_MINUTES": "60", "RETRY_MINUTES": "5",
                    "FFMPEG_BIN": "ffmpeg", "DECODE_TIMEOUT_MINUTES": "1",
                    "NZBGET_STAGING_PREFIX": str(self.root), "HOST_STAGING_PREFIX": str(self.root),
                    "SONARR_STAGING_PREFIX": str(self.root)}
        self.guard = {}
        with patch.dict(os.environ, settings, clear=True):
            exec(compile(body, "language-guard-sonarr.sh", "exec"), self.guard)
        self.guard["cfg"] = settings
        self.real_save = self.guard["save"]
        self.guard["save"] = Mock()
        self.guard["alert"] = Mock()

    def test_stall_pauses_only_its_job_and_records_reason(self):
        job = {"episode": 12, "nzbid": 55, "status": "downloading",
               "download_progress": {"remaining": 10, "since": 100}}
        rpc = self.guard["nzbget"] = Mock(return_value=True)
        with patch("time.time", return_value=3701):
            self.guard["check_stall"](job, {"Status": "DOWNLOADING", "RemainingSizeMB": 10}, False)
        rpc.assert_called_once_with("editqueue", "GroupPause", "", [55])
        self.assertEqual(job["status"], "waiting")
        self.assertEqual(job["failures"][-1]["code"], "download_stalled")
        self.assertEqual(job["failures"][-1]["nzbid"], 55)

    def test_global_and_individual_pause_reset_stall_timer(self):
        rpc = self.guard["nzbget"] = Mock()
        for status, paused in [("DOWNLOADING", True), ("PAUSED", False), ("QUEUED", False)]:
            job = {"download_progress": {"remaining": 10, "since": 100}}
            self.guard["check_stall"](job, {"Status": status}, paused)
            self.assertNotIn("download_progress", job)
        rpc.assert_not_called()

    def test_progress_resets_timer_and_failed_pause_keeps_job(self):
        job = {"episode": 12, "nzbid": 55, "status": "downloading",
               "download_progress": {"remaining": 10, "since": 100}}
        rpc = self.guard["nzbget"] = Mock(return_value=False)
        with patch("time.time", return_value=5000):
            self.guard["check_stall"](job, {"Status": "DOWNLOADING", "RemainingSizeMB": 9}, False)
        self.assertEqual(job["download_progress"]["since"], 5000)
        rpc.assert_not_called()
        with patch("time.time", return_value=9000), self.assertRaises(RuntimeError):
            self.guard["check_stall"](job, {"Status": "DOWNLOADING", "RemainingSizeMB": 9}, False)
        self.assertEqual(job["nzbid"], 55)
        self.assertEqual(job["status"], "downloading")

    def test_recovery_copy_and_import_failure_survive_state_reload(self):
        original = self.root / "original.mkv"
        original.write_bytes(b"original media contents")
        self.guard["mapped_media"] = Mock(return_value=original)
        api = self.guard["sonarr"] = Mock(return_value={"path": str(original)})
        job = {"episode": 12, "file": 9, "status": "importing", "command": 20}
        self.guard["protect_original"](job, 9)
        backup = Path(job["recovery_path"])
        self.assertEqual(backup.read_bytes(), original.read_bytes())
        jobs = self.guard["jobs"]
        jobs["9"] = job
        state = self.root / "jobs.json"
        self.guard["dry"] = False
        self.guard["save"] = self.real_save
        self.real_save()
        restored_job = json.loads(state.read_text())["9"]
        jobs["9"] = restored_job
        api.return_value = {"status": "failed"}
        self.guard["advance"](restored_job, [], 0)
        self.assertEqual(restored_job["status"], "review")
        self.assertIn("recovery_path", restored_job["review_reason"])
        self.assertEqual(backup.read_bytes(), original.read_bytes())
        self.assertIn("recovery_path", json.loads(state.read_text())["9"]["review_reason"])

    def test_corrupt_candidate_never_submits_import(self):
        path = self.root / "candidate.mkv"
        path.touch()
        job = {"episode": 12, "series": 2, "file": 9, "nzbid": 55}
        api = self.guard["sonarr"] = Mock(side_effect=[
            [{"path": str(path), "series": {"id": 2}, "episodes": [{"id": 12}], "rejections": []}],
            {"episodeFileId": 9},
        ])
        self.guard["audio"] = Mock(return_value="english")
        self.guard["decode_candidate"] = Mock(side_effect=subprocess.CalledProcessError(1, "ffmpeg"))
        self.guard["import_verified"](job, {"DestDir": str(self.root)})
        self.assertEqual(job["failures"][-1]["code"], "decode_failed")
        self.assertEqual(api.call_count, 2)

    def test_backup_failure_prevents_import(self):
        path = self.root / "candidate.mkv"
        path.touch()
        job = {"episode": 12, "series": 2, "file": 9}
        api = self.guard["sonarr"] = Mock(side_effect=[
            [{"path": str(path), "series": {"id": 2}, "episodes": [{"id": 12}], "rejections": []}],
            {"episodeFileId": 9}, {"episodeFileId": 9},
        ])
        self.guard["audio"] = Mock(return_value="english")
        self.guard["decode_candidate"] = Mock()
        self.guard["protect_original"] = Mock(side_effect=OSError("disk full"))
        self.guard["import_verified"](job, {"DestDir": str(self.root)})
        self.assertEqual(job["status"], "review")
        self.assertIn("recovery copy", job["review_reason"])
        self.assertEqual(api.call_count, 3)

    def test_success_submits_only_after_decode_and_recovery(self):
        original = self.root / "original.mkv"
        original.write_bytes(b"original")
        path = self.root / "candidate.mkv"
        path.touch()
        job = {"episode": 12, "series": 2, "file": 9}
        calls = []
        def api(route, payload=None):
            if route.startswith("manualimport?"):
                return [{"path": str(path), "series": {"id": 2}, "episodes": [{"id": 12}], "rejections": []}]
            if route.startswith("episode/"):
                return {"episodeFileId": 9}
            if route.startswith("episodefile/"):
                return {"path": str(original)}
            self.assertEqual(calls, ["decoded"])
            self.assertEqual(Path(job["recovery_path"]).read_bytes(), b"original")
            self.assertEqual(payload["files"][0]["episodeIds"], [12])
            return {"id": 15}
        self.guard["sonarr"] = api
        self.guard["audio"] = Mock(return_value="english")
        self.guard["decode_candidate"] = lambda _: calls.append("decoded")
        self.guard["mapped_media"] = Mock(return_value=original)
        self.guard["import_verified"](job, {"DestDir": str(self.root)})
        self.assertEqual(job["status"], "importing")
        self.assertEqual(job["command"], 15)

    def test_search_timeout_is_saved_without_consuming_release(self):
        job = {"episode": 12, "attempts": ["original"]}
        self.guard["sonarr"] = Mock(side_effect=TimeoutError())
        self.assertFalse(self.guard["queue"](job))
        self.assertEqual(job["failures"][-1]["code"], "search_failed")
        self.assertEqual(job["attempts"], ["original"])

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg tools unavailable")
    def test_real_decoder_accepts_good_media_and_rejects_corrupt_media(self):
        good = self.root / "good.mkv"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                        "testsrc2=size=128x128:rate=15", "-f", "lavfi", "-i",
                        "sine=frequency=500", "-t", "3", "-c:v", "ffv1", "-c:a",
                        "pcm_s16le", str(good)], check=True, timeout=20)
        self.guard["decode_candidate"](good)
        bad = self.root / "bad.mkv"
        data = good.read_bytes()
        bad.write_bytes(data[:len(data)//2])
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.guard["decode_candidate"](bad)


if __name__ == "__main__":
    unittest.main()
