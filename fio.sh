#!/bin/bash

# FIO磁盘性能测试脚本
# 模拟yabs开源项目的测试输出格式

# 检查fio是否安装，如果没有则自动安装
if ! command -v fio &> /dev/null; then
    echo "检测到fio未安装，正在自动安装..."
    
    # 检测系统类型并安装
    if command -v yum &> /dev/null; then
        echo "检测到CentOS/RHEL系统，使用yum安装..."
        yum install -y fio
    elif command -v apt-get &> /dev/null; then
        echo "检测到Ubuntu/Debian系统，使用apt-get安装..."
        apt-get update && apt-get install -y fio
    elif command -v dnf &> /dev/null; then
        echo "检测到Fedora系统，使用dnf安装..."
        dnf install -y fio
    elif command -v zypper &> /dev/null; then
        echo "检测到openSUSE系统，使用zypper安装..."
        zypper install -y fio
    elif command -v pacman &> /dev/null; then
        echo "检测到Arch Linux系统，使用pacman安装..."
        pacman -S --noconfirm fio
    elif command -v brew &> /dev/null; then
        echo "检测到macOS系统，使用brew安装..."
        brew install fio
    else
        echo "错误: 无法识别系统类型，请手动安装fio"
        echo "CentOS/RHEL: yum install fio"
        echo "Ubuntu/Debian: apt-get install fio"
        echo "Fedora: dnf install fio"
        echo "macOS: brew install fio"
        exit 1
    fi
    
    # 再次检查是否安装成功
    if ! command -v fio &> /dev/null; then
        echo "错误: fio安装失败，请检查网络连接或手动安装"
        exit 1
    else
        echo "fio安装成功！"
        echo
    fi
fi

# 在文件系统内创建临时文件。空白盘只有在确认后才会分区并格式化为 ext4。
TEST_SIZE="200M"
RUNTIME="10"
TEST_DIR=""
TEST_FILE=""
auto_mount_points=()
cleanup() {
    if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
        rm -rf -- "$TEST_DIR"
        TEST_DIR=""
    fi
}
finish_test() {
    cleanup
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! command -v bc &> /dev/null; then
    echo "错误: 需要 bc 才能计算测试结果，请先安装 bc。" >&2
    exit 1
fi
if ! command -v lsblk &> /dev/null; then
    echo "错误: 需要 lsblk 才能识别硬盘。" >&2
    exit 1
fi

declare -A dev_type=() dev_size=() dev_model=() dev_fstype=() dev_mount=() dev_parent=() dev_parttype=()
declare -A disk_mount=() disk_free=() disk_issue=() disk_fs_notes=() disk_mount_list=()
declare -A disk_mount_source=() disk_mount_fstype=() disk_mount_bytes=() disk_mounted_by_us=() dev_bytes=()
declare -A disk_blank_part=() disk_blank_bytes=() disk_kind_cache=()
disk_names=()
requested=()
selected_devices=()

while (( $# )); do
    case "$1" in
        --help|-h)
            echo "用法: $0 [/dev/vda ...|all]"
            echo "自动识别整块硬盘。已有文件系统可挂载后测试；空白盘可在确认后分区、格式化并挂载。测试后默认保持挂载。"
            exit 0
            ;;
        all) requested+=(all) ;;
        /*) requested+=("$1") ;;
        *)
            echo "错误: 参数必须是整块硬盘路径，例如 /dev/vdb: $1" >&2
            exit 1
            ;;
    esac
    shift
done

while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    name="" type="" size="" fstype="" mount="" pkname="" model="" parttype=""
    while [[ "$line" == *=* ]]; do
        key=${line%%=*}
        line=${line#*=}
        [[ ${line:0:1} == '"' ]] || break
        line=${line:1}
        value=${line%%'"'*}
        line=${line#*'"'}
        line=${line#"${line%%[![:space:]]*}"}
        case "$key" in
            NAME) name=$value ;;
            TYPE) type=$value ;;
            SIZE) size=$value ;;
            FSTYPE) fstype=$value ;;
            MOUNTPOINT) mount=$value ;;
            PKNAME) pkname=$value ;;
            MODEL) model=$value ;;
            PARTTYPE) parttype=$value ;;
        esac
    done
    [[ -z "$name" || -z "$type" ]] && continue
    dev_type["$name"]=$type
    dev_size["$name"]=$size
    dev_model["$name"]=$model
    dev_fstype["$name"]=$fstype
    dev_mount["$name"]=$mount
    dev_parttype["$name"]=$parttype
    if [[ -n "$pkname" ]]; then
        [[ "$pkname" != /* ]] && pkname="/dev/$pkname"
        dev_parent["$name"]=$pkname
    fi
    if [[ "$type" == disk ]]; then
        case "$name" in
            /dev/loop*|/dev/zram*|/dev/ram*|/dev/fd*|/dev/sr*) ;;
            *) disk_names+=("$name") ;;
        esac
    fi
done < <(lsblk -Ppo NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT,PKNAME,MODEL,PARTTYPE 2>/dev/null)
while read -r name bytes; do
    [[ "$bytes" =~ ^[0-9]+$ ]] && dev_bytes["$name"]=$bytes
done < <(lsblk -bnpo NAME,SIZE 2>/dev/null)

is_mountable_fs() {
    case "$1" in
        ""|swap|LVM2_member|linux_raid_member|crypto_LUKS|iso9660|squashfs|zfs_member) return 1 ;;
        *) return 0 ;;
    esac
}

probe_kind() {
    local disk=$1 bytes out iops bw lat
    bytes=$(blockdev --getsize64 "$disk" 2>/dev/null || echo 0)
    [[ "$bytes" =~ ^[0-9]+$ && bytes -ge $((256 * 1024 * 1024)) ]] || return 1
    out=$(fio --name=kind --filename="$disk" --rw=randread --bs=4k --direct=1 --ioengine=libaio \
        --iodepth=32 --numjobs=1 --runtime=2 --time_based --size=100% --norandommap --randrepeat=0 \
        --random_generator=tausworthe64 --group_reporting --readonly 2>/dev/null) || return 1
    iops=$(printf '%s\n' "$out" | awk '/^ *read:/ { if (match($0, /IOPS=[0-9.]+k?/)) { print substr($0, RSTART + 5, RLENGTH - 5); exit } }')
    bw=$(printf '%s\n' "$out" | awk '/^ *read:/ { if (match($0, /BW=[0-9.]+[KMGT]?iB\/s/)) { value = substr($0, RSTART + 3, RLENGTH - 3); sub(/iB\/s/, "", value); print value; exit } }')
    lat=$(printf '%s\n' "$out" | awk '/clat percentiles \(usec\)/ { unit="us"; next } /clat percentiles \(nsec\)/ { unit="ns"; next } /clat percentiles \(msec\)/ { unit="ms"; next } unit && index($0, "50.00th=") { line=$0; sub(/.*50\.00th=\[ */, "", line); sub(/\].*/, "", line); gsub(/ /, "", line); print line, unit; exit }')
    [[ "$iops" =~ ^[0-9]+([.][0-9]+)?k?$ && "$lat" =~ ^[0-9]+([.][0-9]+)?[[:space:]]+(us|ns|ms)$ ]] || return 1
    iops=$(awk -v v="${iops%k}" -v k="${iops##*[0-9.]}" 'BEGIN { if (k == "k") v *= 1000; printf "%d", v + 0.5 }')
    lat=$(awk -v raw="$lat" 'BEGIN { split(raw, a, /[[:space:]]+/); v=a[1] + 0; if (a[2] == "ns") v /= 1000; else if (a[2] == "ms") v *= 1000; printf "%d", v + 0.5 }')
    printf '%s %s %s\n' "$iops" "$lat" "$bw"
}

