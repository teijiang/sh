#!/bin/bash
# VPS 性能快速检测脚本 v0.1.2
# by tj 机组(teijiang,远古巨瘦-稀烂货,钻舰队长-钻石硬盘,鸡贼王-CPU折中、硬盘内存差，石磨盘-石头硬盘,半马人-CPU、硬盘、内存折中,猎豹-CPU、硬盘强悍,牛头人-三项都强)带领claude、dp3出品
# CPU 项改为 cpubench（Go）。综合指数是五项 ops/s 的几何平均，不是 GB5；拿到对照机器后再校准。

# 仅在交互终端启用颜色，重定向输出及 NO_COLOR 环境下保持纯文本。
if [[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-} != dumb ]]; then
    COLOR_TITLE=$'\033[1;36m'
    COLOR_SECTION=$'\033[1;34m'
    COLOR_RESULT=$'\033[1;32m'
    COLOR_RESET=$'\033[0m'
else
    COLOR_TITLE='' COLOR_SECTION='' COLOR_RESULT='' COLOR_RESET=''
fi

section() {
    printf '\n%s── %s ──%s\n' "$COLOR_SECTION" "$1" "$COLOR_RESET"
}

printf '%s%s%s\n' "$COLOR_TITLE" '========== 站长专用 VPS 性能检测 ==========' "$COLOR_RESET"
printf '  将依次检测：系统、磁盘、CPU、内存、稳定性，最后给出 结论（约 30-90 秒）\n'

# 全局变量
declare -gi DISK_IOPS=0
declare -gi MEMORY_BANDWIDTH=0
declare -gi CPU_SINGLE_SCORE=0
declare -gi CPU_MULTI_SCORE=0
declare -gi DISK_READ_OK=0
declare -gi DISK_WRITE_OK=0
declare -gi DISK_WRITE_MBPS=0
declare -g NETWORK_LATENCY="0"
declare -g actual_efficiency=0
declare -g CPU_SCALE="0"
declare -g CPU_GB5_SINGLE_EST="0"
declare -g CPU_GB5_MULTI_EST="0"
declare -g STEAL_PCT="0"
declare -g CPU_CV_PCT="0"
declare -gi CPU_BENCH_OK=0
declare -g VIRT_TYPE="未知"
declare -g CPU_MODEL="未知"
declare -gi INTERRUPT_RATE=0
declare -gi INTERRUPT_STATUS=0
declare -gi CRITICAL_IRQS=0
# 每项时长和重复次数。例：CPU_BENCH_DURATION=2s CPU_BENCH_REPS=1 bash benchx.sh
declare -g CPU_BENCH_DURATION="${CPU_BENCH_DURATION:-1s}"
declare -gi CPU_BENCH_REPS="${CPU_BENCH_REPS:-3}"
declare -g CPUBENCH_BASE_URL="${CPUBENCH_BASE_URL:-https://github.com/teijiang/sh/releases/download/main/}"
declare -g DISK_IOPS_STR="0"    # 字符串存储综合评分
declare -g read_iops_formatted="0"   # 字符串存储原始IOPS值
declare -g write_bw_formatted="0"    # 字符串存储原始带宽值
declare -gi  cores=1
# 工具安装
install_tools() {
    local tools_needed=""
    command -v fio &>/dev/null || tools_needed="$tools_needed fio"
    command -v sysbench &>/dev/null || tools_needed="$tools_needed sysbench"
    command -v bc &>/dev/null || tools_needed="$tools_needed bc"
    command -v jq &>/dev/null || tools_needed="$tools_needed jq"
    command -v curl &>/dev/null || tools_needed="$tools_needed curl"

    if [[ -n "$tools_needed" ]]; then
        echo "  [准备] 安装必要工具:$tools_needed"
        if command -v apt-get &>/dev/null; then
            apt-get update >/dev/null 2>&1
            apt-get install -y $tools_needed >/dev/null 2>&1
        elif command -v yum &>/dev/null; then
            yum install -y $tools_needed >/dev/null 2>&1
        fi
    fi
}

# 数值格式化
format_number() {
    local num=$1
    # 移除非数字字符
    num_str=$(echo "$num" | tr -cd '0-9')
    [[ -z "$num_str" ]] && echo "0" && return

    # 直接使用字符串处理大数值
    echo "$num_str" | awk '{printf "%'\''d", $1}'

}

# 安全的浮点数比较
float_compare() {
    local val1=$1
    local op=$2
    local val2=$3
    echo "$val1 $op $val2" | bc -l 2>/dev/null || echo 0
}

# 下载与当前 Linux 架构匹配的预编译 cpubench，不在服务器安装 Go。
build_cpubench() {
    local arch url bin=/tmp/cpubench tmp magic
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *)
            echo "  [失败] 不支持的 CPU 架构: $(uname -m)"
            return 1
            ;;
    esac

    url="${CPUBENCH_BASE_URL%/}/cpubench-linux-${arch}"
    tmp="${bin}.download.$$"
    if [[ ! -x "$bin" ]]; then
        echo "  [提示] CPU 测速需要从以下地址下载预编译程序："
        echo "         ${url}"
        local reply=""
        if [[ -t 0 ]]; then
            read -r -p "  是否同意下载并运行该测试程序？[y/N]: " reply
        elif (exec < /dev/tty) 2>/dev/null; then
            read -r -p "  是否同意下载并运行该测试程序？[y/N]: " reply < /dev/tty
        else
            echo "  [取消] 当前为非交互环境，且本机尚无 ${bin}，已跳过下载。"
            return 2
        fi
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *)
                echo "  [取消] 未获得下载授权，已跳过 CPU 测试。"
                return 2
                ;;
        esac
    else
        magic=$(od -An -tx1 -N4 "$bin" 2>/dev/null | tr -d ' \n\r')
        if [[ "$magic" == "7f454c46" ]]; then
            echo "  [准备] 检测到本地已有 CPU 测速程序，跳过下载。"
            return 0
        fi
        echo "  [提示] 本地 ${bin} 不是有效的 Linux ELF 程序，需要重新下载："
        echo "         ${url}"
        local reply=""
        if [[ -t 0 ]]; then
            read -r -p "  是否同意重新下载并运行该测试程序？[y/N]: " reply
        elif (exec < /dev/tty) 2>/dev/null; then
            read -r -p "  是否同意重新下载并运行该测试程序？[y/N]: " reply < /dev/tty
        else
            echo "  [取消] 当前为非交互环境，无法确认下载授权，已跳过 CPU 测试。"
            return 2
        fi
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *)
                echo "  [取消] 未获得下载授权，已跳过 CPU 测试。"
                return 2
                ;;
        esac
    fi

    echo "  [准备] 正在下载 CPU 测速程序..."
    rm -f "$bin" "$tmp"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 2 --connect-timeout 20 -o "$tmp" "$url" || {
            rm -f "$tmp"
            return 1
        }
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$tmp" "$url" || {
            rm -f "$tmp"
            return 1
        }
    else
        echo "缺少 curl 或 wget，无法下载 cpubench"
        return 1
    fi

    # Linux Go 二进制必须以 ELF 魔数 7f 45 4c 46 开头。
    # 如果这里失败，通常是上传了 Windows exe、源码/网页，或 Git LFS 指针。
    magic=$(od -An -tx1 -N4 "$tmp" 2>/dev/null | tr -d ' \n\r')
    if [[ "$magic" != "7f454c46" ]]; then
        echo "下载内容不是 Linux ELF 二进制，无法运行：${url}"
        if command -v file >/dev/null 2>&1; then
            file "$tmp"
        fi
        echo "请重新上传由 GOOS=linux 编译的 cpubench-linux-${arch} 文件。"
        rm -f "$tmp"
        return 1
    fi

    chmod +x "$tmp" || {
        rm -f "$tmp"
        return 1
    }
    mv -f "$tmp" "$bin" || {
        rm -f "$tmp"
        return 1
    }
    [[ -x "$bin" ]]
}



