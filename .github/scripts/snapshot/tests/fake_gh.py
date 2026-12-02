#!/usr/bin/env python3
"""Offline `gh` stand-in used by the snapshot tests.

The snapshot code talks to GitHub only through `gh release ...` and
`gh api ...`; this script implements just enough of that surface on top of a
temporary directory.  Set FAKE_GH_STATE to the directory that holds it.

Layout:
    $FAKE_GH_STATE/registry.json          {"next_id": N, "releases": {"repo/tag": id}}
    $FAKE_GH_STATE/assets/<repo>/<tag>/<asset>
"""
from __future__ import annotations

import fnmatch
import json
import os
import shutil
import sys
import time
from pathlib import Path


def state_root() -> Path:
    root = os.environ.get("FAKE_GH_STATE")
    if not root:
        print("fake gh: FAKE_GH_STATE is not set", file=sys.stderr)
        raise SystemExit(2)
    return Path(root)


def registry_path() -> Path:
    return state_root() / "registry.json"


def load_registry() -> dict:
    path = registry_path()
    if not path.is_file():
        return {"next_id": 1, "releases": {}}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        data = {}
    data.setdefault("next_id", 1)
    data.setdefault("releases", {})
    return data


def save_registry(data: dict) -> None:
    path = registry_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".tmp{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def assets_dir(repo: str, tag: str) -> Path:
    return state_root() / "assets" / repo.replace("/", "__") / tag


def ensure_release(repo: str, tag: str) -> int:
    data = load_registry()
    key = f"{repo}/{tag}"
    if key in data["releases"]:
        return int(data["releases"][key])
    rid = int(data["next_id"])
    data["releases"][key] = rid
    data["next_id"] = rid + 1
    save_registry(data)
    assets_dir(repo, tag).mkdir(parents=True, exist_ok=True)
    return rid


def release_by_id(rid: int) -> tuple[str, str] | None:
    data = load_registry()
    for key, value in data["releases"].items():
        if int(value) == int(rid):
            repo, tag = key.rsplit("/", 1)
            return repo, tag
    return None


def repo_from_args(args: list[str]) -> str:
    for i, value in enumerate(args):
        if value == "--repo" and i + 1 < len(args):
            return args[i + 1]
        if value.startswith("--repo="):
            return value.split("=", 1)[1]
    return os.environ.get("FAKE_GH_REPO", "fake/repo")


def asset_items(repo: str, tag: str) -> list[dict]:
    folder = assets_dir(repo, tag)
    out: list[dict] = []
    if not folder.is_dir():
        return out
    for path in sorted(folder.iterdir()):
        if not path.is_file():
            continue
        st = path.stat()
        out.append(
            {
                "name": path.name,
                "size": st.st_size,
                "id": st.st_ino % 1_000_000_000,
                "created_at": time.strftime(
                    "%Y-%m-%dT%H:%M:%SZ", time.gmtime(st.st_mtime)
                ),
            }
        )
    return out


def release_json(repo: str, tag: str, rid: int) -> dict:
    return {
        "id": rid,
        "tag_name": tag,
        "name": tag,
        "html_url": f"https://example.invalid/{repo}/releases/tag/{tag}",
        "assets": asset_items(repo, tag),
    }


def cmd_api(args: list[str]) -> int:
    path = ""
    jq = ""
    for i, value in enumerate(args):
        if value.startswith("repos/"):
            path = value
        elif value == "--jq" and i + 1 < len(args):
            jq = args[i + 1]
    if not path:
        print("fake gh: unsupported api call", file=sys.stderr)
        return 1
    path = path.split("?", 1)[0]
    parts = path.split("/")
    # repos/<owner>/<repo>/...
    if len(parts) < 4 or parts[0] != "repos":
        return 1
    repo = "/".join(parts[1:3])
    rest = "/".join(parts[3:])
    if rest.startswith("releases/tags/"):
        tag = rest.split("/", 2)[2]
        rid = ensure_release(repo, tag)
        if "--jq" in args and ".assets" in jq and "@tsv" in jq:
            # fetch-asset.sh asks for the exact (name, id, size) table.
            for asset in asset_items(repo, tag):
                print(f"{asset['name']}\t{asset['id']}\t{asset['size']}")
            return 0
        print(json.dumps(release_json(repo, tag, rid)))
        return 0
    if rest.startswith("releases/") and rest.endswith("/assets"):
        rid_raw = rest.split("/")[1]
        found = release_by_id(int(rid_raw)) if rid_raw.isdigit() else None
        if found is None:
            print("fake gh: release not found", file=sys.stderr)
            return 1
        repo, tag = found
        print(json.dumps(asset_items(repo, tag)))
        return 0
    if rest == "commits/env-sync":
        date = os.environ.get("FAKE_GH_ENV_SYNC_DATE", "")
        if not date:
            print("fake gh: branch not found", file=sys.stderr)
            return 1
        print(
            json.dumps(
                {
                    "sha": os.environ.get("FAKE_GH_ENV_SYNC_SHA", "0" * 40),
                    "commit": {"committer": {"date": date}},
                }
            )
        )
        return 0
    # Contents API is only used for token rescue; an empty list is harmless.
    if "/contents/" in rest:
        print("[]")
        return 0
    print(f"fake gh: unsupported api path {path}", file=sys.stderr)
    return 1


