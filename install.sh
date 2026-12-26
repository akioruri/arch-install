#!/usr/bin/env bash
# Arch Linux x86_64 UEFI installer. Run from a current official live ISO.
set +x +a
set -Eeuo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8 LANGUAGE=en
umask 022

# pacman expands these placeholders, not the installer.
# shellcheck disable=SC2016
readonly cernet_server='https://mirrors.cernet.edu.cn/archlinux/$repo/os/$arch'
# shellcheck disable=SC2016
readonly tuna_server='https://mirrors.tuna.tsinghua.edu.cn/archlinux/$repo/os/$arch'
# shellcheck disable=SC2016
readonly cn_server='https://mirrors.cernet.edu.cn/archlinuxcn/$arch'
readonly ntp_server=cn.pool.ntp.org
readonly ntp_config=systemd/timesyncd.conf.d/90-arch-install.conf
readonly gib=1073741824
readonly esp_type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
readonly swap_type=0657FD6D-A4AB-43C4-84E5-0933C84B4F4F
readonly root_type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709
readonly -a subvolumes=('@' '@home' '@log' '@pkg' '@snapshots')
readonly -a mount_paths=('/' '/home' '/var/log' '/var/cache/pacman/pkg' '/.snapshots')

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'Warning: %s\n' "$*" >&2; }

step() {
    stage=$1
    printf '\n==> %s\n' "$stage"
    printf '%s  %s\n' "$(date -u +%FT%TZ)" "$stage" >> "$work/stages.log"
}

# Only tear down resources acquired by this run. Never recursively unmount
# unrelated filesystems or turn off swap belonging to the live system.
cleanup() {
    local result=$? i path
    trap - EXIT ERR INT TERM HUP
    unset root_hash account_hash wifi_psk
    if (( swap_active )); then
        swapoff "$paging" || { warn "Cannot deactivate $paging."; result=1; }
    fi
    for ((i=${#mounted[@]}-1; i>=0; i--)); do
        path=${mounted[i]}
        umount "$path" || { warn "Cannot unmount $path."; result=1; }
    done
    if [[ -n $work && $work == /run/arch-install.* ]]; then
        if (( result != 0 && writing )); then
            rm -rf -- "$work/cache" "$work/db"
            warn "Stopped during $stage. Disk contents may have changed. See $work/stages.log."
        else
            rm -rf -- "$work"
        fi
    fi
    if (( result != 0 )); then exit 1; fi
}

# Configuration is collected only from the terminal. No shell evaluation.
valid_setting() {
    local LC_ALL=C
    case $1 in
        host) [[ $2 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] ;;
        account) [[ $2 =~ ^[a-z_][a-z0-9_-]{0,30}$ && $2 != root ]] ;;
        zone) [[ $2 =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f /usr/share/zoneinfo/$2 ]] &&
              [[ $(head -c 4 "/usr/share/zoneinfo/$2") == TZif ]] ;;
        swap) [[ $2 =~ ^[1-9][0-9]{0,2}$ ]] ;;
        ssh|fallback|multilib) [[ $2 == yes || $2 == no ]] ;;
        mirror) [[ $2 == cernet || $2 == live || $2 == tuna ]] ;;
        network) [[ $2 == dhcp || $2 == static || $2 == wifi ]] ;;
        ssid) [[ $2 =~ ^[[:print:]]{1,32}$ && $2 != ' '* && $2 != *' ' && $2 != -* ]] ;;
        *) return 1 ;;
    esac
}

ask() {
    local field=$1 label=$2 input
    while :; do
        printf '%s: ' "$label"
        IFS= read -r input || die "Input closed. Cancelled."
        if [[ $field == mirror && -z $input ]]; then input=cernet; fi
        [[ -n $input ]] || { echo "A value is required."; continue; }
        case $field in
            ssh|fallback|multilib)
                case $input in
                    y|Y|yes|YES) input=yes ;;
                    n|N|no|NO) input=no ;;
                esac ;;
        esac
        if ! valid_setting "$field" "$input"; then
            echo "Invalid value. Try again."
            continue
        fi
        if [[ $field == account ]] && command -v getent >/dev/null &&
           { getent passwd "$input" >/dev/null || getent group "$input" >/dev/null; }; then
            echo "User or group already exists."
            continue
        fi
        printf -v "$field" '%s' "$input"
        return
    done
}

ask_settings() {
    echo "Arch Linux | Only the mirror has a default. Ctrl+C cancels before erase."
    ask host 'Hostname (lowercase letters, digits, hyphens)'
    ask account 'Username (lowercase, e.g. alex)'
    ask zone 'Time zone (e.g. Asia/Shanghai or UTC)'
    ask swap 'Swap size in GiB (1-999, 4 or more recommended)'
    ask mirror 'Official mirror (cernet/live/tuna) [cernet]'
    ask ssh 'Enable SSH password login for regular users? (y/n)'
    ask fallback 'Build fallback initramfs? (y/n)'
    ask multilib 'Enable multilib? (y/n)'
}

# Static IPv4 applies to one chosen Ethernet MAC. DHCP uses NetworkManager's
# automatic wired profile. Live Wi-Fi credentials are never read or imported.
valid_ipv4() {
    python3 -I - "$1" "$2" "$3" <<'PY'
import ipaddress as ip
import sys
try:
    address, router, dns = sys.argv[1:]
    assert "/" in address and address.split("/")[1].isdigit()
    nic, gw, ns = ip.IPv4Interface(address), ip.IPv4Address(router), ip.IPv4Address(dns)
    assert gw in nic.network and gw != nic.ip
    for addr in (nic.ip, gw, ns):
        assert not (addr.is_multicast or addr.is_loopback or addr.is_unspecified or addr.is_reserved)
    if nic.network.prefixlen < 31:
        assert not {nic.ip, gw} & {nic.network.network_address, nic.network.broadcast_address}
except (ValueError, AssertionError):
    sys.exit(1)
PY
}

ask_network() {
    local nic
    unset wifi_psk
    ask network 'Network after reboot (dhcp = wired, static = wired IPv4, wifi = WPA2 personal)'
    case $network in
        static)
            ip -br link
            while :; do
                read -r -p 'Wired interface (e.g. enp1s0): ' nic || die "Input closed."
                if [[ $nic =~ ^[a-zA-Z0-9_.-]+$ && -e /sys/class/net/$nic/device &&
                      ! -e /sys/class/net/$nic/wireless && $(cat "/sys/class/net/$nic/type") == 1 ]]; then
                    mac=$(cat "/sys/class/net/$nic/address")
                    break
                fi
                echo "Choose a wired interface."
            done
            while :; do
                read -r -p 'IPv4 address/prefix: ' address || die "Input closed."
                read -r -p 'IPv4 gateway: ' gateway || die "Input closed."
                read -r -p 'IPv4 DNS server: ' dns || die "Input closed."
                if valid_ipv4 "$address" "$gateway" "$dns"; then break; fi
                echo "Invalid IPv4 settings. The gateway must be on the local subnet."
            done ;;
        wifi)
            ask ssid 'Wi-Fi SSID (1-32 printable ASCII bytes, no outer spaces or leading hyphen)'
            echo "The Wi-Fi PSK will be stored in a root-only NetworkManager profile." ;;
    esac
}