# ==================== 虚拟化检测 ====================
detect_virtualization() {
    section "系统信息"

    local virt_type="未知"

    # 检测容器环境
    if [ -f /proc/1/cgroup ]; then
        if grep -qi "docker" /proc/1/cgroup; then
            virt_type="Docker"
        elif grep -qi "kubepods" /proc/1/cgroup; then
            virt_type="Kubernetes"
        elif grep -qi "lxc" /proc/1/cgroup; then
            virt_type="LXC"
        fi
    fi

    # 检测虚拟机环境
    if [[ "$virt_type" == "未知" ]]; then
        if [[ -f /proc/cpuinfo ]]; then
            if grep -qi "hypervisor" /proc/cpuinfo; then
                if dmesg | grep -qi "kvm"; then
                    virt_type="KVM"
                elif dmesg | grep -qi "vmware"; then
                    virt_type="VMware"
                elif dmesg | grep -qi "xen"; then
                    virt_type="Xen"
                elif dmesg | grep -qi "microsoft hv"; then
                    virt_type="Hyper-V"
                else
                    virt_type="虚拟化 (类型未知)"
                fi
            else
                virt_type="物理机"
            fi
        fi
    fi

    # 使用systemd检测
    if [[ "$virt_type" == "未知" ]]; then
        if command -v systemd-detect-virt &>/dev/null; then
            local sysd_virt=$(systemd-detect-virt)
            [[ "$sysd_virt" != "none" ]] && virt_type="$sysd_virt"
        fi
    fi

    VIRT_TYPE="$virt_type"
    echo "  架构类型 : $virt_type"
}