def cmd_release(args: list[str], repo: str) -> int:
    if not args:
        return 1
    action = args[0]
    args = args[1:]
    if action == "create":
        tag = args[0]
        ensure_release(repo, tag)
        return 0
    if action == "upload":
        tag = args[0]
        ensure_release(repo, tag)
        folder = assets_dir(repo, tag)
        folder.mkdir(parents=True, exist_ok=True)
        fail_glob = os.environ.get("FAKE_GH_FAIL_UPLOAD", "")
        i = 1
        while i < len(args):
            value = args[i]
            if value in ("--repo", "-R"):
                i += 2
                continue
            if value.startswith("-"):
                i += 1
                continue
            src = Path(value)
            if not src.is_file():
                print(f"fake gh: no such file {src}", file=sys.stderr)
                return 1
            if fail_glob and fnmatch.fnmatch(src.name, fail_glob):
                print(f"fake gh: injected upload failure for {src.name}", file=sys.stderr)
                return 1
            tmp = folder / f".{src.name}.tmp{os.getpid()}"
            shutil.copyfile(src, tmp)
            os.replace(tmp, folder / src.name)
            i += 1
        return 0
    if action == "download":
        tag = args[0]
        pattern = ""
        dest = ""
        i = 1
        while i < len(args):
            value = args[i]
            if value in ("--pattern", "-p") and i + 1 < len(args):
                pattern = args[i + 1]
                i += 2
                continue
            if value in ("--dir", "-D") and i + 1 < len(args):
                dest = args[i + 1]
                i += 2
                continue
            i += 1
        folder = assets_dir(repo, tag)
        if not folder.is_dir() or not dest:
            print("fake gh: release not found", file=sys.stderr)
            return 1
        if pattern == "snapshot.*.json" and os.environ.get("FAKE_GH_FAIL_BULK") == "1":
            # Emulate a bulk transfer that dies mid-file: stage a truncated
            # newest manifest, then fail.  The caller must not parse it.
            dest_path = Path(dest)
            dest_path.mkdir(parents=True, exist_ok=True)
            names = sorted(
                p.name for p in folder.iterdir() if p.is_file() and fnmatch.fnmatch(p.name, pattern)
            )
            if names:
                (dest_path / names[-1]).write_text("{truncated", encoding="utf-8")
            print("fake gh: injected bulk manifest failure", file=sys.stderr)
            return 1
        dest_path = Path(dest)
        dest_path.mkdir(parents=True, exist_ok=True)
        names = [p.name for p in folder.iterdir() if p.is_file()]
        selected = [n for n in names if fnmatch.fnmatch(n, pattern or "*")]
        if not selected:
            print(f"fake gh: no asset matches {pattern!r}", file=sys.stderr)
            return 1
        for name in selected:
            shutil.copyfile(folder / name, dest_path / name)
        return 0
    if action == "delete-asset":
        tag = args[0]
        name = args[1]
        path = assets_dir(repo, tag) / name
        try:
            path.unlink()
        except FileNotFoundError:
            print(f"fake gh: no asset {name}", file=sys.stderr)
            return 1
        return 0
    if action == "view":
        tag = args[0]
        data = load_registry()
        key = f"{repo}/{tag}"
        if key not in data["releases"]:
            print("fake gh: release not found", file=sys.stderr)
            return 1
        print(json.dumps(release_json(repo, tag, int(data["releases"][key]))))
        return 0
    print(f"fake gh: unsupported release action {action}", file=sys.stderr)
    return 1


def main(argv: list[str]) -> int:
    if not argv:
        return 1
    repo = repo_from_args(argv)
    if argv[0] == "api":
        return cmd_api(argv[1:])
    if argv[0] == "release":
        return cmd_release(argv[1:], repo)
    if argv[0] == "repo" and len(argv) > 1 and argv[1] == "view":
        if os.environ.get("FAKE_GH_PRIVATE", "1") == "1":
            print("true")
            return 0
        print("false")
        return 0
    print(f"fake gh: unsupported command {argv[0]}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
