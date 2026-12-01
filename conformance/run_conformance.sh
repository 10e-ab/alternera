#!/bin/bash
#
# Run a protocol-conformance suite against a live AlterneraProxy.
#
# Usage:
#   ./conformance/run_conformance.sh <suite> [--cases "1.* 6.*"] [--exclude-cases "9.*"]
#   ./conformance/run_conformance.sh --doctor
#
# --doctor checks every prerequisite in one pass — docker CLI and daemon, the
# compose plugin, bind-mount translation when running in a container, the
# prepared images, the live listeners, and the forward suites' /etc/hosts
# names and loopback aliases — and prints the fix for each. Worth a run
# before the first suite on a new machine: otherwise these surface one failed
# run at a time, and several of them fail with a message that names something
# other than the cause. It never prepares anything (see the prepare scripts'
# headers for why that stays a separate step); it tells you what to run.
#
# Suites:
#   h2spec-reverse    HTTP/2 (RFC 7540) + HPACK (RFC 7541) — needs the TLS
#                     reverse listener (ALTERNERA_REVERSE_PROXY_ENABLED=true) and h2spec
#                     or docker. Case patterns are spec sections ("http2/6.5").
#   h2spec-forward    The same 147 assertions through the FORWARD proxy port
#                     over h2c, each case annotated with what the reverse
#                     listener did. Docker only (h2spec has one host flag, and
#                     the split-horizon topology needs two resolutions of it),
#                     plus, on the proxy host: `127.0.0.5 http11probe` in
#                     /etc/hosts, `http11probe` on the SSRF allowlist, and
#                     H2SPEC_SOURCE_IP (default 127.0.0.3) bound to a proxy user
#                     in TEST_TENANT_ID. The preflight names whichever is missing.
#   autobahn-server   WebSocket (RFC 6455 + RFC 7692), our SERVER role — needs
#                     the PLAIN reverse listener and docker. Case patterns are
#                     Autobahn case ids ("6.*", "9.1.1").
#   autobahn-client   The same suite against our upstream CLIENT role. Also
#                     publishes a fuzzer port on loopback (default 9001).
#   testssl-ingress   TLS configuration of the PROXY PORT (secure ingress).
#                     Needs testssl.sh or docker. Creates no fixtures and needs
#                     NO dashboard. Case patterns are testssl SECTION names
#                     ("protocols vulnerabilities").
#   testssl-reverse   The same scan against the reverse TLS listener, with a
#                     site whose certificate is signed by a CA minted for the
#                     run (so the chain-of-trust check is a real one).
#   http11probe-reverse   NORMATIVE HTTP/1.1: 213 raw payloads scored against what
#                     RFC 9110/9112 REQUIRE — compliance, request smuggling,
#                     malformed input, normalization — through the PLAIN reverse
#                     listener. Needs docker AND a one-time
#                     ./conformance/http11probe_prepare.sh. Case patterns are ONE
#                     category ("Smuggling") or exact test ids
#                     ("SMUG-CHUNK-NEGATIVE").
#   http11probe-forward   The same normative corpus through the FORWARD proxy
#                     port, each case annotated with what the reverse listener
#                     did. Needs the prepare script above PLUS, on the proxy
#                     host: `127.0.0.5 probe` in /etc/hosts, `probe` on the SSRF
#                     allowlist, and HTTP11PROBE_SOURCE_IP (default 127.0.0.3)
#                     bound to a proxy user in TEST_TENANT_ID. The preflight
#                     names whichever is missing.
#   http-garden-reverse   Differential HTTP/1.1: the same payloads through the
#                     PLAIN reverse listener and through reference proxies
#                     (haproxy, nginx, pound), comparing what each EMITTED.
#                     Needs docker AND a one-time
#                     ./conformance/http_garden_prepare.sh. Case patterns are
#                     groups, ids or globs ("trophy", "ours/*chunk*").
#   http-garden-forward   The same corpus through the FORWARD proxy port
#                     (PROXY_HOST:PROXY_PORT), each case annotated with what
#                     the reverse listener did. Needs the garden prerequisites
#                     above PLUS, on the proxy host: `172.31.244.10 a` in
#                     /etc/hosts, `a` on the SSRF allowlist, and
#                     HTTP_GARDEN_SOURCE_IP (default 127.0.0.3) bound to a
#                     proxy user in TEST_TENANT_ID. The preflight names
#                     whichever is missing.
#
# --sections is kept as an alias for --cases (h2spec's word for the same thing).
#
# Environment (same contract as system_test/run_system_test.sh; the
# Observatory TestWorker sets these from the run's target):
#   PROXY_HOST / PROXY_PORT          proxy (default 127.0.0.1:8888)
#   PHOENIX_HOST / PHOENIX_PORT      dashboard (default 127.0.0.1:4000)
#   API_BASE_URL                     overrides the dashboard URL
#   TEST_API_KEY                     system-test API key (else .system_test_api_key)
#   TEST_TENANT_ID                   tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT     reverse TLS listener (default 8443, h2spec)
#   CONFORMANCE_REVERSE_HTTP_PORT    plain reverse listener (default 8080, autobahn)
#   CONFORMANCE_CASES                case patterns, same as --cases
#   CONFORMANCE_EXCLUDE_CASES        case patterns to skip, same as --exclude-cases
#   H2SPEC / H2SPEC_SECTIONS         see conformance/suites/h2spec-reverse.exs
#   H2SPEC_PORT / H2SPEC_TARGET_NAME / H2SPEC_RELAY_BIND / H2SPEC_SOURCE_IP /
#   H2SPEC_ORIGIN_IP                 see conformance/suites/h2spec-forward.exs
#   AUTOBAHN_IMAGE / AUTOBAHN_TIMEOUT_MS / CONFORMANCE_FUZZINGSERVER_PORT
#                                    see conformance/suites/autobahn-server.exs
#   TESTSSL / TESTSSL_IMAGE / TESTSSL_TIMEOUT_MS
#                                    see conformance/suites/testssl-ingress.exs
#   HTTP_GARDEN_DIR / HTTP_GARDEN_REFS / HTTP_GARDEN_ECHO_PORT /
#   HTTP_GARDEN_IMAGE / HTTP_GARDEN_TIMEOUT_MS / HTTP_GARDEN_SKIP_QUIRKS
#                                    see conformance/suites/http-garden-reverse.exs
#   HTTP_GARDEN_RELAY_PORT / HTTP_GARDEN_RELAY_BIND / HTTP_GARDEN_SOURCE_IP
#                                    see conformance/suites/http-garden-forward.exs
#   HTTP11PROBE_IMAGE / HTTP11PROBE_GRID / HTTP11PROBE_CASE_TIMEOUT_S /
#   HTTP11PROBE_TIMEOUT_MS           see conformance/suites/http11probe-reverse.exs
#   HTTP11PROBE_PORT / HTTP11PROBE_RELAY_BIND / HTTP11PROBE_SOURCE_IP /
#   HTTP11PROBE_ORIGIN_IP            see conformance/suites/http11probe-forward.exs
#
# Before a forward suite starts, the host it reaches the conformance origin
# by is checked: it must RESOLVE on this machine, resolve to the ORIGIN
# (not the relay — that is a loop), and be an address the origin can bind.
# Each failure aborts with the /etc/hosts or `ifconfig` line to add, rather
# than dying a minute later with fixtures already created.
#
# Output: streams the suite's progress, writes
# conformance/reports/conformance_<suite>_<ts>.{json,xml,log}, and ends with
# the `LOAD_TEST_EXIT_CODE:<n>` sentinel the Observatory worker watches for.
# Exit 0 = the suite executed (case failures live in the report), 2 = it
# could not run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORTS_DIR="$SCRIPT_DIR/reports"
mkdir -p "$REPORTS_DIR"

PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"
REVERSE_TLS_PORT="${CONFORMANCE_REVERSE_TLS_PORT:-8443}"
REVERSE_HTTP_PORT="${CONFORMANCE_REVERSE_HTTP_PORT:-8080}"

SUITE=""
DOCTOR=0
# H2SPEC_SECTIONS is the pre-existing spelling; CONFORMANCE_CASES is the
# suite-neutral one the worker now sets. Either may arrive from the env.
CASES="${CONFORMANCE_CASES:-${H2SPEC_SECTIONS:-}}"
EXCLUDE_CASES="${CONFORMANCE_EXCLUDE_CASES:-}"

finish() {
  echo "LOAD_TEST_EXIT_CODE:$1"
  exit "$1"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --cases|--sections)
      CASES="$2"
      shift 2
      ;;
    --exclude-cases)
      EXCLUDE_CASES="$2"
      shift 2
      ;;
    --doctor)
      DOCTOR=1
      shift
      ;;
    --help)
      sed -n '2,111p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "Unknown option: $1"
      finish 2
      ;;
    *)
      SUITE="$1"
      shift
      ;;
  esac
done

if [ -z "$SUITE" ] && [ "$DOCTOR" = "0" ]; then
  echo "ERROR: no suite given (try: h2spec-reverse, h2spec-forward, autobahn-server, autobahn-client, testssl-ingress, testssl-reverse, http11probe-reverse, http11probe-forward, http-garden-reverse, http-garden-forward)"
  echo "       (or --doctor to check every prerequisite at once)"
  finish 2
