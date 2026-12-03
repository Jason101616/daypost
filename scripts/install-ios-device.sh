#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
# shellcheck source=scripts/lib/toolchain.sh
source "$ROOT_DIR/scripts/lib/toolchain.sh"
# shellcheck source=scripts/lib/device.sh
source "$ROOT_DIR/scripts/lib/device.sh"

# The last assignment wins, so Config/Local.xcconfig overrides the defaults.
xcconfig_value() {
  cat "$ROOT_DIR/Config/Identity.xcconfig" "$ROOT_DIR/Config/Local.xcconfig" 2>/dev/null |
    awk -v key="$1" '$1 == key && $2 == "=" {value = $3} END {print value}'
}

detect_development_team() {
  if [[ -n "${DEVELOPMENT_TEAM_ID:-}" ]]; then
    printf '%s\n' "$DEVELOPMENT_TEAM_ID"
    return 0
  fi

  local bundle_id="${1:-}"
  if [[ -n "$bundle_id" ]]; then
    local profile plist app_id team_id
    while IFS= read -r profile; do
      plist="$(mktemp "${TMPDIR:-/tmp}/localjournal-profile.plist.XXXXXX")"
      if security cms -D -i "$profile" > "$plist" 2>/dev/null; then
        app_id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$plist" 2>/dev/null || true)"
        team_id="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$plist" 2>/dev/null || true)"
        rm -f "$plist"
        if [[ "$app_id" == *".${bundle_id}" && -n "$team_id" ]]; then
          printf '%s\n' "$team_id"
          return 0
        fi
      else
        rm -f "$plist"
      fi
    done < <(
      find \
        "$HOME/Library/MobileDevice/Provisioning Profiles" \
        "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
        -type f \( -name '*.mobileprovision' -o -name '*.provisionprofile' \) 2>/dev/null
    )
  fi

  xcconfig_value DEVELOPMENT_TEAM
}

canonical_path() {
  local python_bin="${PYTHON3_BIN:-}"
  if [[ -z "$python_bin" && -x /usr/bin/python3 ]]; then
    python_bin=/usr/bin/python3
  fi
  if [[ -z "$python_bin" && -n "${DEVELOPER_DIR:-}" && -x "$DEVELOPER_DIR/usr/bin/python3" ]]; then
    python_bin="$DEVELOPER_DIR/usr/bin/python3"
  fi
  if [[ -z "$python_bin" ]]; then
    python_bin="$(command -v python3 || true)"
  fi
  if [[ -z "$python_bin" ]]; then
    echo "A Python 3 runtime is required to validate DERIVED_DATA safely." >&2
    return 1
  fi

  "$python_bin" - "$1" <<'PY'
import os
import sys

requested = sys.argv[1]
if any(ord(character) < 32 or ord(character) == 127 for character in requested):
    print("Refusing DERIVED_DATA path containing control characters", file=sys.stderr)
    raise SystemExit(1)
print(os.path.realpath(os.path.abspath(os.path.expanduser(requested))))
PY
}

prepare_owned_derived_data() {
  local default_path="$HOME/Library/Developer/Xcode/DerivedData/LocalJournal-Install"
  local requested_path="${DERIVED_DATA:-$default_path}"
  local canonical_default canonical_requested marker owner_token basename
  canonical_default="$(canonical_path "$default_path")"
  canonical_requested="$(canonical_path "$requested_path")"
  marker="$canonical_requested/.localjournal-derived-data-owner"
  owner_token='localjournal-install-ios-device-v1'
  basename="$(basename "$canonical_requested")"

  case "$basename" in
    LocalJournal-*) ;;
    *)
      echo "Refusing unsafe DERIVED_DATA path (basename must start with LocalJournal-): $canonical_requested" >&2
      return 1
      ;;
  esac

  case "$canonical_requested" in
    /|"$HOME"|"$ROOT_DIR"|"$(dirname "$ROOT_DIR")")
      echo "Refusing unsafe DERIVED_DATA path: $canonical_requested" >&2
      return 1
      ;;
  esac

  if [[ -e "$canonical_requested" && ! -d "$canonical_requested" ]]; then
    echo "Refusing non-directory DERIVED_DATA path: $canonical_requested" >&2
    return 1
  fi

  if [[ -d "$canonical_requested" ]]; then
    if [[ -f "$marker" && ! -L "$marker" ]] && grep -Fqx "$owner_token" "$marker"; then
      : # A regular, exact marker proves this script owns the directory.
    elif [[ "$requested_path" == "$default_path"
            && "$canonical_requested" == "$canonical_default"
            && ! -L "$requested_path"
            && ! -e "$marker"
            && ! -L "$marker" ]]; then
      : # Adopt the exact, non-symlink legacy default used before markers existed.
    else
      echo "Refusing to remove unowned DERIVED_DATA directory: $canonical_requested" >&2
      echo "Choose a new LocalJournal-* path or remove the directory manually after inspection." >&2
      return 1
    fi
    rm -rf -- "$canonical_requested"
  fi

  mkdir -p "$canonical_requested"
  printf '%s\n' "$owner_token" > "$canonical_requested/.localjournal-derived-data-owner"
  DERIVED_DATA="$canonical_requested"
}

