#!/bin/sh
# Wi-Fi supervision for the online landscape client (sourced by
# landscape-partial.sh). The Kindle powers the radio down when it is idle or
# asleep, so the client must detect that and bring the link back instead of
# only retrying the HTTP request. POSIX sh only: the device uses ash.
#
# All checks are read-only when the link is healthy; writes happen only during
# recovery, so the normal one-minute refresh does not disturb Wi-Fi settings.

# Config locations for kindle-network static-IP helper; tests may override these.
NET_DIR=${KINDLE_NET_CONFIG_DIR:-/mnt/us/extensions/kindle-network}
NET_AUTO=${KINDLE_NET_AUTO:-$NET_DIR/auto.sh}

# Outage backoff and first-drop snapshot state across main-loop iterations.
network_last_cycle=${network_last_cycle:-0}
network_cycle_streak=${network_cycle_streak:-0}
network_drop_captured=${network_drop_captured:-0}

# Log timestamped recovery/failure diagnostics to stderr and optionally persist
# recent lines to KINDLE_WIFI_EVENT_LOG (capped at 200 lines) for post-mortem.
network_log() {
  ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  [ -n "$ts" ] || ts='unknown-time'
  line="[$ts] $*"
  printf '%s\n' "$line" >&2
  log_file=${KINDLE_WIFI_EVENT_LOG:-}
  [ -n "$log_file" ] || return 0
  log_dir=$(dirname "$log_file" 2>/dev/null)
  [ -n "$log_dir" ] && [ ! -d "$log_dir" ] && mkdir -p "$log_dir" 2>/dev/null
  printf '%s\n' "$line" >> "$log_file" 2>/dev/null || return 0
  lines=$(wc -l < "$log_file" 2>/dev/null)
  case "$lines" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$lines" -gt 220 ]; then
        tail -n 200 "$log_file" > "${log_file}.tmp" 2>/dev/null && \
          mv "${log_file}.tmp" "$log_file" 2>/dev/null || \
          rm -f "${log_file}.tmp" 2>/dev/null
      fi
      ;;
  esac
}

# Print the LIPC radio switch (0/1). Fails when the property is unreadable.
network_wifi_state() {
  value=$(lipc-get-prop com.lab126.cmd wirelessEnable 2>/dev/null) || return 1
  case "$value" in 0|1) printf '%s\n' "$value" ;; *) return 1 ;; esac
}

# Set the LIPC radio switch. Callers treat a failure as "will retry".
network_wifi_set() {
  lipc-set-prop com.lab126.cmd wirelessEnable "$1"
}

# True when wpa_supplicant finished L2 association (even before IPv4 is ready).
network_wpa_completed() {
  status=$(wpa_cli -i wlan0 status 2>/dev/null) || return 1
  printf '%s\n' "$status" | grep -q '^wpa_state=COMPLETED$'
}

# True only when wpa_supplicant finished association and IPv4 is configured;
# a COMPLETED state without an address would still fail every curl.
network_associated() {
  network_wpa_completed || return 1
  ifconfig wlan0 2>/dev/null | grep -q 'inet addr:' || return 1
}

# True when kindle-network is configured for static IP assignment.
network_static_active() {
  [ -r "$NET_DIR/mode" ] || return 1
  mode=$(tr -d ' \t\r\n' < "$NET_DIR/mode" 2>/dev/null)
  [ "$mode" = static ]
}

# Re-apply static IP/gateway/DNS and ensure auto.sh's monitor loop is running
# (recovers immediately when USB unmount or reboot stopped auto.sh).
network_apply_static() {
  network_static_active || return 0
  [ -f "$NET_AUTO" ] || return 0
  /bin/sh "$NET_AUTO" --ensure </dev/null >/dev/null 2>&1
  /bin/sh "$NET_AUTO" --tick </dev/null >/dev/null 2>&1
}

# Poll association for up to $1 seconds (default 60) before giving up.
# In static mode, invoke auto.sh immediately once COMPLETED instead of waiting
# for the external cron/loop interval.
network_wait_connected() {
  limit=${1:-${KINDLE_WIFI_WAIT_SECONDS:-60}}
  tries=0
  while [ "$tries" -lt "$limit" ]; do
    network_associated && return 0
    if network_wpa_completed && network_static_active; then
      network_apply_static
      network_associated && return 0
    fi
    sleep 1
    tries=$((tries + 1))
  done
  return 1
}

# Cheap health check run before every fetch; performs no writes.
network_online() {
  [ "$(network_wifi_state)" = 1 ] || return 1
  network_associated
}