fi

if [ -n "$SUITE" ]; then
  SUITE_SCRIPT="$SCRIPT_DIR/suites/${SUITE}.exs"
  if [ ! -f "$SUITE_SCRIPT" ]; then
    echo "ERROR: unknown suite '$SUITE' (no $SUITE_SCRIPT)"
    finish 2
  fi
fi

cd "$PROJECT_DIR" || finish 2

check_port() {
  local host=$1 port=$2
  if command -v nc &>/dev/null; then
    nc -z -w 3 "$host" "$port" 2>/dev/null
  else
    timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null
  fi
}

# ── host prerequisites ────────────────────────────────────────────────
#
# The forward suites reach the conformance origin by NAME: the probe's
# `Host` is the address it dialled, and a forward proxy dials `Host`, so
# the proxy host must resolve that name to the origin. Get it wrong and
# the run dies 60+ seconds in, after images have been pulled and fixtures
# created — or worse, resolves to the relay and the proxy dials itself.
# Both are cheap to rule out first.

# Resolve a name the way the OS will. `getent` does not exist on macOS,
# so `dscacheutil` and then python3 stand in for it.
resolve_host() {
  local name=$1
  if command -v getent &>/dev/null; then
    getent hosts "$name" 2>/dev/null | awk '{print $1; exit}'
  elif command -v dscacheutil &>/dev/null; then
    dscacheutil -q host -a name "$name" 2>/dev/null | awk '/^ip_address:/ {print $2; exit}'
  elif command -v python3 &>/dev/null; then
    python3 -c 'import socket,sys
try:
    print(socket.gethostbyname(sys.argv[1]))
except OSError:
    pass' "$name"
  fi
}

# Can this address be BOUND here? That is the actual prerequisite — the
# runner binds the origin to it and source-binds the relay from it — and
# it is exactly what fails when a loopback alias is missing.
#
# Returns 0 = bindable, 1 = NOT bindable, 2 = could not determine.
#
# The three-way return is load-bearing. This used to be a two-way test that
# fell through to `ping` when python3 was absent, so a machine with NEITHER
# ran a command that does not exist, got 127, and reported "cannot be bound"
# about an address that was up and bindable — sending the reader after a
# loopback alias instead of after the missing tool. Absence of a way to
# check is not a failed check.
#
# Methods, best first: python3 answers the real question (bind); `ip addr` /
# `ifconfig` answer assignment, which is what a bind of a loopback alias
# actually depends on; ping answers only routing, and 127/8 routes whether
# or not the alias exists — so it is last and weakest.
check_address() {
  local ip=$1

  if command -v python3 &>/dev/null; then
    python3 -c 'import socket,sys
s = socket.socket()
try:
    s.bind((sys.argv[1], 0))
except OSError:
    sys.exit(1)
finally:
    s.close()' "$ip"
    return $?
  fi

  if command -v ip &>/dev/null; then
    ip -o addr show 2>/dev/null | grep -qw "$ip" && return 0
    return 1
  fi

  if command -v ifconfig &>/dev/null; then
    ifconfig 2>/dev/null | grep -qw "$ip" && return 0
    return 1
  fi

  if command -v ping &>/dev/null; then
    if [ "$(uname -s)" = "Darwin" ]; then
      ping -c 1 -t 2 "$ip" &>/dev/null && return 0
    else
      ping -c 1 -W 2 "$ip" &>/dev/null && return 0
    fi
    return 1
  fi

  return 2
}

