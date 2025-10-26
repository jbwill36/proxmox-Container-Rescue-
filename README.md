# proxmox-Container-Rescue-
If you play stupid games, you win stupid prizes. Ran a bad script, munged the GUI, erased all LXC containers' configs from /etc/pve/lxc/, and the config was wiped after blindly following a manual. Do not do that (And dont restart). This works on 8.0.3 Proxmox, not sure of anything else. Use at your own risk. 


1. Pull or download (cprescue.sh and cprescue.env)
2. nano cprescue.env and add your subnets, vlans, etc.. following the design. CTRL S, CTRL X
3. If it were me I would backup and verify some things (which should have happened to begin with)
# Backup container data and configs
BACKUP_DIR=/root/lxc-backups/$(date +%F-%H%M)
mkdir -p "$BACKUP_DIR"

echo "[*] Backing up /var/lib/lxc ..."
rsync -aH --progress /var/lib/lxc/ "$BACKUP_DIR/var-lib-lxc/"

echo "[*] Backing up /etc/pve/lxc ..."
rsync -aH /etc/pve/lxc/ "$BACKUP_DIR/etc-pve-lxc/"

echo "[*] Backing up /etc/pve/storage.cfg ..."
cp -a /etc/pve/storage.cfg "$BACKUP_DIR/" 2>/dev/null || true

echo "[*] Backups saved under $BACKUP_DIR"
echo "[*] Checking ZFS pools..."
zpool status

echo "[*] Checking Proxmox storage definitions..."
pvesm status
echo "[*] Validating all container configs..."
for f in /etc/pve/lxc/*.conf; do
  id="${f##*/}"; id="${id%.conf}"
  echo "== Checking CT $id =="
  pct config "$id" >/dev/null && echo "OK" || echo "!! ERROR in $f"
done

Quick Flight Check
pct list
zfs list
lxc-info <CT_ID>  #You can find these in /var/lib/lxc/
ip -br -a 

Once you have the values filled in ctrescue.env
make the file executable chmod +x ./ctrescue.sh
run it with a sanity 
./ctresue.sh -sanity (should print .env values)
check on single containe
./ctrescue.sh -100 (or whatever container ID)
./ctrescue.sh (will run and save)
./bash +x ./ctrescue.sh if you get errors. 

Also of note, this is for ZFS storage, if you have something else, adjust accordingly. 

once you have verified cat /rebuildCT/100.conf (or whatever your test is), its time to do some things. 
1st make sure storage is mounted. 
echo "[*] Checking ZFS pools..."
zpool list
zfs list -o name,used,avail,mountpoint | grep -v "^rpool"

echo "[*] Checking LVM volumes..."
lvs --noheadings -o vg_name,lv_name,size
vgs

echo "[*] Checking directory mounts..."
df -hT | grep '/mnt/pve'

You can find these with zfs list

now update storage config
nano /etc/pve/storage.cfg

zfspool: <zfs name>
        pool <zfs pool name>
        content rootdir,images
        mountpoint /<mountpoint name>
CTRL+S, CTRL+X

echo "[*] Reloading Proxmox storage subsystem..."
pvesm status

Quick verification to make sure rootfs is right in the generated configs
for f in /etc/pve/lxc/*.conf; do
  id="${f##*/}"; id="${id%.conf}"
  rootfs=$(awk -F: '/^rootfs:/ {print $2}' "$f" | awk '{print $1}')
  echo "CT $id → $rootfs"
  pvesm path "$rootfs" 2>/dev/null || echo "!! Missing volume for $id"
done

If it failed to automount 
zpool import <zfs pool name>
zfs mount -a
Login to the GUI make sure you see your disk, you should also see the rootfs disks for your containers. 

I wasnt willing to risk blowing all of them.

pct status <Container ID>
pct exec <Container ID> -- uptime
pct exec <Container ID> -- ip -4 addr show dev eth0 | awk '/inet /{print $2}'
pct exec <Container ID> -- ip route | awk '/default/{print $0}'
pct exec <Container ID> -- ping -c1 1.1.1.1

When you feel good about it, run a batch. In DONE_IDS= enter the one you just did so it doesnt get rebooted again. 

# ===== Proxmox LXC post-install sanity checks (skip a few IDs) =====
# Folder to derive CTIDs from: use /etc/pve/lxc (or change to ~/rebuildCT)
FOLDER="/etc/pve/lxc"
# CTIDs you already handled
DONE_IDS="<container ID>"

# Helper: test membership
in_done() {
  local id="$1"
  [[ " $DONE_IDS " == *" $id "* ]]
}

# Iterate CTIDs found in the folder
for f in "$FOLDER"/*.conf; do
  [ -e "$f" ] || continue
  id="${f##*/}"; id="${id%.conf}"

  # Skip the ones already done
  if in_done "$id"; then
    echo "== CT $id (skipped: already done) =="
    continue
  fi

  echo "==================== CT $id ===================="

  # 1) status
  if ! pct status "$id"; then
    echo "!! pct status failed for $id (bad/missing config?)"
    continue
  fi

  # Is it running?
  if pct status "$id" | grep -q running; then
    # 2) uptime
    pct exec "$id" -- uptime || echo "!! uptime failed for $id"

    # 3) IPv4 on eth0
    pct exec "$id" -- sh -c "ip -4 addr show dev eth0 | awk '/inet /{print \$2}'" \
      || echo "!! ip addr failed for $id"

    # 4) default route
    pct exec "$id" -- sh -c "ip route | awk '/^default/{print \$0}'" \
      || echo "!! ip route failed for $id"

    # 5) external ping
    pct exec "$id" -- ping -c1 1.1.1.1 >/dev/null \
      && echo "Ping 1.1.1.1: OK" \
      || echo "!! Ping 1.1.1.1 failed for $id"
  else
    echo "CT $id is stopped; skipping exec/network checks."
  fi

  echo
done


That should be it. You should have your containers back. You will need to manually recreate any backup jobs, but this is a happy CT config for version 8.0.3. If it was helpful, find a way to pay it forward. 
Best of luck JW @ Bridger. 



