#!/usr/bin/env bash
set -euo pipefail

# ================================
#  ctrescue.sh  (no pct/pve reads)
# ================================

# ---------- helpers ----------
ts_utc_compact() { date -u +"%m%d%y%H%M%S UTC"; }
trim() { sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'; }
upper() { tr '[:lower:]' '[:upper:]'; }
ensure_dir(){ mkdir -p "$1"; }
log(){ printf '[%s] %s\n' "$(date -u -Iseconds)" "$*" | tee -a "$RUN_LOG"; }

# ip math
ip2int(){ local IFS=. a b c d; read -r a b c d <<< "${1:-0.0.0.0}"; printf "%u\n" $(( (a<<24)+(b<<16)+(c<<8)+d )); }
ip_in_cidr(){
  local ip="${1-}" cidr="${2-}"
  [[ -z "$ip" || -z "$cidr" ]] && { echo 0; return; }
  local net="${cidr%/*}" pre="${cidr#*/}"
  local ipi=$(ip2int "$ip") neti=$(ip2int "$net")
  local mask=$(( 0xFFFFFFFF << (32-pre) & 0xFFFFFFFF ))
  (( (ipi & mask) == (neti & mask) )) && echo 1 || echo 0
}

# Count CPUs from cpuset like "0-3,7,10-11"
count_cpus() {
  local s="${1-}"; s="${s// /}"
  local total=0 IFS=,
  [[ -z "$s" ]] && { echo 0; return; }
  for part in $s; do
    if [[ "$part" =~ ^[0-9]+-[0-9]+$ ]]; then
      local a=${part%-*} b=${part#*-}
      total=$(( total + b - a + 1 ))
    else
      total=$(( total + 1 ))
    fi
  done
  echo "$total"
}

# Bytes -> MiB (ceil)
b2mib_up(){ local b="${1:-0}"; (( b==0 )) && echo 0 || echo $(( (b + 1048575) / 1048576 )); }

# ---------- args ----------
SANITY=0
declare -a CT_FILTER=()
for a in "${@:-}"; do
  case "$a" in
    -sanity) SANITY=1 ;;
    *)
      if [[ "$a" =~ ^[+-]?[0-9]+$ ]]; then
        CT_FILTER+=("${a#[-+]}")
      else
        echo "[warn] ignoring non-CTID arg: $a" >&2
      fi
    ;;
  esac
done

# ---------- env load ----------
ENV_FILE="./ctrescue.env"
[[ -f "$ENV_FILE" ]] || ENV_FILE="./ctpacker.txt"
[[ -f "$ENV_FILE" ]] || { echo "[FATAL] env file not found"; exit 1; }