# ==================== 1. 磁盘IO性能测试 ====================
test_disk_performance() {
    section "磁盘测速"
    local test_file="/tmp/wp_io_test.bin"
    local result_file="/tmp/fio_result.json"
    local io_read_note io_write_note

    DISK_READ_OK=0
    DISK_WRITE_OK=0
    DISK_WRITE_MBPS=0
    rm -f "$test_file" "$result_file" 2>/dev/null

    echo "  [1/2] 测随机读取（模拟数据库查询）..."
    if fio --name=wp_db_read --filename="$test_file" --rw=randread --bs=4k \
        --size=200M --runtime=8 --direct=1 --numjobs=4 --group_reporting \
        --output-format=json --output="$result_file" >/dev/null 2>&1; then
        DISK_READ_OK=1
    fi

    local read_iops=0
    if [[ -f "$result_file" ]]; then
        if command -v jq &>/dev/null; then
            read_iops=$(jq '.jobs[0].read.iops' "$result_file" 2>/dev/null | cut -d. -f1)
        else
            read_iops=$(grep -o '"iops":[0-9.]*' "$result_file" | head -1 | cut -d: -f2 | cut -d. -f1)
        fi
    fi
    [[ -z "$read_iops" ]] || ! [[ "$read_iops" =~ ^[0-9]+$ ]] && read_iops=0
    [[ "$read_iops" -gt 0 ]] || DISK_READ_OK=0

    rm -f "$result_file"
    echo "  [2/2] 测顺序写入（模拟文件/图片上传）..."
    if fio --name=wp_media_write --filename="$test_file" --rw=write --bs=64k \
        --size=200M --runtime=5 --direct=1 --numjobs=2 --group_reporting \
        --output-format=json --output="$result_file" >/dev/null 2>&1; then
        DISK_WRITE_OK=1
    fi

    local write_bw=0
    if [[ -f "$result_file" ]]; then
        if command -v jq &>/dev/null; then
            write_bw=$(jq '.jobs[0].write.bw' "$result_file" 2>/dev/null | cut -d. -f1)
        else
            write_bw=$(grep -o '"bw":[0-9.]*' "$result_file" | head -1 | cut -d: -f2 | cut -d. -f1)
        fi
    fi
    [[ -z "$write_bw" ]] || ! [[ "$write_bw" =~ ^[0-9]+$ ]] && write_bw=0
    [[ "$write_bw" -gt 0 ]] || DISK_WRITE_OK=0

    local write_mbps=$((write_bw / 1024))
    DISK_WRITE_MBPS=$write_mbps
    DISK_IOPS=$((read_iops + write_bw / 100))

    read_iops_formatted=$(format_number "$read_iops")
    write_mbps_formatted=$(format_number "$write_mbps")
    DISK_IOPS_STR=$read_iops

    if (( DISK_READ_OK )); then
        if (( read_iops > 100000 )); then
            io_read_note="极快（多为宿主机内存缓存或高端 NVMe）"
        elif (( read_iops > 10000 )); then
            io_read_note="优秀（NVMe 水平，建站数据库无压力）"
        elif (( read_iops > 3000 )); then
            io_read_note="够用（常见 SSD 水平）"
        elif (( read_iops > 1000 )); then
            io_read_note="偏慢（高并发查库可能卡顿）"
        else
            io_read_note="较差（类似机械盘或被严重限速）"
        fi
        echo "  随机读取 : ${read_iops_formatted} IOPS —— ${io_read_note}"
    else
        echo "  随机读取 : 测试失败"
    fi

    if (( DISK_WRITE_OK )); then
        if (( write_mbps > 1000 )); then
            io_write_note="极快（可能含缓存加速）"
        elif (( write_mbps > 500 )); then
            io_write_note="优秀（大文件/媒体上传很快）"
        elif (( write_mbps > 200 )); then
            io_write_note="良好（日常建站够用）"
        elif (( write_mbps > 50 )); then
            io_write_note="偏慢（大备份或上传耗时较长）"
        else
            io_write_note="很慢（明显被限速或硬盘老化）"
        fi
        echo "  顺序写入 : ${write_mbps_formatted} MB/s —— ${io_write_note}"
    else
        echo "  顺序写入 : 测试失败"
    fi

    rm -f "$test_file" "$result_file" 2>/dev/null
}
# ==================== 2. CPU性能测试 ====================
test_cpu_performance() {
    section "CPU 测速"

    local cpu_model cpu_mhz physical eff cv go_ver json bench_cpus change_pct gm4_single gm4_multi gm4_scale steal_note cv_note eff_note gb5_single_note
    cpu_model=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//')
    [[ -z "$cpu_model" ]] && cpu_model="未知"
    CPU_MODEL="$cpu_model"
    cores=$(nproc 2>/dev/null || echo 1)
    [[ "$cores" =~ ^[0-9]+$ ]] || cores=1
    [[ "$cores" -lt 1 ]] && cores=1
    cpu_mhz=$(grep -m1 "cpu MHz" /proc/cpuinfo | awk '{print $4}' | cut -d. -f1)
    [[ -z "$cpu_mhz" ]] && cpu_mhz="未知"

    echo "  处理器   : $cpu_model（${cores} 核 / ${cpu_mhz} MHz）"
    physical=$(awk '
        /^physical id/ { id = $NF; ids[id] = 1 }
        /^cpu cores/   { if (id == "") id = "x"; cores[id] = $NF }
        END {
            s = 0
            for (i in ids) s += cores[i]
            print s + 0
        }
    ' /proc/cpuinfo)
    if [[ "$physical" =~ ^[0-9]+$ && "$physical" -gt 0 && "$physical" -ne "$cores" ]]; then
        echo "  核心说明 : 约 ${physical} 物理核 / ${cores} 线程（多线程满载效率会低于 100%）"
    fi

    CPU_BENCH_OK=0
    local build_rc=0
    build_cpubench || build_rc=$?
    if (( build_rc == 2 )); then
        return
    elif (( build_rc != 0 )); then
        echo "  [失败] CPU 测试程序下载或校验失败，跳过测试"
        return
    fi

    echo "  [测试] 正在运行 5 项建站负载跑分（每项 ${CPU_BENCH_DURATION}，测 ${CPU_BENCH_REPS} 轮取中位数）..."
    if ! json=$(/tmp/cpubench -d "$CPU_BENCH_DURATION" -reps "$CPU_BENCH_REPS" -json); then
        echo "  [失败] cpubench 运行失败"
        return
    fi
    printf '%s\n' "$json" > /tmp/cpubench_result.json

    if ! command -v jq >/dev/null 2>&1 || ! jq -e '.single_geomean > 0' >/dev/null <<<"$json"; then
        echo "  [失败] 结果解析失败，原始输出：/tmp/cpubench_result.json"
        return
    fi

    bench_cpus=$(jq -r '.cpus' <<<"$json")
    if ! [[ "$bench_cpus" =~ ^[1-9][0-9]*$ ]]; then
        echo "  [失败] 结果缺少有效的 CPU 数量，无法判断测试模式"
        return
    fi

    CPU_SINGLE_SCORE=$(jq -r '.single_geomean | floor' <<<"$json")
    CPU_MULTI_SCORE=$(jq -r '.multi_geomean | floor' <<<"$json")
    CPU_SCALE=$(awk -v s="$(jq -r '.scale_geomean' <<<"$json")" 'BEGIN { printf "%.4f", s }')
    # pointer_chase 受 L3 容量影响极大且跨机跳变，GB5 拟合改用其余四项的几何平均（gm4）
    read -r gm4_single gm4_multi < <(jq -r '[(.results.hash_lookup.single * .results.string_render.single * .results.json_roundtrip.single * .results.branchy_parse.single), (.results.hash_lookup.multi * .results.string_render.multi * .results.json_roundtrip.multi * .results.branchy_parse.multi)] | @tsv' <<<"$json" | awk '{ printf "%.6f %.6f\n", ($1+0)^0.25, ($2+0)^0.25 }')
    gm4_scale=$(awk -v s="$gm4_single" -v m="$gm4_multi" 'BEGIN { if (s > 0) printf "%.6f", m / s; else print "0" }')
    CPU_GB5_SINGLE_EST=$(awk -v g="$gm4_single" 'BEGIN { printf "%.0f", 0.0061361352 * g }')
    CPU_GB5_MULTI_EST=$(awk -v g="$gm4_multi" 'BEGIN { printf "%.0f", 0.0065584990 * g }')
    STEAL_PCT=$(awk -v s="$(jq -r '.steal_pct' <<<"$json")" 'BEGIN { printf "%.2f", s }')
    cv=$(awk -v s="$(jq -r '.single_cv_pct' <<<"$json")" 'BEGIN { printf "%.2f", s }')
    CPU_CV_PCT="$cv"
    go_ver=$(jq -r '.go_version' <<<"$json")
    actual_efficiency="$CPU_SCALE"
    [[ "$CPU_SINGLE_SCORE" =~ ^[0-9]+$ ]] || CPU_SINGLE_SCORE=0
    [[ "$CPU_MULTI_SCORE" =~ ^[0-9]+$ ]] || CPU_MULTI_SCORE=0
    CPU_BENCH_OK=1

    eff=$(awk -v s="$CPU_SCALE" -v c="$cores" 'BEGIN { if (c < 1) c = 1; printf "%.1f", (s / c) * 100 }')

    if (( CPU_GB5_SINGLE_EST >= 1900 )); then
        gb5_single_note="旗舰性能（单核极强，动态建站响应极快）"
    elif (( CPU_GB5_SINGLE_EST >= 1300 )); then
        gb5_single_note="主流偏强（建站/PHP/数据库表现良好）"
    elif (( CPU_GB5_SINGLE_EST >= 800 )); then
        gb5_single_note="够用水平（中小型站点日常运行足够）"
    else
        gb5_single_note="偏弱水平（高并发或重计算会吃力）"
    fi

    steal_note=$(awk -v s="$STEAL_PCT" 'BEGIN {
        if (s >= 10) print "严重（宿主机明显抢占 CPU）";
        else if (s >= 4) print "偏高（邻居较多，偶尔可能被抢 CPU）";
        else if (s >= 1) print "轻微（有少量争用，日常影响不大）";
        else print "几乎无抢占（很干净）";
    }')

    cv_note=$(awk -v c="$cv" 'BEGIN {
        if (c >= 10) print "波动很大（结果不太稳，可能受邻居抢占）";
        else if (c >= 5) print "略有波动（算正常小幅起伏）";
        else print "非常稳定";
    }')

    echo "  GB5 估算 : 单核约 $(format_number "$CPU_GB5_SINGLE_EST") —— ${gb5_single_note}"
    if (( bench_cpus > 1 )); then
        echo "             多核约 $(format_number "$CPU_GB5_MULTI_EST")（由四项基准推算，仅供参考）"
        eff_note=$(awk -v e="$eff" 'BEGIN {
            if (e >= 85) print "优秀（多核几乎无折损）";
            else if (e >= 70) print "正常（符合常见虚拟机/超线程表现）";
            else if (e >= 50) print "偏低（存在一定并行折损或限速）";
            else print "很低（多核严重受限或争用）";
        }')
        echo "  多核扩展 : ${CPU_SCALE}x / ${cores} 核（并行效率 ${eff}% —— ${eff_note}）"
    else
        change_pct=$(awk -v first="$CPU_SINGLE_SCORE" -v second="$CPU_MULTI_SCORE" 'BEGIN { if (first > 0) printf "%+.2f", (second / first - 1) * 100; else print "无法计算" }')
        echo "  前后波动 : 第 2 轮相对第 1 轮 ${change_pct}%（两轮单核复测对比）"
    fi
    echo "  宿主机抢占(steal): ${STEAL_PCT}% —— ${steal_note}"
    if [[ "$CPU_BENCH_REPS" -gt 1 ]]; then
        echo "  测试稳定性(CV)   : ${cv}% —— ${cv_note}"
    fi
    echo "  原始基准 : 单核 $(format_number "$CPU_SINGLE_SCORE") / 多核 $(format_number "$CPU_MULTI_SCORE") ops/s（详情见 /tmp/cpubench_result.json）"
}

# ==================== 3. 内存带宽测试 ====================
test_memory_bandwidth() {
    section "内存测速"

    MEMORY_BANDWIDTH=0

    echo "  [测试] 测内存写入带宽..."
    if command -v sysbench &>/dev/null; then
        # 使用sysbench测试内存
        if sysbench memory --memory-block-size=1K --memory-total-size=2G \
            --memory-oper=write --threads=4 --time=5 run > /tmp/mem_test.log 2>&1; then
            local mem_result
            mem_result=$(awk '/MiB transferred/ { for (i=1; i<=NF; i++) if ($i ~ /MiB\/sec/) { v=$(i-1); gsub(/[()]/, "", v); print v; exit } }' /tmp/mem_test.log)
            if [[ "$mem_result" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                MEMORY_BANDWIDTH=$(awk -v v="$mem_result" 'BEGIN { printf "%d", v }')
            fi
        fi
        rm -f /tmp/mem_test.log 2>/dev/null
    fi

    # 备用方法：使用dd测试
    if [[ $MEMORY_BANDWIDTH -eq 0 ]]; then
        echo "  [备用] 使用 dd 测试内存速度..."
        local temp_file="/dev/shm/memtest.tmp"
        if [[ -d "/dev/shm" ]]; then
            local dd_output dd_result
            if dd_output=$(dd if=/dev/zero of="$temp_file" bs=1M count=500 conv=fdatasync 2>&1); then
                dd_result=$(printf '%s\n' "$dd_output" | grep -o '[0-9.]* [MG]B/s' | head -1)
            else
                dd_result=""
                echo "  [失败] dd 内存测试未完成，结果不计入评估"
            fi

            if [[ "$dd_result" =~ ^[0-9.]+\ GB/s ]]; then
                local gb_speed=$(echo "$dd_result" | awk '{print $1}')
                MEMORY_BANDWIDTH=$(echo "$gb_speed * 1024" | bc | cut -d. -f1)
            elif [[ "$dd_result" =~ ^[0-9.]+\ MB/s ]]; then
                MEMORY_BANDWIDTH=$(echo "$dd_result" | awk '{print $1}' | cut -d. -f1)
            fi

            rm -f "$temp_file" 2>/dev/null
        fi
    fi

    if [[ $MEMORY_BANDWIDTH -gt 0 ]]; then
        local mem_gbs mem_note
        mem_gbs=$(awk -v m="$MEMORY_BANDWIDTH" 'BEGIN { printf "%.2f", m / 1024 }')
        if (( MEMORY_BANDWIDTH > 15 * 1024 )); then
            mem_note="优秀（高带宽 DDR4/DDR5，大流量缓存很快）"
        elif (( MEMORY_BANDWIDTH > 8 * 1024 )); then
            mem_note="良好（常见虚拟机正常水平，够用）"
        elif (( MEMORY_BANDWIDTH > 3 * 1024 )); then
            mem_note="一般（带宽略偏低，高并发内存读写会慢些）"
        else
            mem_note="偏慢（可能受限制或通道较少）"
        fi
        echo "  内存带宽 : ${mem_gbs} GB/s（$(format_number "$MEMORY_BANDWIDTH") MB/s）—— ${mem_note}"
    else
        echo "  内存带宽 : 无法检测"
    fi
}

# ==================== 4. 中断风暴检测 ====================
test_interrupt_stability() {
    section "稳定性测试"

    local before_file="/tmp/interrupts_before"
    local after_file="/tmp/interrupts_after"

    cat /proc/interrupts > "$before_file" 2>/dev/null
    local before_total=$(awk 'NR>1 && NF>2 {for(i=2;i<=NF-3;i++) if($i~/^[0-9]+$/) sum+=$i} END{print sum+0}' "$before_file")

    echo "  [测试] 运行系统负载测试（5 秒）..."
    {
        for i in $(seq 1 $(nproc)); do
            timeout 5 bash -c 'x=0; while [ $((x++)) -lt 10000000 ]; do :; done' &
        done
        timeout 5 dd if=/dev/zero of=/tmp/loadtest bs=1M count=100 conv=fdatasync >/dev/null 2>&1 &
        wait
    } >/dev/null 2>&1

    sleep 1
    cat /proc/interrupts > "$after_file" 2>/dev/null
    local after_total=$(awk 'NR>1 && NF>2 {for(i=2;i<=NF-3;i++) if($i~/^[0-9]+$/) sum+=$i} END{print sum+0}' "$after_file")

    local interrupt_rate=$(( (after_total - before_total) / 5 ))
    INTERRUPT_RATE=$interrupt_rate

    # 分析异常中断
    local critical_irqs=0
    if [[ -f "$before_file" && -f "$after_file" ]]; then
        while read -r line; do
            local irq=$(echo "$line" | awk '{print $1}' | tr -d ':')
            [[ ! "$irq" =~ ^[0-9]+$ ]] && continue

            local before_count=$(grep "^ *$irq:" "$before_file" 2>/dev/null | \
                awk 'NF>2 {sum=0; for(i=2;i<=NF-3;i++) if($i~/^[0-9]+$/) sum+=$i; print sum}')
            local after_count=$(grep "^ *$irq:" "$after_file" 2>/dev/null | \
                awk 'NF>2 {sum=0; for(i=2;i<=NF-3;i++) if($i~/^[0-9]+$/) sum+=$i; print sum}')

            if [[ -n "$before_count" && -n "$after_count" && "$after_count" -gt "$before_count" ]]; then
                local diff=$((after_count - before_count))
                if [[ $diff -gt 2000 ]]; then
                    echo "  [注意] IRQ $irq 触发较多: $diff 次"
                    critical_irqs=$((critical_irqs + 1))
                fi
            fi
        done < <(tail -n +2 "$after_file")
    fi

    CRITICAL_IRQS=$critical_irqs
    rm -f "$before_file" "$after_file" "/tmp/loadtest" 2>/dev/null

    # 稳定性评级
    if [[ $critical_irqs -gt 3 ]]; then
        INTERRUPT_STATUS=2
        echo "  稳定情况 : 异常（发现 $critical_irqs 个高频硬件中断，中断 $(format_number "$interrupt_rate") 次/秒）"
        return 2
    elif [[ $interrupt_rate -gt 100000 ]]; then
        INTERRUPT_STATUS=1
        echo "  稳定情况 : 偏忙（中断频率 $(format_number "$interrupt_rate") 次/秒，负载较高）"
        return 1
    else
        INTERRUPT_STATUS=0
        echo "  稳定情况 : 正常（中断 $(format_number "$interrupt_rate") 次/秒，无异常抖动）"
        return 0
    fi
}

# ==================== 5. 修复的网络延迟测试 ====================
test_network_latency() {
    section "网络测试"

    local targets=("8.8.8.8" "1.1.1.1")
    local total_latency="0"
    local successful_pings=0

    for target in "${targets[@]}"; do
        echo "测试到 $target 的延迟..."
        local ping_result=$(timeout 3 ping -c 3 -W 1 "$target" 2>/dev/null | \
            grep "time=" | awk -F'time=' '{print $2}' | awk '{print $1}' | \
            awk '{sum+=$1; count++} END {if(count>0) printf "%.2f", sum/count; else print "0"}')

        if [[ "$ping_result" =~ ^[0-9.]+$ ]] && [[ $(echo "$ping_result > 0" | bc 2>/dev/null || echo 0) -eq 1 ]]; then
            total_latency=$(echo "$total_latency + $ping_result" | bc)
            successful_pings=$((successful_pings + 1))
            echo "延迟: ${ping_result}ms"
        else
            echo "延迟: 超时"
        fi
    done

    if [[ $successful_pings -gt 0 ]]; then
        NETWORK_LATENCY=$(echo "scale=2; $total_latency / $successful_pings" | bc)
        echo "平均网络延迟: ${NETWORK_LATENCY}ms"
    else
        echo "网络连接异常"
        NETWORK_LATENCY="999"
    fi
}

# ==================== 6. 超售程度评估 ====================
assess_overselling() {
    section "综合体检结论"

    # 最严重的有效指标决定综合等级，低值仅表示风险，不单独证明超售。
    local severity=0 reasons="" missing=0 efficiency_percent steal_level mem_gbs

    if [[ "$CPU_BENCH_OK" -eq 1 ]]; then
        efficiency_percent=$(awk -v s="$actual_efficiency" -v c="$cores" 'BEGIN { if (c < 1) c = 1; printf "%d", s / c * 100 }')
        [[ "$efficiency_percent" =~ ^[0-9]+$ ]] || efficiency_percent=0
        if [[ "$cores" -gt 1 ]]; then
            if (( efficiency_percent < 50 )); then
                (( severity < 3 )) && severity=3
                reasons="${reasons} 多核扩展效率很低（${efficiency_percent}%），多核性能可能被限速或争用;"
            elif (( efficiency_percent < 70 )); then
                (( severity < 2 )) && severity=2
                reasons="${reasons} 多核扩展效率偏低（${efficiency_percent}%），可能受超线程或争用影响;"
            elif (( efficiency_percent < 85 )); then
                (( severity < 1 )) && severity=1
                reasons="${reasons} 多核扩展效率一般（${efficiency_percent}%），常见于开启超线程的虚拟机;"
            fi
        fi
        steal_level=$(awk -v s="${STEAL_PCT:-0}" 'BEGIN { if (s >= 10) print 3; else if (s >= 4) print 2; else print 0 }')
        if (( steal_level == 3 )); then
            (( severity < 3 )) && severity=3
            reasons="${reasons} 宿主机抢占 CPU 严重（steal ${STEAL_PCT}%），高度怀疑超售;"
        elif (( steal_level == 2 )); then
            (( severity < 2 )) && severity=2
            reasons="${reasons} 宿主机 CPU 存在一定抢占（steal ${STEAL_PCT}%）;"
        fi
    else
        missing=1
    fi

    if (( MEMORY_BANDWIDTH > 0 )); then
        mem_gbs=$(awk -v m="$MEMORY_BANDWIDTH" 'BEGIN { printf "%.2f", m / 1024 }')
        if (( MEMORY_BANDWIDTH <= 3 * 1024 )); then
            (( severity < 3 )) && severity=3
            reasons="${reasons} 内存带宽很低（${mem_gbs} GB/s），可能存在明显限速或争用;"
        elif (( MEMORY_BANDWIDTH <= 8 * 1024 )); then
            (( severity < 2 )) && severity=2
            reasons="${reasons} 内存带宽偏低（${mem_gbs} GB/s）;"
        elif (( MEMORY_BANDWIDTH <= 15 * 1024 )); then
            (( severity < 1 )) && severity=1
            reasons="${reasons} 内存带宽 ${mem_gbs} GB/s（普通虚拟机常见水平，低于物理机直通）;"
        fi
    else
        missing=1
    fi

    if (( DISK_READ_OK )); then
        if (( DISK_IOPS_STR <= 1000 )); then
            (( severity < 3 )) && severity=3
            reasons="${reasons} 硬盘随机读很慢（${read_iops_formatted} IOPS），数据库/建站易卡顿;"
        elif (( DISK_IOPS_STR <= 3000 )); then
            (( severity < 2 )) && severity=2
            reasons="${reasons} 硬盘随机读偏慢（${read_iops_formatted} IOPS）;"
        elif (( DISK_IOPS_STR <= 10000 )); then
            (( severity < 1 )) && severity=1
            reasons="${reasons} 硬盘随机读 ${read_iops_formatted} IOPS（入门 SSD 水平）;"
        fi
    else
        missing=1
    fi

    if (( DISK_WRITE_OK )); then
        if (( DISK_WRITE_MBPS <= 50 )); then
            (( severity < 3 )) && severity=3
            reasons="${reasons} 硬盘写入很慢（${write_mbps_formatted} MB/s），存在明显限速;"
        elif (( DISK_WRITE_MBPS <= 200 )); then
            (( severity < 2 )) && severity=2
            reasons="${reasons} 硬盘写入偏慢（${write_mbps_formatted} MB/s）;"
        fi
    else
        missing=1
    fi

    local oversell_level summary_advice cpu_tier disk_tier mem_tier nickname nickname_note
    # 单项分档：3=强悍，2=折中，1=较差，0=缺失
    cpu_tier=0
    if [[ "$CPU_BENCH_OK" -eq 1 ]]; then
        if (( CPU_GB5_SINGLE_EST >= 1600 )); then
            cpu_tier=3
        elif (( CPU_GB5_SINGLE_EST >= 900 )); then
            cpu_tier=2
        else
            cpu_tier=1
        fi
        if (( steal_level == 3 )) || { [[ "$cores" -gt 1 ]] && (( efficiency_percent < 50 )); }; then
            cpu_tier=1
        elif (( cpu_tier == 3 )) && { (( steal_level == 2 )) || { [[ "$cores" -gt 1 ]] && (( efficiency_percent < 70 )); }; }; then
            cpu_tier=2
        fi
    fi

    disk_tier=0
    if (( DISK_READ_OK && DISK_WRITE_OK )); then
        if (( DISK_IOPS_STR > 10000 && DISK_WRITE_MBPS > 500 )); then
            disk_tier=3
        elif (( DISK_IOPS_STR > 3000 && DISK_WRITE_MBPS > 200 )); then
            disk_tier=2
        else
            disk_tier=1
        fi
    elif (( DISK_READ_OK )); then
        if (( DISK_IOPS_STR > 10000 )); then
            disk_tier=3
        elif (( DISK_IOPS_STR > 3000 )); then
            disk_tier=2
        else
            disk_tier=1
        fi
    elif (( DISK_WRITE_OK )); then
        if (( DISK_WRITE_MBPS > 500 )); then
            disk_tier=3
        elif (( DISK_WRITE_MBPS > 200 )); then
            disk_tier=2
        else
            disk_tier=1
        fi
    fi

    mem_tier=0
    if (( MEMORY_BANDWIDTH > 0 )); then
        if (( MEMORY_BANDWIDTH > 15 * 1024 )); then
            mem_tier=3
        elif (( MEMORY_BANDWIDTH > 8 * 1024 )); then
            mem_tier=2
        else
            mem_tier=1
        fi
    fi

    nickname="待定"
    nickname_note="部分关键项目未测得，暂不授予机器称号"
    if (( cpu_tier > 0 && disk_tier > 0 && mem_tier > 0 )); then
        if (( cpu_tier == 1 && disk_tier == 1 && mem_tier == 1 )); then
            nickname="远古巨瘦"
            nickname_note="稀烂货"
        elif (( cpu_tier == 2 && disk_tier == 1 && mem_tier == 1 )); then
            nickname="鸡贼王"
            nickname_note="CPU 折中、硬盘内存差"
        elif (( disk_tier == 3 && cpu_tier < 3 )); then
            nickname="钻舰队长"
            nickname_note="钻石硬盘"
        elif (( disk_tier == 1 )); then
            nickname="石磨盘"
            nickname_note="石头硬盘"
        elif (( cpu_tier == 2 && disk_tier == 2 && mem_tier == 2 )); then
            nickname="半马人"
            nickname_note="CPU、硬盘、内存折中"
        elif (( cpu_tier == 3 && disk_tier == 3 && mem_tier < 3 )); then
            nickname="猎豹"
            nickname_note="CPU、硬盘强悍"
        elif (( cpu_tier == 3 && disk_tier == 3 && mem_tier == 3 )); then
            nickname="牛头人"
            nickname_note="三项都强"
        else
            nickname="混合型"
            nickname_note="CPU、硬盘、内存档位不均衡"
        fi
    fi

    case "$severity" in
        3)
            oversell_level="🔴 高风险：疑似严重超售或硬件/IO 限速明显"
            summary_advice="不建议放高并发或对延迟敏感的生产业务。"
            ;;
        2)
            oversell_level="🟠 中等风险：部分指标偏弱或存在资源争用"
            summary_advice="放轻量站点一般够用，高并发前建议再复测。"
            ;;
        1)
            oversell_level="🟡 轻微折损：整体正常，个别项略低于物理机"
            summary_advice="属于虚拟机常见水平，建站/日常使用基本不受影响。"
            ;;
        *)
            if (( missing )); then
                oversell_level="⚪ 数据不完整，无法得出完整结论"
                summary_advice="部分项目未能完成测试，建议检查依赖或磁盘空间后重跑。"
            else
                oversell_level="🟢 状态优秀：未发现明显超售或限速"
                summary_advice="各项指标充裕，适合生产建站使用。"
            fi
            ;;
    esac

    printf '%s  综合评价 : %s%s\n' "$COLOR_TITLE" "$oversell_level" "$COLOR_RESET"
    printf '%s  机器称号 : %s —— %s%s\n' "$COLOR_TITLE" "$nickname" "$nickname_note" "$COLOR_RESET"
    echo "  使用建议 : $summary_advice"
    if [[ -n "$reasons" ]]; then
        echo "  扣分原因 :"
        printf '%s\n' "$reasons" | tr ';' '\n' | awk 'NF { sub(/^ +/, ""); print "    · " $0 }'
    fi
    (( missing )) && echo "  补充提示 : 部分项目未能完成，综合判断可能不完整。"
    return 0
}

