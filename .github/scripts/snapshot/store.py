"""GitHub Release transport for immutable snapshot generations.

The release is an object store, not a mutable directory:

  * each generation owns uniquely named objects:  g<gen>.<section>.<NNN>.<suf>
  * the manifest is uploaded last:                 snapshot.<gen>.json
  * readers list manifests and validate every referenced object

Consequently an interrupted upload can only create unreferenced garbage.  A
reader never has to guess whether a set of pages belongs together, and no
mutable `meta.json` pointer is required.
"""

from __future__ import annotations

import calendar
import json
import os
import re
import signal
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

from .config import Config
from .manifest import Manifest, Part, Section, manifest_asset_name
from .util import (
    IntegrityError,
    SnapshotError,
    ensure_dir,
    gh,
    gh_json,
    human_bytes,
    log,
    remove_tree,
    require_space,
    run,
    sha256_file,
    warn,
)


@dataclass
class Asset:
    name: str
    id: int
    size: int
    created_at: str = ""


@dataclass
class PendingFetch:
    """A `fetch-asset.sh` process that is still writing section pages.

    Streaming restore consumes each page as soon as it is complete, so the
    archive extraction runs beside the download instead of after it.  The
    process gets its own session: on failure the whole curl/xargs tree is
    killed before a fallback download starts, otherwise orphans would keep
    writing into the same directory.
    """

    section: Section
    dest_dir: Path
    proc: subprocess.Popen
    reader: threading.Thread
    recent: list[str]
    deadline: float

    def wait_part(self, part: Part) -> None:
        """Block until ``part`` is published and verify it before tar reads it.

        ``fetch-asset.sh`` publishes every page with rename(2), so the final
        name only appears once the transfer is complete.  The size/SHA check
        still guards against a stale or tampered page, and a dead downloader
        is reported with its own output instead of making the feeder wait for
        the full deadline.
        """
        path = self.dest_dir / part.name
        while not path.is_file():
            code = self.proc.poll()
            if code is not None:
                if code != 0:
                    self.wait(0)  # raises with the fetch's exit code and tail
                raise SnapshotError(
                    f"fetch {self.section.label}: {part.name} missing "
                    f"although fetch exited {code}"
                )
            left = self.deadline - time.monotonic()
            if left <= 0:
                raise SnapshotError(
                    f"fetch {self.section.label}: timed out waiting for {part.name}"
                )
            time.sleep(min(0.25, left))
        size = path.stat().st_size
        if size != part.bytes:
            raise IntegrityError(
                f"{self.section.label}: {part.name} size {size} != {part.bytes}"
            )
        if sha256_file(path) != part.sha256:
            raise IntegrityError(f"{self.section.label}: {part.name} sha256 mismatch")

    def wait(self, timeout: float | None = None) -> None:
        if timeout is None:
            # All pages have been fed by the time the caller gets here, so the
            # script only has its epilogue left; a short grace is enough even
            # when the overall network deadline has already elapsed.
            timeout = max(30.0, self.deadline - time.monotonic())
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.kill()
            raise SnapshotError(
                f"fetch {self.section.label} timed out after {timeout:.0f}s"
            ) from None
        self.reader.join(timeout=15)
        if rc != 0:
            tail = " | ".join(self.recent[-3:]) or "no output"
            raise SnapshotError(f"fetch {self.section.label} failed rc={rc}: {tail}")
        # Every page was verified while it was fed to tar; this only guards
        # against a page disappearing or being truncated after the feed.
        for part in self.section.parts:
            path = self.dest_dir / part.name
            size = path.stat().st_size if path.is_file() else -1
            if size != part.bytes:
                raise SnapshotError(
                    f"fetch {self.section.label}: {part.name} size {size} != {part.bytes}"
                )

    def kill(self) -> None:
        if self.proc.poll() is None:
            try:
                os.killpg(os.getpgid(self.proc.pid), signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(self.proc.pid), signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    self.proc.kill()
                try:
                    self.proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    pass
        self.reader.join(timeout=5)


@dataclass
class LegacyMeta:
    tag: str
    data: dict
    asset: str
    epoch: int = 0

    @property
    def env_parts(self) -> list[tuple[str, int, str]]:
        return _legacy_parts(self.data.get("env") or {})

    @property
    def targets_parts(self) -> list[tuple[str, int, str]]:
        return _legacy_parts(self.data.get("targets") or {})

    @property
    def records_parts(self) -> list[tuple[str, int, str]]:
        return _legacy_parts(self.data.get("records") or {})


def _legacy_parts(section: dict) -> list[tuple[str, int, str]]:
    """Return [(name, bytes, sha)] for old meta.json sections."""
    name = section.get("name") or ""
    if isinstance(name, str) and name:
        return [(name, int(section.get("bytes") or 0), str(section.get("sha256") or ""))]
    return []


def _natural_key(name: str):
    return [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", name)]


def _parse_iso(value: str) -> int:
    try:
        return int(calendar.timegm(time.strptime(value, "%Y-%m-%dT%H:%M:%SZ")))
    except (TypeError, ValueError, OverflowError):
        return 0


class ReleaseStore:
    def __init__(self, cfg: Config, tag: str | None = None):
        self.cfg = cfg
        self.tag = tag or cfg.tag
        self._assets: dict[str, Asset] | None = None
        self._release_id: int | None = None

    # ---------------------------------------------------------------- assets
    def _release(self) -> dict | None:
        data = gh_json(
            "api",
            f"repos/{self.cfg.repo}/releases/tags/{self.tag}",
            timeout=60,
            check=False,
        )
        if not isinstance(data, dict):
            return None
        # R3073: `gh api --check=false` prints the HTTP error body on stdout for
        # a 404 (`{"message":"Not Found",...}`), which is a truthy dict but not a
        # release. Treating it as one made release_id() raise KeyError('id')
        # before ensure_release() could create the tag (operator-visible:
        # "could not list previous generations: 'id'" / "publish failed ('id')").
        if not isinstance(data.get("id"), int):
            return None
        return data

    def release_id(self) -> int | None:
        if self._release_id is not None:
            return self._release_id
        data = self._release()
        if not data:
            return None
        self._release_id = int(data["id"])
        return self._release_id

    def refresh(self) -> None:
        self._assets = None
        self._release_id = None

    def assets(self, refresh: bool = False) -> dict[str, Asset]:
        if self._assets is not None and not refresh:
            return self._assets
        rid = self.release_id()
        if rid is None:
            self._assets = {}
            return self._assets
        out: dict[str, Asset] = {}
        page = 1
        while True:
            raw = gh(
                "api",
                f"repos/{self.cfg.repo}/releases/{rid}/assets?per_page=100&page={page}",
                timeout=90,
                check=False,
            )
            if not raw:
                break
            try:
                items = json.loads(raw)
            except json.JSONDecodeError:
                raise SnapshotError(f"invalid asset list from GitHub: {raw[:300]}")
            if not isinstance(items, list) or not items:
                break
            for item in items:
                if not isinstance(item, dict) or not item.get("name"):
                    continue
                out[str(item["name"])] = Asset(
                    name=str(item["name"]),
                    id=int(item.get("id") or 0),
                    size=int(item.get("size") or 0),
                    created_at=str(item.get("created_at") or ""),
                )
            if len(items) < 100:
                break
            page += 1
        self._assets = out
        return out

    def ensure_release(self) -> None:
        if self.release_id() is not None:
            return
        try:
            gh(
                "release",
                "create",
                self.tag,
                "--repo",
                self.cfg.repo,
                "--title",
                "environment snapshot",
                "--notes",
                "Immutable environment/workspace generations (snapshot v3).",
                timeout=120,
            )
        except Exception:
            # A concurrent run may have created it between our GET and POST.
            if self._release() is None:
                raise
        self.refresh()

    # -------------------------------------------------------------- manifests
    def manifest_names(self) -> list[str]:
        pat = re.compile(r"^snapshot\.([0-9]{8}T[0-9]{6}Z-r[0-9]+-a[0-9]+-[0-9a-f]{6})\.json$")
        names = [n for n in self.assets() if pat.match(n)]
        return sorted(names, reverse=True)

    def _read_manifest(self, name: str, path: Path) -> Manifest:
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise SnapshotError(f"manifest {name} is not valid JSON: {exc}") from exc
        manifest = Manifest.from_dict(data)
        expected = manifest_asset_name(manifest.generation)
        if name != expected:
            raise SnapshotError(f"manifest {name} claims generation {manifest.generation}")
        return manifest

    def fetch_manifest(self, name: str, dest_dir: Path | None = None) -> Manifest:
        if not re.fullmatch(r"snapshot\.[A-Za-z0-9._-]+\.json", name):
            raise SnapshotError(f"unsafe manifest name {name!r}")
        created = False
        if dest_dir is None:
            dest_dir = Path(
                tempfile.mkdtemp(
                    prefix="snap-manifest-", dir=str(ensure_dir(self.cfg.state_dir))
                )
            )
            created = True
        ensure_dir(dest_dir)
        path = dest_dir / name
        try:
            self.download_asset(name, path)
            return self._read_manifest(name, path)
        finally:
            if created:
                remove_tree(dest_dir)

    def _download_manifests_bulk(self, dest_dir: Path) -> None:
        """Fetch every manifest asset in a single `gh release download`.

        Restore already knows the manifest names from the asset listing; one
        `gh` process per generation costs ~0.4-1s each and serialized that wait
        on the critical path.  A glob keeps the cost flat as generations
        accumulate.  The caller still validates every file, so a truncated or
        corrupt manifest stays skippable.
        """
        last: Exception | None = None
        for attempt in range(1, 4):
            try:
                run(
                    [
                        "gh",
                        "release",
                        "download",
                        self.tag,
                        "--repo",
                        self.cfg.repo,
                        "--pattern",
                        "snapshot.*.json",
                        "--dir",
                        str(dest_dir),
                        "--clobber",
                    ],
                    timeout=120,
                    label="download manifests",
                )
                return
            except Exception as exc:  # noqa: BLE001 - bounded retry
                last = exc
                if attempt < 3:
                    time.sleep(1.5 * attempt)
        raise SnapshotError(f"bulk manifest download failed after 3 attempts: {last}")

    def valid_manifests(self, limit: int = 4) -> list[Manifest]:
        names = self.manifest_names()
        if not names:
            return []
        manifests: list[Manifest] = []
        staging = Path(
            tempfile.mkdtemp(
                prefix="snap-manifests-", dir=str(ensure_dir(self.cfg.state_dir))
            )
        )
        bulk_ok = True
        try:
            try:
                self._download_manifests_bulk(staging)
            except Exception as exc:  # noqa: BLE001 - per-manifest retry still works
                bulk_ok = False
                warn(f"bulk manifest download failed: {exc}; falling back")
            for name in names:
                if len(manifests) >= limit:
                    break
                try:
                    path = staging / name
                    # A failed bulk call can leave a truncated file behind;
                    # never trust staging contents unless the call succeeded.
                    if bulk_ok and path.is_file():
                        manifests.append(self._read_manifest(name, path))
                    else:
                        manifests.append(self.fetch_manifest(name))
                except Exception as exc:  # noqa: BLE001 - a broken generation is skippable
                    warn(f"ignoring unreadable manifest {name}: {exc}")
        finally:
            remove_tree(staging)
        manifests.sort(key=lambda m: (m.created_at, m.generation), reverse=True)
        return manifests

    def latest_manifest(self) -> Manifest | None:
        manifests = self.valid_manifests(limit=1)
        return manifests[0] if manifests else None

    # --------------------------------------------------------------- download
    def download_asset(self, name: str, dest: Path, *, timeout: float = 240) -> Path:
        ensure_dir(dest.parent)
        last: Exception | None = None
        for attempt in range(1, 4):
            try:
                if dest.exists():
                    dest.unlink()
                run(
                    [
                        "gh",
                        "release",
                        "download",
                        self.tag,
                        "--repo",
                        self.cfg.repo,
                        "--pattern",
                        name,
                        "--dir",
                        str(dest.parent),
                        "--clobber",
                    ],
                    timeout=timeout,
                    label=f"download {name}",
                )
                if not dest.is_file():
                    # gh may place the asset under a different basename only
                    # when a glob matched; exact names are deterministic.
                    raise SnapshotError(f"{name} was not downloaded")
                return dest
            except Exception as exc:  # noqa: BLE001 - bounded retry
                last = exc
                if attempt < 3:
                    time.sleep(1.5 * attempt)
        raise SnapshotError(f"download {name} failed after 3 attempts: {last}")

    def _section_fetch_plan(self, section: Section) -> tuple[dict[str, Part], str, int]:
        expected = {p.name: p for p in section.parts}
        if not expected:
            raise SnapshotError(f"section {section.label} has no objects")
        total = sum(p.bytes for p in section.parts)
        # Object names are g<generation>.<section>.<NNN>.<suffix>.  Build the
        # glob from the part name instead of os.path.commonprefix, which could
        # stop in the middle of the index and accidentally match another
        # section (env vs env_db).
        first = section.parts[0].name
        pattern = first if len(expected) == 1 else first.rsplit(".", 2)[0] + ".*"
        return expected, pattern, total

    def start_fetch(self, section: Section, dest_dir: Path) -> PendingFetch | None:
        """Start ``fetch-asset.sh`` without waiting for it.

        Returns ``None`` when the script is absent so callers keep the plain
        download path.  The caller feeds verified pages to tar while this runs.
        """
        if not self.cfg.fetch_asset.is_file():
            return None
        expected, pattern, total = self._section_fetch_plan(section)
        ensure_dir(dest_dir)
        require_space(dest_dir, total + (64 << 20), f"download {section.label}")
        log(
            f"fetch {section.label}: {len(expected)} object(s), {human_bytes(total)} "
            f"(pattern={pattern}, streaming extract)"
        )
        proc = subprocess.Popen(
            [
                "bash",
                str(self.cfg.fetch_asset),
                self.cfg.repo,
                self.tag,
                pattern,
                str(dest_dir),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            start_new_session=True,
        )
        recent: list[str] = []

        def pump() -> None:
            assert proc.stdout is not None
            try:
                for line in iter(proc.stdout.readline, ""):
                    line = line.rstrip()
                    if not line:
                        continue
                    print(line, flush=True)
                    recent.append(line)
                    del recent[:-40]
            finally:
                proc.stdout.close()

        reader = threading.Thread(target=pump, daemon=True)
        reader.start()
        return PendingFetch(
            section,
            dest_dir,
            proc,
            reader,
            recent,
            time.monotonic() + self.cfg.network_deadline,
        )

    def download_section(self, section: Section, dest_dir: Path) -> list[Path]:
        ensure_dir(dest_dir)
        expected, pattern, total = self._section_fetch_plan(section)
        require_space(dest_dir, total + (64 << 20), f"download {section.label}")
        log(
            f"fetch {section.label}: {len(expected)} object(s), {human_bytes(total)} "
            f"(pattern={pattern})"
        )
        # fetch-asset.sh performs parallel range downloads for large objects and
        # has a hard deadline.  Use it for a single huge page as well; the old
        # code only parallelised multi-page sections, which made a 600MB
        # one-object env fallback as slow as a plain stream.
        fetched = False
        if self.cfg.fetch_asset.is_file():
            try:
                run(
                    [
                        "bash",
                        str(self.cfg.fetch_asset),
                        self.cfg.repo,
                        self.tag,
                        pattern,
                        str(dest_dir),
                    ],
                    timeout=self.cfg.network_deadline,
                    label=f"fetch {section.label}",
                )
                fetched = True
            except Exception as exc:  # noqa: BLE001 - fall through to exact downloads
                warn(f"parallel fetch for {section.label} failed: {exc}; retrying object by object")
        if not fetched:
            self._download_exact(list(expected), dest_dir)

        bad = self._check_section(section, dest_dir)
        if bad:
            # fetch-asset.sh can report success after a truncated range or a
            # stale page.  Retry just the damaged objects once with the exact
            # gh path; a second failure is a real integrity failure.
            warn(
                f"{section.label}: {len(bad)} object(s) failed verification after fetch "
                f"({'; '.join(reason for _, reason in bad[:3])}); retrying exact downloads"
            )
            self._download_exact([name for name, _ in bad], dest_dir)
            bad = self._check_section(section, dest_dir)
        if bad:
            detail = "; ".join(reason for _, reason in bad[:6])
            raise IntegrityError(f"{section.label}: downloaded objects are corrupt: {detail}")
        log(f"verified {section.label}: {len(section.parts)} object(s), {human_bytes(total)}")
        return [dest_dir / part.name for part in section.parts]

    def _download_exact(self, names: Sequence[str], dest_dir: Path) -> None:
        names = list(names)
        if not names:
            return
        with ThreadPoolExecutor(max_workers=min(6, len(names))) as pool:
            futures = {
                pool.submit(self.download_asset, name, dest_dir / name): name for name in names
            }
            for future in as_completed(futures):
                future.result()

    def _check_section(self, section: Section, dest_dir: Path) -> list[tuple[str, str]]:
        # R2943：SHA-256 是 CPU 密集但彼此独立的校验；并行算完再按 manifest 顺序
        # 汇总，既缩短恢复时间又不改变失败判定/报序。缺件、大小不符仍逐项 fail-closed。
        def check(part) -> tuple[str, str] | None:
            path = dest_dir / part.name
            if not path.is_file():
                return (part.name, f"{part.name}: missing")
            size = path.stat().st_size
            if size != part.bytes:
                return (part.name, f"{part.name}: size {size} != {part.bytes}")
            if sha256_file(path) != part.sha256:
                return (part.name, f"{part.name}: sha256 mismatch")
            return None

        bad_by_name: dict[str, tuple[str, str]] = {}
        if section.parts:
            with ThreadPoolExecutor(max_workers=min(6, len(section.parts))) as pool:
                futures = {pool.submit(check, part): part.name for part in section.parts}
                for future in as_completed(futures):
                    result = future.result()
                    if result is not None:
                        bad_by_name[futures[future]] = result
        return [bad_by_name[p.name] for p in section.parts if p.name in bad_by_name]

    # ---------------------------------------------------------------- publish
    def publish(
        self,
        manifest: Manifest,
        manifest_path: Path,
        assets: Sequence[Path],
        *,
        preuploaded: set[str] | None = None,
    ) -> None:
        """Upload the generation, manifest last.

        R3236: ``preuploaded`` lists objects the caller already transferred in
        the background while later sections were still being packed.  A name
        only counts when the remote listing shows the exact expected size; a
        missing or short object falls back to the normal upload.  Objects not
        in the set are always re-uploaded (the historical retry-authority
        rule), because generation-unique names make the only other reachable
        case a retry of the same generation.
        """
        self.ensure_release()
        self.refresh()
        remote = self.assets(refresh=True)
        done = preuploaded or set()
        to_upload: list[Path] = []
        for path in assets:
            remote_asset = remote.get(path.name)
            if remote_asset and remote_asset.size == path.stat().st_size:
                if path.name in done:
                    log(f"object already preuploaded: {path.name}")
                    continue
                # Generation-unique names make this only reachable on a retry
                # of the same generation.  Upload anyway so a same-size but
                # different body can never be inherited from a torn attempt.
                log(f"re-uploading {path.name} to make the retry authoritative")
            elif path.name in done:
                warn(f"preuploaded object is missing or short remotely: {path.name}; retrying")
            to_upload.append(path)
        if to_upload:
            log(
                f"uploading {len(to_upload)} object(s), "
                f"{human_bytes(sum(p.stat().st_size for p in to_upload))}"
            )
            jobs = max(1, min(8, int(os.environ.get("SNAPSHOT_UPLOAD_JOBS", "4"))))
            # R3228: `gh release upload` transfers files from one invocation
            # sequentially.  Batching several objects per call therefore kept
            # the upload on one connection; measured 1/2/4/8 worker processes
            # = 13.3/7.8/5.8/5.6s per GiB.  One object per invocation, with
            # `jobs` invocations in flight, is what parallelises the transfer.
            failures: list[tuple[str, Exception]] = []
            workers = min(jobs, len(to_upload))
            with ThreadPoolExecutor(max_workers=workers) as pool:
                futures = {
                    pool.submit(self._upload_batch, [path]): path for path in to_upload
                }
                for future in as_completed(futures):
                    try:
                        future.result()
                    except Exception as exc:  # noqa: BLE001
                        failures.append((futures[future].name, exc))
            if failures:
                names = ", ".join(name for name, _ in failures[:4])
                raise SnapshotError(
                    f"upload failed for {len(failures)} object(s) ({names}): "
                    f"{failures[0][1]}"
                )
        self._verify_remote_sizes(assets)
        # The manifest may also reference carried objects that were not part of
        # this upload.  Re-check every referenced name before publishing the
        # commit marker; a concurrent prune must not create a manifest pointing
        # at objects that no longer exist.
        self._verify_manifest_objects(manifest)
        # Manifest last.  Until this single small upload lands, readers cannot
        # discover the generation, so a torn upload is harmless.
        log(f"uploading manifest {manifest_path.name} (commit marker)")
        self._upload_batch([manifest_path])
        self._verify_remote_sizes([manifest_path])
        # Prove a reader can actually parse it before declaring success.
        self.fetch_manifest(manifest_path.name)
        self.refresh()

    def _verify_manifest_objects(self, manifest: Manifest) -> None:
        """Prove every object named by the manifest exists remotely.

        Uploaded (packed) objects were already size-checked, but carried
        sections reuse older generation objects.  Without this check a prune
        racing with the publisher could commit a manifest that references a
        deleted object, making the whole generation unreadable.
        """
        remote = self.assets(refresh=True)
        bad: list[str] = []
        for part in manifest.all_parts():
            asset = remote.get(part.name)
            if not asset:
                bad.append(f"{part.name}:missing")
            elif asset.size != part.bytes:
                bad.append(f"{part.name}:{asset.size}!={part.bytes}")
        if bad:
            raise SnapshotError(
                "manifest references missing/incomplete remote objects: "
                + ", ".join(bad[:8])
            )

    def _upload_batch(self, paths: Sequence[Path]) -> None:
        cmd = [
            "gh",
            "release",
            "upload",
            self.tag,
            "--repo",
            self.cfg.repo,
            "--clobber",
            *[str(p) for p in paths],
        ]
        last: Exception | None = None
        for attempt in range(1, 4):
            try:
                run(cmd, timeout=1800, label=f"upload {len(paths)} object(s)")
                return
            except Exception as exc:  # noqa: BLE001
                last = exc
                if attempt < 3:
                    warn(f"upload attempt {attempt}/3 failed: {exc}")
                    time.sleep(2 * attempt)
        raise SnapshotError(f"upload failed after 3 attempts: {last}")

    def _verify_remote_sizes(self, paths: Sequence[Path]) -> None:
        remote = self.assets(refresh=True)
        bad: list[str] = []
        for path in paths:
            asset = remote.get(path.name)
            if not asset:
                bad.append(f"{path.name}:missing")
            elif asset.size != path.stat().st_size:
                bad.append(f"{path.name}:{asset.size}!={path.stat().st_size}")
        if bad:
            # One retry for transient partial uploads before failing closed.
            warn(f"remote size mismatch after upload: {', '.join(bad[:6])}; retrying")
            self._upload_batch([p for p in paths if any(p.name == b.split(':', 1)[0] for b in bad)])
            remote = self.assets(refresh=True)
            bad = []
            for path in paths:
                asset = remote.get(path.name)
                if not asset or asset.size != path.stat().st_size:
                    bad.append(path.name)
            if bad:
                raise SnapshotError(f"remote objects incomplete after retry: {', '.join(bad[:8])}")

    # ------------------------------------------------------------------ prune
    def prune(self, keep: Sequence[Manifest]) -> None:
        keep_manifests = {manifest_asset_name(m.generation) for m in keep}
        keep_parts: set[str] = set()
        for manifest in keep:
            keep_parts.update(manifest.asset_names())
        assets = self.assets(refresh=True)
        now = time.time()
        grace = self.cfg.min_age_hours * 3600
        doomed: list[str] = []
        for name, asset in assets.items():
            if name in keep_manifests or name in keep_parts:
                continue
            if not (name.startswith("g") or name.startswith("snapshot.")):
                continue  # never touch legacy assets from this tool
            age = now - _parse_iso(asset.created_at) if asset.created_at else grace + 1
            if age < grace:
                continue
            doomed.append(name)
        if not doomed:
            log("prune: nothing to delete")
            return
        log(f"prune: deleting {len(doomed)} old object(s)/manifest(s), keeping {len(keep)} generation(s)")
        jobs = max(1, min(8, int(os.environ.get("SNAPSHOT_PRUNE_JOBS", "4"))))
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            futures = [
                pool.submit(
                    self._delete_asset,
                    name,
                )
                for name in doomed
            ]
            failures = 0
            for future in as_completed(futures):
                try:
                    future.result()
                except Exception as exc:  # noqa: BLE001 - pruning is best effort
                    failures += 1
                    warn(f"prune failed for one object: {exc}")
        if failures:
            warn(f"prune left {failures} object(s); they will be retried next round")
        self.refresh()

    def _delete_asset(self, name: str) -> None:
        proc = run(
            [
                "gh",
                "release",
                "delete-asset",
                self.tag,
                name,
                "--repo",
                self.cfg.repo,
                "-y",
            ],
            timeout=90,
            check=False,
        )
        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout or b"").decode("utf-8", "replace").strip()
            raise SnapshotError(f"delete {name} failed rc={proc.returncode}: {detail[-400:]}")

    # ---------------------------------------------------------------- legacy
    def legacy_meta(self, *, include_stage: bool = True) -> LegacyMeta | None:
        for asset in ("meta.json", "stage-meta.json"):
            if not include_stage and asset == "stage-meta.json":
                continue
            if asset not in self.assets():
                continue
            tmp = Path(tempfile.mkdtemp(prefix="snap-legacy-", dir=str(ensure_dir(self.cfg.state_dir))))
            path = tmp / asset
            try:
                self.download_asset(asset, path, timeout=60)
                data = json.loads(path.read_text(encoding="utf-8"))
            except Exception as exc:  # noqa: BLE001 - compatibility is best effort
                warn(f"legacy {self.tag}/{asset} unreadable: {exc}")
                continue
            finally:
                remove_tree(tmp)
            if not isinstance(data, dict):
                continue
            meta = LegacyMeta(tag=self.tag, data=data, asset=asset)
            raw = (
                (data.get("env") or {}).get("packed_at")
                or data.get("created_at")
                or ""
            )
            meta.epoch = _parse_iso(raw)
            return meta
        return None

    def legacy_asset_names(self, prefix: str) -> list[str]:
        return sorted(
            n
            for n in self.assets()
            if n.startswith(prefix) and re.fullmatch(rf"{re.escape(prefix)}[A-Za-z0-9._-]+", n)
        )

    def legacy_section_names(self, section: dict, prefixes: Sequence[str]) -> list[str]:
        """Return exactly the pages referenced by a legacy meta section.

        Old packages recorded `volumes`; when it is present, use it so stale
        pages from a failed larger upload can never be concatenated into the
        current generation.  A v1 manifest without `volumes` keeps the old
        `all matching assets` behaviour.
        """
        for prefix in prefixes:
            names = sorted(self.legacy_asset_names(prefix), key=_natural_key)
            if not names:
                continue
            volumes = int(section.get("volumes") or 0)
            if volumes > 0 and len(names) > volumes:
                names = names[:volumes]
            return names
        return []

    def fetch_legacy_parts(
        self,
        names: Sequence[str],
        expected_bytes: int,
        expected_sha: str,
        dest_dir: Path,
    ) -> list[Path]:
        ensure_dir(dest_dir)
        if not names:
            raise SnapshotError(f"{self.tag}: legacy section has no assets")
        pattern = names[0] if len(names) == 1 else names[0].rsplit(".", 1)[0] + "*"
        if self.cfg.fetch_asset.is_file():
            try:
                run(
                    [
                        "bash",
                        str(self.cfg.fetch_asset),
                        self.cfg.repo,
                        self.tag,
                        pattern,
                        str(dest_dir),
                    ],
                    timeout=self.cfg.network_deadline,
                    label=f"legacy fetch {self.tag}",
                )
            except Exception as exc:  # noqa: BLE001
                warn(f"legacy parallel fetch failed: {exc}; downloading exact names")
        for name in names:
            path = dest_dir / name
            if not path.is_file():
                self.download_asset(name, path)
        paths = [dest_dir / n for n in names]
        total = sum(p.stat().st_size for p in paths)
        if expected_bytes and total != expected_bytes:
            raise IntegrityError(
                f"{self.tag}: legacy package size mismatch ({total} != {expected_bytes})"
            )
        if expected_sha:
            import hashlib

            h = hashlib.sha256()
            for path in paths:
                with open(path, "rb") as fh:
                    for block in iter(lambda: fh.read(8 << 20), b""):
                        h.update(block)
            if h.hexdigest() != expected_sha:
                raise IntegrityError(f"{self.tag}: legacy package sha256 mismatch")
        return paths
