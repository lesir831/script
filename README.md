# script

## 一键运行

在目标 Linux 服务器的终端中，按需运行其中一条命令。

**Docker Engine 和 Compose**（Debian，使用 root）。运行后输入 `1` 选择清华镜像，或输入 `2` 选择 Docker 官方源。

```bash
curl -fSSL https://s.lesir.cc/docker | bash
```

**Snell Server**（使用 systemd 和 glibc 的 Linux，使用 root）。同一条命令可用于首次安装和升级。

```bash
curl -fSSL https://s.lesir.cc/snell | bash
```

**Zsh 和 Oh My Zsh**（支持 APT、DNF 或 YUM）。请用需要配置 Zsh 的用户运行，普通用户需要 sudo 权限。

```bash
curl -fSSL https://s.lesir.cc/zsh | bash
```

**GOST 3 SOCKS5**（首次安装需要 systemd，以 root 运行）。每次查询上游最新的 3.x 稳定版，并校验当前 CPU 架构对应安装包的 SHA-256。

```bash
curl -fSSL https://s.lesir.cc/gost | bash
```

首次安装会生成随机的用户名、密码和 TCP 端口，监听所有地址并启用 SOCKS5 BIND。用 `sudo cat /etc/gost/gost.yaml` 查看连接信息，用 `systemctl status gost` 查看服务。旧安装的配置路径可通过 `systemctl cat gost` 查看 `ExecStart` 的 `-C` 参数。从公网连接时，请在防火墙和云安全组放行生成的 TCP 端口。

再次运行时，仅当本机 GOST 3 版本较旧才替换程序。升级保留配置、端口、凭据和 systemd 单元。已运行的服务会重启以加载新版，启动检查失败时回滚；已停止的服务保持停止。独立安装的程序更新后，由原来的进程管理器重启。

## 一键安装或升级 Snell Server

在使用 systemd 和 glibc 的 Linux 服务器上，从仓库目录运行：

```bash
sudo bash ./snell.sh
```

默认监听 `0.0.0.0:11807`。要更改端口，在首次安装时运行 `sudo bash ./snell.sh --port 443`。

脚本根据发行版，通过 APT、DNF、YUM、pacman 或 Zypper 补齐依赖，再从 Surge 官方发布页顶部的下载列表选择本机架构对应的安装包。该列表可能包含 Beta 版本。当期缺少对应架构时，脚本会提示并退出。[官方发布页](https://kb.nssurge.com/surge-knowledge-base/release-notes/snell)

安装成功后，`snell.service` 会以专用用户运行并随系统启动。用 `sudo cat /etc/snell/snell-server.conf` 查看本机随机生成的 PSK，将服务器地址、端口和 PSK 填入脚本输出的 Surge 节点模板。从公网连接时，请在服务器防火墙和云安全组放行所选 TCP 端口。

```bash
systemctl status snell.service       # 查看状态
sudo journalctl -u snell -n 50       # 查看最近的日志
sudo systemctl stop snell.service    # 停止
sudo systemctl start snell.service   # 启动
```

### 升级已有安装

再次运行 `sudo bash ./snell.sh` 即可检查更新。脚本读取已安装程序的版本，仅在官网版本更高时下载并替换可执行文件。版本相同或本机版本更高时，程序和服务进程保持原状。

脚本支持本仓库创建的 `snell.service`、教程中位于 `/lib/systemd/system` 的单元，以及直接运行 `snell-server` 的 `snell-server.service`。升级保留原端口、PSK、配置文件、systemd 单元和开机自启设置。`--port` 仅用于新装。

升级正在运行的服务会短暂中断连接。脚本会在替换前保留旧程序，重启后检查服务和原先可识别的 TCP 监听地址；启动或监听检查失败时，自动换回旧程序并重启服务。已停止的服务保持停止，配置会在下次启动时验证。对于单独安装的可执行文件，脚本更新程序文件，由原进程管理器负责重新启动。

从 v4 或 v5 升至 v6 后，请将 Surge 节点改为 `version=6`，并移除旧的 `obfs` 参数。[Surge 客户端配置说明](https://manual.nssurge.com/policies/snell.html)