testc() {

    cache_mb=$(echo "$l3_cache" | sed 's/.*\\([0-9]\\+\\) MB.*/\\1/')
    [ -n "$cache_mb" ] || cache_mb=0
    cache_bonus=$(($cache_mb * 20))
    echo "L3 cache $cache_mb"
    #estimate_gb5_from_benchmarks 118 216 531
    #test_cpu_performance
    #test_cpu_multicore_efficiency
}
# ==================== 主函数 ====================
main() {
    install_tools
    detect_virtualization
    test_disk_performance
    test_cpu_performance
    test_memory_bandwidth
    test_interrupt_stability
    #test_network_latency
    assess_overselling

    printf '\n%s检测完成。%s\n' "$COLOR_RESULT" "$COLOR_RESET"
}

# 执行主程序
main "$@"
exit $?

# 下面这段不执行，只给 prepare_cpubench_source 在找不到同目录 cpubench.go 时抽出。
# 和 cpubench.go 保持同一份。同目录有 cpubench.go 时以那个文件为准。
#__CPUBENCH_GO__
// cpubench：五项和建站相关的 CPU 微基准。
// 单核分看 single，并行容量看 multi 和 scale，偷取看 steal_pct。
// 跨机器比较必须用同一个 Go 版本、同一份二进制，重复跑取中位数。
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"math/rand"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var sink uint64

