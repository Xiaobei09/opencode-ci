"""Runtime configuration for snapshot v3.

Every knob is an environment variable so the GitHub workflow can override it
without editing code.  Defaults are deliberately conservative: correctness and
fail-closed behaviour win over saving a few seconds.
"""

from __future__ import annotations

import os
import sys
from dataclasses import dataclass, field
from pathlib import Path

from .util import env_flag, parse_size, timeout_value


def _workspace() -> Path:
    raw = os.environ.get("GITHUB_WORKSPACE") or os.getcwd()
    return Path(raw)


@dataclass(frozen=True)
class Config:
    home: Path
    sessions_dir: Path
    targets_dir: Path
    repo: str
    tag: str
    fallback_tag: str
    split_size: int
    state_dir: Path
    keep_generations: int
    min_age_hours: float
    env_max_age_hours: float
    env_full_capture: str
    env_sync_enabled: bool
    env_sync_max_age_min: int
    # R3255: a branch tip that is only seconds newer than the release is the
    # normal run-end ordering (release packed first, branch commit last).
    # Preferring it costs a multi-GB clone for no meaningful freshness.  The
    # branch must beat the release by more than this window to justify it.
    env_sync_prefer_release_window_s: int
    clone_timeout: float
    seed_fetch_timeout: float
    clone_attempts: int
    seed_dir: Path | None
    env_sync_origin: str
    network_deadline: float
    restore_env_deadline: float
    restore_targets_deadline: float
    allow_stale_release: bool
    allow_public: bool
    workspace: Path
    scripts_dir: Path
    fetch_asset: Path
    extra: dict[str, str] = field(default_factory=dict)

    @classmethod
    def from_env(cls, **overrides) -> "Config":
        env = os.environ
        home = Path(overrides.get("home") or env.get("HOME") or Path.home())
        sessions = Path(
            overrides.get("sessions_dir")
            or env.get("SESSIONS_DIR")
            or home / "work" / "sessions"
        )
        targets = Path(
            overrides.get("targets_dir")
            or env.get("TARGETS_DIR")
            or home / "work" / "targets"
        )
        workspace = Path(overrides.get("workspace") or _workspace())
        scripts = Path(overrides.get("scripts_dir") or workspace / ".github" / "scripts")
        state = Path(env.get("SNAPSHOT_STATE_DIR") or "/tmp/opencode/snapshot")
        repo = env.get("SESSIONS_REPO") or "Hi0721yep/ocs"
        tag = env.get("SNAPSHOT_TAG") or env.get("ENV_TAG") or "env"
        fallback = env.get("SESSIONS_FALLBACK_TAG") or "env-safe"
        split = parse_size(env.get("SNAPSHOT_SPLIT_SIZE") or env.get("SPLIT_SIZE") or "256m")
        # GitHub's per-asset hard limit is 2 GiB.  Keep a generous margin so
        # the manifest/last-page logic can never produce an upload that GitHub
        # rejects after minutes of transfer.
        if split > 1536 * 1024 * 1024:
            split = 1536 * 1024 * 1024
        keep = int(env.get("SNAPSHOT_KEEP_GENERATIONS") or "2")
        keep = max(1, min(keep, 6))
        min_age = float(env.get("SNAPSHOT_PRUNE_GRACE_HOURS") or "1")
        env_age = float(env.get("SNAPSHOT_ENV_MAX_AGE_HOURS") or "24")
        full = (env.get("SNAPSHOT_ENV_FULL_CAPTURE") or "auto").strip().lower()
        if full not in ("auto", "always", "never"):
            full = "auto"
        # ENV_SYNC_SEED=0 is the documented rollback switch from the previous
        # implementation; keep it working even though the seed helper itself
        # moved to Python.
        seed_enabled = env_flag("ENV_SYNC_SEED", True)
        seed = (
            Path(env.get("ENV_SYNC_SEED_DIR") or "/tmp/opencode/env-sync-repo")
            if seed_enabled
            else None
        )
        # A shallow clone of the live env-sync branch took 166s on a healthy
        # runner; 180s left no headroom, and one polluted branch tree pushed
        # every clone past the limit.  300s keeps two attempts inside the
        # 720s restore deadline while tolerating normal branch growth.
        clone_timeout = timeout_value(
            "ENV_SYNC_CLONE_TIMEOUT",
            timeout_value("ENV_SYNC_SEED_CLONE_TIMEOUT", 300),
        )
        cfg = cls(
            home=home,
            sessions_dir=sessions,
            targets_dir=targets,
            repo=repo,
            tag=tag,
            fallback_tag=fallback,
            split_size=split,
            state_dir=state,
            keep_generations=keep,
            min_age_hours=max(0.0, min_age),
            env_max_age_hours=max(0.0, env_age),
            env_full_capture=full,
            env_sync_enabled=not env_flag("SNAPSHOT_DISABLE_ENV_SYNC", False),
            env_sync_max_age_min=int(env.get("ENV_SYNC_MAX_AGE_MIN") or "1440"),
            env_sync_prefer_release_window_s=max(
                0, int(env.get("ENV_SYNC_PREFER_RELEASE_WINDOW_S") or "120")
            ),
            clone_timeout=clone_timeout,
            # The incremental fetch only transfers the delta; keep the tighter
            # historical bound instead of inheriting the full-clone timeout.
            seed_fetch_timeout=timeout_value("ENV_SYNC_SEED_FETCH_TIMEOUT", 60),
            clone_attempts=max(1, int(env.get("ENV_SYNC_CLONE_ATTEMPTS") or "2")),
            seed_dir=seed,
            # Resolve once: the origin must stay stable even when the caller
            # later mutates the process environment (tests, wrappers).  The
            # SEED_ORIGIN name is the historical spelling used by the old seed
            # helper and by operator runbooks.
            env_sync_origin=env.get("ENV_SYNC_ORIGIN")
            or env.get("ENV_SYNC_SEED_ORIGIN")
            or f"https://github.com/{repo}.git",
            network_deadline=timeout_value("SNAPSHOT_NETWORK_DEADLINE", 600),
            restore_env_deadline=timeout_value("RESTORE_ENV_DEADLINE", 720),
            restore_targets_deadline=timeout_value("RESTORE_TARGETS_DEADLINE", 480),
            allow_stale_release=env_flag("ENV_ALLOW_STALE_RELEASE", False),
            allow_public=env_flag("ENV_SNAPSHOT_ALLOW_PUBLIC", False)
            or env_flag("ENV_SYNC_ALLOW_PUBLIC", False),
            workspace=workspace,
            scripts_dir=scripts,
            fetch_asset=scripts / "fetch-asset.sh",
            extra={k: v for k, v in env.items() if k.startswith("SNAPSHOT_")},
        )
        return cfg

    def path(self, name: str) -> Path:
        return self.state_dir / name

    @property
    def release_url(self) -> str:
        return f"https://github.com/{self.repo}/releases/tag/{self.tag}"

    def summary(self) -> str:
        return (
            f"repo={self.repo} tag={self.tag} split={self.split_size} "
            f"home={self.home} sessions={self.sessions_dir} targets={self.targets_dir}"
        )


def main_config() -> Config:
    cfg = Config.from_env()
    # Keep Python's default stdout unbuffered enough for the GitHub log to show
    # progress while a 500 MiB archive is being written.
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(line_buffering=True)
    return cfg
