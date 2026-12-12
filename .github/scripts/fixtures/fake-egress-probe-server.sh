#!/usr/bin/env bash
# R3787: shared offline stub for egress-probe-server.sh.
# Sourced/copied only by tests; never shipped as a runtime helper.
#
# Env contract (all optional):
#   SERVER_ENV           capture EGRESS_PROBE_REQUEST_TIMEOUT_MS here
#   EGRESS_PROBE_DIR     write server.pid here
#   FAKE_START_RC        exit code for `start` (default 0)
#   FAKE_READY_RC        exit code for `ready` (default 0)
#   STOPPED              append "stop" here when `stop` runs
set -u

case "${1:-start}" in
  start)
    if [ -n "${SERVER_ENV:-}" ]; then
      printf 'req_timeout_ms=%s\n' "${EGRESS_PROBE_REQUEST_TIMEOUT_MS:-}" > "$SERVER_ENV"
    fi
    if [ -n "${EGRESS_PROBE_DIR:-}" ]; then
      mkdir -p "$EGRESS_PROBE_DIR"
      printf '%s\n' "$$" > "$EGRESS_PROBE_DIR/server.pid"
    fi
    exit "${FAKE_START_RC:-0}"
    ;;
  ready)
    exit "${FAKE_READY_RC:-0}"
    ;;
  stop)
    if [ -n "${STOPPED:-}" ]; then
      printf 'stop\n' >> "$STOPPED"
    fi
    if [ -n "${EGRESS_PROBE_DIR:-}" ]; then
      rm -f "$EGRESS_PROBE_DIR/server.pid"
    fi
    exit 0
    ;;
esac
exit 0
