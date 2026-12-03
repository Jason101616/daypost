#!/usr/bin/env bash

localjournal_find_ios_device_id() {
  if [[ -n "${DEVICE_ID:-}" ]]; then
    printf '%s\n' "$DEVICE_ID"
    return 0
  fi

  local detected
  detected="$(
    xcrun xctrace list devices 2>/dev/null \
      | sed -nE 's/.*\([0-9]+(\.[0-9]+)*\) \(([0-9A-Fa-f-]{8,})\).*/\2/p' \
      | head -n 1 \
      || true
  )"
  if [[ -n "$detected" ]]; then
    printf '%s\n' "$detected"
    return 0
  fi

  ios-deploy -c 2>/dev/null \
    | sed -nE 's/.*Found ([0-9A-Fa-f-]+) .*/\1/p' \
    | head -n 1 \
    || true
}
