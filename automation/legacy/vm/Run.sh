#!/usr/bin/env bash
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
[[ -c /dev/kvm && "$CLIENT_ARCH" =~ ^(x86|x64)$ ]]
src="$GITHUB_WORKSPACE/automation/legacy/vm"
dist="$GITHUB_WORKSPACE/.build/dist"
work=$(mktemp -d "$RUNNER_TEMP/legacy.XXXXXXXX")
cd "$work"
mkdir tests

case "$CLIENT_OS" in
  windows-7)
    build=7601
    url=$WIN7_URL
    checksum=$WIN7_SHA256
    [[ "$url" =~ ^https://([a-z0-9-]+\.)*microsoft\.com/[a-zA-Z0-9._/-]+\.[iI][sS][oO]$ ]]
    ;;
  windows-8|windows-81)
    key="$CLIENT_OS-$CLIENT_ARCH"
    build=$(jq -er --arg k "$key" '.[$k].build' "$src/images.json")
    checksum=$(jq -er --arg k "$key" '.[$k].sha256' "$src/images.json")
    url=$(jq -er --arg k "$key" '.[$k].url' "$src/images.json")
    [[ "$url" == https://download.microsoft.com/download/*.ISO ]]
    ;;
  *) exit 2 ;;
esac
[[ "$checksum" =~ ^[a-fA-F0-9]{64}$ ]]
echo "Downloading Microsoft media for $CLIENT_OS $CLIENT_ARCH"
curl --fail --silent --show-error --proto '=https' --max-time 1200 --retry 3 "$url" -o windows.iso
printf '%s  windows.iso\n' "$checksum" | sha256sum -c -
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends acl qemu-system-x86 qemu-utils genisoimage wimtools
# Check the WIM itself, before booting any code from the image. Only one
# matching English client edition can be selected.
7z e -bso0 -y -ir'!sources/install.wim' -i'!SOURCES/INSTALL.WIM' windows.iso
wiminfo "$(find . -iname install.wim -print -quit)" --extract-xml=wim.xml
python3 "$src/Image.py" wim.xml "$build" "$CLIENT_ARCH" > tests/Autounattend.xml
printf '%s %s\n' "$build" "$CLIENT_ARCH" > tests/platform.txt
cp "$src/Guest.ps1" tests/
printf '@echo off\r\npowershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%%~dp0Guest.ps1"\r\n' > tests/RuntimeVM.cmd
exe=Runtimes_AIO_x86_x64.exe
(cd "$dist" && sha256sum -c SHA256SUMS)
cp "$dist/$exe" tests/
7z x -bso0 "-otests/payload" "tests/$exe"
test -f tests/payload/Platform.exe
jq -e '.legacy.base | length == 15' tests/payload/manifest.json >/dev/null
genisoimage -quiet -J -joliet-long -iso-level 3 -r -o tests.iso tests
qemu-img create -f qcow2 disk.qcow2 36G
sudo setfacl -m "u:$(id -un):rw" /dev/kvm
# One blank disk, two read-only DVDs, no NIC or host shares. COM1 is the
# only output. The VM never receives the checkout, runner environment or token.
qemu-system-x86_64 -machine pc,accel=kvm -cpu host -smp 2 -m 3000 -display none -nic none \
  -monitor none -serial file:serial.log -boot once=d -rtc base=localtime \
  -drive file=disk.qcow2,format=qcow2,if=ide,index=0 \
  -drive file=windows.iso,media=cdrom,format=raw,if=ide,index=2,readonly=on \
  -drive file=tests.iso,media=cdrom,format=raw,if=ide,index=3,readonly=on &
vm=$!
trap 'kill "$vm" 2>/dev/null || true' EXIT
deadline=$((SECONDS + 4000))
lines=0
while (( SECONDS < deadline )); do
    kill -0 "$vm"
    if [[ -s serial.log ]]; then
        tr -d '\r' < serial.log | grep -E '^AIO [a-zA-Z0-9 ._/-]+$' > events || true
        tail -n "+$((lines + 1))" events
        lines=$(wc -l <events)
        if grep -q '^AIO FAIL' events; then exit 1; fi
        if grep -qx "AIO PASS $build $CLIENT_ARCH reboot" events; then
            grep -qx "AIO CLEAN $build $CLIENT_ARCH" events
            grep -qx 'AIO REBOOT' events
            echo "### $CLIENT_OS $CLIENT_ARCH" >> "$GITHUB_STEP_SUMMARY"
            grep -E '^AIO (PASS|TRIAL|SKIP)' events >> "$GITHUB_STEP_SUMMARY"
            exit 0
        fi
    fi
    sleep 10
done
echo 'Legacy VM did not complete setup and the reboot test.' >&2
exit 1
