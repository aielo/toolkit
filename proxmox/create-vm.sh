#!/usr/bin/env bash
# =============================================================================
# proxmox/create-vm.sh: interactively create a VM from a template made by
# create-template.sh, start it and print how to SSH in. Run as root on the
# Proxmox host:
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/aielo/toolkit/main/proxmox/create-vm.sh)
#
# Every prompt shows its default in [brackets]; press Enter to keep it.
# Defaults come from the template: CPU, memory, disk, user and SSH keys.
#
# The VM is a full clone (independent of the template), with delete protection
# on. Cloud-init sets its hostname (the VM name), user, keys and network (DHCP
# or a fixed IP), and installs updates on first boot.
# =============================================================================

# Everything runs inside main(): a truncated download can't run half a script.
main() {
  set -Eeuo pipefail

  die() {
    printf '\e[31merror\e[0m %s\n' "$*" >&2
    exit 1
  }
  log() { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
  warn() { printf '\e[33mwarn\e[0m %s\n' "$*" >&2; }

  # Read from the terminal, so prompts work even when the script is piped in.
  [[ -r /dev/tty ]] || die "no terminal: this script is interactive"
  # ask VAR "Prompt" DEFAULT [CHECK]: CHECK is a function that gets the answer
  # and prints an error (non-zero exit) to make us ask again.
  ask() {
    local __var=$1 __prompt=$2 __def=${3-} __check=${4-} __ans __err
    while true; do
      read -rp "$__prompt${__def:+ [$__def]}: " __ans </dev/tty || die "aborted"
      __ans=${__ans:-$__def}
      if [[ -z $__check ]] || __err=$($__check "$__ans"); then break; fi
      printf '  \e[31m%s\e[0m\n' "$__err" >&2
    done
    printf -v "$__var" '%s' "$__ans"
  }
  confirm() {
    local ans
    read -rp "$1 [y/N]: " ans </dev/tty || die "aborted"
    [[ ${ans,,} == y || ${ans,,} == yes ]]
  }

  # ---------------------------------------------------------------- checks
  [[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
  local c
  for c in qm pvesh perl; do
    command -v "$c" >/dev/null || die "$c not found: run this on the Proxmox host"
  done

  # IPv4 helpers: dotted quad <-> integer.
  ip2int() {
    local IFS=. a b c d
    read -r a b c d <<<"$1"
    echo $(((a << 24) | (b << 16) | (c << 8) | d))
  }
  int2ip() { echo "$((($1 >> 24) & 255)).$((($1 >> 16) & 255)).$((($1 >> 8) & 255)).$(($1 & 255))"; }
  is_ipv4() {
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do ((10#$o <= 255)) || return 1; done
  }

  # Validators for ask(): print a reason and fail to re-prompt.
  v_posint() { [[ $1 =~ ^[1-9][0-9]*$ ]] || { echo "must be a positive number"; return 1; }; }
  v_required() { [[ -n $1 ]] || { echo "required"; return 1; }; }
  v_id() {
    [[ $1 =~ ^[1-9][0-9]+$ ]] || { echo "invalid VM ID (100 or higher)"; return 1; }
    # Errors if the ID is taken anywhere in the cluster.
    pvesh get /cluster/nextid --vmid "$1" >/dev/null 2>&1 || { echo "VM ID $1 is already in use"; return 1; }
  }
  v_name() {
    [[ $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { echo "a hostname: letters, digits, hyphens (max 63)"; return 1; }
    ! qm list | awk 'NR > 1 { print $2 }' | grep -xF -- "$1" >/dev/null || { echo "a VM named $1 already exists"; return 1; }
  }
  v_template() { [[ -n ${templates[$1]+x} ]] || { echo "not a template on this host"; return 1; }; }
  v_disk() {
    v_posint "$1" || return 1
    (($1 >= tpl_disk)) || { echo "can't be smaller than the template's disk (${tpl_disk} GB)"; return 1; }
  }
  v_keyfile() { [[ -z $1 || -r $1 ]] || { echo "file not readable (blank keeps the template's)"; return 1; }; }
  v_ip() { is_ipv4 "$1" || { echo "an IPv4 address, e.g. 192.168.1.1"; return 1; }; }
  v_address() {
    [[ $1 == dhcp ]] && return 0
    local addr=${1%/*} prefix=${1##*/}
    [[ $1 == */* && $prefix =~ ^[0-9]{1,2}$ ]] && is_ipv4 "$addr" && ((10#$prefix >= 8 && 10#$prefix <= 30)) ||
      { echo "dhcp, or an address with its prefix, e.g. 192.168.1.50/24"; return 1; }
    # Best effort: a device that blocks ping won't be noticed.
    if command -v ping >/dev/null && ping -c 1 -W 1 "$addr" >/dev/null 2>&1; then
      echo "$addr already answers on the network: pick another address"
      return 1
    fi
  }

  # ---------------------------------------------------------------- template
  echo
  log "Template"
  local -A templates=()
  local vmid vmname
  while read -r vmid vmname _; do
    # grep without -q reads everything: no SIGPIPE for qm under pipefail.
    if qm config "$vmid" 2>/dev/null | grep -x 'template: 1' >/dev/null; then templates[$vmid]=$vmname; fi
  done < <(qm list | awk 'NR > 1 { print $1, $2 }')
  ((${#templates[@]})) || die "no templates on this host: create one with create-template.sh"

  local default_tpl=''
  for vmid in $(printf '%s\n' "${!templates[@]}" | sort -n); do
    printf '  %-6s %s\n' "$vmid" "${templates[$vmid]}"
    default_tpl=$vmid # the highest ID: usually the newest
  done
  local tpl
  ask tpl "Template ID" "$default_tpl" v_template

  # Read the template's settings: they're the defaults below.
  local tpl_cfg
  tpl_cfg=$(qm config "$tpl")
  cfg() { awk -v k="$1" 'index($0, k ": ") == 1 { print substr($0, length(k) + 3); exit }' <<<"$tpl_cfg"; }

  local scsi0 tpl_disk
  scsi0=$(cfg scsi0)
  [[ -n $scsi0 ]] || die "template $tpl has no scsi0 disk"
  [[ $scsi0 =~ size=([0-9]+)([MGT]) ]] || die "can't read the disk size of template $tpl: $scsi0"
  case ${BASH_REMATCH[2]} in
    M) tpl_disk=$(((BASH_REMATCH[1] + 1023) / 1024)) ;;
    G) tpl_disk=${BASH_REMATCH[1]} ;;
    T) tpl_disk=$((BASH_REMATCH[1] * 1024)) ;;
  esac

  local has_ci=0
  [[ $tpl_cfg == *cloudinit* ]] && has_ci=1
  local tpl_keys
  tpl_keys=$(cfg sshkeys | perl -pe 's/%([0-9A-Fa-f]{2})/chr hex $1/ge' | grep -c . || true)

  # ---------------------------------------------------------------- settings
  echo
  log "VM settings"
  local id name cores memory disk
  ask id "VM ID" "$(pvesh get /cluster/nextid)" v_id
  ask name "Name (also the hostname)" "" v_name
  local tpl_cores tpl_memory
  tpl_cores=$(cfg cores) tpl_memory=$(cfg memory)
  ask cores "CPU cores" "${tpl_cores:-1}" v_posint
  ask memory "Memory (MB)" "${tpl_memory:-2048}" v_posint
  ask disk "Disk size (GB)" "$tpl_disk" v_disk

  local ciuser='' sshkeys='' cipassword='' address=dhcp gateway='' dns=''
  if ((has_ci)); then
    echo
    log "User and network (cloud-init)"
    ask ciuser "User" "$(cfg ciuser)" v_required
    ask sshkeys "SSH public keys file (blank keeps the template's: $tpl_keys key(s))" "" v_keyfile
    read -rsp "Password (blank keeps the template's, hidden): " cipassword </dev/tty || die "aborted"
    echo
    if [[ -z $sshkeys && $tpl_keys == 0 && -z $cipassword && -z $(cfg cipassword) ]]; then
      warn "no SSH keys and no password: you won't be able to log in"
    fi

    ask address "IP address (dhcp, or e.g. 192.168.1.50/24)" "dhcp" v_address
    if [[ $address != dhcp ]]; then
      # Default gateway: the first address of the subnet, usually the router.
      local prefix=${address#*/} mask
      mask=$(((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF))
      ask gateway "Gateway" "$(int2ip $((($(ip2int "${address%/*}") & mask) + 1)))" v_ip
      ask dns "DNS server" "$gateway" v_ip
    fi
  else
    warn "template $tpl has no cloud-init drive: user, SSH keys and IP can't be set, the VM keeps what's installed"
  fi

  # ---------------------------------------------------------------- summary
  local network=$address
  [[ $address != dhcp ]] && network="$address via $gateway, DNS $dns"
  cat <<EOF

  Template   $tpl  ${templates[$tpl]}
  VM         $id  $name  (full clone, delete protection on)
  Hardware   $cores cores, $memory MB, ${disk} GB
EOF
  if ((has_ci)); then
    local keys_desc="template's ($tpl_keys)" pw_desc="template's"
    [[ -n $sshkeys ]] && keys_desc=$sshkeys
    [[ -n $cipassword ]] && pw_desc=new
    cat <<EOF
  User       $ciuser, keys: $keys_desc, password: $pw_desc
  Network    $network
EOF
  fi
  echo
  confirm "Create and start it?" || die "cancelled, nothing changed"

  # ---------------------------------------------------------------- create
  trap 'warn "failed: VM $id may be half-built; remove it with: qm destroy $id --purge"' ERR

  log "Cloning template $tpl to VM $id ($name)"
  qm clone "$tpl" "$id" --name "$name" --full 1

  log "Applying settings"
  local -a set=(
    --cores "$cores"
    --memory "$memory"
    --description "Created by create-vm.sh on $(date '+%Y-%m-%d %H:%M') from template $tpl (${templates[$tpl]})."
  )
  if ((has_ci)); then
    set+=(--ciuser "$ciuser")
    [[ -n $sshkeys ]] && set+=(--sshkeys "$sshkeys")
    [[ -n $cipassword ]] && set+=(--cipassword "$cipassword")
    if [[ $address == dhcp ]]; then
      set+=(--ipconfig0 ip=dhcp)
    else
      set+=(--ipconfig0 "ip=$address,gw=$gateway" --nameserver "$dns")
    fi
  fi
  qm set "$id" "${set[@]}"

  if ((disk > tpl_disk)); then
    log "Growing the disk to ${disk} GB"
    qm resize "$id" scsi0 "${disk}G"
  fi

  # Last, so a half-built VM above can still be destroyed without fuss.
  qm set "$id" --protection 1
  trap - ERR

  log "Starting VM $id"
  qm start "$id"

  # ---------------------------------------------------------------- wait for IP
  # The guest agent reports the VM's address once it's up (first boot: ~1 min).
  log "Waiting for the VM to report its IP (up to 5 minutes, Ctrl-C to stop waiting)"
  local ip='' i
  for ((i = 0; i < 60; i++)); do
    if qm agent "$id" ping >/dev/null 2>&1; then
      ip=$(qm guest cmd "$id" network-get-interfaces 2>/dev/null | perl -MJSON::PP -0777 -ne '
        my $d = eval { decode_json($_) } or exit;
        for my $if (@$d) {
          next if $if->{name} eq "lo";
          for my $a (@{ $if->{"ip-addresses"} || [] }) {
            if ($a->{"ip-address-type"} eq "ipv4") { print $a->{"ip-address"}; exit }
          }
        }' || true)
      [[ -n $ip ]] && break
    fi
    sleep 5
  done

  echo
  if [[ -n $ip ]]; then
    echo "VM $id ($name) is running at $ip."
    if ((has_ci)); then
      echo
      echo "  ssh $ciuser@$ip"
    fi
  else
    echo "VM $id ($name) is started, but didn't report an IP in time."
    echo "Check its Summary page in the Proxmox UI, or run later:"
    echo "  qm guest cmd $id network-get-interfaces"
  fi
  cat <<EOF

First boot installs updates in the background for a few minutes.
Delete protection is on. To remove the VM later:
  qm set $id --protection 0 && qm stop $id && qm destroy $id --purge
EOF
}

main "$@"