# Accept $-prefixed keys, retain quotes/spaces, strip inline comments/notes.
# shellcheck disable=SC1090
source <(awk '
  function ltrim(s){sub(/^[ \t\r\n]+/,"",s);return s}
  function rtrim(s){sub(/[ \t\r\n]+$/,"",s);return s}
  function trim(s){return rtrim(ltrim(s))}
  function squote(s){gsub(/\047/,"'\''",s); return "\047" s "\047"}
  /^[[:space:]]*#/ {next}
  /^[[:space:]]*$/ {next}
  {
    line=$0
    sub(/^[[:space:]]*\$/,"",line)
    if (line !~ /=/) next
    key=line; sub(/=.*/,"",key); key=trim(key)
    val=line; sub(/^[^=]*=/,"",val);  val=trim(val)
    sub(/[[:space:]]+#.*/,"",val)      # strip trailing # comments
    sub(/[[:space:]]+\(.*/,"",val)     # strip trailing (notes)
    val=trim(val)
    if (val=="") { print "export " key "=\"\""; next }
    if (val ~ /^".*"$/ || val ~ /^'\047.*\047'$/) print "export " key "=" val;
    else print "export " key "=" squote(val);
  }' "$ENV_FILE")

# normalize / defaults
gateways="${gateways:-${gateway:-}}"
vlan_subnets="${vlan_subnets:-${ct_ip_vlan:-}}"
ct_ip="$(echo "${ct_ip:-static}" | tr -d ' ' | tr '[:upper:]' '[:lower:]')"
[[ "$ct_ip" == "auto" ]] && ct_ip="dhcp"

zfs_name="$(echo "${zfs_name:-}" | xargs)"
dir_name="$(echo "${dir_name:-/var/lib/lxc}" | xargs)"
storage_types="$(echo "${storage_types:-zfs}" | tr '[:upper:]' '[:lower:]' | xargs)"
dns_servers="$(echo "${dns_servers:-}" | xargs)"
vlan_subnets="$(echo "${vlan_subnets:-}" | xargs)"
gateways="$(echo "${gateways:-}" | xargs)"

# write_out_dir (expand ~)
_raw_out="$(echo "${write_out_dir:-}" | xargs)"
if [[ -z "$_raw_out" ]]; then _raw_out="$HOME/rebuildCT/"; fi
if [[ "$_raw_out" == "~"* ]]; then eval "write_out_dir=\"$_raw_out\""; else write_out_dir="$_raw_out"; fi

# ---------- sanity flag ----------
if (( SANITY==1 )); then
  echo "=== parsed env ==="
  echo "ct_ip        : $ct_ip"
  echo "zfs_name     : $zfs_name"
  echo "dir_name     : $dir_name"
  echo "storage_types: $storage_types"
  echo "write_out_dir: $write_out_dir"
  echo "vlan_subnets : ${vlan_subnets:-}"
  echo "gateways     : ${gateways:-}"
  echo "dns_servers  : ${dns_servers:-}"
  # Parse maps quickly
  declare -A VLAN_CIDR VLAN_GW; DEFAULT_CIDR=""; DEFAULT_GW=""
  IFS=, read -ra __VS <<< "${vlan_subnets:-}"
  for ent in "${__VS[@]}"; do ent="$(echo "$ent" | trim)"; [[ -z "$ent" ]] && continue; if [[ "$ent" == *:* ]]; then VLAN_CIDR["${ent%%:*}"]="${ent#*:}"; else DEFAULT_CIDR="$ent"; fi; done
  IFS=, read -ra __GW <<< "${gateways:-}"
  for ent in "${__GW[@]}"; do ent="$(echo "$ent" | trim)"; [[ -z "$ent" ]] && continue; if [[ "$ent" == *:* ]]; then VLAN_GW["${ent%%:*}"]="${ent#*:}"; else DEFAULT_GW="$ent"; fi; done
  echo "--- VLAN_CIDR ---"; for k in "${!VLAN_CIDR[@]}"; do echo "vlan $k -> ${VLAN_CIDR[$k]}"; done | sort -V
  [[ -n "$DEFAULT_CIDR" ]] && echo "default -> $DEFAULT_CIDR"
  echo "--- VLAN_GW ---"; for k in "${!VLAN_GW[@]}"; do echo "vlan $k -> ${VLAN_GW[$k]}"; done | sort -V
  [[ -n "$DEFAULT_GW" ]] && echo "default -> $DEFAULT_GW"
  exit 0
fi

# ---------- paths & log ----------
HOME_DIR="${HOME:-/root}"
BASE_BUILD="${write_out_dir%/}"
BASE_CATOUT="${HOME_DIR}/root/catout"
ensure_dir "$BASE_BUILD"
ensure_dir "$BASE_CATOUT/logs"
RUN_LOG="${BASE_CATOUT}/logs/$(ts_utc_compact).txt"

log "[start] host=$(hostname -f 2>/dev/null || hostname) build=$BASE_BUILD/ catout=$BASE_CATOUT"

# ---------- parse VLAN & GW maps ----------
declare -A VLAN_CIDR VLAN_GW
DEFAULT_CIDR=""; DEFAULT_GW=""
IFS=, read -ra VS_ARR <<< "${vlan_subnets:-}"
for ent in "${VS_ARR[@]}"; do
  ent="$(echo "$ent" | trim)"; [[ -z "$ent" ]] && continue
  if [[ "$ent" == *:* ]]; then VLAN_CIDR["${ent%%:*}"]="${ent#*:}"; else DEFAULT_CIDR="$ent"; fi
done
IFS=, read -ra GW_ARR <<< "${gateways:-}"
for ent in "${GW_ARR[@]}"; do
  ent="$(echo "$ent" | trim)"; [[ -z "$ent" ]] && continue
  if [[ "$ent" == *:* ]]; then VLAN_GW["${ent%%:*}"]="${ent#*:}"; else DEFAULT_GW="$ent"; fi
done
DNS_LINE="$(echo "$dns_servers" | tr ',' ' ' | xargs)"
NAMESERVER_LINE=""; [[ -n "$DNS_LINE" ]] && NAMESERVER_LINE="nameserver: $DNS_LINE"

# ---------- discover host (optional) ----------
declare -A BR_HAS BR_V4
while read -r dev _; do [[ -n "$dev" ]] && BR_HAS["${dev%%@*}"]=1; done < <(ip -br link show 2>/dev/null || true)
while read -r dev _ ip4 _; do [[ -n "$dev" && "$ip4" == */* ]] && BR_V4["$dev"]="$ip4"; done < <(ip -br -4 addr 2>/dev/null || true)

# ---------- CT set ----------
declare -A WANT
while read -r id; do [[ "$id" =~ ^[0-9]+$ ]] && WANT["$id"]=1; done < <(lxc-ls 2>/dev/null | tr -s ' ' '\n' | sort -n || true)
if [[ -n "$zfs_name" && "$storage_types" == *zfs* ]]; then
  while read -r name; do id=$(sed -n 's/.*subvol-\([0-9]\+\)-disk-.*/\1/p' <<< "$name" || true); [[ -n "$id" ]] && WANT["$id"]=1; done < <(zfs list -H -o name -r "$zfs_name" 2>/dev/null | grep -E 'subvol-[0-9]+-disk-' || true)
fi
if (( ${#CT_FILTER[@]} )); then declare -A ONLY; for id in "${CT_FILTER[@]}"; do ONLY["$id"]=1; done; WANT=(); for k in "${!ONLY[@]}"; do WANT["$k"]=1; done; fi

# ---------- legacy accessor ----------
legacy_val() {
  local ctid="${1:-}" key="${2:-}" f
  [[ -z "$ctid" || -z "$key" ]] && { echo ""; return; }
  f="$dir_name/$ctid/config"; [[ -f "$f" ]] || { echo ""; return; }
  awk -v k="$key" '
    $1==k && $2=="=" { sub(/^[ \t]+|[ \t]+$/,"",$3); print $3; exit }
    $1==k && $2 ~ /[^=]/ { val=$0; sub(/^[^=]*=/,"",val); sub(/^[ \t]+/,"",val); print val; exit }
  ' "$f"
}

# ---------- process CTs ----------
for CTID in "${!WANT[@]}"; do
  [[ -n "${CTID:-}" ]] || continue
  log "===== CT $CTID ====="

  LEGACY_CFG="$dir_name/$CTID/config"
  CAT_DIR="${BASE_CATOUT}/${CTID}.catout"
  ensure_dir "$CAT_DIR"
  OUT_CONF="${BASE_BUILD}/${CTID}.conf"

  # preflight: require at least a rootfs (legacy config optional)
  ds=""
  if [[ -n "$zfs_name" ]]; then
    ds="$(zfs list -H -o name -r "$zfs_name" 2>/dev/null | grep -E "subvol-$CTID-disk-" | head -n1 || true)"
  fi
  if [[ ! -f "$LEGACY_CFG" && -z "$ds" && ! -d "$dir_name/$CTID/rootfs" ]]; then
    log "[skip] CT $CTID: no $LEGACY_CFG and no rootfs; skipping"
    continue
  fi

  # snapshot legacy cfg (overwrite)
  if [[ -f "$LEGACY_CFG" ]]; then cp -f "$LEGACY_CFG" "${CAT_DIR}/og.conf"; else : > "${CAT_DIR}/og.conf"; fi

  # lxc-info & in-CT IP
  LXC_INFO="$(lxc-info -n "$CTID" 2>/dev/null || true)"
  state="$(awk -F': *' '/State:/{print $2}' <<<"$LXC_INFO" || true)"
  ct_ip_lxc="$(awk -F': *' '/IP:/{print $2}'   <<<"$LXC_INFO" | head -n1 || true)"
  veth="$(awk -F': *' '/Link:/{print $2}' <<<"$LXC_INFO" | head -n1 || true)"
  [[ -z "$state" ]] && state="UNKNOWN"

  in_if="" in_cidr=""
  if [[ "$state" == "RUNNING" ]]; then
    if out=$(lxc-attach -n "$CTID" -- ip -br -4 addr 2>/dev/null || true); then
      while read -r IFACE _ ADDR _; do
        [[ "$IFACE" == lo* ]] && continue
        [[ "$ADDR" == */* ]] || continue
        in_if="$IFACE"; in_cidr="$ADDR"; break
      done <<< "$out"
    fi
  fi

  # prefer in-CT IP
  ct_ip_det="${in_cidr%/*}"; [[ -z "$ct_ip_det" ]] && ct_ip_det="$ct_ip_lxc"
# robust IPv4 fallback from lxc-info if in-CT is empty
if [[ -z "$ct_ip_det" ]]; then
  ct_ip_det="$(lxc-info -n "$CTID" 2>/dev/null | awk -F": *" '/^IP:/{print $2; exit}')"
fi

  # network attributes from legacy
  eth_name="$(legacy_val "$CTID" "lxc.net.0.name" || true)";  eth_name="${eth_name:-eth0}"
  net_type="$(legacy_val "$CTID" "lxc.net.0.type" || true)";  net_type="${net_type:-veth}"
  mac_raw="$(legacy_val "$CTID" "lxc.net.0.hwaddr" || true)"; mac_raw="$(echo "${mac_raw:-}" | upper)"

  if [[ -z "$mac_raw" && -n "${veth:-}" ]]; then
    if ip link show "$veth" >/dev/null 2>&1; then
      mac_raw=$(ip -o link show "$veth" | awk '{for(i=1;i<=NF;i++) if($i=="link/ether"){print $(i+1); exit}}')
    else
      for ifc in "fwln${CTID}i0" "fwpr${CTID}p0"; do
        if ip link show "$ifc" >/dev/null 2>&1; then
          mac_raw=$(ip -o link show "$ifc" | awk '{for(i=1;i<=NF;i++) if($i=="link/ether"){print $(i+1); exit}}'); [[ -n "$mac_raw" ]] && break
        fi
      done
    fi
    mac_raw="$(echo "${mac_raw:-}" | upper)"
  fi

  # hostname / arch / cores / memory / swap / features
  hn="$(legacy_val "$CTID" "lxc.uts.name" || true)"; hn="${hn:-ct-${CTID}}"
  arch_line="$(legacy_val "$CTID" "lxc.arch" || true)"; arch="${arch_line:-amd64}"

  cpus_line="$(legacy_val "$CTID" "lxc.cgroup2.cpuset.cpus" || legacy_val "$CTID" "lxc.cgroup.cpuset.cpus" || true)"
  cores="$(count_cpus "$cpus_line")"; [[ "$cores" -eq 0 ]] && cores="2"

  mem_b="$(legacy_val "$CTID" "lxc.cgroup2.memory.max" || legacy_val "$CTID" "lxc.cgroup.memory.limit_in_bytes" || echo 0)"
  memory="$(b2mib_up "${mem_b:-0}")"; [[ "$memory" -eq 0 ]] && memory="1024"

  swap_b="$(legacy_val "$CTID" "lxc.cgroup2.memory.swap.max" || echo 0)"
  swap="$(b2mib_up "${swap_b:-0}")"; [[ "$swap" -eq 0 ]] && swap="512"

  features="nesting=1" # as per allow_nesting=1
# VLAN/bridge/gw/prefix decision from env maps (resilient)
vlan_tag=""; bridge_name="vmbr0"; gw_ip=""; pre=""
if [[ -n "${ct_ip_det:-}" ]]; then
  # 1) exact VLAN matches from env
  for key in "${!VLAN_CIDR[@]}"; do
    cidr="${VLAN_CIDR[$key]}"
    if [[ "$(ip_in_cidr "$ct_ip_det" "$cidr")" == "1" ]]; then
      vlan_tag="$key"; pre="${cidr#*/}"; gw_ip="${VLAN_GW[$key]:-}"; break
    fi
  done
  # 2) default subnet if still not matched
  if [[ -z "$pre" && -n "$DEFAULT_CIDR" && "$(ip_in_cidr "$ct_ip_det" "$DEFAULT_CIDR")" == "1" ]]; then
    pre="${DEFAULT_CIDR#*/}"; gw_ip="${DEFAULT_GW}"; vlan_tag=""
  fi
fi
[[ -z "$pre" ]] && pre="24"

# build net0 (safe commas)
if [[ "$ct_ip" == "dhcp" ]]; then
  net_line="net0: name=${eth_name},bridge=${bridge_name},firewall=1,ip=dhcp,type=${net_type}"
else
  gw_part="";  [[ -n "$gw_ip"    ]] && gw_part="gw=${gw_ip},"
  mac_part=""; [[ -n "$mac_raw" ]] && mac_part="hwaddr=${mac_raw},"
  ip_part="";  [[ -n "$ct_ip_det" ]] && ip_part="ip=${ct_ip_det}/${pre},"
  tag_part=""; [[ -n "$vlan_tag" ]] && tag_part="tag=${vlan_tag},"
  net_line="net0: name=${eth_name},bridge=${bridge_name},firewall=1,${gw_part}${mac_part}${ip_part}${tag_part}"
  net_line="${net_line%,}"; net_line="${net_line%, }"; net_line="${net_line},type=${net_type}"
fi
  if [[ "$ct_ip" == "dhcp" ]]; then
    net_line="net0: name=${eth_name},bridge=${bridge_name},firewall=1,ip=dhcp,type=${net_type}"
  else
    gw_part="";  [[ -n "$gw_ip"    ]] && gw_part="gw=${gw_ip},"
    mac_part=""; [[ -n "$mac_raw" ]] && mac_part="hwaddr=${mac_raw},"
    ip_part="";  [[ -n "$ct_ip_det" ]] && ip_part="ip=${ct_ip_det}/${pre},"
    tag_part=""; [[ -n "$vlan_tag" ]] && tag_part="tag=${vlan_tag},"
    net_line="net0: name=${eth_name},bridge=${bridge_name},firewall=1,${gw_part}${mac_part}${ip_part}${tag_part}"
    net_line="${net_line%,}"; net_line="${net_line%, }"
    net_line="${net_line},type=${net_type}"
  fi

  # ostype (no pipelines): detect common includes; fallback debian
  ostype="debian"
  if [[ -f "$LEGACY_CFG" ]]; then
    if   grep -qE '/usr/share/lxc/(config/)?debian\.(common|userns)\.conf'  "$LEGACY_CFG"; then ostype="debian"
    elif grep -qE '/usr/share/lxc/(config/)?ubuntu\.(common|userns)\.conf'  "$LEGACY_CFG"; then ostype="ubuntu"
    elif grep -qE '/usr/share/lxc/(config/)?alpine\.(common|userns)\.conf'  "$LEGACY_CFG"; then ostype="alpine"
    elif grep -qE '/usr/share/lxc/(config/)?centos\.(common|userns)\.conf'  "$LEGACY_CFG"; then ostype="centos"
    elif grep -qE '/usr/share/lxc/(config/)?rockylinux\.(common|userns)\.conf' "$LEGACY_CFG"; then ostype="rockylinux"
    fi
  fi

  # rootfs from ZFS (rounded size) or dir hint
  if [[ -n "$zfs_name" && "$storage_types" == *zfs* ]]; then
    ds="$(zfs list -H -o name -r "$zfs_name" 2>/dev/null | grep -E "subvol-$CTID-disk-" | head -n1 || true)"
    if [[ -n "$ds" ]]; then
      pool="${ds%%/*}"; rest="${ds#*/}"
      # cap = refer + avail (bytes) -> GiB -> round to nearest 5GiB (down if <=2 remainder, else up)
      read -r _ used avail refer < <(zfs list -Hp -o name,used,avail,refer "$ds")
      cap_gib=$(( (refer + avail) / 1024 / 1024 / 1024 ))
      rem=$(( cap_gib % 5 ))
      if   (( rem == 0 ));    then size_5g=$cap_gib
      elif (( rem <= 2 ));    then size_5g=$((cap_gib - rem))
      else                         size_5g=$((cap_gib + (5 - rem)))
      fi
      rootfs_line="${pool}:${rest},size=${size_5g}G"
    elif [[ -d "$dir_name/$CTID/rootfs" ]]; then
      rootfs_line="# ${dir_name}/${CTID}/rootfs (dir)"
    else
      rootfs_line="# (rootfs not verified)"
    fi
  elif [[ -d "$dir_name/$CTID/rootfs" ]]; then
    rootfs_line="# ${dir_name}/${CTID}/rootfs (dir)"
  else
    rootfs_line="# (rootfs not verified)"
  fi

  # unprivileged from lxc.monitor.unshare (default 1)
  unprivileged="$(awk -F= '/^lxc\.monitor\.unshare/{gsub(/[[:space:]]/,"",$2); print $2}' "$LEGACY_CFG" 2>/dev/null | head -n1 || true)"
  [[ "$unprivileged" == "0" ]] && unprivileged="0" || unprivileged="1"

  # forensics (overwrite)
  {
    echo "[lxc-info]";  echo "$LXC_INFO"
    echo; echo "[ip -br -4 addr IN-CT]"; [[ -n "$in_if" ]] && echo "$in_if $in_cidr" || echo "(not running or unknown)"
    echo; echo "[legacy net] name=${eth_name} type=${net_type} mac=${mac_raw}"
  } > "${CAT_DIR}/net.txt" 2>/dev/null || true

  # ----- WRITE CONFIG (exact order) -----
  {
    echo "arch: $arch"
    echo "cores: $cores"
    echo "features: $features"
    echo "hostname: $hn"
    echo "memory: $memory"
    echo "swap: $swap"
    [[ -n "$NAMESERVER_LINE" ]] && echo "$NAMESERVER_LINE"
    echo "$net_line"
    echo "ostype: $ostype"
    echo "rootfs: $rootfs_line"
    echo "unprivileged: $unprivileged"
  } > "$OUT_CONF"

  log "[write] $OUT_CONF"
done

log "[done] configs in $BASE_BUILD ; logs & originals in $BASE_CATOUT"
