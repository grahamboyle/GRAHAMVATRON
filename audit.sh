#!/usr/bin/env bash
# audit.sh - verify the healthmob deployment on GRAHAMVATRON matches the repo.
#
# READ-ONLY: this script makes no changes.
#
# Usage:  sudo ./audit.sh
# Exit:   0 = no failures, 1 = one or more failures, 2 = config.env missing
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${REPO_DIR}/config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "ERROR: ${CONFIG_FILE} not found. Copy config.env.example to config.env first."
  exit 2
fi
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

NODE_ID="grahamvatron"
HOST_IP="192.168.0.200"
VENV_PY=/opt/healthmob/venv/bin/python
CONF=/etc/healthmob/config.yaml
UNIT_DST=/etc/systemd/system/healthmob.service

PASS=0; FAIL=0; WARN=0; SKIP=0
if [[ -t 1 ]]; then
  G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[1m'; N=$'\033[0m'
else
  G=""; R=""; Y=""; B=""; N=""
fi
section() { printf '\n%s\n' "${B}== $* ==${N}"; }
pass() { echo "  ${G}[ok]${N}   $*"; PASS=$((PASS+1)); }
fail() { echo "  ${R}[FAIL]${N} $*"; FAIL=$((FAIL+1)); }
warn() { echo "  ${Y}[warn]${N} $*"; WARN=$((WARN+1)); }
skip() { echo "  ${Y}[skip]${N} $*"; SKIP=$((SKIP+1)); }
have() { command -v "$1" >/dev/null 2>&1; }

if [[ "${EUID}" -ne 0 ]]; then
  warn "not running as root - systemd/journal/port-owner checks may be inaccurate"
fi

# ------------------------------------------------------------- 0. config.env
section "0. config.env"
_cmode="$(stat -c '%a' "${CONFIG_FILE}" 2>/dev/null || echo '?')"
case "${_cmode}" in
  600|400) pass "mode ${_cmode} (secrets file, owner-only)" ;;
  *) fail "mode ${_cmode} - secrets are group/world readable; fix: chmod 600 ${CONFIG_FILE}" ;;
esac
if [[ -n "${HEALTHMOB_SMTP_PASSWORD:-}" ]]; then
  pass "HEALTHMOB_SMTP_PASSWORD is set"
else
  warn "HEALTHMOB_SMTP_PASSWORD empty - alert emails are disabled"
fi

# ---------------------------------------------------------------- 1. user
section "1. service user"
if getent passwd healthmob >/dev/null; then
  pass "user healthmob exists ($(getent passwd healthmob | cut -d: -f3))"
  shell="$(getent passwd healthmob | cut -d: -f7)"
  [[ "${shell}" == *nologin* ]] && pass "shell is nologin" || warn "shell is ${shell} (expected nologin)"
  if su -s /bin/sh healthmob -c "ping -c1 -W2 127.0.0.1" >/dev/null 2>&1; then
    pass "ping works as healthmob"
  else
    fail "ping FAILS as healthmob - ping checks will alert (see scripts/01-user.sh)"
  fi
else
  fail "user healthmob missing - run sudo ./bootstrap.sh"
fi

# ---------------------------------------------------------------- 2. code
section "2. code (/opt/healthmob/src)"
if [[ -f /opt/healthmob/src/runner.py ]]; then
  pass "runner.py present"
  if [[ -d /opt/healthmob/src/.git ]]; then
    head="$(git -C /opt/healthmob/src log --oneline -1 2>/dev/null || echo '?')"
    pass "git checkout: ${head}"
  else
    warn "no .git - code was copied, cannot report version or pull updates"
  fi
  if [[ -L /opt/healthmob/src/config.yaml ]]; then
    tgt="$(readlink /opt/healthmob/src/config.yaml)"
    [[ "${tgt}" == "/etc/healthmob/config.yaml" ]] && pass "config.yaml symlink -> /etc/healthmob/config.yaml" \
      || warn "config.yaml symlink points to ${tgt}"
  else
    fail "missing /opt/healthmob/src/config.yaml symlink (runner loads config from its own dir)"
  fi
else
  fail "/opt/healthmob/src/runner.py missing - run sudo ./bootstrap.sh"
fi

# ---------------------------------------------------------------- 3. venv
section "3. venv (/opt/healthmob/venv)"
if [[ -x "${VENV_PY}" ]]; then
  if out="$("${VENV_PY}" -c 'import yaml, psutil; print(yaml.__version__, psutil.__version__)' 2>&1)"; then
    pass "venv imports yaml+psutil (${out})"
  else
    fail "venv python cannot import yaml/psutil: ${out}"
  fi
else
  fail "venv python missing - run sudo ./bootstrap.sh"
