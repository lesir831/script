#!/usr/bin/env bash
# 在使用 systemd 和 glibc 的 Linux 上安装或升级 Snell Server。
set -euo pipefail
export LC_ALL=C
export PATH="$PATH:/usr/sbin:/sbin"
umask 077

release_page=https://kb.nssurge.com/surge-knowledge-base/release-notes/snell.md
binary=/usr/local/bin/snell-server
config_dir=/etc/snell
config=$config_dir/snell-server.conf
unit=/etc/systemd/system/snell.service
port=11807

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }
usage() { echo '用法：sudo bash snell.sh [--port 1-65535]（端口仅用于新装，默认 11807）'; }

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --port) [[ $# == 2 ]] || die '请用 --port 指定一个端口'; port=$2 ;;
    '') [[ $# == 0 ]] || die '参数不能为空' ;;
    *) usage >&2; exit 1 ;;
esac
if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then die '端口必须是 1 到 65535 的整数'; fi
[[ $(uname -s) == Linux ]] || die '仅支持 Linux'
(( EUID == 0 )) || die '请以 root 身份运行，或使用 sudo bash snell.sh'
if [[ ! -d /run/systemd/system ]] || ! has systemctl; then die '需要已启动的 systemd 系统服务管理器'; fi
getconf GNU_LIBC_VERSION >/dev/null 2>&1 || die '官方 Linux 安装包需要 glibc'

os_release=/etc/os-release
[[ -r $os_release ]] || os_release=/usr/lib/os-release
[[ -r $os_release ]] || die '找不到 os-release，无法识别发行版'
# shellcheck disable=SC1090
. "$os_release"
pm=
user_pkg=shadow
ss_pkg=iproute2
cpp_pkg=libstdc++6
for family in "${ID:-}" ${ID_LIKE:-}; do
    case "$family" in
        debian|ubuntu) pm=apt-get; user_pkg=passwd; break ;;
        rhel|fedora|centos|amzn|rocky|almalinux|ol)
            if has dnf; then pm=dnf; else pm=yum; fi
            user_pkg=shadow-utils; ss_pkg=iproute; cpp_pkg=libstdc++; break ;;
        arch|archlinux|manjaro) pm=pacman; cpp_pkg=libstdc++; break ;;
        suse|opensuse*|sles|sled) pm=zypper; break ;;
    esac
done
if [[ -z $pm ]] || ! has "$pm"; then die "不支持的发行版或缺少包管理器：${PRETTY_NAME:-${ID:-未知}}"; fi

machine=$(uname -m)
case "$machine/$(getconf LONG_BIT)" in
    x86_64/64|amd64/64) arch=amd64 ;;
    i?86/32|x86_64/32) arch=i386 ;;
    aarch64/64|arm64/64) arch=aarch64 ;;
    armv7l/32|armv8l/32|aarch64/32|arm64/32) arch=armv7l ;;
    *) die "未识别的 CPU 架构：$machine" ;;
esac
printf '系统：%s，架构：%s，包管理器：%s\n' "${PRETTY_NAME:-$ID}" "$arch" "$pm"

install_packages() {
    printf '正在安装缺少的依赖：%s\n' "$*"
    case "$pm" in
        apt-get) apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" ;;
        dnf|yum) "$pm" install -y "$@" ;;
        pacman) pacman -S --needed --noconfirm "$@" || die 'pacman 安装失败。若软件包数据库缺失或过期，请运行 pacman -Syu 后重试' ;;
        zypper) zypper --non-interactive install --no-recommends "$@" ;;
    esac
}