type bench struct {
	name string
	mk   func(seed int64) func() uint64 // 返回“一批工作”，结果为完成的操作数
}

func benchHash(seed int64) func() uint64 {
	keys := make([]string, 50000)
	m := make(map[string]int, len(keys))
	for i := range keys {
		keys[i] = "option_" + strconv.Itoa(i*7919)
		m[keys[i]] = i
	}
	r := rand.New(rand.NewSource(seed))
	return func() uint64 {
		s := 0
		for i := 0; i < 1000; i++ {
			s += m[keys[r.Intn(len(keys))]]
		}
		atomic.AddUint64(&sink, uint64(s))
		return 1000
	}
}

func benchString(_ int64) func() uint64 {
	tpl := strings.Repeat(`<div class="{{cls}}"><a href="{{url}}">{{title}}</a></div>`+"\n", 200)
	return func() uint64 {
		s := strings.ReplaceAll(tpl, "{{cls}}", "post")
		s = strings.ReplaceAll(s, "{{url}}", "/2026/10/hello-world/")
		s = strings.ReplaceAll(s, "{{title}}", "Hello World")
		atomic.AddUint64(&sink, uint64(len(s)+strings.Count(s, "<a ")+strings.Index(s, "World")))
		return 1
	}
}

func benchChase(seed int64) func() uint64 {
	n := 1 << 21 // 8MB，超过常见 L2
	next := make([]int32, n)
	perm := rand.New(rand.NewSource(seed)).Perm(n)
	for i := 0; i < n; i++ { // 构造单一大环，避免提前回到起点
		next[perm[i]] = int32(perm[(i+1)%n])
	}
	p := int32(0)
	return func() uint64 {
		for i := 0; i < 100000; i++ {
			p = next[p]
		}
		atomic.AddUint64(&sink, uint64(p))
		return 100000
	}
}