# Target SSID configured by kindle-network (or test override), if any.
network_target_ssid() {
  nh_ssid=${KINDLE_WIFI_SSID:-}
  if [ -z "$nh_ssid" ] && [ -r "$NET_DIR/ssid" ]; then
    nh_ssid=$(tr -d '\r\n' < "$NET_DIR/ssid" 2>/dev/null)
  fi
  if [ -n "$nh_ssid" ]; then
    printf '%s\n' "$nh_ssid"
  fi
}

# Extract wpa_state from wpa_cli status, returning non-zero when unavailable.
network_wpa_state() {
  nh_status=$(wpa_cli -i wlan0 status 2>/dev/null) || return 1
  nh_state=$(printf '%s\n' "$nh_status" | sed -n 's/^wpa_state=//p' | head -1 | tr -d '\r')
  [ -n "$nh_state" ] || return 1
  printf '%s\n' "$nh_state"
}

# True when wpa_supplicant is already associating, handshaking, or completed.
network_wpa_handshaking() {
  nh_state=$(network_wpa_state 2>/dev/null) || return 1
  case "$nh_state" in
    AUTHENTICATING|ASSOCIATING|ASSOCIATED|4WAY_HANDSHAKE|GROUP_HANDSHAKE|COMPLETED) return 0 ;;
    *) return 1 ;;
  esac
}

# Read-only one-line diagnostic summary (never logs credentials, never fails).
network_diag_summary() {
  nh_radio=$(network_wifi_state 2>/dev/null) || nh_radio='?'
  [ -n "$nh_radio" ] || nh_radio='?'
  nh_wifid=$(lipc-get-prop com.lab126.wifid enable 2>/dev/null) || nh_wifid='?'
  nh_wifid=$(printf '%s' "$nh_wifid" | tr -d '\r\n')
  [ -n "$nh_wifid" ] || nh_wifid='?'
  nh_cm=$(lipc-get-prop com.lab126.wifid cmState 2>/dev/null) || nh_cm='?'
  nh_cm=$(printf '%s' "$nh_cm" | tr -d '\r\n')
  [ -n "$nh_cm" ] || nh_cm='?'
  nh_profiles=$(lipc-get-prop com.lab126.wifid profileCount 2>/dev/null) || nh_profiles='?'
  nh_profiles=$(printf '%s' "$nh_profiles" | tr -d '\r\n')
  [ -n "$nh_profiles" ] || nh_profiles='?'
  nh_wpa_out=$(wpa_cli -i wlan0 status 2>/dev/null) || nh_wpa_out=''
  nh_wpa=$(printf '%s\n' "$nh_wpa_out" | sed -n 's/^wpa_state=//p' | head -1 | tr -d '\r')
  [ -n "$nh_wpa" ] || nh_wpa='?'
  nh_ssid=$(printf '%s\n' "$nh_wpa_out" | sed -n 's/^ssid=//p' | head -1 | tr -d '\r')
  [ -n "$nh_ssid" ] || nh_ssid='-'
  nh_list_out=$(wpa_cli -i wlan0 list_networks 2>/dev/null) || nh_list_out=''
  nh_nets=$(printf '%s\n' "$nh_list_out" | awk '/^[0-9]/{c++} END{print c+0}')
  case "$nh_nets" in ''|*[!0-9]*) nh_nets=0 ;; esac
  nh_if_out=$(ifconfig wlan0 2>/dev/null) || nh_if_out=''
  nh_ip=$(printf '%s\n' "$nh_if_out" | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
  [ -n "$nh_ip" ] || nh_ip='none'
  nh_route_out=$(route -n 2>/dev/null) || nh_route_out=''
  nh_gw=$(printf '%s\n' "$nh_route_out" | awk '$1=="0.0.0.0" && $NF=="wlan0" {print $2; exit}')
  [ -n "$nh_gw" ] || nh_gw='none'
  printf 'radio=%s wifid_en=%s cm=%s profiles=%s wpa=%s ssid=%s nets=%s ip=%s gw=%s\n' \
    "$nh_radio" "$nh_wifid" "$nh_cm" "$nh_profiles" "$nh_wpa" "$nh_ssid" "$nh_nets" "$nh_ip" "$nh_gw"
  return 0
}