# Shared by require_host/require_address so the "no way to check" case reads
# the same in both, and never as a failed bind.
address_uncheckable_note() {
  echo "       (no python3, ip, ifconfig or ping here, so this could not be"
  echo "       verified — install python3 to check it properly)"
}

# ── doctor ────────────────────────────────────────────────────────────
#
# Every prerequisite in one pass, with the fix for each. It exists because
# these are otherwise discovered ONE FAILED RUN AT A TIME, and several of
# them fail with a message that names something other than the cause: a
# missing docker CLI reads as "needs docker" on a host that has docker; an
# untranslated bind-mount reads as "no usable JUnit report" AFTER the suite
# ran all its cases; an SSRF refusal reads as a stream reset. Two minutes
# of runs each, in series.
#
# What it will not do is prepare anything. The two prepare scripts are a
# deliberate separate step — the garden build is tens of minutes and ~10 GB,
# and the Observatory kills a long run on its port timeout, so a run that
# silently started one would be killed halfway and leave a half-built image.
# The doctor names the script; you run it.

DOCTOR_FAIL=0
DOCTOR_WARN=0

# The docker-only suites, per `requires: [:docker]` in
# lib/alternera_proxy/conformance.ex.
docker_suite() {
  case "$1" in
    h2spec-forward|autobahn-*|http11probe-*|http-garden-*) return 0 ;;
    *) return 1 ;;
  esac
}

# The pinned SHAs live in the prepare scripts; read them from there rather
# than keeping a third copy that can drift.
probe_tag() {
  sed -n 's/^PROBE_SHA="\(........\).*/\1/p' "$SCRIPT_DIR/http11probe_prepare.sh" | head -1
}

