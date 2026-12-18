#!/bin/bash
# Package an unsigned build. Checks that the app and every extension carry the release version, as
# xcodebuild set it (MARKETING_VERSION and CURRENT_PROJECT_VERSION); a build without it is refused,
# not fixed up here, so ios-app.yml's check of the IPA can catch it.
# Pass --verify-release-toolchain (or set POKI_VERIFY_RELEASE_TOOLCHAIN=1) for external release
# packaging to enforce config/release-toolchain.json before producing the IPA.
set -euo pipefail
verify_toolchain="${POKI_VERIFY_RELEASE_TOOLCHAIN:-0}"
manifest=""
expected_xcode_build=""
expected_sdk_build=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --verify-release-toolchain)
      verify_toolchain=1
      shift
      ;;
    --manifest)
      [ "$#" -ge 2 ] || { echo "Missing value for --manifest" >&2; exit 2; }
      manifest="$2"
      shift 2
      ;;
    --expected-xcode-build)
      [ "$#" -ge 2 ] || { echo "Missing value for --expected-xcode-build" >&2; exit 2; }
      expected_xcode_build="$2"
      shift 2
      ;;
    --expected-sdk-build)
      [ "$#" -ge 2 ] || { echo "Missing value for --expected-sdk-build" >&2; exit 2; }
      expected_sdk_build="$2"
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done
if [ "$#" != 5 ]; then
  echo "Usage: package-app.sh [--verify-release-toolchain] [--manifest PATH] [--expected-xcode-build BUILD] [--expected-sdk-build BUILD] Poki.app local|external output.ipa version build" >&2
  exit 2
fi
app="$1"; edition="$2"; output="$3"; version="$4"; build="$5"
repo_root="$(cd "$(dirname "$0")/../../.." && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/Poki.app"
python3 - "$stage/Payload/Poki.app" "$edition" "$version" "$build" <<'PY'
import pathlib, plistlib, sys
app, edition, version, build = pathlib.Path(sys.argv[1]), *sys.argv[2:]
if edition not in ('local', 'external'):
    raise SystemExit('Expected local or external connection edition')
extensions = {p.name for p in (app / 'PlugIns').glob('*.appex')}
expected = {'PokiWidgets.appex'} | ({'PokiTunnel.appex'} if edition == 'local' else set())
if extensions != expected:
    raise SystemExit(f'Wrong extensions for {edition}: {sorted(extensions)}')
if edition == 'local':
    with (app / 'PlugIns/PokiTunnel.appex/Info.plist').open('rb') as f:
        extension = plistlib.load(f).get('NSExtension', {})
    if extension.get('NSExtensionPointIdentifier') != 'com.apple.networkextension.packet-tunnel':
        raise SystemExit('Missing packet-tunnel extension point')
    if extension.get('NSExtensionPrincipalClass') != 'PokiTunnel.PacketTunnelProvider':
        raise SystemExit('Wrong packet-tunnel entry point')
for bundle in [app, *sorted((app / 'PlugIns').glob('*.appex'))]:
    with (bundle / 'Info.plist').open('rb') as f:
        info = plistlib.load(f)
    found = (info.get('CFBundleShortVersionString'), info.get('CFBundleVersion'))
    if found != (version, build):
        raise SystemExit(f'{bundle.name} was built as {found[0]} ({found[1]}), expected {version} ({build}): pass MARKETING_VERSION and CURRENT_PROJECT_VERSION to xcodebuild')
print(f'{edition}: app and {len(extensions)} extensions, version {version} ({build})')
PY
if [ "$verify_toolchain" = "1" ]; then
  verify_args=(verify-app "$stage/Payload/Poki.app" --version "$version" --build "$build")
  [ -n "$manifest" ] && verify_args+=(--manifest "$manifest")
  [ -n "$expected_xcode_build" ] && verify_args+=(--expected-xcode-build "$expected_xcode_build")
  [ -n "$expected_sdk_build" ] && verify_args+=(--expected-sdk-build "$expected_sdk_build")
  python3 "$repo_root/scripts/release/release-toolchain.py" "${verify_args[@]}"
fi
mkdir -p "$(dirname "$output")"
ditto -c -k --keepParent --norsrc "$stage/Payload" "$output"