fi

# --------------------------------------------------------------- 4. config
section "4. config (/etc/healthmob/config.yaml)"
if [[ -f "${CONF}" ]]; then
  pass "config present"
  perms="$(stat -c %a "${CONF}" 2>/dev/null || echo '?')"
  owner="$(stat -c %U:%G "${CONF}" 2>/dev/null || echo '?')"
  [[ "${perms}" == "640" ]] && pass "mode 640" || warn "mode ${perms} (expected 640)"
  [[ "${owner}" == "root:healthmob" ]] && pass "owner root:healthmob" || warn "owner ${owner} (expected root:healthmob)"
  # Multi-line single-quoted python (no heredoc: heredocs inside $() do not
  # parse reliably). The python code must contain no single quotes.
  if [[ -x "${VENV_PY}" ]] && out="$("${VENV_PY}" -c '
import sys, yaml
cfg = yaml.safe_load(open(sys.argv[1])) or {}
mob = cfg.get("mob") or {}
node = mob.get("node_id")
assert node == sys.argv[2], "node_id mismatch: %r != %r" % (node, sys.argv[2])
hosts = cfg.get("hosts") or []
peers = mob.get("peers") or {}
assert len(hosts) == 8, "expected 8 hosts, got %d" % len(hosts)
assert len(peers) == 7, "expected 7 peers, got %d" % len(peers)
pw = (cfg.get("alerting") or {}).get("smtp_password") or ""
ra = (cfg.get("alerting") or {}).get("realert_interval_hours")
print("node_id=%s interval=%s realert_h=%s hosts=%d peers=%d smtp=%s" % (node, mob.get("interval"), ra, len(hosts), len(peers), "set" if pw else "EMPTY"))
' "${CONF}" "${NODE_ID}" 2>&1)"; then
    pass "config parses; ${out}"
    [[ "${out}" == *"smtp=EMPTY"* ]] && warn "smtp_password empty in rendered config - alert emails disabled (set HEALTHMOB_SMTP_PASSWORD in config.env, rm ${CONF}, re-run bootstrap)"
  elif [[ -x "${VENV_PY}" ]]; then
    fail "config parse/validate failed: ${out}"
  else
    skip "cannot validate config (venv missing)"
  fi
else
  fail "config missing - run sudo ./bootstrap.sh"
fi

# ------------------------------------------------------------- 5. service
section "5. systemd unit"
if [[ -f "${UNIT_DST}" ]]; then
  if cmp -s "${REPO_DIR}/systemd/healthmob.service" "${UNIT_DST}"; then
    pass "unit matches repo template"
  else
    warn "unit differs from repo template - re-run sudo ./bootstrap.sh"
  fi
  systemctl is-enabled --quiet healthmob.service 2>/dev/null && pass "enabled" || fail "not enabled"
  systemctl is-active --quiet healthmob.service 2>/dev/null && pass "active" || fail "not active (journalctl -u healthmob -n 20)"
else
  fail "unit missing - run sudo ./bootstrap.sh"
fi

# -------------------------------------------------------------- 6. runtime
section "6. runtime (port 8899 / /status)"
if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/8899" 2>/dev/null; then
  pass "port 8899 listening"
  if [[ -x "${VENV_PY}" ]] && out="$("${VENV_PY}" -c '
import json, time, urllib.request
d = json.loads(urllib.request.urlopen("http://127.0.0.1:8899/status", timeout=3).read())
checks = d.get("checks", [])
bad = [c for c in checks if not c.get("success", True)]
age = time.time() - d.get("timestamp", 0)
print("status=%s checks=%d last_cycle_age=%.0fs" % (d.get("status"), len(checks), age))
for c in bad:
    print("  degraded: %s %s: %s" % (c.get("host_name"), c.get("type"), str(c.get("msg"))[:100]))
' 2>&1)"; then
    pass "/status: ${out}"
    grep -q "degraded:" <<<"${out}" && warn "current failures listed above (may be blacked-out or throttled)"
  else
    warn "port open but /status unreadable: ${out:-?}"
  fi
else
  fail "port 8899 not listening - is healthmob running?"
fi

# --------------------------------------------------------------- 7. journal
section "7. recent journal errors"
if have journalctl; then
  if errs="$(journalctl -u healthmob.service -p err --since "-24h" --no-pager -q 2>/dev/null | tail -n 5)"; then
    if [[ -n "${errs}" ]]; then
      warn "recent err-level journal entries:"
      echo "${errs}" | sed 's/^/         /'
    else
      pass "no err-level entries in the last 24h"
    fi
  else
    skip "journal not readable (run with sudo)"
  fi
else
  skip "journalctl not available"
fi