# The on-demand images are PINNED in their runner modules, so read the tag
# from there. Checking a bare name instead resolves to :latest, which is a
# different image and usually absent — reporting "not pulled" about an image
# that is present and about to be used.
runner_image() {
  local file=$1 fallback=$2 found
  found="$(sed -n 's/^  @docker_image "\([^"]*\)".*/\1/p' \
    "$PROJECT_DIR/lib/alternera_proxy/conformance/$file" | head -1)"
  echo "${found:-$fallback}"
}

ok()   { echo "  ok    $1"; }
warn() { echo "  WARN  $1"; DOCTOR_WARN=$((DOCTOR_WARN + 1)); }
bad()  { echo "  FAIL  $1"; DOCTOR_FAIL=$((DOCTOR_FAIL + 1)); }
fix()  { echo "        → $1"; }

doctor_environment() {
  echo "Environment"

  if command -v docker &>/dev/null; then
    if docker info &>/dev/null; then
      ok "docker CLI, daemon reachable"
    else
      bad "docker CLI present but the daemon is not reachable"
      fix "start docker, or check the socket is mounted and your user is in the docker group"
    fi
  else
    bad "no docker CLI (every suite but testssl-* and h2spec-reverse needs one)"
    if [ -f /.dockerenv ]; then
      fix "this process is IN a container — install docker-ce-cli in the image and"
      fix "bind-mount /var/run/docker.sock (see docs/CONFORMANCE_TESTING.md)"
    else
      fix "install docker"
    fi
  fi

  # Only the garden shells out to it, but it is invisible until that suite
  # runs: docker-ce-cli does NOT include the compose plugin.
  if docker compose version &>/dev/null; then
    ok "docker compose plugin (http-garden-* only)"
  else
    warn "no docker compose plugin — http-garden-* cannot start its references"
    fix "install docker-compose-plugin"
  fi

  if [ -f /.dockerenv ]; then
    if [ -n "${HOST_PROJECT_DIR:-}" ]; then
      ok "in a container, HOST_PROJECT_DIR=$HOST_PROJECT_DIR"
    else
      bad "in a container with HOST_PROJECT_DIR unset"
      fix "the host daemon resolves every -v source against the HOST filesystem, so"
      fix "/app/... mounts an empty dir and a suite reports 'no usable report' AFTER"
      fix "running every case. Set HOST_PROJECT_DIR to this checkout's host path."
    fi
  else
    ok "not in a container (bind mounts need no translation)"
  fi

  if command -v python3 &>/dev/null; then
    ok "python3 (address bind checks, grid snapshot)"
  elif command -v ip &>/dev/null || command -v ifconfig &>/dev/null; then
    warn "no python3 — address checks fall back to interface assignment"
    fix "install python3 for a real bind test"
  else
    warn "no python3, ip or ifconfig — address checks cannot run at all"
    fix "install python3"
  fi
}

doctor_prepared() {
  echo
  echo "Prepared suites"

  local tag
  tag="$(probe_tag)"

  if [ -n "$tag" ] && docker image inspect "http11probe:$tag" &>/dev/null; then
    ok "http11probe:$tag"
  else
    bad "http11probe:${tag:-?} image missing (http11probe-reverse, http11probe-forward)"
    fix "./conformance/http11probe_prepare.sh   (~2 min, ~330 MB)"
  fi

  if [ -f "$PROJECT_DIR/conformance/vendor/http11probe-grid.json" ]; then
    ok "http11probe comparison grid snapshot"
  else
    warn "no http11probe grid snapshot — the suite runs, reporting no yardstick"
    fix "./conformance/http11probe_prepare.sh"
  fi

  if [ -d "$PROJECT_DIR/conformance/vendor/http-garden/.git" ]; then
    ok "http-garden checkout"
  else
    bad "no http-garden checkout (http-garden-reverse, http-garden-forward)"
    fix "./conformance/http_garden_prepare.sh   (tens of minutes, ~10 GB)"
  fi

  local missing=""
  for image in garden-tools http-garden-haproxy http-garden-nginx_proxy http-garden-pound; do
    docker image inspect "$image:latest" &>/dev/null || missing="$missing $image"
  done
  if [ -z "$missing" ]; then
    ok "http-garden reference transducers"
  else
    bad "http-garden images missing:$missing"
    fix "./conformance/http_garden_prepare.sh"
  fi

  # h2spec and Autobahn pull their images on demand — no prepare step, but
  # the first run pays the pull, which is worth knowing before timing one.
  local h2spec_image autobahn_image
  h2spec_image="$(runner_image h2spec_runner.ex summerwind/h2spec)"
  autobahn_image="$(runner_image autobahn_runner.ex crossbario/autobahn-testsuite)"

  for image in "$h2spec_image" "$autobahn_image"; do
    if docker image inspect "$image" &>/dev/null; then
      ok "$image (cached)"
    else
      warn "$image not pulled yet — the first run pays the pull"
    fi
  done
}

doctor_targets() {
  echo
  echo "Live targets"

  if check_port "$PROXY_HOST" "$PROXY_PORT"; then
    ok "proxy ${PROXY_HOST}:${PROXY_PORT}"
  else
    bad "proxy not reachable on ${PROXY_HOST}:${PROXY_PORT}"
    fix "start the server"
  fi

  if check_port "$PHOENIX_HOST" "$PHOENIX_PORT"; then
    ok "dashboard ${PHOENIX_HOST}:${PHOENIX_PORT} (fixtures are created through the JSON:API)"
  else
    bad "dashboard not reachable on ${PHOENIX_HOST}:${PHOENIX_PORT}"
    fix "start the server"
  fi

  for spec in "TLS:${REVERSE_TLS_PORT}:h2spec-reverse, testssl-reverse" \
              "HTTP:${REVERSE_HTTP_PORT}:autobahn-*, http11probe-reverse, http-garden-reverse"; do
    local kind port who
    kind="${spec%%:*}"
    port="$(echo "$spec" | cut -d: -f2)"
    who="${spec#*:*:}"
    if check_port 127.0.0.1 "$port"; then
      ok "reverse $kind listener 127.0.0.1:$port"
    else
      bad "reverse $kind listener 127.0.0.1:$port not reachable ($who)"
      fix "ALTERNERA_REVERSE_PROXY_ENABLED=true — a BOOT-time flag, so the server must restart"
    fi
  done
}

doctor_forward() {
  echo
  echo "Forward-suite topology (split-horizon names)"

  local probe_name="${HTTP11PROBE_TARGET_NAME:-http11probe}"
  local probe_origin="${HTTP11PROBE_ORIGIN_IP:-127.0.0.5}"
  local resolved

  for pair in "$probe_name=$probe_origin" "a=${HTTP_GARDEN_ECHO_IP:-172.31.244.10}"; do
    local name="${pair%%=*}" expected="${pair#*=}"
    resolved="$(resolve_host "$name")"
    if [ -z "$resolved" ]; then
      bad "'$name' does not resolve (the PROXY must reach the origin by this name)"
      fix "sudo sh -c 'echo \"$expected $name\" >> /etc/hosts'"
    elif [ "$resolved" != "$expected" ]; then
      bad "'$name' resolves to $resolved, needs $expected"
      fix "fix /etc/hosts — pointing it at the relay makes the proxy dial itself (a containerised proxy copies that file at creation: recreate it after the edit)"
    else
      ok "'$name' -> $resolved"
    fi
  done

  for addr in "${HTTP11PROBE_SOURCE_IP:-127.0.0.3}" "$probe_origin"; do
    check_address "$addr"
    case $? in
      0) ok "$addr bindable" ;;
      1) bad "$addr not bindable"
         fix "macOS: sudo ifconfig lo0 alias $addr up" ;;
      2) warn "$addr — could not verify (no checking tool)" ;;
    esac
  done

  echo
  echo "Cannot be verified from here — confirm by hand if a forward suite fails:"
  echo "  · the proxy's SSRF allowlist must allow '$probe_name' and 'a' at both doors."
  echo "    They resolve to loopback, so without it the proxy refuses the dial and"
  echo "    the suite reports a stream reset; the real cause appears only in the"
  echo "    proxy log as {:ssrf_blocked, :loopback_address}."
  echo "    Set SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both,$probe_name@both,a@both"
  echo "    and restart (an entry without @both is a reverse site's upstream only)."
  echo "  · TEST_TENANT_ID must name a tenant this API key can read."
}