if [[ "${DERIVED_DATA_GUARD_ONLY:-0}" == "1" ]]; then
  prepare_owned_derived_data
  echo "Prepared owned DerivedData: $DERIVED_DATA"
  exit 0
fi

localjournal_require_xcode
xcodebuild -version

DEVICE_ID="$(localjournal_find_ios_device_id)"

if [[ -z "$DEVICE_ID" ]]; then
  cat >&2 <<'MSG'
No trusted iPhone/iPad was detected.
Plug in the phone, unlock it, and tap "Trust This Computer", then rerun this script.
MSG
  exit 3
fi

echo "Using iOS device: $DEVICE_ID"

DEVICE_LIST_JSON="$(mktemp "${TMPDIR:-/tmp}/localjournal-devices.json.XXXXXX")"
trap 'rm -f "$DEVICE_LIST_JSON"' EXIT
if ! xcrun devicectl list devices --json-output "$DEVICE_LIST_JSON" >/dev/null 2>&1; then
  echo "Could not inspect the selected device with devicectl." >&2
  exit 5
fi

DEVICE_STATUS="$(python3 - "$DEVICE_LIST_JSON" "$DEVICE_ID" <<'PY'
import json
import sys

document_path, selected_id = sys.argv[1:]
with open(document_path, encoding="utf-8") as handle:
    devices = json.load(handle).get("result", {}).get("devices", [])

for device in devices:
    hardware = device.get("hardwareProperties", {})
    if selected_id not in {device.get("identifier"), hardware.get("udid")}:
        continue
    connection = device.get("connectionProperties", {})
    properties = device.get("deviceProperties", {})
    print("|".join([
        str(connection.get("tunnelState", "unknown")),
        str(properties.get("ddiServicesAvailable", False)).lower(),
        str(hardware.get("reality", "unknown")),
        str(hardware.get("deviceType", "unknown")),
    ]))
    break
PY
)"

if [[ -z "$DEVICE_STATUS" ]]; then
  echo "The selected DEVICE_ID is not present in devicectl: $DEVICE_ID" >&2
  exit 5
fi
if [[ "$DEVICE_STATUS" != connected\|* ]]; then
  cat >&2 <<'MSG'
The selected iPhone or iPad is known to Xcode, but it is currently unavailable.

On the device:
  1. Keep it connected by USB.
  2. Unlock it and leave it on the Home Screen.
  3. Confirm any "Trust This Computer" or Developer Mode prompt.

Then rerun this script.
MSG
  exit 5
fi

if [[ "$DEVICE_STATUS" != *"|true|physical|"* ]]; then
  cat >&2 <<'MSG'
The selected destination is not a connected physical iPhone/iPad with DDI services available.

On the device:
  1. Unlock it.
  2. Confirm any "Trust This Computer" prompt.
  3. Enable Developer Mode in Settings > Privacy & Security > Developer Mode.
  4. Reboot/confirm Developer Mode if iOS asks, then keep the phone unlocked.

Then rerun this script.
MSG
  exit 5
fi

xcodegen generate

prepare_owned_derived_data

SCHEME="LocalJournal-iOS"
BUNDLE_ID_PREFIX="$(xcconfig_value DAYPOST_BUNDLE_ID_PREFIX)"
BUNDLE_ID="$BUNDLE_ID_PREFIX.LocalJournal"
FULL_PRODUCT_NAME="LocalJournal.app"
CONFIGURATION="${CONFIGURATION:-Release}"
if [[ "${FREE_PROVISIONING:-0}" == "1" ]]; then
  echo "Using free-provisioning mode: iCloud entitlements are disabled for this install."
  SCHEME="LocalJournal-iOS-Free"
  BUNDLE_ID="$BUNDLE_ID_PREFIX.LocalJournalFree"
  FULL_PRODUCT_NAME="LocalJournalFree.app"
fi

