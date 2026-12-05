#!/bin/sh
# Binary-only update of an existing installation. Run from the package root.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
bin=/usr/local/libexec/rtl8821au/rtlctl
backup=$bin.before-network-integration
job=system/com.rtl8821au.wifid
plist=/Library/LaunchDaemons/com.rtl8821au.wifid.plist
case "${1:-}" in
    update) src=build/network-integration/rtlctl ;;
    update-proxy) src=build/proxy-integration/rtlctl; backup=$bin.before-proxy ;;
    rollback-proxy) src=$bin.before-proxy ;;
    rollback) src=$backup ;;
    *) echo "Usage: sudo sh tools/update_daemon.sh update|rollback|update-proxy|rollback-proxy" >&2; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || { echo "Run with sudo" >&2; exit 1; }
[ -x "$src" ] && [ -f "$plist" ] || { echo "Missing binary or launch daemon plist" >&2; exit 1; }
codesign --verify "$src"
plutil -lint "$plist"
if [ "$1" = update ] || [ "$1" = update-proxy ]; then
    if [ ! -e "$backup" ]; then
        install -S -o root -g wheel -m 755 "$bin" "$backup"
        cmp "$bin" "$backup"
    fi
    codesign --verify "$backup"
fi
if launchctl print "$job" >/dev/null 2>&1; then
    launchctl bootout "$job"
fi
install -S -o root -g wheel -m 755 "$src" "$bin"
cmp "$src" "$bin"
# bootout can return while the job is still exiting.
for delay in 1 2 3; do
    if launchctl bootstrap system "$plist"; then exit 0; fi
    sleep "$delay"
done
echo "bootstrap failed. Check launchctl print $job and use rollback if needed." >&2
exit 1