# Use the ISO's libxcrypt directly. Only the salted digest leaves this process.
hash_password() {
    # shellcheck disable=SC2016  # Python string literals, including the $y$ method.
    python3 -I -c '
import ctypes as c, sys
lib = c.CDLL("libcrypt.so.2")
salt = lib.crypt_gensalt
salt.argtypes = [c.c_char_p, c.c_ulong, c.c_char_p, c.c_int]
salt.restype = c.c_char_p
crypt = lib.crypt
crypt.argtypes = [c.c_char_p, c.c_char_p]
crypt.restype = c.c_char_p
setting = salt(b"$y$", 0, None, 0)
secret = sys.stdin.buffer.read()
if not setting or b"\0" in secret:
    sys.exit(1)
digest = crypt(secret, setting)
if not digest or not digest.startswith(b"$y$"):
    sys.exit(1)
print(digest.decode("ascii"))
'
}

read_secret() {
    local LC_ALL=C label=$1 first second digest
    while :; do
        printf '%s (hidden): ' "$label"
        IFS= read -rs first || die "Input closed."
        printf '\n'
        printf 'Confirm %s: ' "$label"
        IFS= read -rs second || die "Input closed."
        printf '\n'
        [[ $first == "$second" ]] || { echo "Passwords do not match. Try again."; continue; }
        case $2 in
            root|user)
                if ! digest=$(printf '%s' "$first" | hash_password); then
                    echo "The system could not hash this password. Try again."
                    continue
                fi
                [[ $digest == \$y\$* ]] || die "Password hashing failed."
                if [[ $2 == root ]]; then root_hash=$digest; else account_hash=$digest; fi ;;
            wifi)
                # A raw WPA2 key is already a PSK. Never truncate it to a passphrase.
                if [[ $first =~ ^[[:xdigit:]]{64}$ ]]; then
                    wifi_psk=$first
                elif (( ${#first} < 8 || ${#first} > 63 )) ||
                     ! wifi_psk=$(printf '%s\n' "$first" | wpa_passphrase "$ssid" |
                         awk -F= '/^[[:space:]]*psk=/ {print $2}') ||
                     [[ ! $wifi_psk =~ ^[0-9a-f]{64}$ ]]; then
                    echo "WPA2 needs an 8-63 byte passphrase or a 64-digit hexadecimal key."
                    continue
                fi ;;
        esac
        return
    done
}

passwords() {
    if [[ $network == wifi ]]; then read_secret 'Wi-Fi passphrase or PSK' wifi; fi
    read_secret 'Password for root' root
    read_secret "Password for $account" user
}

# Storage safety. Every error must also abort when called in an if/subshell.
fingerprint() {
    lsblk -bdnr -o MAJ:MIN,SIZE,MODEL,SERIAL,WWN "$disk" || return 1
    cat "/sys/block/${disk##*/}/diskseq"
}

check_mountpoint() {
    local mounts contents
    mounts=$(findmnt -rn -o TARGET) || die "Cannot inspect mounts."
    [[ -n $mounts && $'\n'$mounts$'\n' != *$'\n/mnt\n'* && $'\n'$mounts != *$'\n/mnt/'* ]] ||
        die "A filesystem is mounted at or under /mnt."
    contents=$(ls -A /mnt) || die "Cannot inspect /mnt."
    [[ -d /mnt && ! -L /mnt && -z $contents ]] || die "/mnt must be an empty directory."
}

check_signatures() {
    local node=$1 signatures sig count
    signatures=$(wipefs --no-act --noheadings --output TYPE "$node") || die "Cannot inspect $node signatures."
    while read -r sig; do
        case $sig in
            ''|gpt|PMBR|dos|vfat|exfat|swap|ntfs|ext2|ext3|ext4|xfs) ;;
            btrfs)
                count=$(btrfs inspect-internal dump-super "$node" | awk '$1=="num_devices"{print $2}') ||
                    die "Cannot check Btrfs members on $node."
                [[ $count == 1 ]] || die "Refusing a multi-device or ambiguous Btrfs volume on $node." ;;
            *) die "Unsupported storage signature '$sig' on $node. Inspect this disk manually." ;;
        esac
    done <<< "$signatures"
}