# ------------------------------------------------------- 8. node_exporter
section "8. node_exporter (scripts/06-node-exporter.sh)"
NE_BIN=/usr/local/bin/node_exporter
NE_UNIT=/etc/systemd/system/node_exporter.service
NE_PIN="v1.13.1"
if ! getent passwd node-exporter >/dev/null; then
  fail "user node-exporter missing - run sudo ./bootstrap.sh"
else
  pass "user node-exporter exists"
fi
if [[ ! -x "${NE_BIN}" ]]; then
  fail "${NE_BIN} missing - run sudo ./bootstrap.sh"
else
  ne_ver="$("${NE_BIN}" --version 2>&1 | head -n 1)"
  if grep -q "version ${NE_PIN#v}" <<<"${ne_ver}"; then
    pass "binary is pinned ${NE_PIN}: ${ne_ver}"
  else
    warn "binary reports '${ne_ver:-?}', pin is ${NE_PIN} - re-run sudo ./bootstrap.sh"
  fi
fi
if [[ -f "${NE_UNIT}" ]]; then
  if cmp -s "${REPO_DIR}/systemd/node_exporter.service" "${NE_UNIT}"; then
    pass "unit matches repo template"
  else
    warn "unit differs from repo template - re-run sudo ./bootstrap.sh"
  fi
  systemctl is-enabled --quiet node_exporter.service 2>/dev/null && pass "enabled" || fail "not enabled"
  systemctl is-active --quiet node_exporter.service 2>/dev/null && pass "active" || fail "not active (journalctl -u node_exporter -n 20)"
else
  fail "unit missing - run sudo ./bootstrap.sh"
fi
if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/9100" 2>/dev/null; then
  pass "port 9100 listening"
  if have curl; then
    # Capture the body before grepping: with `curl | grep -q`, grep exits on
    # the first match and closes the pipe while curl is still writing - curl
    # then dies of EPIPE (rc 23) and, under pipefail, a healthy exporter
    # looks broken. node_exporter bodies run ~68 KB - over the 64 KB pipe
    # buffer - with the match in the first quarter of them.
    if ne_metrics="$(curl -fsS -m 5 http://127.0.0.1:9100/metrics 2>/dev/null)" &&
       grep -q '^node_exporter_build_info' <<<"${ne_metrics}"; then
      pass "/metrics serves node_exporter_build_info"
    else
      warn "port 9100 open but node_exporter_build_info not in /metrics"
    fi
  else
    skip "curl not available - /metrics content check skipped"
  fi
else
  fail "port 9100 not listening - is node_exporter running?"
fi

# ------------------------------------------------- 9. fleet DNS (07-dns.sh)
section "9. fleet DNS -> Pi-hole pair (scripts/07-dns.sh)"
FLEET_DNS="192.168.0.202,192.168.0.204"
if have nmcli; then
  _dev="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
  _conn="$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null |
             awk -F: -v d="${_dev}" '$2 == d {print $1; exit}')"
  if [[ -n "${_conn}" ]]; then
    _dns="$(nmcli -g ipv4.dns con show "${_conn}" 2>/dev/null | tr ';' ',' | sed 's/,$//')"
    if [[ "${_dns}" == "${FLEET_DNS}" ]]; then
      pass "NM '${_conn}' ipv4.dns = Pi-hole pair"
    else
      fail "NM '${_conn}' ipv4.dns = '${_dns:-<unset>}' (want ${FLEET_DNS}) - re-run scripts/07-dns.sh"
    fi
  else
    fail "no active NM connection on ${_dev:-<none>} - cannot verify the DNS profile"
  fi
else
  skip "nmcli not available"
fi
if grep -q "192.168.0.202" /etc/resolv.conf 2>/dev/null &&
   grep -q "192.168.0.204" /etc/resolv.conf 2>/dev/null; then
  pass "/etc/resolv.conf lists both pair servers"
else
  fail "/etc/resolv.conf missing pair servers: $(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"
fi
if have tailscale && systemctl is-active --quiet tailscaled 2>/dev/null; then
  if head -3 /etc/resolv.conf 2>/dev/null | grep -qi "tailscale"; then
    fail "/etc/resolv.conf is tailscale-generated - run: sudo tailscale set --accept-dns=false, then re-run scripts/07-dns.sh"
  else
    pass "tailscaled active but not managing /etc/resolv.conf (accept-dns off)"
  fi
else
  skip "tailscaled not running - resolv.conf ownership check n/a"
fi

printf '\n%s\n' "${B}== summary ==${N}"
echo "  pass: ${PASS}  fail: ${FAIL}  warn: ${WARN}  skip: ${SKIP}"
[[ "${FAIL}" -eq 0 ]] && exit 0 || exit 1