has flock || install_packages util-linux
exec 9>/run/snell-install.lock
flock -n 9 || die '另一个 Snell 安装进程正在运行'
service=
masked_service=
for name in snell.service snell-server.service; do
    state=$(systemctl show -p LoadState "$name") || true
    case "$state" in
        LoadState=not-found) continue ;;
        LoadState=masked) masked_service=$name; continue ;;
        LoadState=loaded) ;;
        *) die "无法识别 $name 的部署状态（$state）" ;;
    esac
    id=$(systemctl show -p Id "$name")
    id=${id#Id=}
    if [[ -n $service && $service != "$id" ]]; then die '检测到两个独立的 Snell 服务，无法确定升级目标'; fi
    service=$id
done
if [[ -n $service ]]; then
    start=$(systemctl show -p ExecStart "$service")
    binary=${start#*path=}
    binary=${binary%% ;*}
    [[ $binary == /*/snell-server && -f $binary && -x $binary ]] || die "无法从 $service 的 ExecStart 确定 Snell 程序路径"
elif [[ ! -e $binary && ! -L $binary ]] && has snell-server; then
    binary=$(command -v snell-server)
fi
if [[ -z $service && -n $masked_service ]]; then
    [[ -f $binary ]] || die "$masked_service 已屏蔽，找不到可升级的 Snell 程序"
    service=$masked_service
fi

existing=false
if [[ -e $binary || -L $binary ]]; then
    [[ -f $binary && -x $binary ]] || die "已有的 $binary 不是可运行的程序"
    binary=$(readlink -f -- "$binary")
    # 旧程序的 --version 将以 root 运行，且暂存文件与它同目录。
    path=$binary
    while :; do
        read -r owner mode < <(stat -c '%u %a' -- "$path")
        if (( owner != 0 || (8#$mode & 0022) != 0 )); then die "路径 $path 可由非 root 用户更改，无法安全地原地升级"; fi
        [[ $path != / ]] || break
        path=$(dirname -- "$path")
    done
    [[ $(head -c 4 -- "$binary") == $'\177ELF' ]] || die "$binary 不是 Snell 的 ELF 可执行文件"
    existing=true
else
    for path in "$config_dir" "$unit" "$unit.d"; do
        [[ ! -e $path && ! -L $path ]] || die "检测到已有路径 $path，但缺少 Snell 程序，请检查现有部署"
    done
    if getent passwd snell >/dev/null || getent group snell >/dev/null; then die '已有 snell 用户或同名组，请检查现有部署'; fi
fi

deps=()
has curl || deps+=(curl)
has awk || deps+=(gawk)
if [[ ! -s /etc/ssl/certs/ca-certificates.crt && ! -s /etc/pki/tls/certs/ca-bundle.crt && ! -s /etc/ssl/ca-bundle.pem ]]; then
    deps+=(ca-certificates)
    if [[ $pm == zypper ]]; then deps+=(ca-certificates-mozilla); fi
fi
if (( ${#deps[@]} )); then install_packages "${deps[@]}"; fi

tmp=$(mktemp -d)
installing=false
created_user=false
stage=
updating=false
was_active=false
old_listeners=

process_matches_binary() {
    local proc=/proc/${1#MainPID=} target inode
    # 受限容器可能禁止读取其他用户的 /proc/PID/exe，仍可通过 socket 检查服务。
    target=$(readlink -- "$proc/exe") || return 0
    [[ ! $proc/exe -ef $binary ]] || return 0
    # binfmt_misc 运行外架构程序时，exe 指向解释器，原程序记录在 maps 中。
    case "${target##*/}" in qemu-*|rosetta|FEXInterpreter|FEXLoader) ;; *) return 1 ;; esac
    [[ $proc/root$binary -ef $binary ]] || return 1
    inode=$(stat -c %i -- "$binary") || return 1
    awk -v ino="$inode" -v file="$binary" '
        ("i" $5 == "i" ino) && substr($0, index($0, "/")) == file { found=1 }
        END { exit !found }
    ' "$proc/maps"
}

# ss 的进程信息在部分容器中不可见，此时也可按 systemd cgroup 识别监听地址。
service_listeners() {
    local pid group
    pid=$(systemctl show -p MainPID "$service") || return 1
    group=$(systemctl show -p ControlGroup "$service") || return 1
    ss -ltnep | awk -v pid="${pid#MainPID=}" -v cg="${group#ControlGroup=}" '
        (pid+0 > 0 && index($0, "pid=" pid ",")) || (cg != "" && index(" " $0 " ", " cgroup:" cg " ")) { print $4 }
    ' | sort -u
}

service_ready() {
    local attempt current pid last_pid=
    for ((attempt=0; attempt<24; attempt++)); do
        if systemctl is-active --quiet "$service"; then
            pid=$(systemctl show -p MainPID "$service") || return 1
            if [[ $pid =~ ^MainPID=[1-9][0-9]*$ && $pid == "$last_pid" ]] && process_matches_binary "$pid"; then
                if [[ -n $old_listeners ]]; then
                    current=$(service_listeners) || return 1
                    [[ $current != "$old_listeners" ]] || return 0
                elif (( attempt >= 4 )); then
                    return 0
                fi
            fi
            last_pid=$pid
        fi
        sleep 0.25
    done
    return 1
}

cleanup() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ $updating == true && ! $binary -ef $stage/previous ]]; then
        echo '升级失败，正在恢复旧程序。' >&2
        if mv -fT -- "$stage/previous" "$binary"; then
            if [[ $was_active == true ]]; then
                systemctl reset-failed "$service" >/dev/null 2>&1
                if ! systemctl restart "$service" || ! service_ready; then
                    printf '旧程序已恢复，服务未就绪，请查看 journalctl -u %s\n' "$service" >&2
                fi
            fi
        else
            printf '恢复失败，旧程序保存在 %s/previous\n' "$stage" >&2
            stage=
        fi
    fi
    if [[ $installing == true ]]; then
        if [[ -f $unit ]]; then
            systemctl stop snell.service
            systemctl disable snell.service
            rm -f -- "$unit"
            systemctl daemon-reload
        fi
        rm -f -- "$binary" "$config"
        if [[ -d $config_dir ]]; then rmdir -- "$config_dir"; fi
        if [[ $created_user == true ]]; then
            userdel snell
            if getent group snell >/dev/null; then groupdel snell; fi
        fi
    fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    rm -rf -- "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