check_disk() {
    [[ $disk =~ ^/dev/((sd|vd|xvd)[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$ ]] || die "Unsupported disk device."
    [[ -b $disk ]] || die "Not a block device."
    inspect_disk
}

inspect_disk() {
    local flags transport tree node kind number use protected swaps backing script_source
    flags=$(lsblk -dnro TYPE,RO,RM "$disk") || die "Cannot inspect disk flags."
    [[ $flags == "disk 0 0" ]] || die "Select a writable, non-removable whole disk."
    transport=$(lsblk -dnro TRAN "$disk") || die "Cannot inspect disk transport."
    [[ $transport != usb ]] || die "USB disks are not supported."
    bytes=$(lsblk -bdnro SIZE "$disk") || die "Cannot read disk size."
    if [[ ! $bytes =~ ^[0-9]+$ ]] || (( bytes < (swap + 25) * gib )); then
        die "Use a disk of at least $((swap + 25)) GiB or reduce swap."
    fi
    tree=$(lsblk -nrpo NAME,TYPE,MAJ:MIN,MOUNTPOINTS "$disk") || die "Cannot inspect disk tree."
    [[ $tree == "$disk disk "* ]] || die "Cannot identify disk in device tree."
    protected=$(findmnt -rn -o MAJ:MIN) || die "Cannot read active mounts."
    script_source=$(findmnt -rn -o MAJ:MIN --target "$script_path") || die "Cannot locate the script filesystem."
    backing=$(losetup --list --noheadings --raw --output BACK-MAJ:MIN) || die "Cannot inspect loop devices."
    swaps=$(swapon --noheadings --raw --show=NAME) || die "Cannot inspect swap."
    protected=$'\n'$protected$'\n'$backing$'\n'$script_source$'\n'
    while read -r node kind number use; do
        [[ $node == /dev/* && $number =~ ^[0-9]+:[0-9]+$ &&
           ($kind == disk || $kind == part) && -z $use ]] ||
            die "Refusing a mounted disk, active swap or mapped storage."
        [[ $protected != *$'\n'"$number"$'\n'* && $'\n'$swaps$'\n' != *$'\n'"$node"$'\n'* ]] ||
            die "$node is used by a filesystem, the installer, a loop device or swap."
        if compgen -G "/sys/class/block/${node##*/}/holders/*" >/dev/null; then
            die "Another device depends on $node."
        fi
        check_signatures "$node"
    done <<< "$tree"
}

choose_disk() {
    local rows path type details choice
    local -a disks=()
    rows=$(lsblk -dnpo NAME,TYPE,SIZE,MODEL,SERIAL)
    echo "Target disk (all partitions including EFI will be lost)"
    while read -r path type details; do
        [[ $type == disk ]] || continue
        disks+=("$path")
        printf '  %d) %s  %s\n' "${#disks[@]}" "$path" "$details"
    done <<< "$rows"
    (( ${#disks[@]} )) || die "No disks found."
    while :; do
        printf 'Disk number (q to quit): '
        IFS= read -r choice || die "Input closed."
        [[ $choice != q ]] || exit 0
        if [[ $choice =~ ^[1-9][0-9]{0,4}$ ]] && ((choice <= ${#disks[@]})); then
            disk=${disks[choice-1]}
            if (check_disk); then return; fi
        fi
        echo "Choose a valid, unused disk."
    done
}

partition_table() {
    printf 'label: gpt\nsize=1GiB, type=%s\nsize=%sGiB, type=%s\ntype=%s\n' \
        "$esp_type" "$swap" "$swap_type" "$root_type"
}

partition_paths() {
    local prefix=$disk
    [[ $disk != *[0-9] ]] || prefix=${disk}p
    esp=${prefix}1
    paging=${prefix}2
    root=${prefix}3
}

mount_owned() {
    local path=$1
    shift
    mount "$@" "$path"
    mounted+=("$path")
}

prepare_disk() {
    local part i path
    local -a types=("$esp_type" "$swap_type" "$root_type")
    partition_paths
    partition_table | sfdisk --lock=yes --wipe always --wipe-partitions always "$disk"
    udevadm trigger --subsystem-match=block --sysname-match="${disk##*/}*"
    udevadm settle --timeout=30
    sfdisk --verify "$disk"
    i=0
    for part in "$esp" "$paging" "$root"; do
        [[ -b $part && $(lsblk -dnro PKNAME "$part") == "${disk##*/}" &&
           $(blkid -s PART_ENTRY_TYPE -p -o value "$part" | tr 'a-f' 'A-F') == "${types[i]}" ]] ||
            die "Cannot verify partition $part on $disk."
        i=$((i + 1))
    done
    [[ $(lsblk -bdnro SIZE "$esp") == "$gib" && $(lsblk -bdnro SIZE "$paging") == "$((swap * gib))" ]] ||
        die "Unexpected partition sizes."
    mkfs.fat -F32 -n EFI "$esp"
    mkswap -L SWAP "$paging"
    mkfs.btrfs -L ROOT "$root"
    udevadm settle --timeout=30
    uuid=$(blkid -s UUID -o value "$root")
    swap_uuid=$(blkid -s UUID -o value "$paging")
    esp_uuid=$(blkid -s UUID -o value "$esp")
    esp_partuuid=$(blkid -s PARTUUID -o value "$esp")
    [[ -n $uuid && -n $swap_uuid && -n $esp_uuid && -n $esp_partuuid ]] || die "Missing partition identifiers."
    swapon "$paging"
    swap_active=1
    mount_owned /mnt "$root"
    for path in "${subvolumes[@]}"; do btrfs subvolume create "/mnt/$path"; done
    umount /mnt
    mounted=()
    for i in "${!subvolumes[@]}"; do
        path=/mnt${mount_paths[i]%/}
        mkdir -p "$path"
        mount_owned "$path" -o "subvol=${subvolumes[i]},compress=zstd:3" "$root"
    done
    mkdir /mnt/boot
    mount_owned /mnt/boot -o umask=0077 "$esp"
}

# Write only the filesystems we created. Subvolume names survive ID changes.
render_fstab() {
    local i
    for i in "${!subvolumes[@]}"; do
        printf 'UUID=%s %s btrfs subvol=/%s,compress=zstd:3 0 0\n' "$uuid" "${mount_paths[i]}" "${subvolumes[i]}"
    done
    printf 'UUID=%s /boot vfat umask=0077 0 2\n' "$esp_uuid"
    printf 'UUID=%s none swap defaults 0 0\n' "$swap_uuid"
}

# Preflight runs before the installer can write to a disk.
check_environment() {
    local tool secure state
    [[ $EUID == 0 && $(uname -sm) == 'Linux x86_64' && -d /run/archiso && -d /run/systemd/system ]] ||
        die "Run as root on a current x86_64 Arch ISO."
    [[ -t 0 ]] || die "Download the script to a file and use an interactive terminal."
    for tool in getent lsblk findmnt losetup wipefs sfdisk swapon swapoff udevadm mkfs.fat \
        mkfs.btrfs mkswap blkid btrfs mount umount pacstrap arch-chroot pacman pacman-conf \
        systemctl systemd-run timedatectl efibootmgr timeout ip python3 \
        wpa_passphrase awk sed grep cat head tr date sleep od ls mkdir chmod install rm \
        mktemp realpath readlink stat cmp mv flock df; do
        command -v "$tool" >/dev/null || die "Required tool missing from live ISO: $tool"
    done
    [[ $(cat /sys/firmware/efi/fw_platform_size) == 64 && -d /sys/firmware/efi/efivars ]] ||
        die "Boot the ISO in 64-bit UEFI mode."
    secure=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
    if [[ -e $secure ]]; then
        state=$(od -An -j4 -N1 -tu1 "$secure" | tr -d ' ')
        [[ $state == 0 ]] || die "Disable Secure Boot before installing."
    else
        warn "Secure Boot state unavailable. This installer uses unsigned boot files."
    fi
    script_path=$(realpath -e "${BASH_SOURCE[0]}")
    [[ -f $script_path ]] || die "Run from a regular script file."
    exec 9>/run/arch-install.lock
    flock -n 9 || die "Another installer is already running."
    udevadm settle --timeout=30
    check_mountpoint
    printf 'archiso-preflight' | hash_password >/dev/null || die "The live ISO must support yescrypt."
    work=$(mktemp -d /run/arch-install.XXXXXXXX)
    trap cleanup EXIT
    # Report a location, never the failed command or its arguments.
    trap 'warn "Command failed at install.sh line $LINENO (exit $?)."' ERR
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    step 'Checking the live environment'
    # alpm needs search permission on the parent of its sandbox directories.
    chmod 0711 "$work"
}

render_timesyncd() {
    # Clear previously configured servers before selecting the pool.
    printf '[Time]\nNTP=\nNTP=%s\n' "$ntp_server"
}

write_timesyncd() {
    local file=$1/$ntp_config
    mkdir -p "${file%/*}"
    render_timesyncd > "$file"
}

sync_clock() {
    local until_time
    # Restart even on retry so the ISO does not keep a previous polling delay.
    systemctl restart systemd-timesyncd.service || return 1
    until_time=$((SECONDS + 45))
    while (( SECONDS < until_time )); do
        if [[ $(timedatectl show -p NTPSynchronized --value) == yes ]]; then return 0; fi
        sleep 2
    done
    return 1
}

check_clock() {
    local choice
    write_timesyncd /run
    while :; do
        echo "Checking network time with $ntp_server..."
        if sync_clock; then return; fi
        date -u
        warn "Could not verify NTP synchronization. An incorrect clock can break HTTPS and package verification."
        read -r -p 'Retry, confirm the displayed UTC time is correct, or quit? [r/c/Q]: ' choice || die "Input closed."
        case $choice in
            c|C)
                # On the ISO, pacman-init is ordered after time-sync.target.
                if [[ $(systemctl show -p ActiveState --value systemd-time-wait-sync.service) == activating ]]; then
                    echo "Releasing the live ISO time wait so the signing keyring can initialize."
                    systemctl stop systemd-time-wait-sync.service
                fi
                return ;;
            r|R) continue ;;
            *) exit 0 ;;
        esac
    done
}

