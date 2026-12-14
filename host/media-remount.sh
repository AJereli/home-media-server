#!/bin/sh
# Re-mount the media HDD after it was unplugged/replugged, then restart the containers that use it.
# A hot replug does not remount on its own (fstab only acts at boot), and running containers keep
# the dead mount: Jellyfin, Transmission, the bot and HA then fail with I/O errors until restarted.
#
# Run by media-remount.service, which 99-usb-replug.rules starts when the media partition appears.
# Containers are restarted only after a successful mount: started on an empty /mnt/media (the bare
# directory on the SD card), Jellyfin would see an empty library and downloads would fill the SD card.
#
# Installed as /usr/local/sbin/media-remount.sh.
set -u
MNT=/mnt/media
log() { echo "media-remount: $*"; }

# A mount whose device is gone answers stat with ENOTCONN/EIO: drop it so mount can start fresh.
if mountpoint -q "$MNT" && ! timeout 10 ls "$MNT" >/dev/null 2>&1; then
    log "stale mount on $MNT, detaching it"
    umount -l "$MNT"
fi

if mountpoint -q "$MNT"; then
    # Boot (fstab already mounted it) or a duplicate udev event: nothing was lost, restart nothing.
    log "$MNT is already mounted and readable, nothing to do"
    exit 0
fi

# Through systemd's unit for the fstab entry, not a plain `mount`: ntfs-3g is a FUSE daemon, and
# started from this oneshot service it would live in the service's cgroup and be killed (taking the
# mount with it) as soon as the service exits. The mount unit keeps it in its own cgroup.
UNIT=$(systemd-escape -p --suffix=mount "$MNT")
systemctl reset-failed "$UNIT" 2>/dev/null
if ! systemctl start "$UNIT"; then
    # Can race with the fstab mount at boot; the result is what matters.
    mountpoint -q "$MNT" || { log "mount $MNT failed, containers left alone"; exit 1; }
fi
# The FUSE daemon can die right after mounting (seen once, after an interrupted earlier attempt),
# leaving a mount that only answers ENOTCONN. Containers started on that fail, so check and retry once.
if ! timeout 10 ls "$MNT" >/dev/null 2>&1; then
    log "fresh mount is not readable, mounting again"
    umount -l "$MNT"; systemctl stop "$UNIT" 2>/dev/null; systemctl reset-failed "$UNIT" 2>/dev/null
    systemctl start "$UNIT" && timeout 10 ls "$MNT" >/dev/null 2>&1 ||
        { log "$MNT is not readable, containers left alone"; exit 1; }
fi
log "mounted $(findmnt -n -o SOURCE "$MNT") on $MNT"

# Wait for Docker when this fires early in boot (a replug during normal operation passes immediately).
i=0
until docker info >/dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -ge 60 ] && { log "docker not available, containers not restarted"; exit 1; }
    sleep 2
done

# Every running container with a bind mount from /mnt/media (or below it) holds the dead mount.
for c in $(docker ps -q); do
    docker inspect -f '{{.Name}}{{range .Mounts}} {{.Source}}{{end}}' "$c" | tr ' ' '\n' | tail -n +2 |
        grep -qE "^$MNT(/|$)" || continue
    name=$(docker inspect -f '{{.Name}}' "$c" | sed 's#^/##')
    log "restarting $name"
    docker restart "$name" >/dev/null || log "restart of $name failed"
done

# Containers that tried to start while the disk was missing (Transmission refuses to: its
# /mnt/media/_Downloads bind has create_host_path: false). Only report them: a stopped container
# may also have been stopped on purpose.
for c in $(docker ps -aq --filter status=exited --filter status=created); do
    docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" | tr ' ' '\n' | grep -qE "^$MNT(/|$)" || continue
    log "note: $(docker inspect -f '{{.Name}}' "$c" | sed 's#^/##') uses $MNT but is not running, start it by hand if needed"
done
