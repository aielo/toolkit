#!/usr/bin/env bash
# =============================================================================
# proxmox/create-template.sh: interactively build a Proxmox VM template from a
# downloaded cloud image (.img/.qcow2/.raw) or installer ISO. Run as root on
# the Proxmox host:
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/aielo/toolkit/main/proxmox/create-template.sh)
#
# Every prompt shows its default in [brackets]; press Enter to keep it.
#
# Downloads go to /var/lib/vz/template/iso (the "local" storage's ISO folder);
# a file already there is used as is, not downloaded again.
#
#   Cloud image: qemu-guest-agent (lets Proxmox see the VM's IP) and
#                avahi-daemon (announces the hostname on the LAN, e.g.
#                name.local) installed into a copy of the image (with
#                virt-customize, from libguestfs-tools), imported as the disk,
#                cloud-init drive attached (user, SSH keys, DHCP), then
#                converted to a template. The download itself stays untouched.
#   ISO:         VM created with it attached. Install the OS from the
#                console, then run: qm template <id>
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

  # Where images are downloaded to and used from: the "local" storage's ISO dir.
  local iso_dir=/var/lib/vz/template/iso iso_storage=local
  # Installed into every cloud-image template.
  local -a packages=(qemu-guest-agent avahi-daemon)

  # ---------------------------------------------------------------- checks
  [[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
  local c
  for c in qm pvesm pvesh curl; do
    command -v "$c" >/dev/null || die "$c not found: run this on the Proxmox host"
  done
  [[ -d $iso_dir ]] || die "$iso_dir not found: is this a Proxmox host?"

  # Validators for ask(): print a reason and fail to re-prompt.
  v_required() { [[ -n $1 ]] || { echo "required"; return 1; }; }
  v_url() { [[ $1 =~ ^https?://[^[:space:]]+$ ]] || { echo "not an http(s) URL"; return 1; }; }
  v_posint() { [[ $1 =~ ^[1-9][0-9]*$ ]] || { echo "must be a positive number"; return 1; }; }
  v_id() {
    [[ $1 =~ ^[1-9][0-9]+$ ]] || { echo "invalid VM ID (100 or higher)"; return 1; }
    # Errors if the ID is taken anywhere in the cluster.
    pvesh get /cluster/nextid --vmid "$1" >/dev/null 2>&1 || { echo "VM ID $1 is already in use"; return 1; }
  }
  v_name() {
    [[ $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,61}[a-zA-Z0-9])?$ ]] || { echo "letters, digits, dots, hyphens (max 63)"; return 1; }
    ! qm list | awk 'NR > 1 { print $2 }' | grep -qxF -- "$1" || { echo "a VM named $1 already exists"; return 1; }
  }
  v_storage() { pvesm status --storage "$1" >/dev/null 2>&1 || { echo "storage not found (pvesm status)"; return 1; }; }
  v_bridge() { ip link show "$1" >/dev/null 2>&1 || { echo "bridge not found"; return 1; }; }
  v_sha256() { [[ -z $1 || ${1,,} =~ ^[0-9a-f]{64}$ ]] || { echo "64 hex characters, or blank to skip"; return 1; }; }
  v_keyfile() { [[ -z $1 || -r $1 ]] || { echo "file not readable (blank for none)"; return 1; }; }
  v_yesno() { [[ ${1,,} =~ ^(y|yes|n|no)$ ]] || { echo "y or n"; return 1; }; }

  # ---------------------------------------------------------------- source
  echo
  log "Source"
  local url
  ask url "Image or ISO URL" \
    "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img" v_url

  local file=${url%%[?#]*}
  file=${file##*/}
  [[ -n $file ]] || die "can't tell a file name from the URL: $url"

  local kind
  case ${file,,} in
    *.iso) kind=iso ;;
    *.img | *.qcow2 | *.raw) kind=image ;;
    *.xz | *.gz | *.zst | *.bz2 | *.zip) die "compressed images aren't supported yet: $file" ;;
    *) die "unknown file type: $file (expected .iso, .img, .qcow2 or .raw)" ;;
  esac

  # Cloud images get packages installed with virt-customize.
  if [[ $kind == image ]] && ! command -v virt-customize >/dev/null; then
    warn "this host doesn't have virt-customize (package libguestfs-tools); it's used to install ${packages[*]} into the image"
    confirm "Install libguestfs-tools on this host now (apt)?" ||
      die "cancelled: install it with  apt install libguestfs-tools  and re-run"
    DEBIAN_FRONTEND=noninteractive apt-get -q update </dev/null
    DEBIAN_FRONTEND=noninteractive apt-get -y -q install libguestfs-tools </dev/null
    command -v virt-customize >/dev/null || die "virt-customize still not found after installing libguestfs-tools"
  fi

  local sha256
  ask sha256 "SHA256 checksum (blank to skip)" "" v_sha256

  # ---------------------------------------------------------------- settings
  echo
  log "Template settings"
  local id name storage disk cores memory bridge onboot
  local default_name=${file%.*}
  default_name=${default_name//[^a-zA-Z0-9.-]/-}
  default_name=${default_name:0:63}

  # Templates live at 9000+, apart from regular VMs: first free ID from there.
  local default_id=9000
  until v_id "$default_id" >/dev/null; do ((default_id++)); done
  ask id "VM ID" "$default_id" v_id
  ask name "Name" "$default_name" v_name
  ask storage "Disk storage" "local-lvm" v_storage
  ask disk "Disk size (GB)" "32" v_posint
  ask cores "CPU cores (type host)" "4" v_posint
  ask memory "Memory (MB)" "4096" v_posint
  ask bridge "Network bridge" "vmbr0" v_bridge
  ask onboot "Start clones at boot (y/n)" "y" v_yesno
  [[ ${onboot,,} == y* ]] && onboot=1 || onboot=0

  # Cloud-init only applies to cloud images.
  local ciuser='' cipassword='' sshkeys=''
  if [[ $kind == image ]]; then
    echo
    log "Cloud-init"
    local default_user=ubuntu
    [[ ${url,,} == *debian* ]] && default_user=debian
    ask ciuser "Default user" "$default_user" v_required
    local default_keys=''
    [[ -r /root/.ssh/authorized_keys ]] && default_keys=/root/.ssh/authorized_keys
    ask sshkeys "SSH public keys file (blank for none)" "$default_keys" v_keyfile
    read -rsp "Password (blank for none, hidden): " cipassword </dev/tty || die "aborted"
    echo
    if [[ -z $sshkeys && -z $cipassword ]]; then
      warn "no SSH keys and no password: you won't be able to log in to clones until you set one"
    fi
  fi

  # ---------------------------------------------------------------- summary
  local dest=$iso_dir/$file
  cat <<EOF

  Source     $url ($kind)
  File       $dest$([[ -s $dest ]] && echo ' (already there, reused)')${sha256:+ (sha256 checked)}
  VM         $id  $name
  Hardware   $cores cores (host), $memory MB, ${disk} GB on $storage, $bridge
  Onboot     $( ((onboot)) && echo yes || echo no)
EOF
  if [[ $kind == image ]]; then
    cat <<EOF
  Cloud-init user $ciuser, keys ${sshkeys:-none}, password $([[ -n $cipassword ]] && echo set || echo none), DHCP
  Installed  ${packages[*]}
EOF
  fi
  echo
  confirm "Create it?" || die "cancelled, nothing changed"

  # ---------------------------------------------------------------- download
  if [[ -s $dest ]]; then
    log "Already downloaded: $dest"
  else
    log "Downloading $file"
    # Resumable: a re-run picks up an interrupted .part file.
    curl -fL --retry 3 -C - --progress-bar -o "$dest.part" "$url"
    mv -f "$dest.part" "$dest"
  fi
  if [[ -n $sha256 ]]; then
    log "Checking SHA256"
    echo "${sha256,,}  $dest" | sha256sum -c --quiet - ||
      die "checksum mismatch: delete $dest and re-run"
  fi

  # ---------------------------------------------------------------- customize
  # Changes go into a copy, so the download stays pristine for the next build.
  local work=''
  if [[ $kind == image ]]; then
    local workdir
    workdir=$(mktemp -d /var/tmp/create-template.XXXXXX)
    # Expanded now: $workdir is a local, gone by the time the script exits.
    # shellcheck disable=SC2064
    trap "rm -rf $(printf %q "$workdir")" EXIT
    work=$workdir/$file
    log "Copying the image to $workdir"
    cp --sparse=always "$dest" "$work"

    log "Installing ${packages[*]} into the image"
    # An empty machine-id: each clone generates its own on first boot.
    LIBGUESTFS_BACKEND=direct virt-customize -a "$work" \
      --install "$(IFS=,; echo "${packages[*]}")" \
      --run-command 'truncate -s 0 /etc/machine-id' ||
      die "virt-customize failed: nothing was created"
  fi

  # ---------------------------------------------------------------- create
  trap 'warn "failed: VM $id may be half-built; remove it with: qm destroy $id --purge"' ERR

  local -a common=(
    --name "$name"
    --onboot "$onboot"
    --ostype l26
    --agent enabled=1
    --scsihw virtio-scsi-single
    --cpu host --sockets 1 --cores "$cores"
    --memory "$memory"
    --net0 "virtio,bridge=$bridge,firewall=1"
  )

  if [[ $kind == iso ]]; then
    log "Creating VM $id ($name) with $file attached"
    qm create "$id" "${common[@]}" \
      --ide2 "$iso_storage:iso/$file,media=cdrom" \
      --scsi0 "$storage:$disk,discard=on,ssd=1,iothread=1" \
      --boot "order=scsi0;ide2;net0"
    trap - ERR
    cat <<EOF

VM $id ($name) is created. Next:

  1. Proxmox UI > VM $id > Start, then Console: install the OS
     (install the OpenSSH server, qemu-guest-agent and avahi-daemon).
  2. Shut it down, detach the ISO and make it a template:
       qm set $id --ide2 none,media=cdrom
       qm template $id
EOF
    exit 0
  fi

  log "Creating VM $id ($name)"
  qm create "$id" "${common[@]}" \
    --serial0 socket --vga serial0

  log "Importing $file as the disk"
  qm set "$id" --scsi0 "$storage:0,import-from=$work,discard=on,ssd=1,iothread=1"
  qm resize "$id" scsi0 "${disk}G"

  log "Configuring cloud-init"
  local -a ci=(--ide2 "$storage:cloudinit" --boot order=scsi0 --ciuser "$ciuser" --ipconfig0 ip=dhcp)
  [[ -n $sshkeys ]] && ci+=(--sshkeys "$sshkeys")
  [[ -n $cipassword ]] && ci+=(--cipassword "$cipassword")
  qm set "$id" "${ci[@]}"

  log "Converting VM $id to a template"
  qm template "$id"
  trap - ERR

  cat <<EOF

Template $id ($name) is ready. Make a VM from it:

  qm clone $id <new-id> --name <hostname> --full
  qm start <new-id>
EOF
}

main "$@"
