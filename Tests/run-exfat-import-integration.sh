#!/bin/zsh
set -eu
cd "${0:A:h}/.."

# The engine rejects symlinked ancestors. macOS system temporary paths may resolve
# through /var, so create this disposable, uniquely named fixture in the real home.
fixture=$(mktemp -d "$(cd "$HOME" && pwd -P)/easy-eject-exfat-fixture.XXXXXX")
attached=""
backend="diskutil"

detach_fixture() {
  [[ -z "$attached" ]] && return 0
  if [[ "$backend" == diskutil ]]; then
    diskutil eject "$attached" || return 1
  else
    hdiutil detach "$attached" || return 1
  fi
  attached=""
}

cleanup_fixture() {
  if ! detach_fixture; then
    print -u2 -- "Fixture still mounted at $attached. Left its files in $fixture."
    return 1
  fi
  python3 - "$fixture" <<'PY'
from pathlib import Path
import shutil
import sys

fixture = Path(sys.argv[1])
assert fixture.resolve() == fixture
assert fixture.name.startswith("easy-eject-exfat-fixture.")
shutil.rmtree(fixture)
PY
}
trap cleanup_fixture EXIT

xcrun swiftc -D EASY_EJECT_TEST_SEAMS Ejector/MediaImportEngine.swift Tests/ExFATImportIntegrationTests.swift -o "$fixture/tests"
if diskutil image create blank --help >/dev/null 2>&1; then
  image="$fixture/card.asif"
  diskutil image create blank --size 2g --fs ExFAT --volumeName EETEST --format ASIF "$image"
else
  backend="hdiutil"
  image="$fixture/card.sparseimage"
  hdiutil create -size 2g -fs ExFAT -volname EETEST -type SPARSE "$image"
fi

mount_fixture() {
  local fixture_mount=$1
  mkdir -p "$fixture_mount"
  if [[ "$backend" == diskutil ]]; then
    diskutil image attach --nobrowse --mountPoint "$fixture_mount" "$image"
  else
    hdiutil attach -nobrowse -mountpoint "$fixture_mount" "$image"
  fi
  attached="$fixture_mount"
}

interrupt_fixture() {
  local destination=$1 result=0
  "$fixture/tests" "$fixture" "$destination" stop || result=$?
  if [[ "$result" != 77 ]]; then
    print -u2 -- "Expected the generated copy to stop mid-write with status 77, got $result."
    return 1
  fi
}

mount_fixture "$fixture/card"
interrupt_fixture "$fixture/card"
detach_fixture
mount_fixture "$fixture/card"
"$fixture/tests" "$fixture" "$fixture/card" retry
mkdir "$fixture/card/replaced-destination"
interrupt_fixture "$fixture/card/replaced-destination"
"$fixture/tests" "$fixture" "$fixture/card/replaced-destination" replace
detach_fixture

mount_fixture "$fixture/source/nested-card"
"$fixture/tests" "$fixture" "$fixture/source/nested-card" nested-source
detach_fixture

dated="$fixture/destination/$(date +%F)"
mount_fixture "$dated"
"$fixture/tests" "$fixture" "$dated" nested-destination
detach_fixture
print -- "4 ExFAT disk-image integration cases passed"