type post struct {
	ID    int               `json:"id"`
	Title string            `json:"title"`
	Tags  []string          `json:"tags"`
	Meta  map[string]string `json:"meta"`
}

func benchJSON(_ int64) func() uint64 {
	p := post{
		ID:    42,
		Title: "Hello World",
		Tags:  []string{"a", "b", "c", "wordpress"},
		Meta:  map[string]string{"_edit_lock": "1700000000:1", "_thumbnail_id": "123", "views": "9999"},
	}
	return func() uint64 {
		b, _ := json.Marshal(p)
		var q post
		_ = json.Unmarshal(b, &q)
		atomic.AddUint64(&sink, uint64(q.ID+len(b)))
		return 1
	}
}

func benchBranchy(seed int64) func() uint64 {
	alpha := []byte("<>/ab =\"\n")
	r := rand.New(rand.NewSource(seed))
	data := make([]byte, 64*1024)
	for i := range data {
		data[i] = alpha[r.Intn(len(alpha))]
	}
	return func() uint64 {
		state, tags, quotes := 0, 0, 0
		for _, c := range data {
			switch state {
			case 0:
				if c == '<' {
					state = 1
				}
			case 1:
				if c == '>' {
					tags++
					state = 0
				} else if c == '"' {
					state = 2
				}
			case 2:
				if c == '"' {
					quotes++
					state = 1
				}
			}
		}
		atomic.AddUint64(&sink, uint64(tags+quotes))
		return 1
	}
}

