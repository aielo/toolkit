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
#
# Optional first-boot script: any script file on this host (or a URL), run once
# as root with the arguments you give, after first-boot updates, like you'd run
# it by hand on any Ubuntu box. For scripts that use files next to them, its
# whole folder can come along (to /opt/<folder>). It travels as cloud-init
# vendor data in a snippet, which is removed again once the VM has started.
# Output: /var/log/cloud-init-output.log in the VM.
#
# Options answer the matching questions, so other scripts can drive this one;
# anything not given is still asked. See --help.
# =============================================================================

usage() {
  cat <<'EOF'
Usage: create-vm.sh [options]

Every option answers one question; questions without an option are still asked.
Without a terminal, those take their default instead (it stops if there is
none, like the name), and --yes is needed to create the VM.

  --template ID          template to clone           default: the newest template
  --id N                 VM ID                       default: next free ID
  --name NAME            VM name and hostname
  --cores N              CPU cores                   default: the template's
  --memory MB            memory                      default: the template's
  --disk GB              disk size (can only grow)   default: the template's
  --user NAME            cloud-init user             default: the template's
  --ssh-keys FILE        public keys file            default: the template's keys
  --password-file FILE   password from a file (first line)
  --random-password      generate a password (shown at the end, and in --result)
  --ip ADDR              dhcp, or an address like 192.168.1.50[/prefix]
  --gateway IP           default: the host's gateway (fixed IP only)
  --dns IP               default: the gateway (fixed IP only)
  --script FILE|URL      script to run once as root on first boot
  --script-args "ARGS"   its arguments, as you'd type them in a shell
  --script-folder        also copy the script's folder (to /opt/<folder>)
  --no-script-folder     copy only the script
  --no-script            no first-boot script
  --yes                  don't ask for confirmation; go ahead despite warnings
  --result FILE          write VM_ID, VM_NAME, VM_IP, VM_USER, VM_PASSWORD as
                         shell variables (mode 600), for scripts that call this one
  -h, --help             this help
EOF
}