select_packages() {
    local vendor
    packages=(base base-devel linux linux-headers linux-firmware btrfs-progs dosfstools
              efibootmgr sudo nushell networkmanager starship helix git man-db man-pages)
    services=(NetworkManager systemd-timesyncd systemd-boot-update.service)
    microcode=
    vendor=$(awk '/^vendor_id/ {print $3; exit}' /proc/cpuinfo)
    case $vendor in
        AuthenticAMD) microcode=amd-ucode ;;
        GenuineIntel) microcode=intel-ucode ;;
        *) warn "Unknown CPU vendor. Skipping the microcode package." ;;
    esac
    if [[ -n $microcode ]]; then packages+=("$microcode"); fi
    if [[ $network == wifi ]]; then packages+=(wpa_supplicant); fi
    if [[ $ssh == yes ]]; then
        packages+=(openssh)
        services+=(sshd)
    fi
    if [[ -e /dev/virtio-ports/org.qemu.guest_agent.0 ]]; then
        packages+=(qemu-guest-agent)
    fi
    if [[ $(cat "/sys/block/${disk##*/}/queue/discard_max_bytes") != 0 ]]; then
        services+=(fstrim.timer)
    fi
}

render_mirrors() {
    case $mirror in
        cernet) printf 'Server = %s\n' "$cernet_server" ;;
        tuna) printf 'Server = %s\n' "$tuna_server" ;;
        live) awk '$1=="Server" && $2=="=" && $3~/^https:\/\// {print "Server = " $3}' /etc/pacman.d/mirrorlist ;;
    esac
}

render_cn() {
    printf '\n[archlinuxcn]\nServer = %s\n' "$cn_server"
}

# Resolve packages once against private sync databases. pacstrap later reads
# these same databases, so a rolling mirror cannot change the transaction.
render_pacman() {
    local repo
    printf '%s\n' '[options]' 'Architecture = auto' 'SigLevel = Required DatabaseOptional' \
        'LocalFileSigLevel = Required' 'CheckSpace' 'ParallelDownloads = 4' 'DownloadUser = alpm'
    for repo in core extra multilib archlinuxcn; do
        if [[ $repo == multilib && $multilib != yes ]]; then continue; fi
        printf '\n[%s]\n' "$repo"
        if [[ $1 == offline ]]; then
            printf 'Server = file://%s/db/sync\n' "$work"
        elif [[ $repo == archlinuxcn ]]; then
            printf 'Server = %s\n' "$cn_server"
        else
            printf 'Include = %s/mirrorlist\n' "$work"
        fi
        if [[ $repo == archlinuxcn ]]; then printf 'Usage = Sync Install\n'; fi
    done
}

download() {
    local attempt
    local -a opts=(--noconfirm)
    for attempt in 1 2 3; do
        if timeout -k 15 1800 pacman --config "$work/probe.conf" --dbpath "$work/db" \
            --cachedir "$cache" --logfile "$work/pacman.log" "${opts[@]}" "$@" </dev/null; then
            return 0
        fi
        if ((attempt < 3)); then
            warn "Transfer failed. Retrying with the existing cache ($attempt/2)."
            opts=(--noconfirm --disable-download-timeout)
            sleep "$((attempt * 3))"
        fi
    done
    return 1
}

probe_repos() {
    cache=$work/cache
    render_mirrors > "$work/mirrorlist" || return 1
    [[ -s $work/mirrorlist ]] || { warn "No HTTPS mirrors found."; return 1; }
    render_pacman online > "$work/probe.conf" || return 1
    render_pacman offline > "$work/offline.conf" || return 1
    mkdir -p "$work/db" "$cache" || return 1
    download -Syy || return 1
    download -Sp --print-format '%s %f' "${packages[@]}" archlinuxcn/archlinuxcn-keyring > "$work/required" || return 1
    download_bytes=$(awk '
        $1 !~ /^[0-9]+$/ || NF!=2 || $2 !~ /^[^/]+[.]pkg[.]tar[.][a-z0-9]+$/ {bad=1}
        {sum+=$1} END {if(bad || sum<=0) exit 1; printf "%.0f",sum}' "$work/required") || return 1
    download -Swdd archlinuxcn/archlinuxcn-keyring || return 1
}

cache_fits() {
    (( $1 >= download_bytes + 128 * 1024 * 1024 && $2 >= download_bytes + 768 * 1024 * 1024 ))
}

choose_cache() {
    local available memory
    available=$(df -B1 --output=avail "$work" | awk 'NR==2 {print $1}')
    memory=$(awk '$1=="MemAvailable:" {printf "%.0f",$2*1024}' /proc/meminfo)
    if [[ $(findmnt -nro FSTYPE -T "$work") == tmpfs ]] && cache_fits "$available" "$memory"; then
        staged=yes
    else
        staged=no
    fi
}

download_packages() {
    local size file
    download -Sw "${packages[@]}" archlinuxcn/archlinuxcn-keyring || return 1
    while read -r size file; do
        if [[ ! -f $cache/$file || $(stat -c %s "$cache/$file") != "$size" ]]; then
            warn "Missing or incomplete archive: $file"
            return 1
        fi
    done < "$work/required"
}

preflight() {
    local choice
    step 'Checking the live signing keyring'
    timeout 300 /usr/bin/systemctl start pacman-init.service || die "The live signing keyring is not ready. Check pacman-init.service and NTP."
    select_packages
    step 'Checking repositories, package availability and the community keyring'
    while ! probe_repos; do
        warn "Repository check failed. Check the network, clock, signing keys and mirror."
        read -r -p 'Retry, change official mirror or quit? [r/m/Q]: ' choice || die "Input closed."
        case $choice in
            r|R) ;;
            m|M) ask mirror 'Official mirror (cernet/live/tuna) [cernet]' ;;
            *) die "Preflight cancelled. No partitions changed." ;;
        esac
    done
    choose_cache
}

target() { arch-chroot /mnt "$@"; }

