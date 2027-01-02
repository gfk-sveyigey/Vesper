"""Mandatory production Swift behavior checks; missing tooling is a failure."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SourceIdentityChecks(unittest.TestCase):
    def test_production_identity_records_and_commit_behaviors(self):
        compiler = shutil.which(os.environ.get("SWIFTC", "swiftc"))
        self.assertIsNotNone(compiler, "Source identity acceptance requires swiftc; no behavior was executed")
        units = [
            "Vesper/Infrastructure/Theme/VesperLocalization.swift",
            "Vesper/Infrastructure/Sources/EmbyAPIClient.swift",
            "Vesper/Infrastructure/Sources/Models/MediaModels.swift",
            "Vesper/Infrastructure/Sources/SourceIdentity.swift",
            "Vesper/Infrastructure/Sources/EmbyAccountStore.swift",
            "Vesper/Infrastructure/Sources/SourceLibrary.swift",
            "Vesper/Infrastructure/Sources/EmbyIntegration.swift",
            "Vesper/Infrastructure/Sources/Caching/AppCacheStore.swift",
            "Vesper/Infrastructure/Sources/Contracts/MediaSourceContracts.swift",
            "Vesper/Infrastructure/Sources/Contracts/SeriesCatalogService.swift",
            "Vesper/Infrastructure/Sources/Adapters/Emby/EmbyMediaModels.swift",
            "Vesper/Infrastructure/Sources/Adapters/Emby/EmbySkipMarkers.swift",
            "Vesper/Infrastructure/Playback/Models/PlaybackModels.swift",
            "Vesper/Infrastructure/Playback/PlaybackIdentityState.swift",
            "Vesper/Infrastructure/Playback/Models/PlaybackHistoryEntry.swift",
            "Vesper/Infrastructure/Playback/RecordArchive.swift",
            "Vesper/Infrastructure/Playback/PlaybackRecordPersistence.swift",
            "Vesper/Infrastructure/Playback/EmbyPlaybackSession.swift",
            "Vesper/Infrastructure/Services/TraktSourceTasks.swift",
            "Tests/SourceIdentityTestSupport.swift",
            "Tests/SourceIdentityChecks.swift",
            "Tests/SourceIdentityIntegrationChecks.swift",
            "Tests/EmbyRouteAuthorizationChecks.swift",
        ]
        with tempfile.TemporaryDirectory(prefix="vesper-identity-") as temporary:
            binary = str(Path(temporary) / "checks")
            env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(Path(temporary) / "clang-cache"),
                       SWIFT_MODULECACHE_PATH=str(Path(temporary) / "swift-cache"))
            subprocess.run([compiler, "-swift-version", "6", "-strict-concurrency=complete",
                            "-parse-as-library", *[str(ROOT / unit) for unit in units], "-o", binary],
                           env=env, check=True, timeout=180)
            result = subprocess.run([binary], env=env, check=False, timeout=60,
                                    text=True, capture_output=True)
            print(result.stdout, end="")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("SOURCE_IDENTITY_BEHAVIORS passed=25 failed=0 skipped=0", result.stdout)
            self.assertIn("ROUTE_AUTHORIZATION_BEHAVIORS passed=9 failed=0 skipped=0", result.stdout)
            self.assertIn("REVIEW_REMEDIATION_BEHAVIORS passed=8 failed=0 skipped=0", result.stdout)