var benches = []bench{
	{"hash_lookup", benchHash},
	{"string_render", benchString},
	{"pointer_chase", benchChase},
	{"json_roundtrip", benchJSON},
	{"branchy_parse", benchBranchy},
}

// 准备阶段不计入计时。单线程时把 GOMAXPROCS 收到 1，避免 GC 蹭到别的核。
func run(b bench, threads int, dur time.Duration) float64 {
	if threads < 1 {
		threads = 1
	}
	prev := runtime.GOMAXPROCS(threads)
	defer runtime.GOMAXPROCS(prev)

	var total uint64
	var wg sync.WaitGroup
	start := make(chan struct{})
	ready := make(chan struct{})
	var readyN int64

	for t := 0; t < threads; t++ {
		wg.Add(1)
		go func(seed int64) {
			defer wg.Done()
			runtime.LockOSThread()
			work := b.mk(seed)
			if atomic.AddInt64(&readyN, 1) == int64(threads) {
				close(ready)
			}
			<-start
			t0 := time.Now()
			var ops uint64
			for time.Since(t0) < dur {
				ops += work()
			}
			atomic.AddUint64(&total, ops)
		}(int64(t) + 1)
	}
	<-ready
	close(start)
	wg.Wait()
	runtime.GC()
	return float64(total) / dur.Seconds()
}