download() {
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 --retry 2 -o "$2" "$1"
}
binary_version() {
    local report pattern='snell-server[[:space:]]+v([0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.-]*)([[:space:]]|$)'
    report=$("$1" --version 2>&1) || { printf '程序无法运行：%s\n' "$report" >&2; return 1; }
    [[ $report =~ $pattern ]] || { echo '无法识别 snell-server --version 的输出' >&2; return 1; }
    printf '%s\n' "${BASH_REMATCH[1]}"
}
version_key() {
    # GNU sort -V 将 ~ 排在正式版之前，亦能正确排列 beta2、beta10 和多位数版本。
    [[ $1 =~ ^([0-9]+\.[0-9]+\.[0-9]+)(.*)$ ]] || return 1
    local core=${BASH_REMATCH[1]} suffix=${BASH_REMATCH[2]}
    suffix=${suffix#[-.]}
    printf '%s%s\n' "$core" "${suffix:+~$suffix}"
}
download "$release_page" "$tmp/releases.md" || die "无法读取官方发布页 $release_page"
# 只读页首的当期下载块。发布说明中的链接可能指向已经停止提供的架构。
release_urls=$(awk '
    /^##[[:space:]]+Release Notes/ || (found && /^```/) { exit }
    { sub(/[[:space:]]+$/, "") }
    /^https:\/\/dl\.nssurge\.com\/snell\/snell-server-v[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.-]*-linux-[a-z0-9_]+\.zip$/ { print; found=1 }
' "$tmp/releases.md")
[[ -n $release_urls ]] || die "发布页中找不到当期 Linux 下载列表：$release_page"
first_url=${release_urls%%$'\n'*}
version=${first_url##*/snell-server-v}
version=${version%-linux-*}
if [[ $existing == true ]]; then
    installed=$(binary_version "$binary") || die "无法判断 $binary 的现有版本"
    old_key=$(version_key "$installed")
    new_key=$(version_key "$version")
    if [[ $old_key == "$new_key" ]]; then
        printf '已是官网当前版本 v%s。\n' "$installed"
        exit 0
    fi
    if ! printf '%s\n%s\n' "$old_key" "$new_key" | sort -V -C; then
        printf '已安装 v%s，高于官网当前版本 v%s，保留现有版本。\n' "$installed" "$version"
        exit 0
    fi
    printf '准备升级 Snell v%s → v%s，沿用现有配置。\n' "$installed" "$version"
fi
url=
while IFS= read -r candidate; do
    if [[ $candidate == */snell-server-v"$version"-linux-"$arch".zip ]]; then url=$candidate; break; fi
done <<< "$release_urls"
[[ -n $url ]] || die "官方当前版本 v$version 未提供 Linux $arch 安装包：$release_page"
deps=()
if ! has unzip && ! has bsdtar; then deps+=(unzip); fi
if [[ $existing == false || -n $service ]] && ! has ss; then deps+=("$ss_pkg"); fi
if [[ $existing == false ]] && ! has useradd; then deps+=("$user_pkg"); fi
if (( ${#deps[@]} )); then install_packages "${deps[@]}"; fi
printf '下载 Snell Server v%s：%s\n' "$version" "$url"
download "$url" "$tmp/server.zip" || die '下载官方安装包失败'
if has unzip; then
    extract=(unzip -p "$tmp/server.zip")
else
    extract=(bsdtar -xOf "$tmp/server.zip")
fi
"${extract[@]}" snell-server > "$tmp/snell-server" || die '安装包损坏或缺少 snell-server'

if [[ $existing == true ]]; then
    # 在目标文件系统预检新版本，保留文件属主、模式、ACL 和文件能力。
    stage=$(mktemp -d -- "$(dirname -- "$binary")/.snell-update.XXXXXXXX")
    candidate=$stage/snell-server
    install -m 0755 "$tmp/snell-server" "$candidate"
    cp --attributes-only --preserve=all -- "$binary" "$candidate"
else
    occupied=$(ss -4ltn "sport = :$port" | awk 'NR > 1')
    [[ -z $occupied ]] || die "TCP 端口 $port 已被占用"
    installing=true
    install -D -m 0755 "$tmp/snell-server" "$binary"
    candidate=$binary
fi
if ldd "$candidate" 2>&1 | grep -E '(libstdc\+\+\.so\.6|libgcc_s\.so\.1) => not found' >/dev/null; then
    install_packages "$cpp_pkg"
fi
candidate_version=$(binary_version "$candidate") || die '下载的程序无法通过版本检查'
[[ $candidate_version == "$version" ]] || die "下载的程序 v$candidate_version 与发布页 v$version 不符"

if [[ $existing == true ]]; then
    if [[ -n $service ]]; then
        state=$(systemctl show -p ActiveState "$service")
        case "$state" in
            ActiveState=active)
                [[ $service != "$masked_service" ]] || die "运行中的 $service 已屏蔽，无法在升级后重启"
                pid=$(systemctl show -p MainPID "$service")
                [[ $pid =~ ^MainPID=[1-9][0-9]*$ ]] || die "$service 没有可验证的主进程"
                process_matches_binary "$pid" || die "$service 正在运行的文件与 $binary 不一致，请检查服务路径"
                was_active=true
                old_listeners=$(service_listeners) ;;
            ActiveState=inactive|ActiveState=failed) ;;
            *) die "服务状态正在变化（$state），请稍后重试" ;;
        esac
    fi
    ln -- "$binary" "$stage/previous"
    updating=true
    mv -fT -- "$candidate" "$binary"
    if [[ $was_active == true ]]; then
        if ! systemctl restart "$service" || ! service_ready; then
            die "新版服务启动或监听检查失败，请查看 journalctl -u $service"
        fi
    fi
    updating=false
    printf 'Snell 已从 v%s 升级到 v%s。\n' "$installed" "$version"
    if [[ $was_active == true ]]; then
        printf '已重启 %s。\n' "$service"
    elif [[ -n $service ]]; then
        printf '%s 保持原来的停止状态，配置将在下次启动时验证。\n' "$service"
    else
        echo '已更新独立程序文件；如由其他进程管理器运行，请通过该管理器重启。'
    fi
    if [[ ${installed%%.*} != "${version%%.*}" ]]; then
        printf '请同步 Surge 节点的协议版本 version=%s。\n' "${version%%.*}"
        if [[ ${version%%.*} == 6 ]]; then echo 'Snell v6 节点请移除旧的 obfs 参数。'; fi
    fi
    exit 0
fi

useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /bin/false snell
created_user=true
install -d -m 0750 -g snell "$config_dir"
psk=$(od -An -N 24 -tx1 /dev/urandom | tr -d '[:space:]')
[[ ${#psk} == 48 ]] || die '随机密钥生成失败'
printf '[snell-server]\nlisten = 0.0.0.0:%s\npsk = %s\nipv6 = false\n' "$port" "$psk" > "$tmp/config"
install -m 0640 -g snell "$tmp/config" "$config"

cat > "$tmp/snell.service" <<EOF
[Unit]
Description=Snell Proxy Service
After=network.target

[Service]
Type=simple
User=snell
ExecStart=$binary -c $config
LimitNOFILE=32768
NoNewPrivileges=true
Restart=on-failure
RestartSec=5s
EOF
unprivileged_port=1024
if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
    read -r unprivileged_port < /proc/sys/net/ipv4/ip_unprivileged_port_start
fi
if (( port < unprivileged_port )); then echo 'AmbientCapabilities=CAP_NET_BIND_SERVICE' >> "$tmp/snell.service"; fi
printf '\n[Install]\nWantedBy=multi-user.target\n' >> "$tmp/snell.service"
install -m 0644 "$tmp/snell.service" "$unit"
systemctl daemon-reload
systemctl start snell.service
# Type=simple 可能在绑定端口前显示 active；核对 socket 属主也适用于隐藏进程信息的容器。
service_uid=$(id -u snell)
ready=false
for ((attempt=0; attempt<20; attempt++)); do
    if ss -4ltne "sport = :$port" | grep -E "(^|[[:space:]])uid:$service_uid([[:space:]]|$)" >/dev/null; then
        ready=true; break
    fi
    sleep 0.25
done
if [[ $ready == false ]] || ! systemctl is-active --quiet snell.service; then
    die '服务未成功监听，请查看 journalctl -u snell.service'
fi
systemctl enable snell.service
installing=false
printf '已启动 Snell v%s 并设置开机自启，监听 0.0.0.0:%s。\n' "$version" "$port"
printf '查看连接密钥：sudo cat %s\n' "$config"
printf 'Surge 节点：Snell = snell, 服务器地址, %s, psk=配置中的密钥, version=%s\n' "$port" "${version%%.*}"
