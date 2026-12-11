#!/usr/bin/env python3
"""Merge committed provider aliases into the live OpenCode config.

`$HOME/.config/opencode/opencode.json` is restored state (release/env-sync), not
tracked by the sessions repo, so provider aliases declared in this CI repo's
`opencode.json` never reach the host by themselves. `run-opencode.sh` calls this
once per round, before the host starts:

    merge-provider-aliases.py <repo-config> <live-config> <provider> <port>

The merge is deliberately narrow:
  * only `providers` is copied; permissions/websearch in the live file win;
  * the selected alias's `settings.baseURL` is pinned to the gateway port used
    by this round (other aliases keep what the repo declared);
  * an unreadable/invalid live config is left untouched (fail closed);
  * writes are atomic and mode 0600.

No network, no secrets: the file only carries public provider metadata.
"""
import json
import os
import sys
import tempfile


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def main(argv):
    if len(argv) != 5:
        print("usage: merge-provider-aliases.py <repo> <live> <provider> <port>", file=sys.stderr)
        return 64
    repo_path, live_path, provider, port_s = argv[1:]
    try:
        port = int(port_s)
    except ValueError:
        print(f"invalid gateway port: {port_s!r}", file=sys.stderr)
        return 64
    if not (1 <= port <= 65535):
        print(f"invalid gateway port: {port}", file=sys.stderr)
        return 64

    try:
        repo = load(repo_path)
    except (OSError, json.JSONDecodeError) as exc:
        # Nothing declared: not an error, the canonical lane stays alone.
        print(f"provider aliases: skip repo config ({exc})", file=sys.stderr)
        return 0
    providers = repo.get("providers") if isinstance(repo, dict) else None
    if not isinstance(providers, dict) or not providers:
        return 0

    try:
        live = load(live_path)
        if not isinstance(live, dict):
            raise ValueError("live config is not an object")
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"provider aliases: refuse to rewrite unreadable live config ({exc})", file=sys.stderr)
        return 1

    merged = dict(live)
    live_providers = live.get("providers")
    merged_providers = dict(live_providers) if isinstance(live_providers, dict) else {}
    merged_providers.update(providers)
    target = merged_providers.get(provider)
    if isinstance(target, dict):
        settings = target.get("settings")
        if not isinstance(settings, dict):
            settings = {}
        settings = dict(settings)
        settings["baseURL"] = f"http://127.0.0.1:{port}/inference/openai/v1"
        target = dict(target)
        target["settings"] = settings
        merged_providers[provider] = target
    merged["providers"] = merged_providers

    fd, tmp = tempfile.mkstemp(prefix=".opencode.json.", dir=os.path.dirname(os.path.abspath(live_path)))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(merged, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, live_path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    print(f"provider aliases: merged {', '.join(sorted(providers))} (port={port})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