DESTINATION="id=$DEVICE_ID"
echo "Using build destination: $DESTINATION"
if ! xcodebuild -project "$ROOT_DIR/LocalJournal.xcodeproj" -scheme "$SCHEME" -showdestinations 2>/dev/null | grep -q "id:$DEVICE_ID"; then
  cat >&2 <<'MSG'
Xcode does not currently list this iPhone as an available development destination.
The script will still target the detected device id; if build fails, unlock the
iPhone, trust this Mac, enable Developer Mode, reconnect USB, then rerun.
MSG
fi

DETECTED_TEAM_ID="$(detect_development_team "$BUNDLE_ID")"
if [[ -n "$DETECTED_TEAM_ID" ]]; then
  echo "Using development team: $DETECTED_TEAM_ID"
fi

BUILD_ARGS=(
  -project "$ROOT_DIR/LocalJournal.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "$DESTINATION" \
  -derivedDataPath "$DERIVED_DATA" \
  -allowProvisioningUpdates \
  -allowProvisioningDeviceRegistration
)
if [[ -n "$DETECTED_TEAM_ID" ]]; then
  BUILD_ARGS+=(DEVELOPMENT_TEAM="$DETECTED_TEAM_ID")
fi
echo "Using build configuration: $CONFIGURATION"

BUILD_LOG="$DERIVED_DATA/xcodebuild-install.log"
set +e
if [[ "${QUIET_XCODEBUILD:-1}" == "1" ]]; then
  echo "Building $SCHEME. Full log: $BUILD_LOG"
  xcodebuild -quiet "${BUILD_ARGS[@]}" build > "$BUILD_LOG" 2>&1
  XCODEBUILD_STATUS="$?"
  if [[ "$XCODEBUILD_STATUS" -ne 0 ]]; then
    tail -n 160 "$BUILD_LOG" >&2
  fi
else
  xcodebuild "${BUILD_ARGS[@]}" build 2>&1 | tee "$BUILD_LOG"
  XCODEBUILD_STATUS="${PIPESTATUS[0]}"
fi
set -e
if [[ "$XCODEBUILD_STATUS" -ne 0 ]]; then
  if grep -q "No Accounts" "$BUILD_LOG"; then
    cat >&2 <<'MSG'

Xcode signing is blocked because no usable Apple ID account is available to
xcodebuild. Open Xcode with the same XCODE_APP path, sign in under
Settings > Accounts, and let Xcode manage signing for the LocalJournal-iOS
target once. Then rerun this script.
MSG
  fi
  if grep -q "No profiles for" "$BUILD_LOG"; then
    cat >&2 <<'MSG'

Xcode could not find or create a provisioning profile for this bundle id.
After signing in to Xcode Accounts, rerun this script with the iPhone unlocked.
MSG
  fi
  exit "$XCODEBUILD_STATUS"
fi

APP_PATH="$(
  find "$DERIVED_DATA/Build/Products" \
    -path "*-iphoneos/$FULL_PRODUCT_NAME" \
    -type d \
    | head -n 1
)"

if [[ -z "$APP_PATH" ]]; then
  echo "Could not find built $FULL_PRODUCT_NAME under $DERIVED_DATA" >&2
  exit 4
fi

BUILT_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null || true)"
if [[ "$BUILT_BUNDLE_ID" != "$BUNDLE_ID" ]]; then
  echo "Refusing to install unexpected bundle id '$BUILT_BUNDLE_ID' from $APP_PATH" >&2
  exit 4
fi

echo "Installing $APP_PATH on $DEVICE_ID"
if xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"; then
  echo "Launching $BUNDLE_ID"
  LAUNCH_LOG="$DERIVED_DATA/devicectl-launch.log"
  set +e
  xcrun devicectl device process launch --device "$DEVICE_ID" --terminate-existing "$BUNDLE_ID" 2>&1 | tee "$LAUNCH_LOG"
  LAUNCH_STATUS="${PIPESTATUS[0]}"
  set -e
  if [[ "$LAUNCH_STATUS" -ne 0 ]]; then
    if grep -qi "profile has not been explicitly trusted" "$LAUNCH_LOG"; then
      cat >&2 <<'MSG'

The app was installed, but iOS blocked launch until the developer profile is trusted.
On the iPhone, open:
  Settings > General > VPN & Device Management
Then trust the Apple Development profile and rerun this script.
MSG
    fi
    exit "$LAUNCH_STATUS"
  fi
  exit 0
fi

echo "devicectl install failed; falling back to ios-deploy." >&2
ios-deploy --id "$DEVICE_ID" --bundle "$APP_PATH" --justlaunch --noninteractive