install_base() {
    local destination=/mnt/var/cache/pacman/pkg
    mv "$cache"/*.pkg.tar.* "$destination/"
    cache=$destination
    if [[ $staged == no ]]; then
        download_packages || die "Package transfer failed after three attempts."
    fi
    pacstrap -K -M -C "$work/offline.conf" /mnt "${packages[@]}" archlinuxcn/archlinuxcn-keyring
    install -m 0644 "$work/mirrorlist" /mnt/etc/pacman.d/mirrorlist
    if [[ $multilib == yes ]] && ! grep -Fxq '[multilib]' /mnt/etc/pacman.conf; then
        printf '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' >> /mnt/etc/pacman.conf
    fi
    if grep -Fxq '[archlinuxcn]' /mnt/etc/pacman.conf; then die "Unexpected existing archlinuxcn configuration."; fi
    render_cn >> /mnt/etc/pacman.conf
    render_fstab > /mnt/etc/fstab
}

configure_system() {
    target ln -sf "/usr/share/zoneinfo/$zone" /etc/localtime
    target hwclock --systohc
    write_timesyncd /mnt/etc
    sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /mnt/etc/locale.gen
    target locale-gen
    echo 'LANG=en_US.UTF-8' > /mnt/etc/locale.conf
    echo "$host" > /mnt/etc/hostname
    printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s\n' "$host" > /mnt/etc/hosts

    target useradd -m -G wheel -s /usr/bin/nu "$account"
    if ! grep -Fxq /usr/bin/nu /mnt/etc/shells; then echo /usr/bin/nu >> /mnt/etc/shells; fi
    echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/10-wheel
    chmod 0440 /mnt/etc/sudoers.d/10-wheel
    target visudo -c
    printf 'root:%s\n%s:%s\n' "$root_hash" "$account" "$account_hash" | target chpasswd -e
    unset root_hash account_hash
    # shellcheck disable=SC2016  # Expand HOME in the target user's shell.
    target runuser -u "$account" -- bash -c '
        set -eu
        cd "$HOME"
        mkdir -p .config/nushell/autoload
        starship init nu > .config/nushell/autoload/starship.nu
    '
}

write_network_profile() {
    local profile=$1
    install -Dm 0600 /dev/null "$profile"
    if [[ $network == static ]]; then
        target nmcli --offline connection add type ethernet ifname '*' con-name arch-install \
            ethernet.mac-address "$mac" ipv4.method manual ipv4.addresses "$address" \
            ipv4.gateway "$gateway" ipv4.dns "$dns" > "$profile"
    else
        # Keep the PSK off the command line and out of temporary files.
        {
            printf '%s\n' "$wifi_psk"
            target nmcli --offline connection add type wifi ifname '*' con-name arch-install ssid "$ssid" \
                wifi-sec.key-mgmt wpa-psk
        } | awk '
            NR==1 {key=$0; next}
            {print}
            /^\[wifi-security\]$/ {print "psk=" key; found=1}
            END {if(!found) exit 1}' > "$profile"
        unset wifi_psk
    fi
}

configure_network() {
    if [[ $network != dhcp ]]; then
        write_network_profile /mnt/etc/NetworkManager/system-connections/arch-install.nmconnection
    fi
    if [[ $ssh == yes ]]; then
        mkdir -p /mnt/etc/ssh/sshd_config.d
        printf 'PermitRootLogin no\nPasswordAuthentication yes\n' > /mnt/etc/ssh/sshd_config.d/00-arch-install.conf
        target ssh-keygen -A
        target sshd -t
    fi
    target systemctl enable "${services[@]}"
}

render_entry() {
    local title='Arch Linux' suffix=
    if [[ $1 == fallback ]]; then title+=' (fallback)'; suffix=-fallback; fi
    printf 'title   %s\nlinux   /vmlinuz-linux\ninitrd  /initramfs-linux%s.img\n' "$title" "$suffix"
    printf 'options root=UUID=%s rw rootflags=subvol=@\n' "$uuid"
}

configure_preset() {
    local preset=$1
    grep -Eq '^default_image=' "$preset" || die "Unsupported linux preset."
    sed -i -E '/^(PRESETS|fallback_image|fallback_options)=/d' "$preset"
    if [[ $fallback == yes ]]; then
        cat >> "$preset" <<'PRESET'
PRESETS=('default' 'fallback')
fallback_image="/boot/initramfs-linux-fallback.img"
fallback_options="-S autodetect"
PRESET
    else
        echo "PRESETS=('default')" >> "$preset"
    fi
}

registered_boot_entry() {
    local line
    while IFS= read -r line; do
        if [[ $line == boot????\** && $line == *"$esp_partuuid"* &&
              $line == *'\efi\systemd\systemd-bootx64.efi'* ]]; then
            return 0
        fi
    done <<< "$1"
    return 1
}

setup_boot() {
    local loader=/mnt/boot/loader preset=/mnt/etc/mkinitcpio.d/linux.preset firmware
    if [[ $fallback == yes ]] || grep -Eq '^PRESETS=.*fallback' "$preset"; then
        configure_preset "$preset"
    fi
    # pacstrap normally builds the default image in the kernel install hook.
    if [[ ! -s /mnt/boot/initramfs-linux.img ]]; then
        target mkinitcpio -p linux
    elif [[ $fallback == yes && ! -s /mnt/boot/initramfs-linux-fallback.img ]]; then
        target mkinitcpio -k /boot/vmlinuz-linux -g /boot/initramfs-linux-fallback.img -S autodetect
    fi
    # A regular chroot is in a PID namespace. Use the systemd mode for NVRAM.
    if ! arch-chroot -S /mnt bootctl --esp-path=/boot --variables=yes install; then
        warn "UEFI registration failed. Installing the default EFI boot path."
        target bootctl --esp-path=/boot --variables=no install
    fi
    firmware=$(efibootmgr -v 2>/dev/null | tr '[:upper:]' '[:lower:]' || :)
    if ! registered_boot_entry "$firmware"; then
        manual_boot=yes
        warn "No matching active UEFI entry found. Check the firmware boot menu."
    fi
    cat > "$loader/loader.conf" <<'LOADER'
default  arch.conf
timeout  4
console-mode max
editor   no
LOADER
    render_entry default > "$loader/entries/arch.conf"
    if [[ $fallback == yes ]]; then
        render_entry fallback > "$loader/entries/arch-fallback.conf"
    fi
}

verify_mounts() {
    local i path
    render_fstab | cmp - /mnt/etc/fstab
    target findmnt --verify --tab-file /etc/fstab
    for i in "${!subvolumes[@]}"; do
        path=/mnt${mount_paths[i]%/}
        [[ $(findmnt -rn -M "$path" -o UUID,FSROOT) == "$uuid /${subvolumes[i]}" ]] ||
            die "Wrong subvolume mounted on $path."
    done
    [[ $(findmnt -rn -M /mnt/boot -o UUID,FSTYPE) == "$esp_uuid vfat" ]] || die "Wrong ESP."
    swapon --noheadings --raw --show=NAME | grep -Fx "$paging" >/dev/null || die "Swap is not active."
    [[ $(blkid -s UUID -o value "$paging") == "$swap_uuid" ]] || die "Unexpected swap UUID."
}

verify_boot() {
    local file loader=/mnt/boot/loader
    for file in vmlinuz-linux initramfs-linux.img EFI/systemd/systemd-bootx64.efi EFI/BOOT/BOOTX64.EFI; do
        [[ -s /mnt/boot/$file ]] || die "Missing or empty boot file: $file"
    done
    target bootctl --esp-path=/boot is-installed
    grep -Fxq 'default  arch.conf' "$loader/loader.conf" || die "Unexpected default boot entry."
    render_entry default | cmp - "$loader/entries/arch.conf"
    target lsinitcpio -l /boot/initramfs-linux.img >/dev/null
    if [[ -n $microcode ]]; then
        if ! target lsinitcpio --early -l /boot/initramfs-linux.img 2>/dev/null |
                grep -E 'kernel/x86/microcode/.*[.]bin' >/dev/null; then
            warn "No early microcode found. This can be normal on virtual or unsupported CPUs."
        fi
    fi
    if [[ $fallback == yes ]]; then
        render_entry fallback | cmp - "$loader/entries/arch-fallback.conf"
        target lsinitcpio -l /boot/initramfs-linux-fallback.img >/dev/null
    fi
}

# A package can be installed even if its keyring hook failed. As in pacman-key,
# a revocation in either keyring takes precedence over any trust declaration.
keyring_files_match() {
    awk -F: '
        FILENAME==ARGV[1] {
            if ($1=="pub") {primary=1; disabled=($12~/D/)}
            if ($1=="fpr" && primary) {key[toupper($10)]=disabled; primary=0}
            next
        }
        $1 !~ /^[[:xdigit:]]+$/ {next}
        {id=toupper($1)}
        FILENAME==ARGV[2] {trust[id]=$2; next}
        FILENAME==ARGV[3] {revoked[id]=1; next}
        !(id in revoked) {
            if (!(id in key) || key[id] || trust[id]!=$2) bad=1
            required[FILENAME]++
        }
        END {
            for (id in revoked) if (id in key && !key[id]) bad=1
            exit (bad || !required[ARGV[4]] || !required[ARGV[5]])
        }
    ' "$@"
}

keyrings_ready() {
    local keydir=/mnt/usr/share/pacman/keyrings repo
    # pacman-key uses a shared, root-owned public keyring instead of a private GNUPGHOME.
    local -a gpg=(gpg --homedir /etc/pacman.d/gnupg --no-permission-warning --batch)
    target "${gpg[@]}" --with-colons --with-fingerprint --list-keys > "$work/public" || return 1
    target "${gpg[@]}" --export-ownertrust > "$work/ownertrust" || return 1
    for repo in archlinux archlinuxcn; do
        if [[ -f $keydir/$repo-revoked ]]; then cat "$keydir/$repo-revoked" || return 1; fi
    done > "$work/revoked"
    keyring_files_match "$work/public" "$work/ownertrust" "$work/revoked" \
        "$keydir/archlinux-trusted" "$keydir/archlinuxcn-trusted"
}

verify_keyrings() {
    local dir=/mnt/etc/pacman.d/gnupg
    [[ -d $dir && ! -L $dir && $(stat -c %u:%a "$dir") == 0:7[0145][0145] ]] ||
        die "Unexpected pacman keyring ownership or permissions."
    if ! keyrings_ready; then
        warn "Reconciling trust and revocations from both signed keyrings."
        target pacman-key --populate archlinux archlinuxcn
        keyrings_ready || die "Keyring verification failed. Check pacman-key and /var/log/pacman.log."
    fi
}

verify_ssh() {
    local effective
    # sshd -T may preserve directive capitalization, depending on the release.
    effective=$(target sshd -T -C user=root,host=localhost,addr=127.0.0.1) || die "Cannot read root SSH policy."
    grep -Fixq 'PermitRootLogin no' <<< "$effective" || die "Root SSH login not disabled."
    effective=$(target sshd -T -C "user=$account,host=localhost,addr=127.0.0.1") || die "Cannot read user SSH policy."
    grep -Fixq 'PasswordAuthentication yes' <<< "$effective" || die "SSH password login not enabled."
}

verify_system() {
    local service user repos profile=/mnt/etc/NetworkManager/system-connections/arch-install.nmconnection
    target pacman -Q "${packages[@]}" archlinuxcn-keyring >/dev/null
    verify_keyrings
    cmp "$work/mirrorlist" /mnt/etc/pacman.d/mirrorlist
    repos=$(target pacman-conf --repo-list)
    grep -Fxq archlinuxcn <<< "$repos" || die "Missing archlinuxcn repository."
    if grep -Fxq multilib <<< "$repos"; then
        [[ $multilib == yes ]] || die "Unexpected multilib repository."
    else
        [[ $multilib == no ]] || die "Missing multilib repository."
    fi
    [[ $(readlink /mnt/etc/localtime) == "/usr/share/zoneinfo/$zone" && $(cat /mnt/etc/hostname) == "$host" ]] ||
        die "Unexpected time zone or hostname."
    render_timesyncd | cmp - "/mnt/etc/$ntp_config" || die "Unexpected NTP configuration."
    target locale -a | grep -ixE 'en_US[.]utf-?8' >/dev/null || die "Missing en_US.UTF-8."
    grep -Fxq 'LANG=en_US.UTF-8' /mnt/etc/locale.conf || die "Unexpected system locale."
    target test -x /usr/bin/nu
    target getent passwd "$account" | grep -F ":/home/$account:/usr/bin/nu" >/dev/null
    target id -nG "$account" | grep -w wheel >/dev/null
    target runuser -u "$account" -- /usr/bin/nu -c 'version | ignore'
    for user in root "$account"; do
        target passwd -S "$user" | awk '$2=="P" {ok=1} END {exit !ok}' || die "Password not set for $user."
    done
    if [[ $ssh == yes ]]; then verify_ssh; fi
    if [[ $network != dhcp ]]; then
        [[ $(stat -c %a:%u "$profile") == 600:0 ]] || die "Insecure network profile permissions."
        target nmcli --offline connection modify connection.autoconnect yes < "$profile" >/dev/null
    fi
    for service in "${services[@]}"; do
        target systemctl is-enabled --quiet "$service" || die "$service is not enabled."
    done
}

summary() {
    printf '\nHost: %s | User: %s | Time zone: %s | Locale: en_US.UTF-8\n' "$host" "$account" "$zone"
    printf 'NTP server: %s\n' "$ntp_server"
    printf 'GPT: EFI 1 GiB | swap %s GiB | rest Btrfs (zstd:3)\n' "$swap"
    printf 'systemd-boot fallback=%s | SSH=%s | mirror=%s | multilib=%s\n' "$fallback" "$ssh" "$mirror" "$multilib"
    printf 'Community repository: [archlinuxcn] %s\n' "$cn_server"
    case $network in
        dhcp) echo "Network: automatic wired DHCP" ;;
        static) echo "Network: Ethernet $mac | $address | Gateway $gateway | DNS $dns" ;;
        wifi) echo "Network: WPA2 Personal, SSID $ssid" ;;
    esac
    if [[ $mode == plan ]]; then return; fi
    if [[ $mode == check ]]; then
        printf 'Check only: %s (no disk writes)' "$disk"
    else
        printf 'Target: ERASE ALL OF %s' "$disk"
    fi
    printf ' | Planned root: about %s GiB\n' "$((bytes / gib - swap - 1))"
    lsblk -o NAME,SIZE,MODEL,SERIAL,TYPE,FSTYPE,UUID,MOUNTPOINTS "$disk"
    if (( bytes < (swap + 34) * gib )); then warn "Less than 32 GiB for root."; fi
    if (( swap < 4 )); then warn "Less than 4 GiB of swap."; fi
    printf 'Package data: about %s MiB. ' "$(((download_bytes + 1048575) / 1048576))"
    if [[ $staged == yes ]]; then
        echo "Packages will be downloaded and checked in RAM before erasing the disk."
    else
        echo "Limited RAM. Packages will download to the target AFTER formatting."
    fi
    echo "Boot: install systemd-boot and request a UEFI boot entry."
    echo "Packages: ${packages[*]} archlinuxcn-keyring"
    echo "Enable: ${services[*]}"
}

review() {
    local action
    while :; do
        read -r -p 'Continue to passwords, edit settings, change disk or quit? [c/e/d/Q]: ' action ||
            die "Input closed."
        case $action in
            c|C) return ;;
            e|E) edit=all; return ;;
            d|D) edit=disk; return ;;
            ''|q|Q) echo "Cancelled."; exit 0 ;;
        esac
    done
}

ask_reboot() {
    local reply
    while :; do
        printf 'Reboot now? [y/N]: '
        IFS= read -r reply || return 0
        case $reply in
            y|Y|yes|YES) systemctl reboot; return ;;
            ''|n|N|no|NO) echo "Staying in the live environment."; return ;;
            *) echo "Enter y or n." ;;
        esac
    done
}

install_all() {
    step '1/8 Creating GPT, formatting partitions and mounting filesystems'
    writing=1
    prepare_disk
    step '2/8 Installing Arch Linux and initializing repositories'
    install_base
    step '3/8 Configuring locale, time, accounts and Nushell'
    configure_system
    step '4/8 Configuring networking and services'
    configure_network
    step '5/8 Installing and registering systemd-boot'
    setup_boot
    step '6/8 Verifying filesystems and swap'
    verify_mounts
    step '7/8 Verifying packages, accounts, SSH and enabled services'
    verify_system
    step '8/8 Verifying kernel, initramfs and EFI boot files'
    verify_boot
    install -m 0600 "$work/stages.log" /mnt/root/arch-install.log
}

# Screen-only modes do not enter the installation path.
main() {
    local edit=all identity current reply
    mode=install
    disk=
    if (($#)); then
        case $1 in
            --self-test) [[ $# == 1 ]] || die "Unexpected argument."; self_test; return ;;
            --plan|--check|--install) mode=${1#--} ;;
            -h|--help) echo "bash install.sh [--plan | --check [--disk /dev/DEVICE] | --install | --self-test]"; return ;;
            *) die "Unknown option: $1" ;;
        esac
        shift
    fi
    if (($#)); then
        [[ $mode == check && $# == 2 && $1 == --disk && $2 == /dev/* ]] || die "Only --check accepts --disk /dev/DEVICE."
        disk=$2
    fi
    if [[ $mode == plan ]]; then ask_settings; ask_network; summary; return; fi

    unset root_hash account_hash first second digest wifi_psk
    check_environment
    check_clock
    while :; do
        if [[ $edit == all ]]; then ask_settings; ask_network; fi
        if [[ $mode != check || -z $disk ]]; then choose_disk; fi
        disk=$(realpath -e "$disk")
        check_disk
        identity=$(fingerprint)
        preflight
        check_mountpoint
        summary
        if [[ $mode == check ]]; then echo "Preflight passed. No partitions changed."; return; fi
        edit=no
        review
        [[ $edit == no ]] && break
    done
    passwords
    printf 'Target: %s | Host: %s | User: %s\n' "$disk" "$host" "$account"
    IFS= read -r -p "ALL DATA including EFI will be lost. Type ERASE $disk to confirm: " reply || die "Input closed."
    [[ $reply == "ERASE $disk" ]] || die "Cancelled."
    if [[ $staged == yes ]]; then
        step 'Downloading and verifying packages before erasing the disk'
        download_packages || die "Package download or verification failed. Disk unchanged."
    fi
    udevadm settle --timeout=30
    check_disk
    check_mountpoint
    current=$(fingerprint)
    [[ $current == "$identity" && -n $identity ]] || die "Disk identity changed. Installation cancelled."

    # No interaction after destructive confirmation until successful cleanup.
    install_all </dev/null
    step 'Unmounting the installed system'
    cleanup
    echo "Installation verified. Filesystems unmounted. Remove the ISO before booting from $disk."
    if [[ $manual_boot == yes ]]; then
        warn 'UEFI entry not confirmed. Select the disk or EFI/BOOT/BOOTX64.EFI in the firmware menu.'
    fi
    ask_reboot
}

# Tests are isolated from the install path. They never open a real block device.
self_test() (
    reject() {
        if ("$@") >/dev/null 2>&1; then echo "Unexpected success: $1" >&2; exit 1; fi
    }
    getent() { [[ $2 == taken ]]; }
    reject valid_setting account root
    reject valid_setting zone ../UTC
    reject valid_setting swap 0
    reject valid_setting ssh maybe
    reject valid_setting host 'bad host'
    reject valid_setting mirror http
    ask mirror Mirror <<< ''
    [[ $mirror == cernet ]]
    render_mirrors | grep -Fx "Server = $cernet_server" >/dev/null
    render_cn | grep -Fx "Server = $cn_server" >/dev/null
    [[ $(render_timesyncd) == $'[Time]\nNTP=\nNTP=cn.pool.ntp.org' ]]
    (
        sync_attempts=0
        write_timesyncd() { [[ $1 == /run ]]; }
        systemctl() {
            [[ $* == 'restart systemd-timesyncd.service' ]] || exit 1
            sync_attempts=$((sync_attempts + 1))
        }
        timedatectl() { if (( sync_attempts == 2 )); then echo yes; else echo no; fi; }
        sleep() { SECONDS=$((SECONDS + 46)); }
        check_clock <<< r >/dev/null 2>&1
        [[ $sync_attempts == 2 ]]
    )
    for field in host account zone swap ssh fallback multilib network; do
        reject ask "$field" "$field" <<< ''
    done
    ask_settings <<'INPUT'
bad name
node-1
root
taken
archdemo
../UTC
UTC
0
8
tuna
n
Y
y
INPUT
    [[ $host == node-1 && $account == archdemo && $zone == UTC && $swap == 8 ]]
    [[ $mirror == tuna && $ssh == no && $fallback == yes && $multilib == yes ]]
    valid_ipv4 192.0.2.8/24 192.0.2.1 192.0.2.53
    reject valid_ipv4 192.0.2.1/24 192.0.2.1 192.0.2.53
    reject valid_ipv4 192.0.2.8/24 192.0.3.1 192.0.2.53
    disk=/dev/nvme0n1
    partition_paths
    [[ $esp == /dev/nvme0n1p1 && $root == /dev/nvme0n1p3 ]]
    disk=/dev/vda
    partition_paths
    [[ $paging == /dev/vda2 ]]
    partition_table | grep -F 'size=8GiB' >/dev/null
    uuid=abc-123 esp_uuid=abcd swap_uuid=swap-test esp_partuuid=1234
    render_fstab | awk '$2=="/home" && $4=="subvol=/@home,compress=zstd:3"{h++}
        $3=="swap" && $1=="UUID=swap-test"{s++} END {exit !(h==1 && s==1 && NR==7)}'
    render_entry default | grep -F 'root=UUID=abc-123 rw rootflags=subvol=@' >/dev/null
    render_entry fallback | grep -F '/initramfs-linux-fallback.img' >/dev/null
    registered_boot_entry 'boot0001* linux boot manager hd(1,gpt,1234,0x800,0x100000)/file(\efi\systemd\systemd-bootx64.efi)'
    reject registered_boot_entry 'boot0001* linux boot manager hd(1,gpt,5678)/file(\efi\systemd\systemd-bootx64.efi)'
    signature=crypto_LUKS
    wipefs() { echo "$signature"; }
    btrfs() { echo "num_devices 2"; }
    for signature in crypto_LUKS LVM2_member linux_raid_member btrfs iso9660; do
        reject check_signatures /dev/mock
    done
    signature=ext4
    check_signatures /dev/mock
    trust_fixture() {
        keyring_files_match \
            <(printf 'pub:::::::::::sc:\nfpr:::::::::AA:\npub:::::::::::sc:\nfpr:::::::::BB:\npub:::::::::::%s:\nfpr:::::::::CC:\n' "$1") \
            <(printf 'AA:4:\nBB:%s:\nCC:4:\n' "$2") <(printf 'CC\nDD\n') \
            <(printf 'AA:4:\n') <(printf 'bb:4:\nCC:4:\n')
    }
    trust_fixture scD 4
    reject trust_fixture sc 4
    reject trust_fixture scD 2
    (
        target() { printf '%s\n' "$policy"; }
        policy=$'permitrootlogin no\npasswordauthentication yes'
        verify_ssh
        policy=$'PermitRootLogin no\nPasswordAuthentication yes'
        verify_ssh
        policy=$'PermitRootLogin yes\nPasswordAuthentication yes'
        reject verify_ssh
        policy=$'PermitRootLogin no\nPasswordAuthentication no'
        reject verify_ssh
    )
    (
        disk=/dev/vdtest script_path=/mock/install.sh
        mock_tree="$disk disk 8:0"
        lsblk() {
            case $2 in
                TYPE,RO,RM) echo "${mock_flags:-disk 0 0}" ;;
                TRAN) echo "${mock_bus:-virtio}" ;;
                SIZE) echo "${mock_size:-50000000000}" ;;
                NAME,TYPE,MAJ:MIN,MOUNTPOINTS) echo "$mock_tree" ;;
                *) return 1 ;;
            esac
        }
        findmnt() { echo "${mock_mount:-0:1}"; }
        swapon() { echo "${mock_swap:-}"; }
        losetup() { echo "${mock_loop:-}"; }
        inspect_disk
        mock_flags='disk 1 0' reject inspect_disk
        mock_flags='disk 0 1' reject inspect_disk
        mock_bus=usb reject inspect_disk
        mock_size=100 reject inspect_disk
        mock_mount=/mnt reject check_mountpoint
        mock_mount=/mnt/boot reject check_mountpoint
        mock_tree+=$'\n/dev/vdtest1 part 8:1'
        inspect_disk
        mock_swap=/dev/vdtest1 reject inspect_disk
        mock_loop=8:1 reject inspect_disk
        mock_mount=8:1 reject inspect_disk
        mock_tree+=" /boot"
        reject inspect_disk
        mock_tree=$'/dev/vdtest disk 8:0\n/dev/dm-0 crypt 253:0'
        reject inspect_disk
    )
    (
        download_bytes=$gib
        cache_fits "$((2*gib))" "$((3*gib))"
        reject cache_fits "$gib" "$((3*gib))"
        reject cache_fits "$((3*gib))" "$gib"
        sleep() { :; }
        timeout() { attempts=$((attempts + 1)); return 1; }
        attempts=0 cache=/mock
        if download -Sw 2>/dev/null; then exit 1; fi
        [[ $attempts == 3 ]]
    )
    (
        swap_active=1 paging=/dev/mock2 mounted=(/mnt /mnt/home /mnt/boot)
        swapoff() { echo "$1"; }
        umount() { echo "$1"; }
        [[ $(cleanup) == $'/dev/mock2\n/mnt/boot\n/mnt/home\n/mnt' ]]
    )
    edit=no
    review <<< e
    [[ $edit == all ]]
    review <<< d
    [[ $edit == disk ]]
    edit=no
    review <<< c
    [[ $edit == no ]]
    ( review <<< ''; exit 1 )
    (
        hash_password() {
            local value
            value=$(cat)
            [[ $value != unhashable ]] || return 1
            printf '%s' "\$y\$test-${#value}"
        }
        network=dhcp
        passwords <<< $'typo\nx\nx\nx\nx\nx'
        [[ $root_hash == "\$y\$test-1" && $account_hash == "$root_hash" ]]
        passwords <<< $'\n\n   \n   '
        [[ $root_hash == "\$y\$test-0" && $account_hash == "\$y\$test-3" ]]
        printf -v long_password '%0300d' 1
        passwords < <(printf '%s\n' unhashable unhashable "$long_password" "$long_password" a a)
        [[ $root_hash == "\$y\$test-300" && $account_hash == "\$y\$test-1" ]]
        network=wifi
        printf -v key '%064d' 1
        passwords < <(printf '%s\n' "$key" "$key" a a b b)
        [[ $wifi_psk == "$key" && $account_hash == "\$y\$test-1" ]]
    ) >/dev/null
    rebooted=no
    systemctl() { [[ $* == reboot ]] && rebooted=yes; }
    ask_reboot <<< ''
    ask_reboot </dev/null
    ask_reboot <<< n
    [[ $rebooted == no ]]
    ask_reboot <<< y
    [[ $rebooted == yes ]]
    echo 'PASS'
)

# Empty state, populated by the wizard and device inspection.
host='' account='' zone='' swap='' mirror='' ssh='' fallback='' multilib='' network='' ssid=''
work='' stage=preflight writing=0 swap_active=0 manual_boot=no
mounted=()
main "$@"