func readCPU() (steal, total uint64) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return
	}
	f := strings.Fields(strings.SplitN(string(data), "\n", 2)[0])
	for i := 1; i < len(f) && i <= 8; i++ {
		v, _ := strconv.ParseUint(f[i], 10, 64)
		total += v
		if i == 8 {
			steal = v
		}
	}
	return
}

func meanOf(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}
	var s float64
	for _, x := range xs {
		s += x
	}
	return s / float64(len(xs))
}

func cvRatio(xs []float64) float64 {
	if len(xs) < 2 {
		return 0
	}
	m := meanOf(xs)
	if m == 0 {
		return 0
	}
	var v float64
	for _, x := range xs {
		d := x - m
		v += d * d
	}
	return math.Sqrt(v/float64(len(xs))) / m
}

func stability(secs int) (mean, cv float64) {
	var xs []float64
	for i := 0; i < secs; i++ {
		xs = append(xs, run(benches[1], 1, time.Second))
	}
	return meanOf(xs), cvRatio(xs)
}

func median(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}
	cp := append([]float64(nil), xs...)
	sort.Float64s(cp)
	n := len(cp)
	if n%2 == 1 {
		return cp[n/2]
	}
	return (cp[n/2-1] + cp[n/2]) / 2
}

func geomean(xs []float64) float64 {
	if len(xs) == 0 {
		return 0
	}
	s := 0.0
	for _, x := range xs {
		if x <= 0 {
			return 0
		}
		s += math.Log(x)
	}
	return math.Exp(s / float64(len(xs)))
}

type benchResult struct {
	Single float64 `json:"single"`
	Multi  float64 `json:"multi"`
	Scale  float64 `json:"scale"`
}

func main() {
	d := flag.Duration("d", 2*time.Second, "每项测试时长")
	reps := flag.Int("reps", 1, "重复次数，取中位数")
	stab := flag.Int("stable", 0, "稳定性测试秒数(0 为跳过)")
	asJSON := flag.Bool("json", false, "输出 JSON")
	flag.Parse()
	if *reps < 1 {
		*reps = 1
	}

	n := runtime.NumCPU()
	s0, t0 := readCPU()

	type samples struct {
		single []float64
		multi  []float64
	}
	collected := make(map[string]*samples, len(benches))
	for _, b := range benches {
		collected[b.name] = &samples{}
	}
	repSingleGM := make([]float64, 0, *reps)

	for rep := 0; rep < *reps; rep++ {
		var singles []float64
		for _, b := range benches {
			one := run(b, 1, *d)
			all := run(b, n, *d)
			collected[b.name].single = append(collected[b.name].single, one)
			collected[b.name].multi = append(collected[b.name].multi, all)
			singles = append(singles, one)
		}
		repSingleGM = append(repSingleGM, geomean(singles))
	}

	res := make(map[string]benchResult, len(benches))
	singleMeds := make([]float64, 0, len(benches))
	multiMeds := make([]float64, 0, len(benches))
	for _, b := range benches {
		s := collected[b.name]
		one := median(s.single)
		all := median(s.multi)
		scale := 0.0
		if one > 0 {
			scale = all / one
		}
		res[b.name] = benchResult{Single: one, Multi: all, Scale: scale}
		singleMeds = append(singleMeds, one)
		multiMeds = append(multiMeds, all)
	}

	s1, t1 := readCPU()
	steal := 0.0
	if t1 > t0 {
		steal = float64(s1-s0) / float64(t1-t0) * 100
	}

	singleGM := geomean(singleMeds)
	multiGM := geomean(multiMeds)
	scaleGM := 0.0
	if singleGM > 0 {
		scaleGM = multiGM / singleGM
	}

	out := map[string]interface{}{
		"cpus":           n,
		"go_version":     runtime.Version(),
		"reps":           *reps,
		"duration_sec":   d.Seconds(),
		"steal_pct":      steal,
		"single_geomean": singleGM,
		"multi_geomean":  multiGM,
		"scale_geomean":  scaleGM,
		"single_cv_pct":  cvRatio(repSingleGM) * 100,
		"results":        res,
	}
	if *stab > 0 {
		m, cv := stability(*stab)
		out["stability"] = map[string]float64{"mean_ops": m, "cv_pct": cv * 100}
	}

	if *asJSON {
		buf, _ := json.MarshalIndent(out, "", "  ")
		fmt.Println(string(buf))
		return
	}
	fmt.Printf("CPUs: %d  Go: %s  steal: %.2f%%  reps: %d\n", n, runtime.Version(), steal, *reps)
	for _, b := range benches {
		r := res[b.name]
		fmt.Printf("%-16s single=%12.0f  multi=%12.0f  scale=%.2fx\n", b.name, r.Single, r.Multi, r.Scale)
	}
	fmt.Printf("geomean          single=%12.0f  multi=%12.0f  scale=%.2fx", singleGM, multiGM, scaleGM)
	if *reps > 1 {
		fmt.Printf("  CV=%.2f%%", cvRatio(repSingleGM)*100)
	}
	fmt.Println()
	if s, ok := out["stability"].(map[string]float64); ok {
		fmt.Printf("stability: mean=%.0f ops/s  CV=%.2f%%\n", s["mean_ops"], s["cv_pct"])
	}
}
#__CPUBENCH_END__
