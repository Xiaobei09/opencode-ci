# shellcheck shell=bash
# OpenCode session DB fixtures. Schema variants live here so tests do not
# repeat CREATE TABLE blocks; scenario rows stay in the test.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

# fx_session_db <path> [full|progress|gap|activity|min|legacy|auth]
#   full     : session_v2(5 cols) + session_message(6 cols)   (bot activity)
#   progress : no-progress-check schema incl. session_part
#   gap      : step-gap-probe schema incl. kv
#   activity : session_v2(id, model)                          (recovery)
#   min      : session_message(id)                            (backup payload)
#   legacy   : session_message(data)                          (snapshot refs)
fx_session_db() {
  local db="${1:?fx_session_db: db path}" kind="${2:-full}"
  fx_dir "$(dirname "$db")" || return 1
  rm -f "$db"
  case "$kind" in
    full)
      sqlite3 "$db" '
        CREATE TABLE session_v2 (
          id TEXT, time_busy INTEGER, time_idle INTEGER,
          time_updated INTEGER, time_archived INTEGER);
        CREATE TABLE session_message (
          id TEXT, session_id TEXT, type TEXT,
          time_created INTEGER, time_updated INTEGER, data TEXT);' ;;
    progress)
      sqlite3 "$db" '
        create table session_v2 (id text primary key, time_busy integer, time_idle integer);
        create table session_message (id text primary key, session_id text, type text,
                                      time_created integer, time_updated integer);
        create table session_part (id text primary key, message_id text, type text,
                                   data text, time_updated integer);' ;;
    gap)
      sqlite3 "$db" '
        create table session_message(id text primary key, session_id text not null,
          type text not null, seq int not null, time_created int not null,
          time_updated int not null, data text not null);
        create table session_part(message_id text not null, session_id text not null,
          ordinal int not null, type text not null, call_id text,
          time_created int not null, time_updated int not null, data text not null,
          primary key(message_id, ordinal));
        create table kv(key text primary key, value text, time_created int, time_updated int);' ;;
    activity)
      sqlite3 "$db" 'create table session_v2 (id text primary key, model text)' ;;
    min)
      sqlite3 "$db" 'create table session_message (id text primary key)' ;;
    legacy)
      sqlite3 "$db" 'create table session_message (id text primary key, data text)' ;;
    auth)
      sqlite3 "$db" 'create table session_message (id text, time_created integer, data text)' ;;
    *)
      fx_die "unknown session db variant: $kind"; return 2 ;;
  esac
}

# fx_session_sql <db> <sql...>
# For one-off schemas/queries; creates the parent directory first.
fx_session_sql() {
  local db="${1:?fx_session_sql: db path}"
  shift
  fx_dir "$(dirname "$db")" || return 1
  sqlite3 "$db" "$*"
}
