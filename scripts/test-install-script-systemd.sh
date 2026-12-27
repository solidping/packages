#!/bin/sh
# The part containers can't test: install.sh starting the service for real,
# on a machine booted with systemd (the GitHub runner itself, or a container
# running systemd as PID 1 for Arch). Runs install.sh as a user does, piped
# into sh, then checks the service is active, /api/mgmt/version answers and
# the first login was printed, and that --uninstall --purge removes it all.
# Then the same with --agent-token: an agent enrolls on a throwaway server in
# test mode, run from a copy of the installed binary on port 4200.
#
#   scripts/test-install-script-systemd.sh package <repo-url> <version>
#   scripts/test-install-script-systemd.sh binary  <repo-url>
#
# "binary" downloads the latest real release from GitHub and runs it with
# --port 4100. Not root: privileged steps go through sudo, as install.sh does.
set -eu

method="$1"
repo="$2"
version="${3:-}"

fail() {
  echo "test-install-script-systemd.sh: $*" >&2
  exit 1
}

root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

run() {
  echo "+ install.sh $*"
  curl -fsSL "$repo/install.sh" | SOLIDPING_REPO_URL="$repo" sh -s -- "$@"
}

[ -d /run/systemd/system ] || fail "systemd is not running here"

if [ "$method" = package ]; then
  port=4000
  run 2>&1 | tee /tmp/install.out
  unit=/usr/lib/systemd/system/solidping.service
else
  port=4100
  run --method binary --port "$port" 2>&1 | tee /tmp/install.out
  unit=/etc/systemd/system/solidping.service
fi

root systemctl is-active --quiet solidping || fail "the service is not active"
[ -f "$unit" ] || fail "no unit at $unit"
answer="$(curl -fsS "http://127.0.0.1:$port/api/mgmt/version")" || fail "nothing answers on port $port"
echo "version endpoint: $answer"
if [ -n "$version" ]; then
  case "$answer" in
    *"$version"*) ;;
    *) fail "the running server is not $version: $answer" ;;
  esac
fi
grep -q "SolidPing is running: http://localhost:$port" /tmp/install.out || fail "no address printed"
# The generated password line, not the reminder later starts log.
grep -q 'First login: generated admin password.*password=' /tmp/install.out || fail "no generated first login printed"

# A second run restarts nothing it shouldn't and keeps the service up.
if [ "$method" = package ]; then
  run
else
  run --method binary
fi
root systemctl is-active --quiet solidping || fail "the service is down after a second run"

# An agent does not take over the service of a server.
if out="$(run --method "$method" --agent-token spe_abc 2>&1)"; then
  fail "an agent was installed over a server"
fi
case "$out" in
  *"already holds a SolidPing server"*) ;;
  *) fail "unexpected message for an agent over a server: $out" ;;
esac

# A copy for the server the agent enrolls on. Not in /tmp, which can be mounted noexec.
work="$(mktemp -d /var/tmp/solidping-test.XXXXXX)"
cp "$(command -v solidping)" "$work/solidping-server"

run --uninstall --purge
root systemctl is-active --quiet solidping && fail "the service still runs after --purge"
[ -e "$unit" ] && fail "--purge left $unit"
[ -e /var/lib/solidping ] && fail "--purge left /var/lib/solidping"
getent passwd solidping >/dev/null && fail "--purge left the solidping account"
[ -e /usr/bin/solidping ] && fail "--purge left /usr/bin/solidping"
[ -e /usr/local/bin/solidping ] && fail "--purge left /usr/local/bin/solidping"

api=http://127.0.0.1:4200/api/v1
(cd "$work" && SP_RUNMODE=test SP_DB_TYPE=sqlite SP_DB_DIR="$work" PORT=4200 exec ./solidping-server serve) >"$work/server.log" 2>&1 &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT
i=0
until curl -fsS -o /dev/null "$api/../mgmt/version" 2>/dev/null; do
  i=$((i + 1))
  [ "$i" -lt 60 ] || { tail -n 20 "$work/server.log" >&2; fail "the test server did not start"; }
  sleep 1
done

post() { # path json: with the token of $auth when set
  curl -fsS -X POST -H 'Content-Type: application/json' -H "Authorization: Bearer ${auth:-none}" -d "$2" "$api/$1"
}
field() { # name: the string value of a JSON field
  sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" | head -n 1
}
auth="$(post auth/login '{"org":"test","email":"test@test.com","password":"test"}' | tr ',' '\n' | field accessToken)"
[ -n "$auth" ] || fail "no access token from the test server"
post orgs/test/private-regions '{"slug":"dc1","name":"DC1"}' >/dev/null
token="$(post orgs/test/agent-enrollment-tokens '{"regionSlug":"dc1"}' | tr ',' '\n' | field token)"
[ -n "$token" ] || fail "no enrollment token from the test server"

run --method "$method" --agent-token "$token" --agent-server http://127.0.0.1:4200 2>&1 | tee "$work/agent.out"
grep -q 'agent is enrolled and running' "$work/agent.out" || fail "the agent did not enroll"
root systemctl is-active --quiet solidping || fail "the agent service is not active"
curl -fsS -H "Authorization: Bearer $auth" "$api/orgs/test/agents" | grep -q 'dc1' || fail "the server lists no agent in dc1"
root test -s /var/lib/solidping/agent-keys.json || fail "no agent-keys.json"

# A plain second run (an upgrade) knows it is an agent, and keeps it.
run --method "$method" 2>&1 | tee "$work/agent.out"
grep -q 'agent is enrolled and running' "$work/agent.out" || fail "a second run did not see the agent"

run --uninstall --purge
[ -e /var/lib/solidping ] && fail "--purge left the agent's data"

echo "test-install-script-systemd.sh: $method install started, answered on $port, printed the first login, and was purged; then an agent enrolled and was purged"
