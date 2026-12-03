#!/usr/bin/env bash

localjournal_find_xcode_app() {
  local candidate selected developer
  if [[ -n "${XCODE_APP:-}" && -d "$XCODE_APP/Contents/Developer" ]]; then
    printf '%s\n' "$XCODE_APP"
    return 0
  fi
  if [[ -n "${DEVELOPER_DIR:-}" && -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
    printf '%s\n' "${DEVELOPER_DIR%/Contents/Developer}"
    return 0
  fi
  selected="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$selected" && -x "$selected/usr/bin/xcodebuild" ]]; then
    printf '%s\n' "${selected%/Contents/Developer}"
    return 0
  fi
  while IFS= read -r candidate; do
    developer="$candidate/Contents/Developer"
    if [[ -x "$developer/usr/bin/xcodebuild" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done < <(
    find /Applications \
      -maxdepth 1 -name 'Xcode*.app' -type d 2>/dev/null | sort -Vr
  )
  return 1
}

localjournal_require_xcode() {
  local app
  app="$(localjournal_find_xcode_app)" || {
    echo "error: a full Xcode installation is required" >&2
    return 2
  }
  export XCODE_APP="$app"
  export DEVELOPER_DIR="$app/Contents/Developer"
  export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
  printf 'Using Xcode: %s\n' "$app"
}

localjournal_require_xcodegen() {
  local expected="${LOCALJOURNAL_XCODEGEN_VERSION:-2.45.4}"
  local actual
  command -v xcodegen >/dev/null 2>&1 || {
    echo "error: XcodeGen $expected is required" >&2
    return 2
  }
  actual="$(xcodegen --version | awk '{print $NF}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "error: XcodeGen drift: expected $expected, found $actual" >&2
    return 2
  fi
  printf 'XcodeGen: %s\n' "$actual"
}