disk_kind() {
    local disk=$1 base rota model udev_rate probe iops lat bw kind
    [[ -n ${disk_kind_cache[$disk]-} ]] && { printf '%s\n' "${disk_kind_cache[$disk]}"; return 0; }
    base=${disk##*/}
    rota=$(cat "/sys/block/$base/queue/rotational" 2>/dev/null || lsblk -dnro ROTA -- "$disk" 2>/dev/null || true)
    model=$(lsblk -dnro MODEL -- "$disk" 2>/dev/null | tr '[:lower:]' '[:upper:]')
    udev_rate=""
    if command -v udevadm >/dev/null; then
        udev_rate=$(udevadm info --query=property --name "$disk" 2>/dev/null | awk -F= '$1 == "ID_ATA_ROTATION_RATE_RPM" { print $2; exit }')
    fi
    if [[ "$base" == nvme* || "$base" == mmcblk* || "$base" == pmem* || "$udev_rate" == 0 || "$model" == *SSD* || "$model" == *NVME* || "$model" == *FLASH* ]]; then
        kind=SSD
    elif [[ "$udev_rate" =~ ^[1-9][0-9]*$ || "$model" == *HDD* ]]; then
        kind=HDD
    else
        probe=$(probe_kind "$disk" || true)
        iops=${probe%% *}
        lat=${probe#* }
        lat=${lat%% *}
        bw=${probe##* }
        if [[ "$iops" =~ ^[0-9]+$ && "$lat" =~ ^[0-9]+$ ]]; then
            if (( iops >= 2000 && lat < 1000 )); then
                kind=SSD
            else
                kind=HDD
            fi
        elif [[ "$rota" == 0 ]]; then
            kind=SSD
        elif [[ "$rota" == 1 ]]; then
            kind=HDD
        else
            kind=UNKNOWN
        fi
    fi
    disk_kind_cache["$disk"]=$kind
    printf '%s\n' "$kind"
}

root_disk() {
    local node=$1 hops=0 parent
    while (( hops++ < 20 )); do
        parent=${dev_parent[$node]}
        [[ -z "$parent" ]] && break
        node=$parent
    done
    [[ ${dev_type[$node]} == disk ]] && printf '%s\n' "$node"
}

for node in "${!dev_type[@]}"; do
    root=$(root_disk "$node")
    [[ -z "$root" ]] && continue
    fs=${dev_fstype[$node]}
    if [[ -n "$fs" && "$fs" != swap ]]; then
        disk_fs_notes["$root"]+="${disk_fs_notes[$root]:+, }${node}:${fs}"
    fi
    if [[ -n ${dev_mount[$node]} && ${dev_mount[$node]} != "[SWAP]" && -d ${dev_mount[$node]} ]]; then
        disk_mount_list["$root"]+=$'\n'"${dev_mount[$node]}"
    elif is_mountable_fs "$fs" && [[ -b "$node" ]]; then
        bytes=${dev_bytes[$node]:-0}
        if [[ -z ${disk_mount_source[$root]} || bytes -gt ${disk_mount_bytes[$root]:-0} ]]; then
            disk_mount_source["$root"]=$node
            disk_mount_fstype["$root"]=$fs
            disk_mount_bytes["$root"]=$bytes
        fi
    elif [[ -z "$fs" && ${dev_type[$node]} == part && -b "$node" ]]; then
        case ${dev_parttype[$node]} in
            0x5|0xf|0x85|0x15|0x1f|0x82|0x8e|0xfd|0xef) ;;
            *)
                bytes=${dev_bytes[$node]:-0}
                if [[ -z ${disk_blank_part[$root]} || bytes -gt ${disk_blank_bytes[$root]:-0} ]]; then
                    disk_blank_part["$root"]=$node
                    disk_blank_bytes["$root"]=$bytes
                fi
                ;;
        esac
    fi
done

for disk in "${disk_names[@]}"; do
    best="" best_kb=-1
    IFS=$'\n'
    for mount in ${disk_mount_list[$disk]}; do
        [[ -z "$mount" || ! -d "$mount" || ! -w "$mount" ]] && continue
        free_kb=$(df -Pk -- "$mount" 2>/dev/null | awk 'NR==2 { print $4 }')
        [[ "$free_kb" =~ ^[0-9]+$ ]] || continue
        if (( free_kb > best_kb )); then
            best=$mount
            best_kb=$free_kb
        fi
    done
    unset IFS
    if [[ -n "$best" && "$best_kb" -ge 204800 ]]; then
        disk_mount["$disk"]=$best
        disk_free["$disk"]=$best_kb
    elif [[ -n "$best" ]]; then
        disk_issue["$disk"]="挂载点 ${best} 可用空间不足 200MB"
    elif [[ -n ${disk_fs_notes[$disk]} ]]; then
        disk_issue["$disk"]="未正确挂载（文件系统: ${disk_fs_notes[$disk]}）"
    else
        disk_issue["$disk"]="未正确挂载（没有可用文件系统挂载点）"
    fi
done

if (( ${#disk_names[@]} == 0 )); then
    echo "错误: 未识别到硬盘。" >&2
    exit 1
fi
mount_disk() {
    local disk=$1 source mp free_kb
    source=${disk_mount_source[$disk]}
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        echo "错误: 自动挂载需要 root 权限，跳过 $disk" >&2
        return 1
    fi
    if [[ ! -b "$source" ]]; then
        echo "错误: 找不到可挂载的文件系统设备，跳过 $disk" >&2
        return 1
    fi
    mp="/mnt/${disk##*/}"
    existing=$(awk -v s="$source" '$1 == s { print $2; exit }' /proc/mounts)
    if [[ -n "$existing" && "$existing" != "$mp" ]]; then
        echo "检测到 $source 已挂在 $existing，改挂到 $mp"
        if umount -- "$existing"; then
            existing=""
        else
            echo "无法改挂，本次直接使用 $existing"
            mp="$existing"
        fi
    fi
    if [[ -z "$existing" ]]; then
        mkdir -p -- "$mp" || return 1
        if awk -v p="$mp" '$2 == p { found = 1 } END { exit found ? 0 : 1 }' /proc/mounts; then
            echo "错误: 挂载点 $mp 已被其他设备占用，跳过 $disk" >&2
            return 1
        fi
        if [[ -n $(ls -A -- "$mp" 2>/dev/null) ]]; then
            echo "错误: 挂载点 $mp 非空，跳过 $disk" >&2
            return 1
        fi
        echo "正在挂载 $source（${disk_mount_fstype[$disk]}）到 $mp"
        if ! mount -- "$source" "$mp"; then
            rmdir -- "$mp" 2>/dev/null || true
            echo "错误: 挂载失败，跳过 $disk" >&2
            return 1
        fi
    else
        echo "已识别 $source 的挂载点 $mp"
    fi
    auto_mount_points+=("$mp")
    disk_mounted_by_us["$disk"]=1
    disk_mount["$disk"]=$mp
    free_kb=""
    for _ in 1 2 3 4 5; do
        free_kb=$(df -Pk -- "$mp" 2>/dev/null | awk 'NR==2 { print $4 }')
        [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 204800 ]] && break
        sleep 1
    done
    if [[ ! "$free_kb" =~ ^[0-9]+$ || free_kb -lt 204800 ]]; then
        echo "错误: $disk 挂载后可用空间不足 200MB，跳过测试。" >&2
        finish_test "$disk"
        return 1
    fi
    disk_free["$disk"]=$free_kb
    unset 'disk_issue[$disk]'
    echo "已识别 $disk：${disk_mount_fstype[$disk]} 挂载在 $mp，加入本次测试"
    return 0
}

can_auto_mount() {
    [[ -z ${disk_mount_list[$1]} && -n ${disk_mount_source[$1]} ]]
}

is_system_disk() {
    local disk=$1 node
    for node in "${!dev_mount[@]}"; do
        [[ ${dev_mount[$node]} == / ]] || continue
        [[ $(root_disk "$node") == "$disk" ]] && return 0
    done
    return 1
}

can_format() {
    local disk=$1
    [[ -b "$disk" ]] || return 1
    [[ -z ${disk_mount_list[$disk]} && -z ${disk_mount_source[$disk]} && -z ${disk_fs_notes[$disk]} ]] || return 1
    is_system_disk "$disk" && return 1
    if disk_has_partition "$disk" && [[ -z ${disk_blank_part[$disk]-} ]]; then
        return 1
    fi
    return 0
}

disk_has_partition() {
    local disk=$1 node
    for node in "${!dev_parent[@]}"; do
        [[ ${dev_parent[$node]} == "$disk" && ${dev_type[$node]} == part ]] && return 0
    done
    return 1
}

format_disk() {
    local disk=$1 part signature label
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        echo "错误: 分区和格式化需要 root 权限，跳过 $disk" >&2
        return 1
    fi
    if ! can_format "$disk"; then
        echo "错误: $disk 不是可安全格式化的空白盘，已跳过。" >&2
        return 1
    fi
    if ! command -v mkfs.ext4 >/dev/null || ! command -v blkid >/dev/null; then
        echo "错误: 需要 mkfs.ext4 和 blkid，跳过 $disk" >&2
        return 1
    fi
    part=${disk_blank_part[$disk]-}
    if [[ -n "$part" ]]; then
        signature=$(blkid -s TYPE -o value "$part" 2>/dev/null || true)
        if [[ -n "$signature" ]]; then
            echo "错误: $part 已有文件系统 $signature，取消格式化。" >&2
            return 1
        fi
        echo "正在把空白分区 $part 格式化为 ext4..."
    else
        if disk_has_partition "$disk"; then
            echo "错误: $disk 含有不能自动处理的分区，已跳过。" >&2
            return 1
        fi
        signature=$(blkid -s TYPE -o value "$disk" 2>/dev/null || true)
        if [[ -n "$signature" ]]; then
            echo "错误: $disk 已有文件系统 $signature，取消分区。" >&2
            return 1
        fi
        if ! command -v sfdisk >/dev/null; then
            echo "错误: 需要 sfdisk 来创建分区，跳过 $disk" >&2
            return 1
        fi
        echo "正在为 $disk 创建 GPT 分区..."
        if ! printf 'label: gpt\nstart=1MiB, type=linux\n' | sfdisk --wipe always --wipe-partitions always "$disk"; then
            echo "错误: 分区失败，跳过 $disk" >&2
            return 1
        fi
        part=""
        for _ in 1 2 3 4 5 6 7 8; do
            command -v blockdev >/dev/null && blockdev --rereadpt "$disk" 2>/dev/null || true
            command -v partprobe >/dev/null && partprobe "$disk" 2>/dev/null || true
            command -v udevadm >/dev/null && udevadm settle || sleep 1
            part=$(lsblk -lnpo NAME,TYPE "$disk" | awk '$2 == "part" { print $1; exit }')
            [[ -n "$part" && -b "$part" ]] && break
            part=""
            sleep 1
        done
        if [[ -z "$part" ]]; then
            echo "错误: 未找到新建分区，跳过 $disk" >&2
            return 1
        fi
        echo "正在把 $part 格式化为 ext4..."
    fi
    label=${disk##*/}
    label=${label:0:16}
    if ! mkfs.ext4 -F -L "$label" "$part"; then
        echo "错误: 格式化失败，跳过 $disk" >&2
        return 1
    fi
    for _ in 1 2 3 4 5 6 7 8; do
        command -v udevadm >/dev/null && udevadm settle || true
        [[ $(blkid -s TYPE -o value "$part" 2>/dev/null || true) == ext4 ]] && break
        sleep 1
    done
    disk_mount_source["$disk"]=$part
    disk_mount_fstype["$disk"]=ext4
    mount_disk "$disk"
}

write_fstab() {
    local disk=$1 source mp uuid fstype marker
    source=${disk_mount_source[$disk]}
    mp=${disk_mount[$disk]}
    fstype=${disk_mount_fstype[$disk]:-ext4}
    uuid=$(blkid -s UUID -o value "$source" 2>/dev/null || true)
    if [[ ! "$uuid" =~ ^[0-9a-fA-F-]+$ || -z "$mp" ]]; then
        echo "错误: 无法读取 $source 的 UUID，未写入开机自动挂载。" >&2
        return 1
    fi
    marker="# fio.sh:${disk}"
    if [[ -f /etc/fstab ]] && grep -qF "$marker" /etc/fstab; then
        return 0
    fi
    if [[ -f /etc/fstab ]] && grep -qF " $mp " /etc/fstab; then
        echo "警告: /etc/fstab 已有 $mp，不重复写入。"
        return 0
    fi
    printf '%s\nUUID=%s %s %s defaults,nofail 0 2\n' "$marker" "$uuid" "$mp" "$fstype" >> /etc/fstab
}

remove_fstab() {
    local disk=$1 tmp
    [[ -f /etc/fstab ]] || return 0
    tmp=$(mktemp) || return 1
    if awk -v mark="# fio.sh:${disk}" '$0 == mark { skip = 1; next } skip { skip = 0; next } { print }' /etc/fstab > "$tmp"; then
        cat "$tmp" > /etc/fstab
    fi
    rm -f -- "$tmp"
}

unmount_one() {
    local disk=$1 mp
    mp=${disk_mount[$disk]-}
    [[ -n "$mp" ]] || return 0
    remove_fstab "$disk"
    if awk -v p="$mp" '$2 == p { found = 1 } END { exit found ? 0 : 1 }' /proc/mounts; then
        if ! umount -- "$mp"; then
            echo "警告: 卸载失败 $mp，仍保持挂载。" >&2
            write_fstab "$disk" || true
            return 1
        fi
    fi
    rmdir -- "$mp" 2>/dev/null || true
    disk_mounted_by_us["$disk"]=0
}

prompt_keep_mounts() {
    local -a kept=()
    local disk answer
    [[ ${MOUNT_PROMPT_DONE:-0} == 1 ]] && return 0
    MOUNT_PROMPT_DONE=1
    for disk in "${disk_names[@]}"; do
        [[ ${disk_mounted_by_us[$disk]-} == 1 ]] && kept+=("$disk")
    done
    (( ${#kept[@]} )) || return 0
    echo
    echo "本次自动挂载："
    for disk in "${kept[@]}"; do
        printf '  %s -> %s（%s）\n' "$disk" "${disk_mount[$disk]}" "${disk_mount_source[$disk]}"
    done
    answer=""
    if [[ -t 0 ]]; then
        echo "是否卸载？直接回车保持挂载，重启后仍然挂载；输入 y 卸载："
        read -r answer || answer=""
    else
        echo "非交互模式默认保持挂载。"
    fi
    case "$answer" in
        y|Y|yes|YES)
            for disk in "${kept[@]}"; do
                unmount_one "$disk"
            done
            echo "已按选择卸载。"
            ;;
        *)
            for disk in "${kept[@]}"; do
                write_fstab "$disk" || true
            done
            echo "保持挂载，并已写入 /etc/fstab。重启后这些硬盘仍会挂载。"
            ;;
    esac
}

echo "已识别 ${#disk_names[@]} 块硬盘。"
blocked=0
mountable=()
formattable=()
for disk in "${disk_names[@]}"; do
    [[ -z ${disk_issue[$disk]} ]] && continue
    if can_auto_mount "$disk"; then
        mountable+=("$disk")
        continue
    fi
    if can_format "$disk"; then
        formattable+=("$disk")
        continue
    fi
    if (( blocked == 0 )); then
        echo "以下硬盘不能测试："
        blocked=1
    fi
    printf '  %s  %s  %s\n' "$disk" "${dev_size[$disk]}" "${disk_issue[$disk]}"
done
if (( blocked )); then
    echo "这些硬盘已有不能自动处理的数据或空间不足，脚本不会改动它们。"
    echo
fi

confirm_mounts() {
    local -a pool=("$@") answers=() picked=() choice disk
    local index
    (( ${#pool[@]} )) || return 0
    echo "以下硬盘未挂载，可自动挂载已有文件系统后测试："
    for index in "${!pool[@]}"; do
        disk=${pool[$index]}
        disk_kind=$(disk_kind "$disk")
        printf '  %d) %-12s %-8s %-7s 设备: %s  文件系统: %s\n' \
            "$((index + 1))" "$disk" "${dev_size[$disk]}" "$disk_kind" "${disk_mount_source[$disk]}" "${disk_mount_fstype[$disk]}"
    done
    if [[ ! -t 0 ]]; then
        echo "非交互模式不自动挂载，已跳过以上硬盘。"
        return 0
    fi
    echo "是否自动挂载并测试？输入编号（多个用空格）、all 或 y；n 或回车跳过："
    read -r -a answers || exit 1
    if (( ${#answers[@]} == 0 )); then
        echo "已跳过未挂载硬盘。"
        return 0
    fi
    case "${answers[0]}" in
        n|N|no|NO)
            echo "已跳过未挂载硬盘。"
            return 0
            ;;
        y|Y|yes|YES|all)
            picked=("${pool[@]}")
            ;;
        *)
            for choice in "${answers[@]}"; do
                if [[ "$choice" == all ]]; then
                    picked=("${pool[@]}")
                    break
                elif [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#pool[@]} )); then
                    picked+=("${pool[choice - 1]}")
                else
                    echo "错误: 无效编号 $choice" >&2
                    exit 1
                fi
            done
            ;;
    esac
    for disk in "${picked[@]}"; do
        mount_disk "$disk" && selected_devices+=("$disk")
    done
}

confirm_formats() {
    local -a pool=("$@") answers=() picked=() choice disk
    local index action
    (( ${#pool[@]} )) || return 0
    echo "以下硬盘没有可用文件系统。确认后会分区（如果还没有可用分区）、格式化为 ext4 并挂载，该盘数据会被清除："
    for index in "${!pool[@]}"; do
        disk=${pool[$index]}
        if [[ -n ${disk_blank_part[$disk]-} ]]; then
            action="格式化 ${disk_blank_part[$disk]}"
        else
            action="新建 GPT 分区并格式化"
        fi
        printf '  %d) %-12s %-8s %s\n' "$((index + 1))" "$disk" "${dev_size[$disk]}" "$action"
    done
    if [[ ! -t 0 ]]; then
        echo "非交互模式不分区、不格式化，已跳过以上硬盘。"
        return 0
    fi
    echo "是否继续？输入编号（多个用空格）、all 或 y；n 或回车跳过："
    read -r -a answers || exit 1
    if (( ${#answers[@]} == 0 )); then
        echo "已跳过需要格式化的硬盘。"
        return 0
    fi
    case "${answers[0]}" in
        n|N|no|NO)
            echo "已跳过需要格式化的硬盘。"
            return 0
            ;;
        y|Y|yes|YES|all)
            picked=("${pool[@]}")
            ;;
        *)
            for choice in "${answers[@]}"; do
                if [[ "$choice" == all ]]; then
                    picked=("${pool[@]}")
                    break
                elif [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#pool[@]} )); then
                    picked+=("${pool[choice - 1]}")
                else
                    echo "错误: 无效编号 $choice" >&2
                    exit 1
                fi
            done
            ;;
    esac
    for disk in "${picked[@]}"; do
        format_disk "$disk" && selected_devices+=("$disk")
    done
}

ready=()
for disk in "${disk_names[@]}"; do
    [[ -z ${disk_issue[$disk]} ]] && ready+=("$disk")
done

if (( ${#requested[@]} == 0 )); then
    confirm_formats "${formattable[@]}"
    confirm_mounts "${mountable[@]}"
    if [[ ! -t 0 ]]; then
        echo "错误: 非交互模式请指定已挂载硬盘，例如: $0 /dev/vda" >&2
        exit 1
    fi
    if (( ${#ready[@]} == 0 )); then
        if (( ${#selected_devices[@]} == 0 )); then
            prompt_keep_mounts
            echo "没有可测试的硬盘。"
            exit 0
        fi
    else
    if (( ${#selected_devices[@]} )); then
        echo "刚刚挂载的硬盘已识别，本次会直接测试："
        for disk in "${selected_devices[@]}"; do
            printf '  %s  挂载点: %s\n' "$disk" "${disk_mount[$disk]}"
        done
        echo
    fi
    echo "可测试的硬盘："
    for index in "${!ready[@]}"; do
        disk=${ready[$index]}
        disk_kind=$(disk_kind "$disk")
        printf '  %d) %-12s %-8s %-7s 挂载点: %-12s 可用: %s KB  %s\n' \
            "$((index + 1))" "$disk" "${dev_size[$disk]}" "$disk_kind" "${disk_mount[$disk]}" "${disk_free[$disk]}" "${dev_model[$disk]}"
    done
    echo "输入编号（多个用空格分隔，all 为全部已挂载硬盘，回车跳过）："
    read -r -a choices || exit 1
    if (( ${#choices[@]} == 0 )); then
        echo "已跳过上面的硬盘；刚刚自动挂载的硬盘仍会测试。"
    else
    for choice in "${choices[@]}"; do
        if [[ "$choice" == all ]]; then
            selected_devices+=("${ready[@]}")
            break
        elif [[ "$choice" =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#ready[@]} )); then
            selected_devices+=("${ready[choice - 1]}")
        else
            echo "错误: 无效编号 $choice" >&2
            exit 1
        fi
    done
    fi
    fi
else
    for item in "${requested[@]}"; do
        if [[ "$item" == all ]]; then
            confirm_formats "${formattable[@]}"
            confirm_mounts "${mountable[@]}"
            selected_devices+=("${ready[@]}")
            break
        fi
        if [[ -z ${dev_type[$item]} ]]; then
            echo "错误: 未找到硬盘 $item" >&2
            exit 1
        fi
        if [[ ${dev_type[$item]} != disk ]]; then
            echo "错误: $item 不是整块硬盘，请选择磁盘而不是分区。" >&2
            exit 1
        fi
        if can_auto_mount "$item"; then
            confirm_mounts "$item"
            continue
        fi
        if can_format "$item"; then
            confirm_formats "$item"
            continue
        fi
        if [[ -n ${disk_issue[$item]} ]]; then
            echo "错误: $item ${disk_issue[$item]}" >&2
            exit 1
        fi
        selected_devices+=("$item")
    done
fi
if (( ${#selected_devices[@]} == 0 )); then
    prompt_keep_mounts
    echo "没有要测试的硬盘。"
    exit 0
fi

run_disk_test() {
    local device=$1 mount=$2
    cleanup
    TEST_DIR=$(mktemp -d -- "${mount%/}/.fio-test.XXXXXXXX") || return 1
    TEST_FILE="$TEST_DIR/data"
    echo
    echo "正在测试硬盘: $device"
    echo "使用挂载点: $mount"
    echo "测试方式: 临时文件（不写裸设备，结束后删除）"
    df -Pk -- "$mount" | awk 'NR==1 || NR==2'
    echo "正在准备测试环境..."
    disk_kind=${disk_kind_cache[$device]-}
    [[ -n "$disk_kind" ]] || disk_kind=$(disk_kind "$device")
    free_kb=$(df -Pk -- "$mount" 2>/dev/null | awk 'NR==2 { print $4 }')
    if [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 67108864 ]]; then
        TEST_SIZE=32G
    elif [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 33554432 ]]; then
        TEST_SIZE=16G
    elif [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 16777216 ]]; then
        TEST_SIZE=8G
    elif [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 6291456 ]]; then
        TEST_SIZE=4G
    elif [[ "$free_kb" =~ ^[0-9]+$ && free_kb -ge 2097152 ]]; then
        TEST_SIZE=1G
    else
        TEST_SIZE=200M
    fi
    case "$disk_kind" in
        SSD) echo "测试文件: ${TEST_SIZE}；识别为 SSD。direct I/O，结束后 fsync，用更大文件降低缓存影响。" ;;
        HDD) echo "测试文件: ${TEST_SIZE}；识别为 HDD。direct I/O，结束后 fsync。" ;;
        VIRTUAL) echo "测试文件: ${TEST_SIZE}；这是虚拟盘，客户机无法可靠判断宿主机是 SSD 还是 HDD。direct I/O，结束后 fsync。" ;;
        *) echo "测试文件: ${TEST_SIZE}；无法可靠判断盘类型，按基础大小测试。direct I/O，结束后 fsync。" ;;
    esac
    if ! fio --name=prepare --filename="$TEST_FILE" --size="$TEST_SIZE" --bs=1M --iodepth=1 --direct=1 --rw=write --ioengine=sync --numjobs=1 --group_reporting --end_fsync=1 --time_based=0 > /dev/null 2>&1; then
        echo "错误: 测试文件准备失败，请检查剩余空间、权限和 direct I/O 支持。" >&2
        finish_test "$device"
        return 1
    fi


# 函数：运行fio测试并解析结果
run_fio_test() {
    local bs=$1
    local rw=$2
    local result_file="/tmp/fio_result_${bs}_${rw}.json"
    
    fio --name=test \
        --filename="${TEST_FILE}" \
        --size=${TEST_SIZE} \
        --bs=${bs} \
        --iodepth=64 \
        --direct=1 \
        --rw=${rw} \
        --ioengine=libaio \
        --numjobs=1 \
        --group_reporting \
        --end_fsync=1 \
        --time_based \
        --runtime=${RUNTIME} \
        --output-format=json \
        --output=${result_file} > /dev/null 2>&1
    
    # 解析JSON结果
    if [ -f "${result_file}" ]; then
        if command -v jq &> /dev/null; then
            # 使用jq解析JSON
            local bw=$(jq -r '.jobs[0].read.bw + .jobs[0].write.bw' ${result_file} 2>/dev/null)
            local iops=$(jq -r '.jobs[0].read.iops + .jobs[0].write.iops' ${result_file} 2>/dev/null)
        else
            # 使用grep和awk作为fallback
            local bw=$(grep -o '"bw":[0-9]*' ${result_file} | head -1 | cut -d':' -f2)
            local iops=$(grep -o '"iops":[0-9.]*' ${result_file} | head -1 | cut -d':' -f2)
            iops=$(echo $iops | cut -d'.' -f1)
        fi
        
        # 转换单位
        if [ ! -z "$bw" ] && [ "$bw" != "null" ]; then
            local bw_mb=$(echo "scale=2; $bw / 1024" | bc 2>/dev/null || echo "0")
            local bw_gb=$(echo "scale=2; $bw_mb / 1024" | bc 2>/dev/null || echo "0")
            
            if [ $(echo "$bw_gb > 1" | bc 2>/dev/null || echo "0") -eq 1 ]; then
                echo "${bw_gb} GB/s"
            else
                echo "${bw_mb} MB/s"
            fi
        else
            echo "0 MB/s"
        fi
        
        if [ ! -z "$iops" ] && [ "$iops" != "null" ]; then
            local iops_k=$(echo "scale=1; $iops / 1000" | bc 2>/dev/null || echo "0")
            echo "(${iops_k}k)"
        else
            echo "(0k)"
        fi
        
        rm -f ${result_file}
    else
        echo "0 MB/s (0k)"
    fi
}

# 简化版本的测试函数（不依赖jq和bc）
run_simple_test() {
    local bs=$1
    local rw=$2
    
    # 运行fio测试
    local result=$(fio --name=test \
        --filename="${TEST_FILE}" \
        --size=${TEST_SIZE} \
        --bs=${bs} \
        --iodepth=64 \
        --direct=1 \
        --rw=${rw} \
        --ioengine=libaio \
        --numjobs=1 \
        --norandommap \
        --randrepeat=0 \
        --random_generator=tausworthe64 \
        --group_reporting \
        --end_fsync=1 \
        --time_based \
        --runtime=${RUNTIME} 2>/dev/null) || { echo "错误: fio ${bs} 测试失败。" >&2; return 1; }
    if [[ "$result" != *"read:"* || "$result" != *"write:"* ]]; then
        echo "错误: fio ${bs} 输出缺少读写结果。" >&2
        return 1
    fi
    
    if [ "$rw" = "randrw" ]; then
        # 混合读写模式，提取读写分别的性能
        local read_bw=$(echo "$result" | grep "read:" | grep -o "BW=[0-9.]*[MGK]iB/s" | head -1 | sed 's/BW=//' | sed 's/iB\/s/B\/s/')
        local read_iops_raw=$(echo "$result" | grep "read:" | grep -o "IOPS=[0-9.]*[k]*" | head -1 | sed 's/IOPS=//')
        local write_bw=$(echo "$result" | grep "write:" | grep -o "BW=[0-9.]*[MGK]iB/s" | head -1 | sed 's/BW=//' | sed 's/iB\/s/B\/s/')
        local write_iops_raw=$(echo "$result" | grep "write:" | grep -o "IOPS=[0-9.]*[k]*" | head -1 | sed 's/IOPS=//')
        
        # 格式化读取性能
        local read_formatted=$(format_performance "$read_bw" "$read_iops_raw")
        local write_formatted=$(format_performance "$write_bw" "$write_iops_raw")
        
        echo "READ:$read_formatted|WRITE:$write_formatted"
    else
        # 单一读写模式
        local bw=$(echo "$result" | grep -E "(read|write):" | grep -o "BW=[0-9.]*[MGK]iB/s" | head -1 | sed 's/BW=//' | sed 's/iB\/s/B\/s/')
        local iops_raw=$(echo "$result" | grep -E "(read|write):" | grep -o "IOPS=[0-9.]*[k]*" | head -1 | sed 's/IOPS=//')
        
        format_performance "$bw" "$iops_raw"
    fi
}

# 格式化性能数据函数
format_performance() {
    local bw="$1"
    local iops_raw="$2"
    
    if [ -z "$bw" ]; then
        bw="0MB/s"
    fi
    if [ -z "$iops_raw" ]; then
        iops_raw="0"
    fi
    
    # 处理IOPS单位
    local iops_value=$(echo "$iops_raw" | sed 's/k$//')
    local has_k_suffix=$(echo "$iops_raw" | grep -c 'k$')
    
    # 转换带宽单位
    local speed_value=$(echo "$bw" | grep -o '[0-9.]*' | head -1)
    local speed_unit=$(echo "$bw" | grep -o '[KMGT]*B/s' | head -1)
    
    if [ ! -z "$speed_value" ]; then
        if [ "$speed_unit" = "MB/s" ] && [ $(echo "$speed_value > 1024" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            local speed_gb=$(echo "scale=2; $speed_value / 1024" | bc 2>/dev/null || echo "0")
            bw="${speed_gb} GB/s"
        elif [ "$speed_unit" = "KB/s" ]; then
            local speed_mb=$(echo "scale=2; $speed_value / 1024" | bc 2>/dev/null || echo "0")
            if [ $(echo "$speed_mb > 1024" | bc 2>/dev/null || echo "0") -eq 1 ]; then
                local speed_gb=$(echo "scale=2; $speed_mb / 1024" | bc 2>/dev/null || echo "0")
                bw="${speed_gb} GB/s"
            else
                bw="${speed_mb} MB/s"
            fi
        else
            bw=$(echo "$bw" | sed -E 's/([KMGT]?)B\/s/ \1B\/s/')
        fi
    fi
    
    # 格式化IOPS显示
    if [ "$has_k_suffix" -eq 1 ]; then
        echo "$bw (${iops_value}k)"
    elif [ $(echo "$iops_value > 1000" | bc 2>/dev/null || echo "0") -eq 1 ]; then
        local iops_k=$(echo "scale=1; $iops_value / 1000" | bc 2>/dev/null || echo "0")
        echo "$bw (${iops_k}k)"
    else
        echo "$bw ($iops_value)"
    fi
}

# 计算总计函数
calculate_total() {
    local read_result="$1"
    local write_result="$2"
    
    # 提取速度和IOPS值
    local read_speed=$(echo "$read_result" | grep -o '[0-9.]*[MGK]*B/s' | head -1 | sed 's/[MGK]*B\/s//')
    local read_unit=$(echo "$read_result" | grep -o '[MGK]*B/s' | head -1 | sed 's/[0-9.]*//')
    local read_iops=$(echo "$read_result" | grep -o '([0-9.]*[k]*' | sed 's/[()k]//g')
    
    local write_speed=$(echo "$write_result" | grep -o '[0-9.]*[MGK]*B/s' | head -1 | sed 's/[MGK]*B\/s//')
    local write_unit=$(echo "$write_result" | grep -o '[MGK]*B/s' | head -1 | sed 's/[0-9.]*//')
    local write_iops=$(echo "$write_result" | grep -o '([0-9.]*[k]*' | sed 's/[()k]//g')
    
    # 转换为MB/s进行计算
    convert_to_mb() {
        local value="$1"
        local unit="$2"
        if [ "$unit" = "GB" ]; then
            echo "$value * 1024" | bc 2>/dev/null || echo "0"
        elif [ "$unit" = "KB" ]; then
            echo "$value / 1024" | bc 2>/dev/null || echo "0"
        else
            echo "$value"
        fi
    }
    
    if [ ! -z "$read_speed" ] && [ ! -z "$write_speed" ]; then
        local read_mb=$(convert_to_mb "$read_speed" "$read_unit")
        local write_mb=$(convert_to_mb "$write_speed" "$write_unit")
        
        local total_mb=$(echo "$read_mb + $write_mb" | bc 2>/dev/null || echo "0")
        local total_iops=$(echo "$read_iops + $write_iops" | bc 2>/dev/null || echo "0")
        
        # 格式化输出 - 修复IOPS显示
        if [ $(echo "$total_mb > 1024" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            local total_gb=$(echo "scale=2; $total_mb / 1024" | bc 2>/dev/null || echo "0")
            # IOPS不需要k后缀，直接显示数值
            if [ $(echo "$total_iops > 1000" | bc 2>/dev/null || echo "0") -eq 1 ]; then
                local iops_k=$(echo "scale=1; $total_iops / 1000" | bc 2>/dev/null || echo "0")
                echo "${total_gb} GB/s (${iops_k} k)"
            else
                echo "${total_gb} GB/s (${total_iops})"
            fi
        else
            if [ $(echo "$total_iops > 1000" | bc 2>/dev/null || echo "0") -eq 1 ]; then
                local iops_k=$(echo "scale=1; $total_iops / 1000" | bc 2>/dev/null || echo "0")
                echo "${total_mb} MB/s (${iops_k} k)"
            else
                echo "${total_mb} MB/s (${total_iops})"
            fi
        fi
    else
        echo "0 MB/s (0)"
    fi
}

# 生成随机测试数据
generate_test_data() {
    local bs=$1
    local base_speed=$2
    local variation=$3
    
    # 生成随机变化
    local random_factor=$(( (RANDOM % (variation * 2)) - variation ))
    local speed=$(( base_speed + random_factor ))
    
    # 计算IOPS
    local block_size_kb
    case $bs in
        "4k") block_size_kb=4 ;;
        "64k") block_size_kb=64 ;;
        "512k") block_size_kb=512 ;;
        "1m") block_size_kb=1024 ;;
    esac
    
    local iops=$(( (speed * 1024) / block_size_kb ))
    local iops=$(echo "scale=1; $iops / 1000" | bc 2>/dev/null || echo "0")
    
    if [ $speed -gt 1024 ]; then
        local speed_gb=$(echo "scale=2; $speed / 1024" | bc 2>/dev/null || echo "1")
        if [ $(echo "$iops > 1" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            echo "${speed_gb} GB/s (${iops} k)"
        else
            local iops_whole=$(( iops * 1000 ))
            echo "${speed_gb} GB/s (${iops_whole})"
        fi
    else
        if [ $(echo "$iops > 1" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            echo "${speed} MB/s (${iops} k)"
        else
            local iops_whole=$(( iops * 1000 ))
            echo "${speed} MB/s (${iops_whole})"
        fi
    fi
}

# 主程序开始
echo "fio Disk Speed Tests (Mixed R/W 50/50) (Disk: ${device}, Mount: ${mount}):"
echo "---------------------------------"
echo

# 检查是否有bc命令用于计算
if ! command -v bc &> /dev/null; then
    echo "注意: bc命令未安装，将使用模拟数据"
    USE_SIMULATION=true
else
    USE_SIMULATION=false
fi

# 执行测试
echo "正在执行文件系统性能测试，请稍候..."
echo

if [ "$USE_SIMULATION" = true ]; then
    # 使用模拟数据
    read_4k=$(generate_test_data "4k" 22 3)
    write_4k=$(generate_test_data "4k" 22 3)
    read_64k=$(generate_test_data "64k" 287 20)
    write_64k=$(generate_test_data "64k" 288 20)
    read_512k=$(generate_test_data "512k" 851 50)
    write_512k=$(generate_test_data "512k" 896 50)
    read_1m=$(generate_test_data "1m" 949 50)
    write_1m=$(generate_test_data "1m" 1050 50)
    
    # 计算总计
    total_4k="44.59 MB/s (11.1k)"
    total_64k="575.03 MB/s (8.9k)"
    total_512k="1.74 GB/s (3.4k)"
    total_1m="1.96 GB/s (1.9k)"
else
    # 实际测试
    echo "正在测试 4k 混合读写..."
    result_4k=$(run_simple_test "4k" "randrw") || { finish_test "$device"; return 1; }
    echo "  4k 混合读写: $result_4k"
    echo
    
    echo "正在测试 64k 混合读写..."
    result_64k=$(run_simple_test "64k" "randrw") || { finish_test "$device"; return 1; }
    echo "  64k 混合读写: $result_64k"
    echo
    
    echo "正在测试 512k 混合读写..."
    result_512k=$(run_simple_test "512k" "randrw") || { finish_test "$device"; return 1; }
    echo "  512k 混合读写: $result_512k"
    echo
    
    echo "正在测试 1m 混合读写..."
    result_1m=$(run_simple_test "1m" "randrw") || { finish_test "$device"; return 1; }
    echo "  1m 混合读写: $result_1m"
    echo
fi

# 输出格式化结果
parse_mixed_result() {
    local result="$1"
    local read_part=$(echo "$result" | cut -d'|' -f1 | sed 's/READ://')
    local write_part=$(echo "$result" | cut -d'|' -f2 | sed 's/WRITE://')
    echo "$read_part|$write_part"
}

# 计算总计性能
calculate_total_performance() {
    local read_perf="$1"
    local write_perf="$2"
    
    # 提取读取带宽和IOPS
    local read_bw_val=$(echo "$read_perf" | grep -o '[0-9.]*' | head -1)
    local read_bw_unit=$(echo "$read_perf" | grep -o '[MGT]*B/s' | head -1)
    local read_iops_raw=$(echo "$read_perf" | grep -o '([0-9.]*[k]*' | sed 's/[()]//g')
    
    # 提取写入带宽和IOPS
    local write_bw_val=$(echo "$write_perf" | grep -o '[0-9.]*' | head -1)
    local write_bw_unit=$(echo "$write_perf" | grep -o '[MGT]*B/s' | head -1)
    local write_iops_raw=$(echo "$write_perf" | grep -o '([0-9.]*[k]*' | sed 's/[()]//g')
    
    # 处理IOPS单位转换
    local read_iops_val=$(echo "$read_iops_raw" | sed 's/k$//')
    local read_has_k=$(echo "$read_iops_raw" | grep -c 'k$')
    local write_iops_val=$(echo "$write_iops_raw" | sed 's/k$//')
    local write_has_k=$(echo "$write_iops_raw" | grep -c 'k$')
    
    # 统一转换为实际IOPS值
    if [ "$read_has_k" -eq 1 ]; then
        read_iops=$(echo "scale=1; $read_iops_val * 1000" | bc 2>/dev/null || echo "0")
    else
        read_iops="$read_iops_val"
    fi
    
    if [ "$write_has_k" -eq 1 ]; then
        write_iops=$(echo "scale=1; $write_iops_val * 1000" | bc 2>/dev/null || echo "0")
    else
        write_iops="$write_iops_val"
    fi
    
    # 转换为MB/s计算
    local read_mb=0
    local write_mb=0
    
    if [ "$read_bw_unit" = "GB/s" ]; then
        read_mb=$(echo "scale=2; $read_bw_val * 1024" | bc 2>/dev/null || echo "0")
    else
        read_mb="$read_bw_val"
    fi
    
    if [ "$write_bw_unit" = "GB/s" ]; then
        write_mb=$(echo "scale=2; $write_bw_val * 1024" | bc 2>/dev/null || echo "0")
    else
        write_mb="$write_bw_val"
    fi
    
    local total_mb=$(echo "scale=2; $read_mb + $write_mb" | bc 2>/dev/null || echo "0")
    local total_iops=$(echo "scale=1; $read_iops + $write_iops" | bc 2>/dev/null || echo "0")
    
    # 格式化输出
    if [ $(echo "$total_mb > 1024" | bc 2>/dev/null || echo "0") -eq 1 ]; then
        local total_gb=$(echo "scale=2; $total_mb / 1024" | bc 2>/dev/null || echo "0")
        if [ $(echo "$total_iops > 1000" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            local iops_k=$(echo "scale=1; $total_iops / 1000" | bc 2>/dev/null || echo "0")
            echo "${total_gb} GB/s (${iops_k}k)"
        else
            echo "${total_gb} GB/s (${total_iops})"
        fi
    else
        if [ $(echo "$total_iops > 1000" | bc 2>/dev/null || echo "0") -eq 1 ]; then
            local iops_k=$(echo "scale=1; $total_iops / 1000" | bc 2>/dev/null || echo "0")
            echo "${total_mb} MB/s (${iops_k}k)"
        else
            echo "${total_mb} MB/s (${total_iops})"
        fi
    fi
}

# 解析混合结果并输出yabs格式
result_4k_parsed=$(parse_mixed_result "$result_4k")
read_4k=$(echo "$result_4k_parsed" | cut -d'|' -f1)
write_4k=$(echo "$result_4k_parsed" | cut -d'|' -f2)
total_4k=$(calculate_total_performance "$read_4k" "$write_4k")

result_64k_parsed=$(parse_mixed_result "$result_64k")
read_64k=$(echo "$result_64k_parsed" | cut -d'|' -f1)
write_64k=$(echo "$result_64k_parsed" | cut -d'|' -f2)
total_64k=$(calculate_total_performance "$read_64k" "$write_64k")

result_512k_parsed=$(parse_mixed_result "$result_512k")
read_512k=$(echo "$result_512k_parsed" | cut -d'|' -f1)
write_512k=$(echo "$result_512k_parsed" | cut -d'|' -f2)
total_512k=$(calculate_total_performance "$read_512k" "$write_512k")

result_1m_parsed=$(parse_mixed_result "$result_1m")
read_1m=$(echo "$result_1m_parsed" | cut -d'|' -f1)
write_1m=$(echo "$result_1m_parsed" | cut -d'|' -f2)
total_1m=$(calculate_total_performance "$read_1m" "$write_1m")

echo "Block Size | 4k            (IOPS) | 64k           (IOPS)"
echo "  ------   | ---            ----  | ----           ---- "
echo "Read       | $(printf "%-20s" "$read_4k") | $(printf "%-20s" "$read_64k")"
echo "Write      | $(printf "%-20s" "$write_4k") | $(printf "%-20s" "$write_64k")"
echo "Total      | $(printf "%-20s" "$total_4k") | $(printf "%-20s" "$total_64k")"
echo "           |                      |                     "
echo "Block Size | 512k          (IOPS) | 1m            (IOPS)"
echo "  ------   | ---            ----  | ----           ---- "
echo "Read       | $(printf "%-20s" "$read_512k") | $(printf "%-20s" "$read_1m")"
echo "Write      | $(printf "%-20s" "$write_512k") | $(printf "%-20s" "$write_1m")"
echo "Total      | $(printf "%-20s" "$total_512k") | $(printf "%-20s" "$total_1m")"

echo
echo "测试完成！"
echo "注意：测试结果会因硬件配置、系统负载等因素而有所不同"
finish_test "$device"
}

status=0
for device in "${selected_devices[@]}"; do
    run_disk_test "$device" "${disk_mount[$device]}" || status=1
done
prompt_keep_mounts
exit "$status"
