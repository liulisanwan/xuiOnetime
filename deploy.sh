#!/usr/bin/env bash
# Run this file on the Linux host running 3x-ui.
set -euo pipefail
umask 077

install_git=false
preview=false
help=false
python_args=()
for arg in "$@"; do
    case "$arg" in
        --install-git) install_git=true ;;
        --dry-run) preview=true; python_args+=("$arg") ;;
        -h|--help) help=true; python_args+=("$arg") ;;
        *) python_args+=("$arg") ;;
    esac
done

if "$help"; then
    printf '%s\n' '用法：sudo bash deploy.sh [--install-git] [下列部署选项]' \
        '--install-git  同时使用发行版软件包安装 Git（已安装时跳过）。'
    if ! command -v python3 >/dev/null; then
        printf '%s\n' '部署可选参数包括 --domain 域名、--ipv4 公网IPv4、--db 数据库路径和 --dry-run。'
        exit 0
    fi
else
    if [[ "$(uname -s)" != Linux ]]; then
        printf '%s\n' '请在运行 3x-ui 的 Linux 服务器上执行此脚本。' >&2
        exit 1
    fi
    if (( EUID != 0 )); then
        printf '%s\n' '请以 root 运行，例如 sudo bash deploy.sh。' >&2
        exit 1
    fi
    packages=()
    if ! command -v python3 >/dev/null; then packages+=(python3); fi
    if "$install_git" && ! command -v git >/dev/null; then packages+=(git); fi
    if (( ${#packages[@]} )); then
        if "$preview"; then
            printf '预览模式不会安装软件包。缺少：%s\n' "${packages[*]}" >&2
            command -v python3 >/dev/null || exit 1
        elif command -v apt-get >/dev/null; then
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
        elif command -v dnf >/dev/null; then
            dnf install -y "${packages[@]}"
        elif command -v yum >/dev/null; then
            yum install -y "${packages[@]}"
        elif command -v apk >/dev/null; then
            apk add --no-cache "${packages[@]}"
        else
            printf '请先用发行版的软件包管理器安装：%s\n' "${packages[*]}" >&2
            exit 1
        fi
    fi
    if "$install_git" && command -v git >/dev/null; then git --version; fi
fi

if ! python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
    printf '%s\n' '需要 Python 3.8 或更高版本。' >&2
    exit 1
fi

exec python3 -I - "${python_args[@]}" <<'XUI_DEPLOY_PYTHON'
"""在本机 3x-ui 上部署两个 IPv4 节点并输出 v2rayN 订阅。"""
from __future__ import annotations

# Local panel access and SQLite backup
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import secrets
import socket
import sqlite3
import ssl
import stat
import tempfile
import time
from contextlib import closing
from pathlib import Path
from urllib.parse import urlencode


class LocalError(RuntimeError):
    """An error suitable for the operator's terminal."""


def _installer_token(path):
    """Read only the installer's ASCII token assignment, never evaluate the file."""
    try:
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        fd = os.open(str(path), flags)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0
                or info.st_mode & 0o077 or info.st_size > 65536):
            return None
        match = re.search(rb"^XUI_API_TOKEN=([A-Za-z0-9_-]+)\r?$", source.read(65537), re.M)
    return match.group(1).decode("ascii") if match else None


def _panel_address(settings):
    listen = settings.get("webListen") or "0.0.0.0"
    if listen == "localhost":
        return "127.0.0.1"
    try:
        address = ipaddress.ip_address(listen.strip("[]"))
    except ValueError:
        raise LocalError("面板监听地址必须允许本机回环连接。") from None
    if address.is_unspecified:
        return "::1" if address.version == 6 else "127.0.0.1"
    if not address.is_loopback:
        raise LocalError("面板请监听回环或通配地址，以便通过本机 API 访问。")
    return str(address)


def _leaf_pin(path):
    try:
        with open(path, "rb") as source:
            content = source.read(1024 * 1024)
        match = re.search(rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", content, re.S)
        if match:
            return ssl.PEM_cert_to_DER_cert(match.group().decode("ascii"))
    except (OSError, ValueError) as exc:
        raise LocalError("无法读取面板的 webCertFile 证书。") from exc
    raise LocalError("webCertFile 中缺少 PEM 证书。")


class PanelSession:
    """Use as a context manager. Dry runs use settings and inbounds() offline."""

    def __init__(self, db_path, *, dry_run=False, token=None, backup_dir=None):
        self.path = Path(db_path).resolve()
        self.dry_run = dry_run
        self.backup_dir = Path(backup_dir) if backup_dir else self.path.parent / "ipv4-node-backups"
        self._provided = token or os.environ.get("XUI_API_TOKEN")
        self._db = None
        self._token = None
        self._temporary = None
        self._backup = None

    def _connect(self, mode="ro"):
        con = sqlite3.connect(self.path.as_uri() + "?mode=" + mode, uri=True, timeout=10)
        con.row_factory = sqlite3.Row
        return con

    def __enter__(self):
        try:
            self._db = self._connect()
            # Upstream GetSetting uses First(id) for a duplicated key.
            self.settings = {}
            for row in self._db.execute("SELECT key, value FROM settings ORDER BY id"):
                self.settings.setdefault(row[0], row[1] or "")
        except sqlite3.Error:
            if self._db is not None:
                self._db.close()
            raise LocalError("无法读取本机 3x-ui SQLite 设置，请检查 --db。") from None
        return self

    def __exit__(self, exc_type, exc, tb):
        try:
            if self._temporary:
                with closing(self._connect("rw")) as con, con:
                    con.execute("DELETE FROM api_tokens WHERE name = ? AND token = ?", self._temporary)
        except sqlite3.Error:
            raise LocalError("临时 API 令牌未能清理，令牌将在创建后 15 分钟失效。") from None
        finally:
            self._db.close()
            self._token = self._provided = self._temporary = None

    def inbounds(self):
        """Local rows for port/tag checks. No calls to the global client API."""
        result = []
        try:
            for row in self._db.execute("SELECT * FROM inbounds ORDER BY id"):
                item = {}
                for column in row.keys():
                    name = re.sub(r"_([a-z])", lambda m: m.group(1).upper(), column)
                    value = row[column]
                    if column in ("settings", "stream_settings", "sniffing"):
                        value = json.loads(value) if value else {}
                    elif column in ("enable", "exclude_from_sub", "disable_flow"):
                        value = bool(value)
                    item[name] = value
                result.append(item)
        except (sqlite3.Error, ValueError):
            raise LocalError("无法读取入站配置，请检查数据库和配置格式。") from None
        return result

    def backup(self):
        """Create one private, integrity-checked online snapshot per session."""
        if self.dry_run:
            raise LocalError("预览模式禁止创建备份。")
        if self._backup:
            return self._backup
        self.backup_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        folder = self.backup_dir.stat()
        if os.name == "posix" and (folder.st_uid != os.geteuid() or folder.st_mode & 0o022):
            raise LocalError("备份目录需要归当前用户所有，且只有该用户可写。")
        fd, dest = tempfile.mkstemp(prefix=time.strftime("x-ui-%Y%m%d-%H%M%S-"),
                                    suffix=".db", dir=str(self.backup_dir))
        os.close(fd)
        path = Path(dest)
        try:
            with closing(sqlite3.connect(dest)) as target:
                self._db.backup(target, pages=256)
                if target.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                    raise LocalError("SQLite 备份完整性检查失败。")
        except BaseException:
            path.unlink()
            raise
        self._backup = path
        return path

    def _authorized(self, value):
        if not value or not value.isascii() or not value.isprintable():
            return False
        digest = hashlib.sha256(value.encode("ascii")).hexdigest()
        return self._db.execute(
            "SELECT 1 FROM api_tokens WHERE token = ? AND enabled = 1 AND scope = 'admin' "
            "AND (expires_at = 0 OR expires_at > ?) LIMIT 1",
            (digest, int(time.time() * 1000)),
        ).fetchone() is not None

    def _credential(self):
        if self._token:
            return self._token
        try:
            if self._provided:
                if not self._authorized(self._provided):
                    raise LocalError("XUI_API_TOKEN 与本机数据库中的有效 admin 令牌不匹配。")
                self._token = self._provided
            else:
                token = _installer_token(self.path.parent / "install-result.env")
                if self._authorized(token):
                    self._token = token
                else:
                    # Upstream stores only lowercase SHA-256, checks the expiry in
                    # Unix milliseconds on every request, and has no token cache.
                    # A single expiring row avoids rotating the CLI's fallback slot.
                    self.backup()
                    token = secrets.token_urlsafe(36)
                    name = "ipv4-nodes-" + secrets.token_hex(12)
                    digest = hashlib.sha256(token.encode("ascii")).hexdigest()
                    now = time.time()
                    with closing(self._connect("rw")) as con, con:
                        con.execute(
                            "INSERT INTO api_tokens(name, token, enabled, created_at, scope, expires_at) "
                            "VALUES(?, ?, 1, ?, 'admin', ?)",
                            (name, digest, int(now), int((now + 900) * 1000)),
                        )
                        self._temporary = (name, digest)
                    self._token = token
        except sqlite3.Error:
            raise LocalError("无法使用面板令牌表，请检查 3x-ui 版本和 SQLite 权限。") from None
        return self._token

    def request(self, method, path, payload=None, *, form=False):
        """Return a 3x-ui success envelope. Redirects and proxies are never followed."""
        if self.dry_run:
            raise LocalError("预览模式禁止调用面板 API。")
        if not path.startswith("/panel/api/") or any(c in path for c in "\r\n#"):
            raise LocalError("面板 API 路径无效。")
        cert = self.settings.get("webCertFile")
        if not cert:
            raise LocalError("请为本机 3x-ui 面板配置 HTTPS 证书（webCertFile）。")
        pinned = _leaf_pin(cert)
        address = _panel_address(self.settings)
        host = self.settings.get("webDomain") or address
        port = int(os.environ.get("XUI_PORT") or self.settings.get("webPort") or "2053")
        base = self.settings.get("webBasePath") or "/"
        endpoint = "/" + base.strip("/") + path if base.strip("/") else path
        if not re.fullmatch(r"[A-Za-z0-9:.\-]+", host) or not 1 <= port <= 65535:
            raise LocalError("面板域名或端口无效。")
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        # Trust precisely the installed leaf. This also supports self-signed/IP
        # certificates. Verify the peer before sending any HTTP headers.
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        authority = ("[" + host + "]" if ":" in host else host) + ":" + str(port)
        headers = {"Host": authority, "Accept": "application/json"}
        body = None
        if payload is not None:
            body = (urlencode(payload) if form else json.dumps(payload)).encode("utf-8")
            headers["Content-Type"] = "application/x-www-form-urlencoded" if form else "application/json"
        with closing(http.client.HTTPConnection(address, port, timeout=20)) as conn:
            try:
                with socket.create_connection((address, port), timeout=20) as raw:
                    conn.sock = context.wrap_socket(raw, server_hostname=host)
                    if not hmac.compare_digest(conn.sock.getpeercert(binary_form=True), pinned):
                        raise LocalError("本机面板证书与 webCertFile 不匹配。")
                    headers["Authorization"] = "Bearer " + self._credential()
                    conn.request(method, endpoint, body=body, headers=headers)
                    response = conn.getresponse()
                    if response.status != 200:
                        raise LocalError("本机面板 API 返回 HTTP %d。" % response.status)
                    content = response.read(64 * 1024 * 1024 + 1)
            except (OSError, http.client.HTTPException):
                raise LocalError("无法与本机 HTTPS 面板通信，请检查监听地址、端口和证书。") from None
        try:
            if len(content) > 64 * 1024 * 1024:
                raise ValueError
            parsed = json.loads(content)
        except (UnicodeError, ValueError):
            raise LocalError("面板 API 未返回可处理的 JSON。") from None
        if not isinstance(parsed, dict) or parsed.get("success") is not True:
            # Server errors may quote request fields containing credentials.
            raise LocalError("面板 API 未完成请求，请检查 3x-ui 日志。")
        return parsed


# Deployment and verification
import argparse
import base64
import copy
import errno
import http.client
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlsplit



REAL = "xui-ipv4-reality"
HY2 = "xui-ipv4-hy2"
FORWARD = "xui-ipv4-hy2-loopback"
HOP_COUNT = 16
FLOW = "xtls-rprx-vision"
MAX_BODY = 2 * 1024 * 1024


def require(ok, message):
    if not ok:
        raise LocalError(message)


def obj(value):
    return json.loads(value) if isinstance(value, str) else value


def api(panel, method, path, payload=None, **kwargs):
    return panel.request(method, "/panel/api/" + path, payload, **kwargs).get("obj")


def public_ipv4(value):
    try:
        ip = ipaddress.IPv4Address(value)
    except (ValueError, TypeError):
        return None
    return str(ip) if ip.is_global and not ip.is_multicast else None


def local_ipv4():
    # A NAT host can use --ipv4 with its public ingress address.
    path = shutil.which("ip")
    if path:
        proc = subprocess.run([path, "-j", "-4", "addr", "show", "scope", "global"],
                              capture_output=True, timeout=5)
        if proc.returncode == 0:
            found = {public_ipv4(a.get("local")) for iface in json.loads(proc.stdout)
                     for a in iface.get("addr_info", [])} - {None}
            if len(found) == 1:
                return found.pop()
    return None


def dns_name(value):
    value = (value or "").rstrip(".").lower()
    labels = value.split(".")
    if len(labels) < 2 or len(value) > 253 or labels[-1].isdigit():
        return None
    pattern = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    return value if all(re.fullmatch(pattern, label) for label in labels) else None


def subscription_options(settings, override):
    require(settings.get("subEnable", "true").lower() == "true",
            "请先在 3x-ui 中启用订阅服务。")
    cert, key = settings.get("subCertFile"), settings.get("subKeyFile")
    require(cert and key and Path(cert).is_file() and Path(key).is_file(),
            "请先给订阅服务配置本机可读的完整 TLS 证书链和私钥。")
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=lambda: "")
    candidates = [settings.get("subDomain"), settings.get("webDomain"), Path(cert).parent.name]
    # CPython's local PEM decoder avoids shell commands and never reads the key.
    try:
        names = [v for k, v in ssl._ssl._test_decode_cert(cert).get("subjectAltName", ())
                 if k == "DNS" and dns_name(v)]
    except (AttributeError, ValueError, ssl.SSLError):
        names = []
    if len(names) == 1:
        candidates += names
    domain = dns_name(override) if override else next((dns_name(c) for c in candidates if dns_name(c)), None)
    require(domain, "无法确定证书域名，请使用 --domain example.com。")
    port = int(settings.get("subPort", 2096))
    require(1 <= port <= 65535 and port != 443, "订阅 TLS 后端端口必须与 REALITY 的 443 不同。")
    path = settings.get("subPath", "/sub/").rstrip("/") + "/"
    require(path.startswith("/") and not path.startswith("//") and not re.search(r"[?#\s]", path),
            "订阅路径格式无效，请检查 3x-ui 的 subPath。")
    # Connect strictly to loopback while validating the real certificate name.
    try:
        with tls_socket(domain, port):
            pass
    except OSError as error:
        raise LocalError("请检查 127.0.0.1:%d 的订阅服务、TLS 1.3 和 %s 的证书链：%s" %
                         (port, domain, error)) from error
    return domain, port, path, cert, key


def tls_socket(domain, port):
    ctx = ssl.create_default_context()
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["http/1.1"])
    sock = socket.create_connection(("127.0.0.1", port), timeout=6)
    try:
        return ctx.wrap_socket(sock, server_hostname=domain)
    except BaseException:
        sock.close()
        raise


def local_subscription(domain, port, path):
    with tls_socket(domain, port) as sock:
        sock.sendall(("GET " + path + " HTTP/1.1\r\nHost: " + domain + ":" + str(port) +
                      "\r\nUser-Agent: v2rayN/7.0\r\nAccept: */*\r\nConnection: close\r\n\r\n").encode("ascii"))
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            require(response.status == 200, "本机 v2rayN 订阅请求返回 HTTP %d。" % response.status)
            body = response.read(MAX_BODY + 1)
    require(len(body) <= MAX_BODY, "订阅响应过大。")
    if b"://" not in body:
        compact = b"".join(body.split())
        body = base64.b64decode(compact + b"=" * (-len(compact) % 4), altchars=b"-_", validate=True)
    return [line.strip() for line in body.decode().splitlines() if line.strip()]


def in_use(port, sock_type):
    with socket.socket(socket.AF_INET, sock_type) as sock:
        try:
            sock.bind(("0.0.0.0", port))
        except OSError as error:
            if error.errno in (errno.EADDRINUSE, 10048):
                return True
            raise
    return False


def reserved_by(row, port):
    if row.get("nodeId"):
        return False
    for part in str(row.get("port", "")).split(","):
        bounds = part.strip().split("-")
        if len(bounds) in (1, 2) and all(n.isdigit() for n in bounds):
            if int(bounds[0]) <= port <= int(bounds[-1]):
                return True
    return False


def choose_base(rows, override):
    for _ in range(128):
        base = override if override is not None else 15000 + secrets.randbelow(15000)
        require(1024 <= base <= 65535 - HOP_COUNT + 1, "无效的 UDP 起始端口。")
        if all(not any(reserved_by(row, p) for row in rows) and not in_use(p, socket.SOCK_DGRAM)
               for p in range(base, base + HOP_COUNT)):
            return base
        if override is not None:
            break
    raise LocalError("没有找到连续的 16 个空闲 UDP 端口，请检查监听端口或指定 --hy2-port。")


def hop_range(base):
    return "%d-%d" % (base, base + HOP_COUNT - 1)


def stage_hops(template, base):
    result = copy.deepcopy(template)
    incoming = result.setdefault("inbounds", [])
    outgoing = result.setdefault("outbounds", [])
    require(outgoing, "Xray 模板没有默认出站，无法安全追加跳端口转发。")
    rules = result.setdefault("routing", {}).setdefault("rules", [])
    tags = ["%s-hop-%d" % (HY2, p) for p in range(base + 1, base + HOP_COUNT)]
    for item in incoming:
        tag = item.get("tag") or ""
        require(not tag.startswith(HY2 + "-hop-") or tag in tags,
                "已有其他受管跳端口范围，请先检查 Xray 模板。")
    for port in range(base + 1, base + HOP_COUNT):
        tag = "%s-hop-%d" % (HY2, port)
        expected = {"tag": tag, "listen": "0.0.0.0", "port": port, "protocol": "tunnel",
                    "settings": {"allowedNetwork": "udp", "rewriteAddress": "127.0.0.1", "rewritePort": base}}
        existing = [r for r in incoming if r.get("tag") == tag or reserved_by(r, port)]
        require(not existing or existing == [expected], "Xray 模板已有其他配置占用 UDP %d 或同名标签。" % port)
        if not existing:
            require(not in_use(port, socket.SOCK_DGRAM), "UDP %d 已被占用。" % port)
            incoming.append(expected)
    expected_out = {"tag": FORWARD, "protocol": "freedom", "settings": {"redirect": "127.0.0.1:%d" % base}}
    existing = [r for r in outgoing if r.get("tag") == FORWARD]
    require(not existing or existing == [expected_out], "同名 Xray 出站已有其他配置。")
    if not existing:
        outgoing.append(expected_out)
    rule = {"type": "field", "inboundTag": tags, "network": "udp", "ip": ["127.0.0.1/32"],
            "port": str(base), "outboundTag": FORWARD}
    existing = [r for r in rules if r.get("outboundTag") == FORWARD or set(r.get("inboundTag") or ()) & set(tags)]
    require(not existing or existing == [rule], "Xray 模板中同名路由已有其他配置。")
    if not existing:
        # Preserve relative order of all pre-existing rules.
        after_api = int(bool(rules and rules[0].get("outboundTag") == result.get("api", {}).get("tag", "api")))
        rules.insert(after_api, rule)
    return result


def new_client(tag):
    return {"email": "%s-%s" % (tag, secrets.token_hex(6)), "enable": True, "subId": secrets.token_hex(16)}


def make_nodes(ip, domain, subport, cert, key, base, rc, hc, pair, short_id):
    common = {"enable": True, "listen": "0.0.0.0", "shareAddrStrategy": "custom",
              "shareAddr": ip, "trafficReset": "never", "sniffing": {"enabled": False}}
    reality = dict(common, protocol="vless", port=443, tag=REAL, remark="IPv4 REALITY Vision",
                   settings={"clients": [rc], "decryption": "none", "encryption": "none"},
                   streamSettings={"network": "tcp", "security": "reality", "realitySettings": {
                       "target": "127.0.0.1:%d" % subport, "serverNames": [domain], "shortIds": [short_id],
                       "privateKey": pair["privateKey"], "settings": {"publicKey": pair["publicKey"],
                       "fingerprint": "chrome", "serverName": domain, "spiderX": "/"}}})
    hy2 = dict(common, protocol="hysteria", port=base, tag=HY2, remark="IPv4 Hysteria 2",
               settings={"version": 2, "clients": [hc]},
               streamSettings={"network": "hysteria", "security": "tls", "hysteriaSettings": {"version": 2},
                               "tlsSettings": {"serverName": domain, "minVersion": "1.3", "alpn": ["h3"],
                                   "certificates": [{"certificateFile": cert, "keyFile": key, "oneTimeLoading": False}]},
                               "finalmask": {"quicParams": {"udpHop": {"interval": 30, "ports": hop_range(base)}}}})
    return reality, hy2


def matches(actual, expected):
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(k in actual and matches(actual[k], v) for k, v in expected.items())
    if isinstance(expected, list):
        return isinstance(actual, list) and len(actual) == len(expected) and all(map(matches, actual, expected))
    return actual == expected


def managed(rows, tag):
    found = [r for r in rows if r.get("tag") == tag and not r.get("nodeId")]
    require(len(found) <= 1, "发现重复的受管入站标签 " + tag)
    if not found:
        return None
    row = dict(found[0])
    for k in ("settings", "streamSettings", "sniffing"):
        row[k] = obj(row.get(k))
    return row


def identity(row, tag):
    if not row:
        return new_client(tag)
    clients = row["settings"].get("clients", [])
    require(len(clients) == 1 and re.fullmatch(re.escape(tag) + "-[0-9a-f]{12}", clients[0].get("email", "")),
            "同名入站没有唯一的受管客户端，请检查 " + tag)
    client = clients[0]
    require(client.get("enable") and re.fullmatch("[0-9a-f]{32}", client.get("subId", "")),
            "受管客户端已停用或订阅标识已变化，请检查 " + tag)
    return client


def read_template(panel):
    wrapper = obj(api(panel, "POST", "xray/"))
    return wrapper["xraySetting"], wrapper["outboundTestUrl"]


def put_template(panel, template, test_url):
    api(panel, "POST", "xray/update", {"xraySetting": json.dumps(template), "outboundTestUrl": test_url}, form=True)


def revert_hops(panel, before, after):
    # The panel can normalize unrelated settings during save. Remove only
    # our additions from the latest template, retaining unrelated edits.
    current, url = read_template(panel)
    restored = copy.deepcopy(current)
    for key in ("inbounds", "outbounds", "rules"):
        def entries(config):
            return config.get("routing", {}).get(key, []) if key == "rules" else config.get(key, [])
        for entry in entries(after):
            if entry in entries(before):
                continue
            live = entries(restored)
            if entry in live:
                live.remove(entry)
            else:
                field = "outboundTag" if key == "rules" else "tag"
                require(not any(row.get(field) == entry.get(field) for row in live),
                        "受管转发在撤回前已被修改。")
    if restored != current:
        put_template(panel, restored, url)


def xray_binary(override):
    paths = [Path(override)] if override else sorted(Path("/usr/local/x-ui/bin").glob("xray-linux-*"))
    if not override and shutil.which("xray"):
        paths.append(Path(shutil.which("xray")))
    for file in paths:
        if file.is_file() and os.access(str(file), os.X_OK):
            return file.resolve()
    raise LocalError("未找到本机 Xray 可执行文件，请指定 --xray。")


def test_config(binary, template, new_nodes):
    config = copy.deepcopy(template)
    for node in new_nodes:
        inbound = {k: copy.deepcopy(node[k]) for k in ("tag", "listen", "port", "protocol", "settings", "streamSettings", "sniffing")}
        # This is a panel-only share parameter. 3x-ui strips it for the core.
        inbound["settings"].pop("encryption", None)
        config["inbounds"].append(inbound)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", suffix=".json") as temp:
        json.dump(config, temp)
        temp.flush()
        check = subprocess.run([str(binary), "run", "-test", "-c", temp.name], cwd=str(binary.parent),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    require(check.returncode == 0, "本机 Xray 未通过拟部署配置的语法检查。请核对 Xray 版本、证书和 geodata。")


def check_link(link, node, domain):
    url = urlsplit(link)
    params = parse_qs(url.query)
    client = node["settings"]["clients"][0]
    keys = {"sni": domain}
    if node["tag"] == REAL:
        sec = node["streamSettings"]["realitySettings"]
        keys.update(security="reality", encryption="none", flow=FLOW, pbk=sec["settings"]["publicKey"],
                    sid=sec["shortIds"][0], fp="chrome")
        valid_scheme = url.scheme == "vless" and params.get("type") in (["tcp"], ["raw"])
        secret = client["id"]
    else:
        keys.update(security="tls", mport=hop_range(node["port"]), alpn="h3")
        valid_scheme = url.scheme in ("hysteria2", "hy2") and params.get("insecure", ["0"]) == ["0"]
        secret = client["auth"]
    require(valid_scheme and url.hostname == node["shareAddr"] and url.port == node["port"]
            and unquote(url.username or "") == secret and all(params.get(k) == [v] for k, v in keys.items()),
            "导出链接的协议、IPv4、凭据或客户端参数不匹配，请检查 " + node["tag"])


def sync_external(panel, reality, hy2, domain, undo):
    def email(node):
        return quote(node["settings"]["clients"][0]["email"], safe="")

    links = api(panel, "GET", "clients/links/" + email(hy2))
    require(isinstance(links, list) and len(links) == 1, "Hy2 客户端没有唯一的原生导出链接。")
    check_link(links[0], hy2, domain)
    record = api(panel, "GET", "clients/get/" + email(reality))
    current = record.get("externalLinks") or []
    expected = {"kind": "link", "value": links[0], "enable": True, "remark": "IPv4 Hysteria 2"}
    if current:
        require(len(current) == 1 and matches(current[0], expected) and not current[0].get("expiryTime"),
                "REALITY 客户端已有不同的外部链接，请先在面板检查，以保留原订阅内容。")
        return
    def save(items):
        api(panel, "POST", "clients/" + email(reality) + "/externalLinks", {"externalLinks": items})
    def restore():
        after = api(panel, "GET", "clients/get/" + email(reality)).get("externalLinks") or []
        if after:
            require(len(after) == 1 and matches(after[0], expected), "订阅已被并发修改。")
            save([])
    panel.backup()
    undo.append(restore)
    save([expected])


def verify(domain, port, path, nodes):
    links = local_subscription(domain, port, path)
    require(len(links) == 2, "v2rayN 订阅未返回恰好两个节点，请检查订阅格式、信息节点或 Hosts 设置。")
    for node in nodes:
        schemes = ("vless",) if node["tag"] == REAL else ("hy2", "hysteria2")
        found = [link for link in links if urlsplit(link).scheme in schemes]
        require(len(found) == 1, "订阅中缺少或重复节点 " + node["tag"])
        check_link(found[0], node, domain)
    base = nodes[1]["port"]
    require(in_use(443, socket.SOCK_STREAM) and all(in_use(p, socket.SOCK_DGRAM) for p in range(base, base + HOP_COUNT)),
            "本机尚未监听 TCP 443 或全部 16 个 UDP 端口。")


def remove_created(panel, node):
    # Even a timeout can mean that the panel committed. Match the random
    # client identity before deleting, and leave a concurrent admin edit alone.
    client = node["settings"]["clients"][0]
    rows = api(panel, "GET", "inbounds/list") or []
    # A tag taken between preflight and add can cause 3x-ui to generate a
    # different tag. Recover the exact newly added row from its client.
    candidates = [r for r in rows if not r.get("nodeId") and r.get("protocol") == node["protocol"]
                  and any(c.get("email") == client["email"]
                          for c in (obj(r.get("settings")) or {}).get("clients", []))]
    require(len(candidates) <= 1, "无法唯一识别本次创建的入站。")
    row = managed(candidates, candidates[0]["tag"]) if candidates else None
    if row:
        require(matches(row, dict(node, tag=row["tag"])), "入站已被并发修改。")
        api(panel, "POST", "inbounds/del/%d" % row["id"])
        # In v3 deleting an inbound detaches its global client. Remove only
        # the new, uniquely named record when it is still orphaned.
        email = quote(client["email"], safe="")
        record = api(panel, "GET", "clients/get/" + email)
        if record and not record.get("inboundIds") and record["client"].get("subId") == client["subId"]:
            api(panel, "POST", "clients/del/" + email)


def deploy(panel, args):
    domain, subport, subpath, cert, key = subscription_options(panel.settings, args.domain)
    status = {} if args.dry_run else api(panel, "GET", "server/status")
    if status:
        require(status.get("xray", {}).get("state") == "running", "请先启动面板的 Xray 服务。")
    ip = public_ipv4(args.ipv4) if args.ipv4 else (public_ipv4(status.get("publicIP", {}).get("ipv4")) or local_ipv4())
    require(ip, "无法确定公网 IPv4，请明确指定 --ipv4。")
    rows = (panel.inbounds() if args.dry_run else api(panel, "GET", "inbounds/list")) or []
    if args.dry_run:
        # An absent DB row means the panel is using its compiled default.
        template = obj(panel.settings.get("xrayTemplateConfig") or '{"inbounds":[],"outbounds":[{"protocol":"freedom"}]}')
    else:
        template, test_url = read_template(panel)
    real_row, hy_row = managed(rows, REAL), managed(rows, HY2)
    reserved_tags = {REAL, HY2}
    for item in template.get("inbounds", []) + [r for r in rows if r.get("nodeId")]:
        require(item.get("tag") not in reserved_tags, "已有其他入站使用了受管标签。")
    others = [row for row in rows if row.get("tag") not in (REAL, HY2)]
    occupied = others + template.get("inbounds", [])
    require(real_row or (not any(reserved_by(r, 443) for r in occupied) and not in_use(443, socket.SOCK_STREAM)),
            "TCP 443 已被其他入站或进程占用。")
    base = int(hy_row["port"]) if hy_row else choose_base(occupied, args.hy2_port)
    require(1024 <= base <= 65535 - HOP_COUNT + 1, "受管 Hy2 的端口不合法。")
    require(not hy_row or args.hy2_port in (None, base), "已有受管 Hy2，指定端口与现有端口不一致。")
    require(not any(reserved_by(r, p) for r in others for p in range(base, base + HOP_COUNT)),
            "UDP 端口范围与面板中的其他入站冲突。")
    next_template = stage_hops(template, base)
    print("%s    IPv4 %s    REALITY TCP 443 → 127.0.0.1:%d    Hy2 UDP %s" % (domain, ip, subport, hop_range(base)))
    if args.dry_run:
        print("预览完成。实际部署时还会检查面板 API、Xray 配置和订阅内容。")
        return
    rc, hc = identity(real_row, REAL), identity(hy_row, HY2)
    if real_row:
        rs = real_row["streamSettings"]["realitySettings"]
        pair = {"privateKey": rs["privateKey"], "publicKey": rs["settings"]["publicKey"]}
        short_id = rs["shortIds"][0]
    else:
        pair = api(panel, "GET", "server/getNewX25519Cert")
        short_id = secrets.token_hex(8)
        rc.update(id=str(uuid.uuid4()), flow=FLOW)
    if not hy_row:
        hc["auth"] = secrets.token_urlsafe(32)
    require(rc.get("id") and rc.get("flow") == FLOW and hc.get("auth") and short_id and all(pair.values()),
            "已有受管入站的凭据或 Vision 配置不完整。")
    nodes = make_nodes(ip, domain, subport, cert, key, base, rc, hc, pair, short_id)
    missing = []
    for row, node in zip((real_row, hy_row), nodes):
        if row:
            require(matches(row, node), "受管入站已有不同配置，请检查 " + node["tag"])
        else:
            missing.append(node)
    if missing or template != next_template:
        # The live projection also contains the panel's generated inbounds
        # and subscription outbounds, which may be referenced by routing.
        projected = copy.deepcopy(obj(api(panel, "GET", "server/getConfigJson")))
        for field in ("inbounds", "outbounds"):
            projected.setdefault(field, []).extend(item for item in next_template[field]
                                                  if item not in template.get(field, []))
        new_rules = [r for r in next_template["routing"]["rules"] if r not in template.get("routing", {}).get("rules", [])]
        rules = projected.setdefault("routing", {}).setdefault("rules", [])
        where = int(bool(rules and rules[0].get("outboundTag") == projected.get("api", {}).get("tag", "api")))
        rules[where:where] = new_rules
        test_config(xray_binary(args.xray), projected, missing)
    undo = []
    try:
        if missing or template != next_template:
            print("SQLite 备份", panel.backup())
        for node in missing:
            undo.append(lambda node=node: remove_created(panel, node))
            created = api(panel, "POST", "inbounds/add", node)
            require(created and created.get("tag") == node["tag"], "面板未保留受管入站标签。")
        if template != next_template:
            require(read_template(panel) == (template, test_url), "Xray 模板在部署期间发生变化，请重试。")
            undo.append(lambda: revert_hops(panel, template, next_template))
            put_template(panel, next_template, test_url)
        if missing or template != next_template:
            api(panel, "POST", "server/restartXrayService")
        sync_external(panel, *nodes, domain, undo)
        sub_id = rc["subId"]
        for attempt in range(8):
            try:
                verify(domain, subport, subpath + sub_id, nodes)
                break
            except (LocalError, OSError, ValueError, http.client.HTTPException):
                if attempt == 7:
                    raise
                time.sleep(1)
    except (Exception, KeyboardInterrupt):
        if undo:
            print("验证或部署失败，正在通过本机面板撤回本次变更。", file=sys.stderr)
            for action in reversed(undo):
                try:
                    action()
                except Exception:
                    print("一项撤回操作未完成，请核对面板及本次 SQLite 备份。", file=sys.stderr)
            if missing or template != next_template:
                try:
                    api(panel, "POST", "server/restartXrayService")
                except LocalError:
                    print("请检查 Xray 运行状态。", file=sys.stderr)
        raise
    public_base = panel.settings.get("subURI") or "https://%s:%d%s" % (domain, subport, subpath)
    print("本机已验证两条 v2rayN 订阅链接及 16 个 UDP 监听端口。")
    print("v2rayN 订阅（含访问凭据）", public_base.rstrip("/") + "/" + sub_id)


@contextmanager
def host_lock(db):
    import fcntl
    # Lock the directory inode, without modifying the SQLite file or its WAL.
    fd = os.open(str(Path(db).resolve().parent), os.O_RDONLY)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise LocalError("同一目录中已有一个部署进程。")
        yield
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--domain", help="订阅证书的 DNS 域名")
    parser.add_argument("--ipv4", help="节点的公网 IPv4")
    parser.add_argument("--hy2-port", type=int, help="16 个连续 UDP 端口中的第一个")
    parser.add_argument("--db", default="/etc/x-ui/x-ui.db", help="本机 3x-ui SQLite 数据库")
    parser.add_argument("--xray", help="Xray 可执行文件的完整路径")
    parser.add_argument("--backup-dir", help="SQLite 备份目录")
    parser.add_argument("--dry-run", action="store_true", help="预览地址、端口和冲突")
    args = parser.parse_args()
    try:
        require(sys.platform.startswith("linux") and os.geteuid() == 0, "请在 Linux 主机上以 root 运行。")
        with host_lock(args.db), PanelSession(args.db, dry_run=args.dry_run, backup_dir=args.backup_dir) as panel:
            deploy(panel, args)
    except (LocalError, OSError, ValueError, KeyError, IndexError, TypeError, subprocess.SubprocessError,
            http.client.HTTPException) as error:
        print("部署未完成：", error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
XUI_DEPLOY_PYTHON
