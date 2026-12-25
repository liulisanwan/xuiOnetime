# xuiOnetime

3x-ui IPv4 双节点部署脚本。

在已经运行 3x-ui 的 Linux 服务器上执行 `deploy.sh`，为 v2rayN 生成一条含两个 IPv4 节点的订阅。两个节点直连服务器的公网 IPv4，SNI 使用你自己的证书域名。

| 节点 | 对外端口 | 配置 |
| --- | --- | --- |
| VLESS + REALITY | TCP 443 | TCP、XTLS Vision，使用本机 HTTPS 订阅服务作为 REALITY 目标 |
| Hysteria 2 | 16 个连续 UDP 端口 | 随机选择起始端口，客户端按区间跳跃，默认间隔 30 秒 |

## 在服务器运行

下载本仓库的 `deploy.sh` 到服务器。如果已使用 root 登录，可省略命令里的 `sudo`。脚本是单文件，可单独复制。以下命令也会在服务器上安装 Git（若尚未安装）。

```bash
curl -fL https://raw.githubusercontent.com/liulisanwan/xuiOnetime/main/deploy.sh -o deploy.sh && sudo bash deploy.sh --install-git
```

不需要安装 Git 时，执行 `sudo bash deploy.sh` 即可。终端最后一行会显示私有订阅地址。把它复制到 v2rayN 的「订阅分组设置」中，然后更新订阅。订阅地址和节点凭据仅供订阅使用者保存。

### 运行条件

- Linux 上已安装并正在运行的 **3x-ui** 和支持 Hysteria 2 的 Xray。脚本按 **3x-ui 3.12.x / 3.13.x** 的 SQLite 和 API 结构编写。默认数据库为 `/etc/x-ui/x-ui.db`。
- 面板已启用 HTTPS（`webCertFile` 指向实际使用的证书），监听通配地址或回环地址。脚本在发送令牌前比对本机面板证书。已启用 3x-ui 的 **HTTPS 订阅服务**。订阅服务须能通过本机 `127.0.0.1` 访问，使用受系统信任且匹配 SNI 的证书，并支持 TLS 1.3。订阅域名需指向可访问订阅服务的入口。
- 服务器具有公网 IPv4，或已为该地址配置到服务器的端口映射。TCP 443 和所选 UDP 范围需可用。云安全组、主机防火墙和 NAT 应允许这些入站端口；订阅地址对应的 HTTPS 端口也需要可达。
- 使用 root 权限执行。脚本使用 Python 3.8 或更高版本的标准库；缺少 Python 时会尝试通过发行版软件包管理器安装。

### 指定域名、IP 或 UDP 范围

如果证书含多个域名、有多个公网 IP 或需要提前配置安全组，可以明确指定参数。替换下列域名和 IPv4 占位符。

```bash
sudo bash deploy.sh --domain '你的证书域名' --ipv4 '你的公网IPv4' --hy2-port 28000
```

上述命令的 UDP 范围是 `28000–28015`。随机模式下终端会显示本次分配的范围。使用 `--db /路径/x-ui.db` 可指定数据库，`--xray /路径/xray` 可指定 Xray 可执行文件。

## 预览和复用

```bash
sudo bash deploy.sh --dry-run
bash deploy.sh --help
```

重复运行时，脚本会识别它创建的入站，核对配置并复用订阅。已有服务占用 443、UDP 范围冲突或受管配置与预期不一致时，脚本会报告冲突。随机端口的预览值可能与正式部署不同；需要固定范围时，两次使用同一个 `--hy2-port`。

## 配置会写到哪里

脚本从本机 SQLite 读取面板设置，通过本机面板 API 创建两个入站，给 REALITY 客户端的订阅附加本机 Hy2 链接。15 个额外 UDP 监听器把流量送到同一个 Hy2 端口。这些监听器和专用路由写入 3x-ui 的 Xray 模板，只将对应 UDP 流量转发到本机指定端口。修改配置时可能触发 Xray 重启。

脚本优先使用环境变量 `XUI_API_TOKEN` 或安装器在数据库目录下保存的 `install-result.env`。若没有可用的安装器令牌，会在备份后向 `api_tokens` 表创建一个 15 分钟有效的临时凭据，退出时移除这一条记录。`--dry-run` 不创建令牌。

脚本在写入部署配置前使用 SQLite 在线备份，并输出备份路径。可用 `--backup-dir /私有备份目录` 指定位置。部署或校验失败时，脚本尝试撤回本次变更。若需从快照恢复，请先停止面板、保留现场数据库及其 WAL 文件，再按该版本 3x-ui 的备份恢复流程操作。快照包含面板和节点的私密数据，请保存在服务器上。

部署成功前会校验 v2rayN 订阅中的协议、地址和凭据，并检查本机监听端口。公网访问还取决于 DNS、防火墙和上游网络。

参考 [3x-ui](https://github.com/MHSanaei/3x-ui)、[Xray-core](https://github.com/XTLS/Xray-core) 和 [Hysteria 2 端口跳跃说明](https://v2.hysteria.network/docs/advanced/Port-Hopping/)。
