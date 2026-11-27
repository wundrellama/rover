#!/usr/bin/env bash
# Build a fresh Rover test pier, ready for bin/event-test.sh.
#
# bin/event-test.sh tests a PREPARED ship. It does not build one. Without this
# script the only way to run the battery is to reuse a pier a previous run
# already filled, and accumulated photos change the result: a pier that passes
# on its second run can kill the ship on its fifth, because fixture 86 builds
# the whole export archive in ship memory and that archive grows with every run.
#
#   usage: bin/build-test-pier.sh <pier-dir> <http-port> <ames-port> [loom]
#
# STANDING RULE: boot every pier with --loom 33 or 34. The default loom is too
# small for work this project does in ship memory. Fixture 86 builds the whole
# export archive there, and that archive grows with every battery run: a pier
# booted without a loom flag died at 368 MB after four runs, taking eight
# fixtures down with it. 33 is the default here; pass 34 for a large corpus.
#
# The pier directory must not exist. The script leaves ~bel running there with
# a live conn.sock, the pinned Obelisk desk and this worktree's Rover desk
# installed, and %storage pointed at the bucket.
#
# THE TEMPLATE. By default the pier is a COPY of a stopped template pier. The
# script boots the template from the brass pill one time, installs both desks,
# and stops the ship. Each later run copies the stopped template and starts the
# copy, which takes seconds and not minutes. No battery has run on a copy, so
# it is a fresh pier. A copy of a stopped fake pier is the start of a test run
# and nothing else: it is not a backup, and it never restores a failed run.
#
# The key of a template is a hash of all that goes into it: the urbit binary,
# the pill, the loom, the pinned Obelisk desk, this worktree's Rover desk, the
# bucket settings and this script. A change to one of them makes a new
# template, so a changed file never meets an old one.
#
#   ROVER_PIER_FRESH=1     boot the pier from the pill itself, with no template
#   ROVER_PIER_TEMPLATES   the templates folder
#                          (default ~/Projects/urbit/.pier-templates-rover).
#                          Never on /tmp, which is memory on this host.
#
# THE MARKER. Each template and each copy holds the file .rover-fake-pier. A
# started copy has no -F on its command line, so the marker is what says that
# a pier is a fake of this script. The script removes a folder only when it
# holds the marker and no urbit process names it.
set -uo pipefail

PIER="${1:?pier directory}"
HTTP="${2:?http port}"
AMES="${3:?ames port}"
LOOM="${4:-33}"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
URBIT="$HOME/workspace/urbit/bin/urbit"
PILL="$HOME/Projects/urbit/pills/brass-408k-1.pill"
OBELISK="$HOME/Projects/urbit/pins/obelisk-fresh/desk"
SESSION="$(basename "$PIER")"
TEMPLATES="${ROVER_PIER_TEMPLATES:-$HOME/Projects/urbit/.pier-templates-rover}"
MARK=.rover-fake-pier
KEEP=2
SOCK_TAIL=/.urb/conn.sock
PROMPT='^~bel:dojo> *$'

# The shared local RustFS the battery's S3 fixtures write to. Override in the
# environment when the bucket lives somewhere else.
S3_ENDPOINT="${ROVER_S3_ENDPOINT:-http://localhost:9200}"
S3_BUCKET="${ROVER_S3_BUCKET:-rover-attachments}"
S3_REGION="${ROVER_S3_REGION:-us-east-1}"
S3_KEY="${ROVER_S3_KEY:-roverm8key}"
S3_SECRET="${ROVER_S3_SECRET:-roverm8secret123}"

die() { echo "build-test-pier: $*" >&2; exit 1; }

[ -e "$PIER" ] && die "$PIER already exists; this script builds a FRESH pier"
[ -x "$URBIT" ] || die "no urbit binary at $URBIT"
[ -f "$PILL" ] || die "no pill at $PILL"
[ -d "$OBELISK" ] || die "no pinned Obelisk desk at $OBELISK"
command -v click >/dev/null || PATH="$HOME/workspace/urbit/bin:$PATH"
command -v click >/dev/null || die "click is not on PATH"