# Persist a one-shot diagnostic snapshot on the first drop of each outage.
# Must be called directly (not in a subshell) so network_drop_captured persists.
network_capture_drop_snapshot() {
  nh_snap=${KINDLE_WIFI_DROP_LOG:-}
  [ -n "$nh_snap" ] || return 0
  [ "${network_drop_captured:-0}" -eq 0 ] || return 0
  network_drop_captured=1
  nh_snap_dir=$(dirname "$nh_snap" 2>/dev/null)
  if [ -n "$nh_snap_dir" ] && [ ! -d "$nh_snap_dir" ]; then
    mkdir -p "$nh_snap_dir" 2>/dev/null || return 0
  fi
  nh_ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
  [ -n "$nh_ts" ] || nh_ts='unknown-time'
  nh_summary=$(network_diag_summary)
  {
    printf '=== [%s] DROP SNAPSHOT: %s ===\n' "$nh_ts" "${1:-unknown}"
    printf 'summary: %s\n' "$nh_summary"
    printf -- '--- wpa_cli status ---\n'
    wpa_cli -i wlan0 status 2>/dev/null
    printf -- '--- wpa_cli list_networks ---\n'
    wpa_cli -i wlan0 list_networks 2>/dev/null
    printf -- '--- ifconfig wlan0 ---\n'
    ifconfig wlan0 2>/dev/null
    printf -- '--- route -n ---\n'
    route -n 2>/dev/null
    printf -- '--- processes ---\n'
    ps 2>/dev/null | grep -E 'wifid|wpa_supplicant|udhcpc|auto\.sh' | grep -v grep
    printf -- '--- dmesg ---\n'
    dmesg 2>/dev/null | grep -i -E 'wlan|wifi|ar6|ath|cfg80211|dhcp|link' | tail -n 30
    printf '\n'
  } >> "$nh_snap" 2>/dev/null || return 0
  nh_lines=$(wc -l < "$nh_snap" 2>/dev/null)
  case "$nh_lines" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$nh_lines" -gt 450 ]; then
        tail -n 400 "$nh_snap" > "${nh_snap}.tmp" 2>/dev/null && \
          mv "${nh_snap}.tmp" "$nh_snap" 2>/dev/null || \
          rm -f "${nh_snap}.tmp" 2>/dev/null
      fi
      ;;
  esac
  return 0
}

# Reset outage backoff and first-drop snapshot state once online again.
network_mark_healthy() {
  network_last_cycle=0
  network_cycle_streak=0
  network_drop_captured=0
}

# Cooldown seconds before the next radio power-cycle during a sustained outage.
network_cycle_cooldown() {
  case "${KINDLE_WIFI_CYCLE_COOLDOWN_SECONDS:-}" in
    ''|*[!0-9]*)
      if [ "${network_cycle_streak:-0}" -ge 3 ]; then
        printf '900\n'
      else
        printf '300\n'
      fi
      ;;
    *)
      printf '%s\n' "$KINDLE_WIFI_CYCLE_COOLDOWN_SECONDS"
      ;;
  esac
}

# True when enough time has passed since the previous radio power-cycle.
network_cycle_allowed() {
  case "${network_last_cycle:-0}" in ''|*[!0-9]*) return 0 ;; esac
  [ "${network_last_cycle:-0}" -gt 0 ] || return 0
  nh_cooldown=$(network_cycle_cooldown)
  [ "${nh_cooldown:-0}" -gt 0 ] || return 0
  nh_now=$(date +%s 2>/dev/null)
  case "$nh_now" in ''|*[!0-9]*) return 0 ;; esac
  [ $((nh_now - network_last_cycle)) -ge "$nh_cooldown" ]
}

# Re-assert the screensaver block. If powerd drops it the device sleeps and
# powers the radio down, which looks exactly like a Wi-Fi outage from here.
network_keep_awake() {
  lipc-set-prop com.lab126.powerd preventScreenSaver 1 >/dev/null 2>&1
}

# Enable wireless daemons, ask wifid to connect the saved profile, and nudge
# wpa_supplicant only when forced ($1=1) or not already associating/handshaking.
network_kick_radio() {
  nh_force=${1:-0}
  network_wifi_set 1 >/dev/null 2>&1
  lipc-set-prop com.lab126.wifid enable 1 >/dev/null 2>&1
  lipc-set-prop com.lab126.cmd ensureConnection wifi >/dev/null 2>&1
  nh_ssid=$(network_target_ssid)
  if [ -n "$nh_ssid" ]; then
    lipc-set-prop com.lab126.wifid cmConnect "$nh_ssid" >/dev/null 2>&1
    sleep "${KINDLE_WIFI_CONNECT_SETTLE_SECONDS:-2}"
  fi
  if [ "$nh_force" = 1 ] || ! network_wpa_handshaking; then
    wpa_cli -i wlan0 enable_network all >/dev/null 2>&1
    wpa_cli -i wlan0 reconnect >/dev/null 2>&1
    wpa_cli -i wlan0 reassociate >/dev/null 2>&1
  fi
}