run_doctor() {
  echo "Conformance doctor"
  echo

  doctor_environment
  doctor_prepared
  doctor_targets
  doctor_forward

  echo
  if [ "$DOCTOR_FAIL" -gt 0 ]; then
    echo "$DOCTOR_FAIL blocking, $DOCTOR_WARN advisory."
    return 1
  fi

  if [ "$DOCTOR_WARN" -gt 0 ]; then
    echo "Nothing blocking; $DOCTOR_WARN advisory."
  else
    echo "All checks passed."
  fi
  return 0
}

# `locality` is "local" (the origin listens on an address of THIS machine,
# so it must be bindable here) or "remote" (it listens in a namespace of
# its own — the garden echo owns port 80 on its own bridge, and that
# address is routable here but never bindable here).
require_host() {
  local name=$1 expected=$2 locality=${3:-local} resolved
  resolved="$(resolve_host "$name")"

  if [ -z "$resolved" ]; then
    echo "ERROR: the host '$name' does not resolve on this machine, and this suite"
    echo "       needs it to reach the conformance origin. Add it to /etc/hosts:"
    echo "         sudo sh -c 'echo \"$expected $name\" >> /etc/hosts'"
    finish 2
  fi

  if [ "$resolved" != "$expected" ]; then
    echo "ERROR: the host '$name' resolves to $resolved, but this suite needs $expected."
    echo "       The PROXY dials this name and must reach the conformance origin. If it"
    echo "       points at the relay instead, the proxy dials itself — the loop this"
    echo "       topology exists to avoid. Fix the /etc/hosts entry:  $expected $name"
    finish 2
  fi

  if [ "$locality" = "local" ]; then
    check_address "$resolved"
    case $? in
      1)
        echo "ERROR: $resolved ($name) cannot be bound on this machine, so the origin has"
        echo "       nowhere to listen. On macOS the alias has to be brought up after every"
        echo "       reboot:  sudo ifconfig lo0 alias $resolved up"
        finish 2
        ;;
      2)
        # Advisory only: refusing a run because we cannot check would be a
        # worse answer than letting the suite try and report what it meets.
        echo "WARNING: could not verify that $resolved ($name) is bindable here"
        address_uncheckable_note
        ;;
    esac
  fi

  echo "Host: $name -> $resolved"
}