PIER="$(mkdir -p "$(dirname "$PIER")" && cd "$(dirname "$PIER")" && pwd)/$(basename "$PIER")"

# A Unix socket path holds at most 107 bytes. A longer one fails late: the
# ship boots, and click prints nothing.
sock_fits() { [ $((${#1} + ${#SOCK_TAIL})) -le 107 ]; }

# The urbit processes whose command line names this pier exactly.
pier_pids() {
  local pid arg
  for pid in $(pgrep -x urbit); do
    while IFS= read -r -d '' arg; do
      if [ "$arg" = "$1" ]; then
        echo "$pid"
        break
      fi
    done 2>/dev/null <"/proc/$pid/cmdline"
  done
}

wait_sock() {  # <pier> <tries> <seconds between tries>
  local _
  for _ in $(seq 1 "$2"); do
    [ -S "$1/.urb/conn.sock" ] && return 0
    sleep "$3"
  done
  return 1
}

wait_view() {  # <http port>
  local _ code
  for _ in $(seq 1 40); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://localhost:$1/apps/rover/view")"
    # 303 is the auth fence, which means the agent is installed and serving.
    [ "$code" = 303 ] && return 0
    sleep 10
  done
  return 1
}

# Boot ~bel from the pill at <pier> and install both desks. This is the whole
# build of a pier with no template, and it is also how a template is made.
build_fresh() {  # <pier> <tmux session> <http port> <ames port>
  local PIER="$1" SESSION="$2" HTTP="$3" AMES="$4"

  echo "build-test-pier: booting ~bel at $PIER (http $HTTP, ames $AMES, loom $LOOM)"
  tmux kill-session -t "$SESSION" 2>/dev/null
  tmux new-session -d -s "$SESSION" -x 200 -y 50 \
    "script -qfc '$URBIT -F bel -B $PILL --loom $LOOM --http-port $HTTP -p $AMES -c $PIER' /dev/null"

  wait_sock "$PIER" 120 5 || die "no conn.sock after 10 minutes"
  sleep 20

  dojo() { tmux send-keys -t "$SESSION" "$1" Enter; sleep "${2:-5}"; }

  echo "build-test-pier: mirroring the pinned Obelisk desk"
  # `|merge` alone leaves the desk unmounted, and `|commit` on an unmounted desk
  # answers "kiln: desk not live". Mount first, THEN copy, THEN commit. The
  # empty-directory sweep has to run after the copy, not before it: a stale empty
  # app/debug/ makes Gall try to compile /app//hoon.
  dojo '|merge %obelisk our %base' 12
  dojo '|mount %obelisk' 12
  rm -rf "$PIER/obelisk"/* 2>/dev/null
  cp -r "$OBELISK"/* "$PIER/obelisk/"
  find "$PIER/obelisk" -type d -empty -delete
  dojo '|commit %obelisk' 40
  # A freshly merged desk installs SUSPENDED. `|start` cannot wake it and Rover
  # then logs "gall: not running %obelisk yet" on every watch and poke, which
  # surfaces as fixture 1 failing with a gateway timeout. `|revive` is the arm
  # that boots the agents on a suspended desk.
  dojo '|revive %obelisk' 45

  echo "build-test-pier: mirroring the Rover desk from $REPO"
  dojo '|merge %rover our %base' 10
  dojo '|mount %rover' 8
  rm -rf "$PIER/rover"/* 2>/dev/null
  cp -r "$REPO/desk"/* "$PIER/rover/"
  find "$PIER/rover" -type d -empty -delete
  dojo '|commit %rover' 30
  dojo '|install our %rover' 25

  echo "build-test-pier: pointing %storage at the local RustFS bucket"
  # Fixture 100 tests the S3 backend end to end and answers HTTP 409
  # (storage-unconfigured) on a pier that has no bucket. A pier is not ready for
  # the battery until Rover reports the s3 backend available.
  local poke
  for poke in \
    "[%set-endpoint '$S3_ENDPOINT']" \
    "[%set-access-key-id '$S3_KEY']" \
    "[%set-secret-access-key '$S3_SECRET']" \
    "[%add-bucket '$S3_BUCKET']" \
    "[%set-current-bucket '$S3_BUCKET']" \
    "[%set-region '$S3_REGION']" ; do
    dojo ":storage &storage-action $poke" 3
  done

  echo "build-test-pier: waiting for the agent to answer"
  wait_view "$HTTP" || die "the Rover view never answered on port $HTTP"
}

# One click thread on <pier>. The answer is the last line that click prints.
thread() {  # <pier> <hoon>
  local file out
  file="$(mktemp "$TEMPLATES/.thread.XXXXXX.hoon")"
  printf '%s\n' "$2" >"$file"
  out="$(click -k -i "$file" "$1" 2>/dev/null | tail -1)"
  rm -f "$file"
  printf '%s\n' "$out"
}

# Stop the ship of <pier>. Ctrl-d goes only to a dojo prompt: one that arrives
# while the ship still works can end in a loom fault.
stop_ship() {  # <pier> <tmux session>
  local _ last=''
  for _ in $(seq 1 120); do
    last="$(tmux capture-pane -p -t "=$2:" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1)"
    [[ "$last" =~ $PROMPT ]] && break
    sleep 1
  done
  [[ "$last" =~ $PROMPT ]] || die "no dojo prompt in the session $2; the ship still runs at $1"
  tmux send-keys -t "=$2:" C-d
  for _ in $(seq 1 120); do
    [ -z "$(pier_pids "$1")" ] && return 0
    sleep 1
  done
  die "the ship at $1 did not stop"
}

# Remove a template or the work folder of a make. The marker is the rule: with
# no marker, or with a process that names the pier, the folder stays.
remove_marked() {  # <template> or <work folder, whose pier is at p>
  local pier="$1"
  [ -d "$1/p" ] && pier="$1/p"
  [ -f "$1/$MARK" ] || return 1
  [ -z "$(pier_pids "$pier")" ] || return 1
  case "$1" in
    "$TEMPLATES"/?*) rm -rf -- "$1" ;;
    *) return 1 ;;
  esac
}

tree_hash() {
  (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) | sha256sum
}

template_key() {
  {
    echo "ship=bel loom=$LOOM"
    sha256sum <"$URBIT"
    sha256sum <"$PILL"
    tree_hash "$OBELISK"
    tree_hash "$REPO/desk"
    echo "$S3_ENDPOINT $S3_BUCKET $S3_REGION $S3_KEY $S3_SECRET"
    sha256sum <"$0"
  } | sha256sum | cut -c1-12
}

free_port() {  # <udp|tcp>: a free loopback port, which the kernel picks
  python3 -c '
import socket, sys
kind = socket.SOCK_DGRAM if sys.argv[1] == "udp" else socket.SOCK_STREAM
s = socket.socket(socket.AF_INET, kind)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])' "$1"
}

# Make the template of this key when it is missing. There is one lock for each
# key, so two runs that need the same template make it one time.
ensure_template() {  # sets TEMPLATE
  local key work old pid n=0 started="$SECONDS"
  mkdir -p "$TEMPLATES" || die "cannot make $TEMPLATES"
  key="$(template_key)"
  TEMPLATE="$TEMPLATES/bel-$key"
  exec 9>"$TEMPLATES/.lock-$key"
  flock 9
  if [ -f "$TEMPLATE/$MARK" ]; then
    flock -u 9
    return 0
  fi

  # A make that died left a work folder. Its name ends in the pid of that make.
  for old in "$TEMPLATES"/.mk-"$key"-*; do
    [ -d "$old" ] || continue
    pid="${old##*-}"
    kill -0 "$pid" 2>/dev/null && continue
    remove_marked "$old" || die "an old make is at $old and its ship can still run; stop it and remove the folder"
  done

  work="$TEMPLATES/.mk-$key-$$"
  sock_fits "$work/p" || die "the path $work/p is too long for a conn.sock"
  mkdir "$work" || die "cannot make $work"
  : >"$work/$MARK"
  echo "build-test-pier: no template of key $key, so this run makes one from the pill"
  build_fresh "$work/p" "rt-bel-$key" "$(free_port tcp)" "$(free_port udp)"
  stop_ship "$work/p" "rt-bel-$key"
  rm -f "$work/p/.vere.lock" "$work/p/.http.ports" "$work/p/.urb/conn.sock"
  printf 'ship=bel\nkind=template\nkey=%s\nloom=%s\nmade=%s\n' \
    "$key" "$LOOM" "$(date -Is)" >"$work/p/$MARK"
  mv "$work/p" "$TEMPLATE" || die "cannot move the template into place"
  rm -f "$work/$MARK"
  rmdir "$work"
  echo "build-test-pier: made the template $TEMPLATE in $((SECONDS - started)) s"

  # Keep the newest templates. The count of folders must not grow with the
  # count of changes to the desk.
  while IFS= read -r old; do
    n=$((n + 1))
    [ "$n" -le "$KEEP" ] && continue
    remove_marked "$old" && echo "build-test-pier: removed the old template $old"
  done < <(ls -1dt "$TEMPLATES"/bel-* 2>/dev/null)
  flock -u 9
}

# Start a copy of the template at $PIER and prove that it is a working ship.
start_copy() {
  local _ desk answer='' started="$SECONDS"
  [ -z "$(pier_pids "$TEMPLATE")" ] || die "the template $TEMPLATE is running"
  cp -a --reflink=auto "$TEMPLATE" "$PIER" || die "cannot copy $TEMPLATE"
  rm -f "$PIER/.vere.lock" "$PIER/.http.ports" "$PIER/.urb/conn.sock"
  printf 'kind=copy\ncopied=%s\n' "$(date -Is)" >>"$PIER/$MARK"

  echo "build-test-pier: starting a copy of $(basename "$TEMPLATE") at $PIER (http $HTTP, ames $AMES, loom $LOOM)"
  tmux kill-session -t "$SESSION" 2>/dev/null
  tmux new-session -d -s "$SESSION" -x 200 -y 50 \
    "script -qfc '$URBIT --loom $LOOM --http-port $HTTP -p $AMES $PIER' /dev/null"
  wait_sock "$PIER" 120 1 || die "the copy made no conn.sock in 2 minutes"

  for _ in $(seq 1 60); do
    answer="$(thread "$PIER" '=/  m  (strand ,vase)
;<  =bowl:strand  bind:m  get-bowl
=/  rover  .^(? %gu /(scot %p our.bowl)/rover/(scot %da now.bowl)/$)
=/  obelisk  .^(? %gu /(scot %p our.bowl)/obelisk/(scot %da now.bowl)/$)
(pure:m !>(?:(&(rover obelisk) %agents-up %agents-down)))')"
    grep -q '%agents-up' <<<"$answer" && break
    sleep 1
  done
  grep -q '%agents-up' <<<"$answer" || die "%rover and %obelisk do not both run on the copy: $answer"

  # After a restart Vere scans only the top level of a mounted desk. One commit
  # with no change makes it learn the files below, so a later delete through
  # the mount reaches Clay.
  for desk in obelisk rover; do
    answer="$(thread "$PIER" "=/  m  (strand ,vase)
;<  our=@p  bind:m  get-our
;<  ~  bind:m  (poke [our %hood] %kiln-commit !>([%$desk |]))
(pure:m !>(%learned))")"
    grep -q '%learned' <<<"$answer" || die "the copy did not commit the mount of %$desk: $answer"
  done

  wait_view "$HTTP" || die "the Rover view never answered on port $HTTP"
  echo "build-test-pier: the copy answers $((SECONDS - started)) s after the copy began"
}

sock_fits "$PIER" || die "the path $PIER is too long for a conn.sock"

if [ "${ROVER_PIER_FRESH:-0}" = 1 ]; then
  build_fresh "$PIER" "$SESSION" "$HTTP" "$AMES"
  printf 'ship=bel\nkind=fresh\nmade=%s\n' "$(date -Is)" >"$PIER/$MARK"
else
  ensure_template
  start_copy
fi

echo "build-test-pier: READY  pier=$PIER  http=$HTTP  tmux=$SESSION"