# Everything runs inside main(): a truncated download can't run half a script.
main() {
  set -Eeuo pipefail

  die() {
    printf '\e[31merror\e[0m %s\n' "$*" >&2
    exit 1
  }
  log() { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
  warn() { printf '\e[33mwarn\e[0m %s\n' "$*" >&2; }

  # Options: values keyed by name without the dashes; flags are set to 1.
  local -A opt=()
  while (($#)); do
    case $1 in
      --template | --id | --name | --cores | --memory | --disk | --user | --ssh-keys | --password-file | \
        --ip | --gateway | --dns | --script | --script-args | --result)
        (($# >= 2)) || die "$1 needs a value"
        opt[${1#--}]=$2
        shift 2
        ;;
      --random-password | --script-folder | --no-script-folder | --no-script | --yes)
        opt[${1#--}]=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
  done
  has() { [[ -n ${opt[$1]+x} ]]; }
  has password-file && has random-password && die "--password-file and --random-password don't go together"
  has script && has no-script && die "--script and --no-script don't go together"
  has script-folder && has no-script-folder && die "--script-folder and --no-script-folder don't go together"

  # Questions are read from the terminal, so they work even when the script is
  # piped in; without one, every answer has to come from an option.
  tty_ok() { { : </dev/tty; } 2>/dev/null; }
  # ask VAR "Prompt" DEFAULT [CHECK]: CHECK is a function that gets the answer
  # and prints an error (non-zero exit) to make us ask again.
  ask() {
    local __var=$1 __prompt=$2 __def=${3-} __check=${4-} __ans __err
    if ! tty_ok; then
      # No one to ask: take the default, if there is a valid one.
      if [[ -n $__check ]] && ! __err=$($__check "$__def"); then
        die "no terminal to ask \"$__prompt\" ($__err): pass it as an option (see --help)"
      fi
      printf '%s: %s (default, no terminal)\n' "$__prompt" "${__def:-<blank>}"
      printf -v "$__var" '%s' "$__def"
      return 0
    fi
    while true; do
      read -rp "$__prompt${__def:+ [$__def]}: " __ans </dev/tty || die "aborted"
      __ans=${__ans:-$__def}
      if [[ -z $__check ]] || __err=$($__check "$__ans"); then break; fi
      printf '  \e[31m%s\e[0m\n' "$__err" >&2
    done
    printf -v "$__var" '%s' "$__ans"
  }
  # ask_opt VAR KEY "Prompt" DEFAULT [CHECK]: the --KEY option if given (checked
  # the same way, fatal if invalid), else the question.
  ask_opt() {
    local __v=$1 __k=$2 __e
    if has "$__k"; then
      if [[ -n ${5-} ]] && ! __e=$($5 "${opt[$__k]}"); then die "--$__k ${opt[$__k]}: $__e"; fi
      printf -v "$__v" '%s' "${opt[$__k]}"
    else
      ask "$__v" "$3" "${4-}" "${5-}"
    fi
  }
  confirm() {
    local ans
    tty_ok || die "no terminal to ask \"$1\": pass it as an option, or --yes (see --help)"
    read -rp "$1 [y/N]: " ans </dev/tty || die "aborted"
    [[ ${ans,,} == y || ${ans,,} == yes ]]
  }
  # For warnings: --yes goes ahead, otherwise ask.
  confirm_or_yes() {
    if has yes; then
      warn "going ahead anyway (--yes)"
      return 0
    fi
    confirm "$1"
  }
  # Shell-quote for /bin/sh: 'it'\''s' style works in any POSIX shell.
  shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

  # ---------------------------------------------------------------- checks
  [[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
  local c
  for c in qm pvesh pvesm perl; do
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
  v_fbsrc() {
    [[ -z $1 || $1 =~ ^https?://[^[:space:]]+$ || (-f $1 && -r $1) ]] ||
      { echo "a script file on this host, an http(s) URL, or blank"; return 1; }
  }
  v_keyfile() { [[ -z $1 || -r $1 ]] || { echo "file not readable (blank keeps the template's)"; return 1; }; }
  v_ip() { is_ipv4 "$1" || { echo "an IPv4 address, e.g. 192.168.1.1"; return 1; }; }
  # Only the format is enforced here; everything else is a warning (see below).
  v_address() {
    [[ $1 == dhcp ]] && return 0
    local prefix=${1##*/}
    is_ipv4 "${1%/*}" && { [[ $1 != */* ]] || { [[ $prefix =~ ^[0-9]{1,2}$ ]] && ((10#$prefix >= 1 && 10#$prefix <= 32)); }; } ||
      { echo "dhcp, or an IPv4 address like 192.168.1.50 (optionally with /prefix)"; return 1; }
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
    has template || printf '  %-6s %s\n' "$vmid" "${templates[$vmid]}"
    default_tpl=$vmid # the highest ID: usually the newest
  done
  local tpl
  ask_opt tpl template "Template ID" "$default_tpl" v_template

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
  ask_opt id id "VM ID" "$(pvesh get /cluster/nextid)" v_id
  ask_opt name name "Name (also the hostname)" "" v_name
  local tpl_cores tpl_memory
  tpl_cores=$(cfg cores) tpl_memory=$(cfg memory)
  ask_opt cores cores "CPU cores" "${tpl_cores:-1}" v_posint
  ask_opt memory memory "Memory (MB)" "${tpl_memory:-2048}" v_posint
  ask_opt disk disk "Disk size (GB)" "$tpl_disk" v_disk

  local ciuser='' sshkeys='' cipassword='' pw_generated=0 address=dhcp gateway='' dns=''
  local fb_src='' fb_name='' fb_args='' fb_dir='' fb_sum='' snip_storage='' snip_enable=0 workdir=''
  if ((has_ci)); then
    echo
    log "User and network (cloud-init)"
    ask_opt ciuser user "User" "$(cfg ciuser)" v_required
    ask_opt sshkeys ssh-keys "SSH public keys file (blank keeps the template's: $tpl_keys key(s))" "" v_keyfile
    if has password-file; then
      [[ -r ${opt[password-file]} ]] || die "--password-file: can't read ${opt[password-file]}"
      IFS= read -r cipassword <"${opt[password-file]}" || true
      [[ -n $cipassword ]] || die "--password-file: ${opt[password-file]} has no password on its first line"
    elif ! has random-password && tty_ok; then
      read -rsp "Password (blank generates a random one, shown at the end; hidden): " cipassword </dev/tty || die "aborted"
      echo
    fi
    if [[ -z $cipassword ]]; then
      # 20 characters without look-alikes (0/O, 1/l/I): easy to read back and type.
      cipassword=$(tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 20 || true)
      [[ ${#cipassword} -eq 20 ]] || die "could not generate a password"
      pw_generated=1
    fi

    # The VM joins the host's network through the template's bridge: use the
    # host's address on it (subnet size) and its default gateway as defaults.
    local bridge host_cidr='' host_gw='' host_prefix=24
    bridge=$(cfg net0 | sed -n 's/.*bridge=\([^,]*\).*/\1/p')
    if [[ -n $bridge ]]; then
      host_cidr=$(ip -4 -o addr show dev "$bridge" 2>/dev/null | awk '{ print $4; exit }' || true)
    fi
    [[ $host_cidr == */* ]] && host_prefix=${host_cidr#*/}
    host_gw=$(ip -4 route show default 2>/dev/null | awk '{ print $3; exit }' || true)

    # Doubtful addresses get a warning and a "use it anyway?", never a refusal.
    local a p m ai issue
    local -a issues
    while true; do
      ask_opt address ip "IP address (dhcp, or e.g. 192.168.1.50)" "dhcp" v_address
      [[ $address == dhcp ]] && break
      [[ $address == */* ]] || address+=/$host_prefix
      a=${address%/*} p=${address#*/}
      m=$(((0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF)) ai=$(ip2int "$a")
      issues=()
      ((p >= 8 && p <= 30)) || issues+=("/$p is an unusual network size (most are /16 to /24)")
      if ((p <= 30)); then
        ((ai == (ai & m))) && issues+=("$a is the network's own address, not usable by a device")
        ((ai == (ai | (~m & 0xFFFFFFFF)))) && issues+=("$a is the network's broadcast address, not usable by a device")
      fi
      if [[ $host_cidr == */* ]]; then
        local hi hm
        hi=$(ip2int "${host_cidr%/*}") hm=$(((0xFFFFFFFF << (32 - ${host_cidr#*/})) & 0xFFFFFFFF))
        (((ai & hm) == (hi & hm))) ||
          issues+=("$a is outside Proxmox's network on $bridge ($(int2ip $((hi & hm)))/${host_cidr#*/})")
      fi
      # Best effort: a device that blocks ping won't be noticed.
      if command -v ping >/dev/null && ping -c 1 -W 1 "$a" >/dev/null 2>&1; then
        issues+=("$a already answers ping: another device may be using it")
      fi
      ((${#issues[@]} == 0)) && break
      for issue in "${issues[@]}"; do warn "$issue"; done
      confirm_or_yes "Use $address anyway?" && break
      ! has ip || die "cancelled: pick another --ip"
    done

    if [[ $address != dhcp ]]; then
      # Default gateway: the host's, if it's on the VM's subnet; else the subnet's first address.
      local default_gw
      default_gw=$(int2ip $(((ai & m) + 1)))
      if [[ -n $host_gw ]] && is_ipv4 "$host_gw" && (((($(ip2int "$host_gw") & m)) == (ai & m))); then
        default_gw=$host_gw
      fi
      while true; do
        ask_opt gateway gateway "Gateway" "$default_gw" v_ip
        ((($(ip2int "$gateway") & m) == (ai & m))) && break
        warn "$gateway is outside $address's network: the VM won't be able to reach it"
        confirm_or_yes "Use $gateway anyway?" && break
        ! has gateway || die "cancelled: pick another --gateway"
      done
      ask_opt dns dns "DNS server" "$gateway" v_ip
    elif has gateway || has dns; then
      warn "--gateway and --dns only apply to a fixed IP; ignored with dhcp"
    fi

    if ! has no-script; then
      has script || { echo; log "First-boot script (optional)"; }
      ask_opt fb_src script "Script to run once on first boot (file or URL, blank for none)" "" v_fbsrc
    fi
    if [[ -n $fb_src ]]; then
      ask_opt fb_args script-args "Arguments (blank for none)" ""
      if [[ $fb_src =~ ^https?:// ]]; then
        fb_name=${fb_src%%[?#]*}
        fb_name=${fb_name##*/}
        has script-folder && warn "--script-folder doesn't apply to a URL; ignored"
      else
        fb_src=$(realpath "$fb_src")
        fb_name=$(basename "$fb_src")
        local copy_folder=0
        if has script-folder; then
          copy_folder=1
        elif ! has no-script-folder && tty_ok && confirm "Copy the rest of $(dirname "$fb_src") along too (for scripts that use files next to them)?"; then
          copy_folder=1
        fi
        if ((copy_folder)); then
          fb_dir=$(dirname "$fb_src")
          [[ $fb_dir != / ]] || die "won't copy the whole filesystem: put the script in its own folder"
        fi
      fi
      [[ -n $fb_name && $fb_name != . && $fb_name != .. ]] || fb_name=firstboot.sh
    fi
  else
    warn "template $tpl has no cloud-init drive: user, SSH keys and IP can't be set, the VM keeps what's installed"
  fi

  # ---------------------------------------------------------------- first-boot payload
  if [[ -n $fb_src ]]; then
    workdir=$(mktemp -d /var/tmp/create-vm.XXXXXX)
    # Expanded now: $workdir is a local, gone by the time the script exits.
    # shellcheck disable=SC2064
    trap "rm -rf $(printf %q "$workdir")" EXIT

    local payload=$workdir/payload target run opt_dir=''
    if [[ -n $fb_dir ]]; then
      opt_dir=$(basename "$fb_dir")
      opt_dir=/opt/${opt_dir//[^a-zA-Z0-9._-]/-}
      # Owned by root in the VM, whoever owns the files here; .git stays behind.
      tar -C "$fb_dir" --exclude=.git --owner=0 --group=0 -czf "$payload" .
      target=/run/firstboot/payload.tar.gz
      run="mkdir -p $opt_dir
    tar --no-same-owner -xzf $target -C $opt_dir
    rm -f $target
    cd $opt_dir
    chmod +x $(shq "$fb_name")
    ./$(shq "$fb_name")${fb_args:+ $fb_args}"
    else
      fb_name=${fb_name//[^a-zA-Z0-9._-]/-}
      if [[ $fb_src =~ ^https?:// ]]; then
        log "Downloading $fb_src"
        curl -fsSL --retry 3 -o "$payload" "$fb_src" || die "can't download $fb_src"
      else
        cp "$fb_src" "$payload"
      fi
      target=/run/firstboot/$fb_name
      run="cd /run/firstboot
    ./$fb_name${fb_args:+ $fb_args}"
    fi
    fb_sum=$(sha256sum "$payload" | cut -c1-16)

    # Vendor data sits next to the user-data Proxmox generates (user, keys,
    # network), which has no write_files or runcmd of its own to clash with.
    {
      echo '#cloud-config'
      echo '# Written by create-vm.sh: runs a script once, on first boot.'
      echo 'write_files:'
      echo "  - path: '$target'"
      echo '    encoding: b64'
      echo "    permissions: '0700'"
      echo "    content: $(base64 -w0 "$payload")"
      echo 'runcmd:'
      echo '  - |'
      echo '    set -e'
      echo '    export HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
      echo '    echo "==> first-boot script: start"'
      echo "    $run"
      echo '    echo "==> first-boot script: done"'
    } >"$workdir/vendor.yaml"

    # Proxmox caps all cloud-init data at 3 MiB; leave room for the rest.
    local size
    size=$(stat -c %s "$workdir/vendor.yaml")
    ((size <= 2621440)) || die "first-boot payload too big ($((size / 1024)) KB, max 2560 KB once encoded): trim the folder"

    # Snippets need a storage that allows them; "local" doesn't by default.
    snip_storage=$(pvesm status --content snippets 2>/dev/null | awk 'NR > 1 && $3 == "active" { print $1 }' |
      awk '$1 == "local" { l = 1 } NR == 1 { f = $1 } END { print (l ? "local" : f) }')
    if [[ -z $snip_storage ]]; then
      pvesm status --storage local >/dev/null 2>&1 || die "no storage allows snippets, and there's no 'local' storage to enable them on"
      snip_storage=local snip_enable=1
    fi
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
    local keys_desc="template's ($tpl_keys)" pw_desc="yours"
    [[ -n $sshkeys ]] && keys_desc=$sshkeys
    ((pw_generated)) && pw_desc="random (shown at the end)"
    cat <<EOF
  User       $ciuser, keys: $keys_desc, password: $pw_desc
  Network    $network
EOF
    if [[ -n $fb_src ]]; then
      local kb=$(($(stat -c %s "$workdir/payload") / 1024 + 1))
      if [[ -n $fb_dir ]]; then
        cat <<EOF
  First boot $fb_src, with its folder ($kb KB, sha256 $fb_sum)
             copied to $opt_dir, runs as root: ./$fb_name${fb_args:+ $fb_args}
EOF
      else
        cat <<EOF
  First boot $fb_src ($kb KB, sha256 $fb_sum)
             runs as root: ./$fb_name${fb_args:+ $fb_args}
EOF
      fi
      ((snip_enable)) && echo "  Snippets   will be enabled on storage 'local' (needed to pass the script)"
    fi
  fi
  echo
  if has yes; then
    log "Creating it (--yes)"
  else
    confirm "Create and start it?" || die "cancelled, nothing changed"
  fi

  # ---------------------------------------------------------------- create
  trap 'warn "failed: VM $id may be half-built; remove it with: qm destroy $id --purge"' ERR

  log "Cloning template $tpl to VM $id ($name)"
  qm clone "$tpl" "$id" --name "$name" --full 1

  log "Applying settings"
  local notes="Created by create-vm.sh on $(date '+%Y-%m-%d %H:%M') from template $tpl (${templates[$tpl]})."
  local -a set=(--cores "$cores" --memory "$memory")
  if ((has_ci)); then
    set+=(--ciuser "$ciuser")
    [[ -n $sshkeys ]] && set+=(--sshkeys "$sshkeys")
    set+=(--cipassword "$cipassword")
    if [[ $address == dhcp ]]; then
      set+=(--ipconfig0 ip=dhcp)
    else
      set+=(--ipconfig0 "ip=$address,gw=$gateway" --nameserver "$dns")
    fi
  fi

  local snip_path=''
  if [[ -n $fb_src ]]; then
    if ((snip_enable)); then
      local content
      content=$(pvesh get /storage/local --output-format json | perl -MJSON::PP -0777 -ne 'print decode_json($_)->{content} // ""')
      log "Enabling snippets on storage 'local' (content: ${content:+$content,}snippets)"
      pvesm set local --content "${content:+$content,}snippets"
    fi
    local snip_vol=$snip_storage:snippets/create-vm-$id.yaml
    snip_path=$(pvesm path "$snip_vol")
    mkdir -p "$(dirname "$snip_path")"
    install -m 0600 "$workdir/vendor.yaml" "$snip_path"
    # Removed once the VM has started (or if anything fails): the script and
    # anything in its folder should not linger on the host.
    # shellcheck disable=SC2064
    trap "qm set $id --delete cicustom >/dev/null 2>&1 || true; rm -rf $(printf %q "$snip_path") $(printf %q "$workdir")" EXIT
    set+=(--cicustom "vendor=$snip_vol")
    # The source and checksum only: the command line may hold secrets.
    notes+=" First-boot script: $fb_src (sha256 $fb_sum)."
  fi
  qm set "$id" "${set[@]}" --description "$notes"

  if ((disk > tpl_disk)); then
    log "Growing the disk to ${disk} GB"
    qm resize "$id" scsi0 "${disk}G"
  fi

  # Last, so a half-built VM above can still be destroyed without fuss.
  qm set "$id" --protection 1
  trap - ERR

  log "Starting VM $id"
  qm start "$id"

  if [[ -n $snip_path ]]; then
    # The cloud-init drive was built at start: the snippet isn't needed anymore.
    # (Vendor data isn't part of the instance-id, so this doesn't re-run cloud-init.)
    qm set "$id" --delete cicustom >/dev/null
    rm -f "$snip_path"
    # shellcheck disable=SC2064
    trap "rm -rf $(printf %q "$workdir")" EXIT
  fi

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
  if [[ -n $fb_src ]]; then
    local at=${ip:-<ip>}
    cat <<EOF

The first-boot script runs after the updates. Follow it, then check the result:
  ssh $ciuser@$at sudo tail -f /var/log/cloud-init-output.log
  ssh $ciuser@$at cloud-init status --long
EOF
  fi
  if ((pw_generated)); then
    cat <<EOF

Password for $ciuser (generated; shown only now, so save it):
  $cipassword
EOF
  fi
  cat <<EOF

First boot installs updates in the background for a few minutes.
Delete protection is on. To remove the VM later:
  qm set $id --protection 0 && qm stop $id && qm destroy $id --purge
EOF

  # For scripts that call this one: source the file to get the results.
  # VM_PASSWORD is set only when it was generated here; VM_IP is empty if none
  # came. The VM_ prefix keeps sourcing it from clobbering the caller's $USER.
  if has result; then
    local pw_out=''
    ((pw_generated)) && pw_out=$cipassword
    (
      umask 077
      printf 'VM_ID=%s\nVM_NAME=%s\nVM_IP=%s\nVM_USER=%s\nVM_PASSWORD=%s\n' \
        "$(shq "$id")" "$(shq "$name")" "$(shq "$ip")" "$(shq "$ciuser")" "$(shq "$pw_out")" >"${opt[result]}"
    ) || die "can't write --result ${opt[result]}"
  fi
}

main "$@"