require_address() {
  local ip=$1 what=$2

  check_address "$ip"
  case $? in
    1)
      echo "ERROR: $ip ($what) cannot be bound on this machine."
      echo "       On macOS:  sudo ifconfig lo0 alias $ip up"
      finish 2
      ;;
    2)
      echo "WARNING: could not verify that $ip ($what) is bindable here"
      address_uncheckable_note
      ;;
  esac

  echo "Address: $ip ($what)"
}

if [ "$DOCTOR" = "1" ]; then
  # No LOAD_TEST_EXIT_CODE sentinel: the doctor is not a run, and printing
  # one would have the Observatory record it as a suite that produced no
  # report.
  run_doctor
  exit $?
fi

# What each suite actually needs to be reachable before it starts. The
# testssl suites are the reason this is per-suite rather than a fixed pair:
# testssl-ingress scans the proxy port itself and creates no fixtures, so
# requiring a dashboard would refuse a run that would have worked.
NEED_PROXY=1
NEED_DASHBOARD=1
# `name=address` pairs the PROXY host must resolve, and bare addresses
# that must be bindable. Only the forward suites need either.
REQUIRE_HOSTS=""
REQUIRE_ADDRS=""

echo "Conformance suite: $SUITE"
case "$SUITE" in
  autobahn-*)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT}  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http-garden-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http-garden-forward)
    # `a` is the corpus host and is NOT renameable — `Host: a` is authored
    # into the payload bytes (see HttpGardenCorpus). `Host: a` also names no
    # port, so the echo must answer on 80 — it owns 80 on a bridge of its
    # own (@forward_echo_ip in http_garden_runner.ex, which this must
    # agree with) rather than on the host, whose 80 may belong to a real
    # web server. Hence `remote`: routable here, never bindable here.
    REQUIRE_HOSTS="a=${HTTP_GARDEN_ECHO_IP:-172.31.244.10}=remote"
    REQUIRE_ADDRS="${HTTP_GARDEN_SOURCE_IP:-127.0.0.3}"
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (relayed from ${HTTP_GARDEN_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  h2spec-forward)
    # The split-horizon name is shared with the Http11Probe forward suite
    # (one /etc/hosts line, one allowlist entry, two suites) — see the
    # H2specRunner moduledoc.
    REQUIRE_HOSTS="${H2SPEC_TARGET_NAME:-http11probe}=${H2SPEC_ORIGIN_IP:-127.0.0.5}"
    REQUIRE_ADDRS="${H2SPEC_SOURCE_IP:-127.0.0.3}"
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (h2c, relayed from ${H2SPEC_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  http11probe-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http11probe-forward)
    REQUIRE_HOSTS="${HTTP11PROBE_TARGET_NAME:-http11probe}=${HTTP11PROBE_ORIGIN_IP:-127.0.0.5}"
    REQUIRE_ADDRS="${HTTP11PROBE_SOURCE_IP:-127.0.0.3}"
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (relayed from ${HTTP11PROBE_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  testssl-ingress)
    NEED_DASHBOARD=0
    echo "Target: TLS on the proxy port ${PROXY_HOST}:${PROXY_PORT} (no fixtures, no dashboard)"
    ;;
  testssl-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse TLS: 127.0.0.1:${REVERSE_TLS_PORT}"
    ;;
  *)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT}  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse TLS: 127.0.0.1:${REVERSE_TLS_PORT}"
    ;;
esac

if [ -n "$CASES" ]; then
  echo "Cases: $CASES"
fi
if [ -n "$EXCLUDE_CASES" ]; then
  echo "Excluding: $EXCLUDE_CASES"
fi

if [ "$NEED_PROXY" = "1" ] && ! check_port "$PROXY_HOST" "$PROXY_PORT"; then
  echo "ERROR: proxy not reachable on ${PROXY_HOST}:${PROXY_PORT}"
  finish 2
fi

if [ "$NEED_DASHBOARD" = "1" ] && ! check_port "$PHOENIX_HOST" "$PHOENIX_PORT"; then
  echo "ERROR: dashboard not reachable on ${PHOENIX_HOST}:${PHOENIX_PORT} (the suite creates its fixtures through the JSON:API)"
  finish 2
fi

for pair in $REQUIRE_HOSTS; do
  # name=expected[=locality]
  rest="${pair#*=}"
  # Not inside "$(...)": bash 3.2 (macOS) reads a pattern's ")" there as
  # the end of the substitution.
  case "$rest" in
    *=*) locality="${rest#*=}" ;;
    *) locality=local ;;
  esac
  require_host "${pair%%=*}" "${rest%%=*}" "$locality"