# Full radio toggle used when soft reconnect fails or repeated curl errors occur.
# Waits for teardown and initialization before triggering connection to avoid races.
network_cycle_radio() {
  nh_force=${1:-0}
  network_wifi_set 0 >/dev/null 2>&1
  lipc-set-prop com.lab126.wifid enable 0 >/dev/null 2>&1
  sleep "${KINDLE_WIFI_CYCLE_DOWN_SECONDS:-4}"
  network_wifi_set 1 >/dev/null 2>&1
  lipc-set-prop com.lab126.wifid enable 1 >/dev/null 2>&1
  sleep "${KINDLE_WIFI_CYCLE_UP_SECONDS:-5}"
  network_kick_radio "$nh_force"
}

# Restore the link with the smallest step that works:
#   1. if already COMPLETED in static mode without IPv4, invoke auto.sh first,
#   2. turn wireless/wifid on, call cmConnect, and nudge wpa_supplicant if idle,
#   3. toggle the radio off and on with settle waits and cooldown backoff.
network_ensure_online() {
  if network_online; then
    if [ "${network_cycle_streak:-0}" -ne 0 ] || [ "${network_drop_captured:-0}" -ne 0 ]; then
      network_mark_healthy
    fi
    return 0
  fi
  network_capture_drop_snapshot 'offline'
  network_log "Wi-Fi offline ($(network_diag_summary)); attempting recovery."
  if [ "$(network_wifi_state 2>/dev/null)" = 1 ] && network_wpa_completed && network_static_active; then
    network_log 'Associated without IPv4 in static mode; invoking auto.sh.'
    network_apply_static
    if network_online; then
      network_mark_healthy
      network_log 'Static IP restored without restarting radio.'
      return 0
    fi
  fi
  if [ "$(network_wifi_state 2>/dev/null)" != 1 ]; then
    network_log 'Wi-Fi radio is off; enabling.'
  fi
  network_kick_radio 0
  if network_wait_connected "${KINDLE_WIFI_RECOVER_SECONDS:-30}"; then
    network_static_active && network_apply_static
    network_mark_healthy
    network_log 'Wi-Fi recovered via soft reconnect.'
    return 0
  fi
  if ! network_cycle_allowed; then
    network_log "Soft reconnect failed ($(network_diag_summary)); radio toggle cooling down (streak=$network_cycle_streak)."
    return 1
  fi
  network_log "Soft reconnect failed ($(network_diag_summary)); toggling the radio."
  nh_now=$(date +%s 2>/dev/null)
  case "$nh_now" in ''|*[!0-9]*) nh_now=0 ;; esac
  network_last_cycle=$nh_now
  network_cycle_streak=$((network_cycle_streak + 1))
  network_cycle_radio 0
  if network_wait_connected "${KINDLE_WIFI_RECOVER_SECONDS:-30}"; then
    network_static_active && network_apply_static
    network_mark_healthy
    network_log 'Wi-Fi recovered after radio toggle.'
    return 0
  fi
  network_log "Wi-Fi recovery failed ($(network_diag_summary)); retrying next cycle."
  return 1
}

# Force recovery even when local link state looks online (e.g. static IP stays
# bound on wlan0 while route, AP session, or driver TX queue is wedged).
# Escalates to a radio power-cycle at streak >= 6.
network_force_recover() {
  nh_streak=${1:-3}
  network_capture_drop_snapshot "force_recover streak=$nh_streak"
  network_log "Consecutive fetch failures ($nh_streak); forcing Wi-Fi recovery."
  network_static_active && network_apply_static
  network_kick_radio 1
  if [ "$nh_streak" -ge 6 ] || ! network_wait_connected "${KINDLE_WIFI_RECOVER_SECONDS:-30}"; then
    network_log "Escalating to radio toggle (streak=$nh_streak)."
    nh_now=$(date +%s 2>/dev/null)
    case "$nh_now" in ''|*[!0-9]*) nh_now=0 ;; esac
    network_last_cycle=$nh_now
    network_cycle_streak=$((network_cycle_streak + 1))
    network_cycle_radio 1
    if ! network_wait_connected "${KINDLE_WIFI_RECOVER_SECONDS:-30}"; then
      network_log "Forced Wi-Fi recovery failed ($(network_diag_summary)); retrying later."
      return 1
    fi
  fi
  network_static_active && network_apply_static
  network_mark_healthy
  network_log 'Forced Wi-Fi recovery completed.'
  return 0
}
