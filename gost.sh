#!/usr/bin/env bash
# 在 Linux 上安装或原地升级 GOST 3。
set -euo pipefail
export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }
case "${1:-}" in
    --help|-h) echo '用法：以 root 运行 bash gost.sh，安装或检查 GOST 3 更新'; exit 0 ;;
esac
(( $# == 0 )) || die '不支持参数，请查看 --help'
[[ $(uname -s) == Linux && $EUID == 0 ]] || die '请在 Linux 上以 root 运行'
binary=/usr/local/bin/gost
config=/etc/gost/gost.yml
unit=/etc/systemd/system/gost.service
api=https://api.github.com/repos/go-gost/gost/releases
download() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 -o "$2" "$1"
}
packages() {
    if has apt-get; then apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
    elif has dnf; then dnf install -y "$@"
    elif has yum; then yum install -y "$@"
    elif has zypper; then zypper --non-interactive install --no-recommends "$@"
    elif has pacman; then pacman -S --needed --noconfirm "$@"
    else die "请安装缺少的依赖：$*"; fi
}
has flock || packages util-linux
exec 9>/run/gost-install.lock
flock -n 9 || die '另一个 GOST 安装进程正在运行'

managed=false
active=false
service_property() {
    local entry
    entry=$(systemctl show -p "$1" gost.service) || return 1
    printf '%s\n' "${entry#*=}"
}
if has systemctl && [[ -d /run/systemd/system ]]; then
    load=$(service_property LoadState)
    case "$load" in
        loaded)
            start=$(service_property ExecStart)
            binary=${start#*path=}; binary=${binary%% ;*}
            [[ $binary == /*/gost && -x $binary ]] || die '无法确定 gost.service 直接使用的程序路径'
            managed=true ;;
        not-found) ;;
        *) die "gost.service 状态为 $load，请检查现有部署" ;;
    esac
fi
if [[ $managed == false && ! -e $binary && ! -L $binary ]] && has gost; then binary=$(command -v gost); fi
existing=false
if [[ -e $binary || -L $binary ]]; then
    binary=$(readlink -e -- "$binary") || die '现有程序的符号链接无效'
    [[ -f $binary && -x $binary ]] || die "现有路径不是可运行的文件：$binary"
    # 只以 root 执行受 root 控制的现有文件。
    path=$binary
    while :; do
        read -r uid mode < <(stat -c '%u %a' -- "$path")
        (( uid == 0 && (8#$mode & 0022) == 0 )) || die "非 root 用户可修改 $path"
        [[ $path != / ]] || break
        path=$(dirname -- "$path")
    done
    existing=true
else
    if [[ ! -d /run/systemd/system ]] || ! has systemctl; then die '首次安装需要正在运行的 systemd'; fi
    for path in /etc/gost "$unit" "$unit.d"; do
        [[ ! -e $path && ! -L $path ]] || die "已有 $path 但找不到 gost 程序，请检查现有部署"
    done
    if getent passwd gost >/dev/null || getent group gost >/dev/null; then die '已有同名的 gost 用户或组，请检查现有部署'; fi
fi

deps=()
has curl || deps+=(curl)
if ! has python3; then
    if has pacman; then deps+=(python); else deps+=(python3); fi
fi
if [[ ! -s /etc/ssl/certs/ca-certificates.crt && ! -s /etc/pki/tls/certs/ca-bundle.crt && ! -s /etc/ssl/ca-bundle.pem ]]; then deps+=(ca-certificates); fi
if (( ${#deps[@]} )); then packages "${deps[@]}"; fi
tmp=$(mktemp -d)
stage=
installing=false
created_user=false
updating=false
cleanup() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [[ $updating == true && ! $binary -ef $stage/previous ]]; then
        if mv -fT -- "$stage/previous" "$binary"; then
            echo '已恢复旧版 GOST。' >&2
            if [[ $active == true ]]; then systemctl reset-failed gost.service; systemctl restart gost.service; fi
        else
            echo "无法恢复旧程序，备份保留在 $stage/previous" >&2
            stage=
        fi
    fi
    if [[ $installing == true ]]; then
        if [[ -f $unit ]]; then systemctl disable --now gost.service; rm -f -- "$unit"; systemctl daemon-reload; fi
        rm -f -- "$binary" "$config"
        if [[ -d /etc/gost ]]; then rmdir /etc/gost; fi
        if [[ $created_user == true ]]; then userdel gost; if getent group gost >/dev/null; then groupdel gost; fi; fi
    fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    rm -rf -- "$tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# 如果 latest 将来指向其他主版本，继续查找 3.x 稳定版。
download "$api/latest" "$tmp/release.json"
tag=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$tmp/release.json")
page=1
while [[ ! $tag =~ ^v3\.[0-9]+\.[0-9]+$ ]]; do
    download "$api?per_page=100&page=$page" "$tmp/releases.json"
    tag=$(python3 - "$tmp/releases.json" <<'PY'
import json, re, sys
releases = json.load(open(sys.argv[1]))
if not releases:
    sys.exit("没有找到 GOST 3 稳定版")
print(next((r["tag_name"] for r in releases if not r["draft"] and not r["prerelease"]
            and re.fullmatch(r"v3\.\d+\.\d+", r["tag_name"])), ""))
PY
)
    ((page+=1))
done
version=${tag#v}
binary_version() {
    local output pattern='^gost v?([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)([[:space:]]|$)'
    output=$("$1" -V 2>&1) && [[ $output =~ $pattern ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}
if [[ $existing == true ]]; then
    old=$(binary_version "$binary") || die "无法识别 $binary -V 的输出"
    [[ $old == 3.* ]] || die "检测到 GOST $old，仅支持 GOST 3 原地升级"
    core=${old%%-*}
    if [[ $old == "$version" ]] || { [[ $core != "$version" ]] && ! printf '%s\n%s\n' "$core" "$version" | sort -VC; }; then
        printf '本机 v%s，上游 %s，无需更新。\n' "$old" "$tag"
        exit 0
    fi
fi

# uname 标识内核架构，当前 Bash 的 ELF 头标识用户空间的位数和字节序。
read -r bits endian < <(od -An -tu1 -j4 -N2 "/proc/$$/exe")
case "$(uname -m):$bits" in
    x86_64:2|amd64:2) arch=amd64 ;;
    x86_64:1|i?86:1) arch=386 ;;
    aarch64:2|arm64:2) arch=arm64 ;;
    aarch64:1|arm64:1|armv8*:1|armv7*:1) arch=armv7 ;;
    armv6*:1) arch=armv6 ;;
    armv5*:1) arch=armv5 ;;
    riscv64:2) arch=riscv64 ;;
    loongarch64:2) arch=loong64 ;;
    s390x:2) arch=s390x ;;
    mips*:1|mips*:2)
        arch=mips; float=softfloat
        if [[ $bits == 2 ]]; then arch=mips64; float=hardfloat; fi
        if [[ $endian == 1 ]]; then arch+=le; fi
        arch+=_$float ;;
    *) die "官方没有适配此 Linux 架构的安装包：$(uname -m) (ELF class $bits)" ;;
esac
deps=()
has tar || deps+=(tar)
has gzip || deps+=(gzip)
if [[ $existing == false ]] && ! has useradd; then
    if has apt-get; then deps+=(passwd)
    elif has pacman || has zypper; then deps+=(shadow)
    else deps+=(shadow-utils); fi
fi
if (( ${#deps[@]} )); then packages "${deps[@]}"; fi
asset=gost_${version}_linux_${arch}.tar.gz
base=https://github.com/go-gost/gost/releases/download/$tag
download "$base/checksums.txt" "$tmp/checksums"
checksum=$(awk -v name="$asset" '$2 == name {print $1}' "$tmp/checksums")
[[ $checksum =~ ^[[:xdigit:]]{64}$ ]] || die "$tag 没有为 $asset 发布 SHA-256"
echo "正在下载并校验 $asset"
download "$base/$asset" "$tmp/archive"
printf '%s  %s\n' "$checksum" "$tmp/archive" | sha256sum --check --status || die '安装包 SHA-256 不匹配'
if [[ ! -d ${binary%/*} ]]; then install -d -m 0755 "${binary%/*}"; fi
stage=$(mktemp -d -- "$(dirname -- "$binary")/.gost-install.XXXXXXXX")
tar -xzOf "$tmp/archive" gost > "$stage/gost"
chmod 0755 "$stage/gost"
[[ $(binary_version "$stage/gost") == "$version" ]] || die '新程序未通过运行和版本检查'

service_ready() {
    local state pid previous='' attempt
    for ((attempt=0; attempt<16; attempt++)); do
        state=$(systemctl is-active gost.service) || true
        pid=$(service_property MainPID)
        if [[ $state == active && $pid =~ ^[1-9][0-9]*$ && $pid == "$previous" ]]; then return 0; fi
        previous=$pid
        sleep 1
    done
    return 1
}
if [[ $existing == true ]]; then
    if [[ $managed == true ]]; then
        state=$(service_property ActiveState)
        case "$state" in active) active=true ;; inactive|failed) ;; *) die "服务状态为 $state，请稍后重试" ;; esac
    fi
    cp --attributes-only --preserve=all -- "$binary" "$stage/gost"
    ln -- "$binary" "$stage/previous"
    updating=true
    mv -fT -- "$stage/gost" "$binary"
    if [[ $active == true ]]; then
        if ! systemctl restart gost.service || ! service_ready; then die '新版服务启动失败'; fi
    fi
    updating=false
    printf '已将 %s 从 v%s 升级到 %s，沿用现有配置。\n' "$binary" "$old" "$tag"
    exit 0
fi

python3 - "$tmp/gost.yml" <<'PY'
import secrets, socket, sys
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
    for _ in range(128):
        port = 20000 + secrets.randbelow(40000)
        try:
            sock.bind(("", port))
            break
        except OSError:
            continue
    else:
        sys.exit("找不到可用的 TCP 端口")
with open(sys.argv[1], "x") as out:
    print(f"""services:
  - name: socks5
    addr: ":{port}"
    handler:
      type: socks5
      auth:
        username: "gost_{secrets.token_hex(6)}"
        password: "{secrets.token_hex(24)}"
      metadata:
        bind: true
    listener:
      type: tcp""", file=out)
PY
installing=true
useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /bin/false gost
created_user=true
install -d -m 0750 -g gost /etc/gost
install -m 0640 -g gost "$tmp/gost.yml" "$config"
mv -T -- "$stage/gost" "$binary"
cat > "$tmp/gost.service" <<'UNIT'
[Unit]
Description=GO Simple Tunnel
After=network.target

[Service]
Type=simple
User=gost
Group=gost
ExecStart=/usr/local/bin/gost -C /etc/gost/gost.yml
Restart=always
RestartSec=3
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
install -m 0644 "$tmp/gost.service" "$unit"
systemctl daemon-reload
systemctl start gost.service
service_ready || die 'gost.service 未成功启动'
port=$(sed -n 's/.*addr: ":\([0-9]*\)"/\1/p' "$config")
python3 - "$port" <<'PY'
import socket, sys
with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5) as sock:
    sock.sendall(b"\x05\x02\x00\x02")
    if sock.recv(2, socket.MSG_WAITALL) != b"\x05\x02":
        sys.exit("SOCKS5 监听未通过用户名密码认证检查")
PY
systemctl enable gost.service
installing=false
printf '已安装 GOST %s，SOCKS5 TCP 端口 %s。查看用户名和密码：sudo cat %s\n' "$tag" "$port" "$config"