done

for addr in $REQUIRE_ADDRS; do
  require_address "$addr" "the relay's source address"
done

# Docker prerequisites, checked in seconds rather than discovered minutes
# into a run — or, for the bind-mount one, only AFTER every case has run
# and the report cannot be read back. `--doctor` reports all of these at
# once with their fixes; these are just the ones that block THIS suite.
if docker_suite "$SUITE"; then
  if ! command -v docker &>/dev/null; then
    echo "ERROR: $SUITE needs a docker CLI and there is none on PATH"
    if [ -f /.dockerenv ]; then
      echo "       This process is running INSIDE a container. Installing docker on the"
      echo "       HOST is not enough — the image needs docker-ce-cli and a bind-mounted"
      echo "       /var/run/docker.sock. See docs/CONFORMANCE_TESTING.md."
    fi
    echo "       Full check:  ./conformance/run_conformance.sh --doctor"
    finish 2
  fi

  if ! docker info &>/dev/null; then
    echo "ERROR: the docker daemon is not reachable (the CLI is present)"
    echo "       Full check:  ./conformance/run_conformance.sh --doctor"
    finish 2
  fi

  # A -v source is resolved by the DAEMON against the HOST filesystem. From
  # inside a container that makes /app/... an empty directory on the host:
  # the suite runs every case and then cannot read its own report back.
  if [ -f /.dockerenv ] && [ -z "${HOST_PROJECT_DIR:-}" ]; then
    echo "ERROR: running inside a container with HOST_PROJECT_DIR unset."
    echo "       Bind mounts would point at a non-existent host path, so $SUITE would"
    echo "       run to completion and then fail to read its own report."
    echo "       Set HOST_PROJECT_DIR to this checkout's path on the host."
    finish 2
  fi

  case "$SUITE" in
    http-garden-*)
      if ! docker compose version &>/dev/null; then
        echo "ERROR: $SUITE drives its reference transducers with 'docker compose',"
        echo "       which is not installed (docker-ce-cli does NOT include it)."
        echo "       Install docker-compose-plugin."
        finish 2
      fi
      ;;
  esac
fi

# --no-deps-check: the release runner bundle (027) is pre-built and has no
# git binary — the lock check would shell out to git for git-sourced deps.
MIX_ENV="${MIX_ENV:-dev}" \
CONFORMANCE_REPORTS_DIR="$REPORTS_DIR" \
PROXY_HOST="$PROXY_HOST" \
PROXY_PORT="$PROXY_PORT" \
CONFORMANCE_REVERSE_TLS_PORT="$REVERSE_TLS_PORT" \
CONFORMANCE_REVERSE_HTTP_PORT="$REVERSE_HTTP_PORT" \
CONFORMANCE_CASES="$CASES" \
CONFORMANCE_EXCLUDE_CASES="$EXCLUDE_CASES" \
H2SPEC_SECTIONS="$CASES" \
  mix run --no-deps-check --no-start "$SUITE_SCRIPT"
CODE=$?

finish "$CODE"
