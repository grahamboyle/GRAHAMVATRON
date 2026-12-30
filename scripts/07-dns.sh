#!/usr/bin/env bash
set -euo pipefail

# 07-dns.sh - point this host's DNS at the Pi-hole pair (fleet DNS architecture).
#
# Fleet architecture (Dec 2026): every client host resolves through the
# Pi-hole pair GRAHAMICRON (192.168.0.202, HA primary) / BOYLINOCK
# (192.168.0.204, HA secondary). The router stays on Auto/Vodafone and is
# deliberately NOT relied on for DNS.
#
# This step is ALWAYS the LAST bootstrap step on purpose: everything
# before it (apt, git, pip, docker pulls) needs working DNS, so DNS is
# the last thing flipped - never the first.
#
# GRAHAMVATRON specifics:
#   * NetworkManager owns networking (no systemd-resolved, and no netplan
#     binary/generator on this host). The wired profile is the NM
#     connection on the default-route device (historically
#     "netplan-eth0"); `nmcli con mod` is both the runtime AND the
#     persistent change - NM keyfiles under
#     /etc/NetworkManager/system-connections survive reboots. The
#     /etc/netplan/90-NM-<uuid>.yaml files are inert exports (nothing
#     re-imports them); this script only warns if they still mention
#     stale DNS.
#   * tailscaled runs in "direct" DNS mode: while accept-dns (MagicDNS)
#     is on, tailscale OVERWRITES /etc/resolv.conf with 100.100.100.100
#     and NM's nameservers never take effect. The documented fix for
#     Pi-hole hosts is `tailscale set --accept-dns=false` - use `set`,
#     never `up`/`login` (those may silently revert the flag).
#     Trade-off: tailnet MagicDNS names (*.ts.net) stop resolving FROM
#     this host; tailnet IPs, `tailscale status` and all other traffic
#     keep working. (The alternative - an admin-console "Override local
#     DNS resolver" pointing at .202 - keeps MagicDNS but lives outside
#     git; rejected on purpose.)
#
# Idempotent: safe to re-run; only changes what drifted, then verifies
# /etc/resolv.conf really ended up on the pair. Exits non-zero with
# diagnostics if it did not.
#
# Usage: sudo ./bootstrap.sh                  (runs this as step 07)
#    or: sudo bash scripts/07-dns.sh          (standalone)

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

FLEET_DNS="192.168.0.202,192.168.0.204"

# --- 1. tailscale: stop it owning /etc/resolv.conf (direct mode) ----------
if command -v tailscale >/dev/null 2>&1 &&
   systemctl is-active --quiet tailscaled 2>/dev/null; then
  ts_on=0
  if prefs="$(tailscale debug prefs 2>/dev/null)"; then
    # "CorpDNS" is the prefs-JSON field behind --accept-dns.
    if grep -qE '"CorpDNS":[[:space:]]*true' <<<"${prefs}"; then
      ts_on=1
    fi
  fi
  # Fallback for builds where debug prefs is unavailable: is tailscale
  # actually writing the file right now?
  if (( ! ts_on )) && head -3 /etc/resolv.conf 2>/dev/null | grep -qi "tailscale"; then
    ts_on=1
  fi
  if (( ts_on )); then
    tailscale set --accept-dns=false
    echo "tailscale: --accept-dns=false (was overwriting /etc/resolv.conf with MagicDNS;"
    echo "         tailnet MagicDNS names no longer resolve from this host; IPs still work)"
  else
    echo "tailscale: accept-dns already off - /etc/resolv.conf is ours to manage"
  fi
fi

# --- 2. NM: pin the wired profile to the pair ------------------------------
if ! command -v nmcli >/dev/null 2>&1; then
  echo "ERROR: nmcli not found - cannot manage DNS on this host." >&2
  exit 1
fi

DEV="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -z "${DEV}" ]]; then
  echo "ERROR: no default route - cannot determine the wired interface." >&2
  exit 1
fi
CONN="$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null |
         awk -F: -v d="${DEV}" '$2 == d {print $1; exit}')"
if [[ -z "${CONN}" ]]; then
  echo "ERROR: no active NM connection on ${DEV}." >&2
  exit 1
fi

# nmcli -g joins list values with ';' (and appends a trailing one) -
# normalise to the comma form used by FLEET_DNS before comparing.
CURRENT="$(nmcli -g ipv4.dns con show "${CONN}" 2>/dev/null | tr ';' ',' | sed 's/,$//')"
if [[ "${CURRENT}" == "${FLEET_DNS}" ]]; then
  echo "NM connection '${CONN}': ipv4.dns already ${FLEET_DNS}."
else
  nmcli con mod "${CONN}" ipv4.dns "${FLEET_DNS}"
  echo "NM connection '${CONN}': ipv4.dns '${CURRENT:-<unset>}' -> '${FLEET_DNS}'"
  # reapply pushes the DNS change without re-establishing the link -
  # never `con up` here: it can drop the interface mid-bootstrap.
  nmcli dev reapply "${DEV}" 2>/dev/null || true
fi

# --- 3. Verify resolv.conf really ended up on the pair ---------------------
ok=0
for _ in 1 2 3 4 5; do
  if grep -q "192.168.0.202" /etc/resolv.conf 2>/dev/null &&
     grep -q "192.168.0.204" /etc/resolv.conf 2>/dev/null; then
    ok=1
    break
  fi
  sleep 1
done
if (( ! ok )); then
  echo "ERROR: /etc/resolv.conf does not list both Pi-hole pair servers." >&2
  echo "--- /etc/resolv.conf:" >&2
  cat /etc/resolv.conf >&2 2>/dev/null || true
  echo "--- nmcli dev show ${DEV} (DNS):" >&2
  nmcli dev show "${DEV}" 2>/dev/null | grep -iE "^IP4\.(DNS|DOMAIN)" >&2 || true
  echo "--- recent NetworkManager journal:" >&2
  journalctl -u NetworkManager -n 15 --no-pager 2>/dev/null | tail -n 15 >&2 || true
  exit 1
fi
echo "DNS verified: $(grep -h '^nameserver' /etc/resolv.conf | tr '\n' ' ')"

# --- 4. Informational: inert netplan exports --------------------------------
# No netplan binary/generator on this host, so nothing re-imports these;
# NM is the source of truth. Flag them once so nobody trips over stale
# DNS values sitting in them later.
stale_netplan="$(grep -lE 'nameservers|ipv4\.dns' /etc/netplan/*.y*ml 2>/dev/null || true)"
if [[ -n "${stale_netplan}" ]]; then
  echo "note: inert /etc/netplan yaml still references DNS (no netplan on this host - NM is authoritative):"
  while IFS= read -r f; do echo "  ${f}"; done <<<"${stale_netplan}"
fi