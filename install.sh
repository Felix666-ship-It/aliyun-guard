#!/bin/sh
# Aliyun Guard self-contained interactive installer.
set -eu
umask 077

APP_DIR=${ALIYUN_GUARD_HOME:-/opt/aliyun-guard}
VENV_DIR="$APP_DIR/venv"
SERVICE_NAME="aliyun-guard"
BIN_LINK="/usr/local/bin/aliyun-guard"
SHORT_BIN_LINK="/usr/local/bin/ag"
MIN_PYTHON="3.8"
SHORTCUT_AVAILABLE=no
PRESERVE_DIR=""

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
CYAN='\033[36m'
RESET='\033[0m'

case ${1:-} in
    "") INSTALL_ACTION=interactive ;;
    --update) INSTALL_ACTION=update ;;
    *)
        printf '%s\n' "未知安装参数: $1" >&2
        exit 2
        ;;
esac

say() {
    printf '%b\n' "$*"
}

die() {
    say "${RED}错误: $*${RESET}" >&2
    exit 1
}

if [ "$(id -u)" -ne 0 ]; then
    die "请使用 root 权限运行（sudo -i）。"
fi

TTY_AVAILABLE=no
if [ "$INSTALL_ACTION" = update ]; then
    # Web/systemd updates are deliberately non-interactive and need no controlling terminal.
    exec 3</dev/null
elif { : </dev/tty; } 2>/dev/null; then
    exec 3</dev/tty
    TTY_AVAILABLE=yes
else
    die "这是交互式安装器，但当前没有可用终端。请在 SSH/VNC 终端中运行。"
fi

prompt() {
    question=$1
    default_value=${2:-}
    if [ -n "$default_value" ]; then
        printf '%s [%s]: ' "$question" "$default_value"
    else
        printf '%s: ' "$question"
    fi
    IFS= read -r answer <&3 || answer=""
    if [ -z "$answer" ]; then
        answer=$default_value
    fi
    REPLY=$answer
}

confirm() {
    question=$1
    default_value=${2:-y}
    if [ "$default_value" = y ]; then
        prompt "$question (Y/n)" "y"
    else
        prompt "$question (y/N)" "n"
    fi
    case "$REPLY" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

cleanup_preserved_data() {
    if [ -n "$PRESERVE_DIR" ] && [ -d "$PRESERVE_DIR" ]; then
        rm -rf "$PRESERVE_DIR"
    fi
    PRESERVE_DIR=""
}

trap cleanup_preserved_data EXIT
trap 'exit 130' HUP INT TERM

say "${CYAN}==============================================================${RESET}"
say "${CYAN}       阿里云 ECS 保活 + CDT 止损 + Telegram 通知${RESET}"
say "${CYAN}==============================================================${RESET}"
say "安装目录: $APP_DIR"

detect_os() {
    OS_NAME="Unknown Linux"
    if [ -r /etc/os-release ]; then
        OS_NAME=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | tr -d '"')
    fi
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER=apt
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MANAGER=dnf
    elif command -v yum >/dev/null 2>&1; then
        PKG_MANAGER=yum
    elif command -v apk >/dev/null 2>&1; then
        PKG_MANAGER=apk
    elif command -v pacman >/dev/null 2>&1; then
        PKG_MANAGER=pacman
    elif command -v zypper >/dev/null 2>&1; then
        PKG_MANAGER=zypper
    else
        PKG_MANAGER=unknown
    fi
    say "检测到系统: ${GREEN}$OS_NAME${RESET}（包管理器: $PKG_MANAGER）"
}

existing_menu() {
    if [ "$INSTALL_ACTION" = update ]; then
        [ -f "$APP_DIR/config.json" ] || die "未检测到现有配置，不能使用 --update；请执行首次交互安装。"
        say "${YELLOW}更新模式：保留现有配置和状态。${RESET}"
        return
    fi
    if [ ! -f "$APP_DIR/config.json" ]; then
        return
    fi
    say "${YELLOW}检测到已有 Aliyun Guard 配置。${RESET}"
    say " 1) 打开管理面板"
    say " 2) 更新程序并保留配置"
    say " 3) 重置配置并重新安装"
    say " 4) 卸载"
    say " 5) 退出"
    prompt "请选择" "1"
    case "$REPLY" in
        1)
            if [ -x "$VENV_DIR/bin/python" ] && [ -f "$APP_DIR/manager.py" ]; then
                "$VENV_DIR/bin/python" "$APP_DIR/manager.py" menu <&3
                exit $?
            fi
            say "${YELLOW}现有程序不完整，将进入修复更新。${RESET}"
            ;;
        2)
            ;;
        3)
            if ! confirm "会备份并清空当前配置，确认继续" n; then
                exit 0
            fi
            backup_dir="/root/aliyun-guard-backup-$(date +%Y%m%d-%H%M%S)"
            mkdir -p "$backup_dir"
            cp "$APP_DIR/config.json" "$backup_dir/config.json"
            [ ! -f "$APP_DIR/state.json" ] || cp "$APP_DIR/state.json" "$backup_dir/state.json"
            chmod 600 "$backup_dir"/*.json 2>/dev/null || true
            rm -f "$APP_DIR/config.json" "$APP_DIR/state.json"
            say "旧配置已备份到: $backup_dir"
            ;;
        4)
            if [ -x "$APP_DIR/uninstall.sh" ]; then
                "$APP_DIR/uninstall.sh" <&3
                exit $?
            fi
            die "卸载脚本缺失，请先选择更新修复。"
            ;;
        5)
            exit 0
            ;;
        *)
            die "无效选择。"
            ;;
    esac
}

preserve_local_data() {
    if [ ! -f "$APP_DIR/config.json" ]; then
        return
    fi
    PRESERVE_DIR=$(mktemp -d)
    cp "$APP_DIR/config.json" "$PRESERVE_DIR/config.json"
    [ ! -f "$APP_DIR/state.json" ] || cp "$APP_DIR/state.json" "$PRESERVE_DIR/state.json"
    if [ -f "$APP_DIR/bin/sing-box" ]; then
        mkdir -p "$PRESERVE_DIR/bin"
        cp "$APP_DIR/bin/sing-box" "$PRESERVE_DIR/bin/sing-box"
    fi
    chmod 600 "$PRESERVE_DIR/config.json"
    say "${GREEN}已保护现有配置（包括 Telegram 连接方式、节点和网页面板设置）。${RESET}"
}

restore_local_data() {
    if [ -z "$PRESERVE_DIR" ] || [ ! -f "$PRESERVE_DIR/config.json" ]; then
        return
    fi
    cp "$PRESERVE_DIR/config.json" "$APP_DIR/config.json"
    chmod 600 "$APP_DIR/config.json"
    if [ -f "$PRESERVE_DIR/state.json" ]; then
        cp "$PRESERVE_DIR/state.json" "$APP_DIR/state.json"
        chmod 600 "$APP_DIR/state.json"
    fi
    if [ -f "$PRESERVE_DIR/bin/sing-box" ] && [ ! -x "$APP_DIR/bin/sing-box" ]; then
        mkdir -p "$APP_DIR/bin"
        cp "$PRESERVE_DIR/bin/sing-box" "$APP_DIR/bin/sing-box"
        chmod 700 "$APP_DIR/bin/sing-box"
    fi
    say "${GREEN}已恢复现有配置，Telegram 代理、节点和网页面板设置保持不变。${RESET}"
    cleanup_preserved_data
}

handle_legacy_monitor() {
    if [ "$INSTALL_ACTION" = update ]; then
        return
    fi
    legacy_found=no
    if [ -f /opt/scripts/monitor.py ]; then
        legacy_found=yes
    elif command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q '#aliyun_monitor'; then
        legacy_found=yes
    fi
    if [ "$legacy_found" != yes ]; then
        return
    fi
    say "${YELLOW}检测到旧项目 /opt/scripts 或 #aliyun_monitor 定时任务。${RESET}"
    say "新旧监控同时运行会重复通知，并可能对同一 ECS 重复执行动作。"
    if ! confirm "是否停用旧项目的 cron 定时任务（保留旧文件和控制 Bot）" y; then
        say "${YELLOW}已保留旧任务，请自行确保两套程序不监控同一实例。${RESET}"
        return
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        say "${YELLOW}当前找不到 crontab，未修改旧项目。${RESET}"
        return
    fi
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    backup_file="/root/aliyun-monitor-crontab-$(date +%Y%m%d-%H%M%S).bak"
    cp "$cron_old" "$backup_file"
    chmod 600 "$backup_file"
    grep -v '#aliyun_monitor' "$cron_old" > "$cron_new" || :
    if [ -s "$cron_new" ]; then
        crontab "$cron_new"
    else
        crontab -r >/dev/null 2>&1 || true
    fi
    rm -f "$cron_old" "$cron_new"
    say "旧 cron 已停用，备份位于: $backup_file"
}

install_packages() {
    if [ "$INSTALL_ACTION" = update ] && [ -x "$VENV_DIR/bin/python" ]; then
        say "${GREEN}更新模式：复用现有 Python 环境，跳过系统依赖安装。${RESET}"
        return
    fi
    say "${YELLOW}[1/6] 安装系统依赖...${RESET}"
    case "$PKG_MANAGER" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y python3 python3-venv python3-pip ca-certificates cron
            ;;
        dnf)
            dnf install -y python3 python3-pip ca-certificates cronie
            ;;
        yum)
            yum install -y python3 python3-pip ca-certificates cronie
            ;;
        apk)
            apk add --no-cache python3 py3-pip py3-virtualenv ca-certificates openrc dcron
            update-ca-certificates >/dev/null 2>&1 || true
            ;;
        pacman)
            pacman -Sy --noconfirm python python-pip ca-certificates cronie
            ;;
        zypper)
            zypper --non-interactive install python3 python3-pip python3-virtualenv ca-certificates cron
            ;;
        unknown)
            if ! command -v python3 >/dev/null 2>&1; then
                die "未识别包管理器，且未找到 python3。"
            fi
            say "${YELLOW}未识别包管理器，将使用系统现有 Python。${RESET}"
            ;;
    esac
}

find_python() {
    PYTHON=""
    for candidate in python3.13 python3.12 python3.11 python3.10 python3.9 python3.8 python3; do
        if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' 2>/dev/null; then
            PYTHON=$(command -v "$candidate")
            break
        fi
    done
    [ -n "$PYTHON" ] || die "需要 Python $MIN_PYTHON 或更高版本。"
    say "使用 Python: $PYTHON（$($PYTHON -c 'import platform; print(platform.python_version())')）"
}

create_venv() {
    say "${YELLOW}[2/6] 创建 Python 独立环境...${RESET}"
    if [ "$INSTALL_ACTION" = update ] && [ -x "$VENV_DIR/bin/python" ]; then
        say "${GREEN}更新模式：复用现有虚拟环境。${RESET}"
        return
    fi
    if [ ! -x "$VENV_DIR/bin/python" ]; then
        rm -rf "$VENV_DIR"
        if ! "$PYTHON" -m venv "$VENV_DIR" 2>/dev/null; then
            if "$PYTHON" -m virtualenv --version >/dev/null 2>&1; then
                "$PYTHON" -m virtualenv "$VENV_DIR"
            elif command -v virtualenv >/dev/null 2>&1; then
                virtualenv -p "$PYTHON" "$VENV_DIR"
            else
                die "无法创建虚拟环境，请安装 Python venv/virtualenv 后重试。"
            fi
        fi
    fi
    "$VENV_DIR/bin/python" -m pip install --disable-pip-version-check --upgrade pip setuptools wheel
    "$VENV_DIR/bin/python" -m pip install --disable-pip-version-check \
        'aliyun-python-sdk-core>=2.16,<3' \
        'aliyun-python-sdk-ecs>=4.24,<5' \
        'requests[socks]>=2.31,<3' \
        'cryptography>=42,<46' \
        'boto3>=1.34,<2'
}

stop_old_backend() {
    if command -v systemctl >/dev/null 2>&1 && [ -f "/etc/systemd/system/$SERVICE_NAME.service" ]; then
        systemctl stop "$SERVICE_NAME.service" >/dev/null 2>&1 || true
    fi
    if command -v rc-service >/dev/null 2>&1 && [ -f "/etc/init.d/$SERVICE_NAME" ]; then
        rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
    fi
    if [ -x "$VENV_DIR/bin/python" ] && [ -f "$APP_DIR/web_panel.py" ]; then
        "$VENV_DIR/bin/python" "$APP_DIR/web_panel.py" stop >/dev/null 2>&1 || true
    fi
}

write_payload() {
    say "${YELLOW}[3/6] 写入程序文件...${RESET}"
    mkdir -p "$APP_DIR/logs"
    cat > "$APP_DIR/backup_manager.py" <<'__AG_BACKUP_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Authenticated backups and local program rollback snapshots."""

import base64
import datetime as dt
import hashlib
import hmac
import importlib
import json
import os
from pathlib import Path
import secrets
import shutil
import tarfile
import tempfile

AESGCM = None
CRYPTOGRAPHY_IMPORT_ERROR = None


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
BACKUP_DIR = Path(os.environ.get("ALIYUN_GUARD_BACKUP_DIR", APP_DIR / "backups"))
BACKUP_FORMAT = "aliyun-guard-backup-v1"
SNAPSHOT_FORMAT = "aliyun-guard-program-v1"
PBKDF2_ITERATIONS = 240000
MAX_FILE_BYTES = 16 * 1024 * 1024
MAX_BACKUP_BYTES = 64 * 1024 * 1024
MAX_BACKUP_FILE_BYTES = 88 * 1024 * 1024
# Base64 and JSON metadata expand source files before encryption. Keep collection
# below the encrypted payload limit without building an oversized object in RAM.
MAX_BACKUP_SOURCE_BYTES = 45 * 1024 * 1024

DATA_FILES = (
    "config.json",
    "state.json",
    "telegram-control-state.json",
    "s3-backup-state.json",
    "service_backend",
)
PROGRAM_FILES = (
    "aliyun_guard.py",
    "s3_backup.py",
    "manager.py",
    "telegram_proxy.py",
    "telegram_control.py",
    "web_actions.py",
    "web_panel.py",
    "web_panel.html",
    "control.sh",
    "uninstall.sh",
    "version.json",
)


class BackupError(RuntimeError):
    pass


def _now_text():
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def _stamp():
    return dt.datetime.now().strftime("%Y%m%d-%H%M%S")


def _b64encode(value):
    return base64.b64encode(value).decode("ascii")


def _b64decode(value, label):
    try:
        return base64.b64decode(str(value).encode("ascii"), validate=True)
    except Exception as exc:
        raise BackupError("备份中的 {} 格式无效".format(label)) from exc


def _derive_keys(passphrase, salt, iterations):
    phrase = str(passphrase or "")
    if len(phrase) < 8:
        raise BackupError("备份密码至少需要 8 个字符")
    return hashlib.pbkdf2_hmac(
        "sha256", phrase.encode("utf-8"), salt, int(iterations), dklen=32
    )


def _require_cryptography():
    global AESGCM, CRYPTOGRAPHY_IMPORT_ERROR
    if AESGCM is not None:
        return
    if CRYPTOGRAPHY_IMPORT_ERROR is not None:
        raise BackupError(
            "缺少备份加密依赖 cryptography: {}".format(CRYPTOGRAPHY_IMPORT_ERROR)
        )
    try:
        AESGCM = importlib.import_module(
            "cryptography.hazmat.primitives.ciphers.aead"
        ).AESGCM
    except ImportError as exc:
        CRYPTOGRAPHY_IMPORT_ERROR = exc
        raise BackupError("缺少备份加密依赖 cryptography: {}".format(exc)) from exc


def encrypt_payload(payload, passphrase, iterations=PBKDF2_ITERATIONS):
    _require_cryptography()
    plaintext = json.dumps(
        payload, ensure_ascii=False, separators=(",", ":"), sort_keys=True
    ).encode("utf-8")
    if len(plaintext) > MAX_BACKUP_BYTES:
        raise BackupError("备份内容超过 {} MiB 限制".format(MAX_BACKUP_BYTES // 1048576))
    salt = secrets.token_bytes(16)
    nonce = secrets.token_bytes(12)
    encryption_key = _derive_keys(passphrase, salt, iterations)
    associated_data = (
        BACKUP_FORMAT.encode("ascii") + b"\0" + str(int(iterations)).encode("ascii")
    )
    ciphertext = AESGCM(encryption_key).encrypt(nonce, plaintext, associated_data)
    return {
        "format": BACKUP_FORMAT,
        "created_at": _now_text(),
        "kdf": "pbkdf2-hmac-sha256",
        "cipher": "aes-256-gcm",
        "iterations": int(iterations),
        "salt": _b64encode(salt),
        "nonce": _b64encode(nonce),
        "ciphertext": _b64encode(ciphertext),
    }


def _write_encrypted_payload(payload, passphrase, destination, iterations=PBKDF2_ITERATIONS):
    """Write the existing v1 envelope without materializing plaintext/ciphertext twice."""
    _require_cryptography()
    try:
        cipher_module = importlib.import_module(
            "cryptography.hazmat.primitives.ciphers"
        )
        algorithms = importlib.import_module(
            "cryptography.hazmat.primitives.ciphers.algorithms"
        )
        modes = importlib.import_module("cryptography.hazmat.primitives.ciphers.modes")
    except ImportError as exc:
        raise BackupError("缺少备份加密依赖 cryptography: {}".format(exc)) from exc

    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    salt = secrets.token_bytes(16)
    nonce = secrets.token_bytes(12)
    encryption_key = _derive_keys(passphrase, salt, iterations)
    associated_data = (
        BACKUP_FORMAT.encode("ascii") + b"\0" + str(int(iterations)).encode("ascii")
    )
    descriptor, ciphertext_name = tempfile.mkstemp(
        prefix=".{}-".format(destination.name), suffix=".cipher.tmp", dir=str(destination.parent)
    )
    ciphertext_path = Path(ciphertext_name)
    envelope_path = None
    try:
        encryptor = cipher_module.Cipher(
            algorithms.AES(encryption_key), modes.GCM(nonce)
        ).encryptor()
        encryptor.authenticate_additional_data(associated_data)
        plaintext_size = 0
        encoder = json.JSONEncoder(
            ensure_ascii=False, separators=(",", ":"), sort_keys=True
        )
        with os.fdopen(descriptor, "wb") as handle:
            for piece in encoder.iterencode(payload):
                data = piece.encode("utf-8")
                plaintext_size += len(data)
                if plaintext_size > MAX_BACKUP_BYTES:
                    raise BackupError(
                        "备份内容超过 {} MiB 限制".format(
                            MAX_BACKUP_BYTES // 1048576
                        )
                    )
                handle.write(encryptor.update(data))
            handle.write(encryptor.finalize())
            handle.write(encryptor.tag)
            handle.flush()
            os.fsync(handle.fileno())

        descriptor, envelope_name = tempfile.mkstemp(
            prefix=".{}-".format(destination.name), suffix=".envelope.tmp", dir=str(destination.parent)
        )
        envelope_path = Path(envelope_name)
        fields = (
            ("format", BACKUP_FORMAT),
            ("created_at", _now_text()),
            ("kdf", "pbkdf2-hmac-sha256"),
            ("cipher", "aes-256-gcm"),
            ("iterations", int(iterations)),
            ("salt", _b64encode(salt)),
            ("nonce", _b64encode(nonce)),
        )
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write("{\n")
            for key, value in fields:
                handle.write(
                    "  {}: {},\n".format(
                        json.dumps(key), json.dumps(value, ensure_ascii=True)
                    )
                )
            handle.write('  "ciphertext": "')
            with ciphertext_path.open("rb") as ciphertext:
                while True:
                    chunk = ciphertext.read(768 * 1024)
                    if not chunk:
                        break
                    handle.write(_b64encode(chunk))
            handle.write("\"\n}\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(str(envelope_path), 0o600)
        os.replace(str(envelope_path), str(destination))
    finally:
        ciphertext_path.unlink(missing_ok=True)
        if envelope_path is not None:
            envelope_path.unlink(missing_ok=True)


def decrypt_payload(envelope, passphrase):
    _require_cryptography()
    if not isinstance(envelope, dict) or envelope.get("format") != BACKUP_FORMAT:
        raise BackupError("不是受支持的 Aliyun Guard 备份")
    try:
        iterations = int(envelope.get("iterations"))
    except (TypeError, ValueError) as exc:
        raise BackupError("备份 KDF 参数无效") from exc
    if iterations < 100000 or iterations > 2000000:
        raise BackupError("备份 KDF 参数超出安全范围")
    salt = _b64decode(envelope.get("salt", ""), "salt")
    nonce = _b64decode(envelope.get("nonce", ""), "nonce")
    ciphertext = _b64decode(envelope.get("ciphertext", ""), "ciphertext")
    if len(ciphertext) > MAX_BACKUP_BYTES + 16:
        raise BackupError("备份内容过大")
    if envelope.get("cipher") != "aes-256-gcm":
        raise BackupError("备份加密算法不受支持")
    encryption_key = _derive_keys(passphrase, salt, iterations)
    associated_data = BACKUP_FORMAT.encode("ascii") + b"\0" + str(iterations).encode("ascii")
    try:
        plaintext = AESGCM(encryption_key).decrypt(
            nonce, ciphertext, associated_data
        )
    except Exception as exc:
        raise BackupError("备份密码错误或文件已损坏") from exc
    try:
        payload = json.loads(plaintext.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise BackupError("备份解密后内容无效") from exc
    if not isinstance(payload, dict) or not isinstance(payload.get("files"), dict):
        raise BackupError("备份内容结构无效")
    return payload


class _StreamingBackupUnavailable(RuntimeError):
    pass


def _load_backup_streaming(path, passphrase):
    """Decode the v1 JSON envelope without holding its Base64 ciphertext in RAM."""
    backup_path = Path(path)
    markers = (b'"ciphertext": "', b'"ciphertext":"')
    with backup_path.open("rb") as source:
        header = b""
        marker_index = -1
        marker = None
        while len(header) <= 65536:
            chunk = source.read(8192)
            if not chunk:
                break
            header += chunk
            found = [(header.find(value), value) for value in markers]
            found = [item for item in found if item[0] >= 0]
            if found:
                marker_index, marker = min(found, key=lambda item: item[0])
                break
        if marker is None:
            raise _StreamingBackupUnavailable()
        try:
            prefix = header[:marker_index].decode("utf-8").rstrip()
            envelope = json.loads(prefix.rstrip(",") + "\n}")
        except (UnicodeDecodeError, ValueError) as exc:
            raise BackupError("备份文件头无效") from exc
        if not isinstance(envelope, dict) or envelope.get("format") != BACKUP_FORMAT:
            raise BackupError("不是受支持的 Aliyun Guard 备份")
        try:
            iterations = int(envelope.get("iterations"))
        except (TypeError, ValueError) as exc:
            raise BackupError("备份 KDF 参数无效") from exc
        if iterations < 100000 or iterations > 2000000:
            raise BackupError("备份 KDF 参数超出安全范围")
        if envelope.get("cipher") != "aes-256-gcm":
            raise BackupError("备份加密算法不受支持")
        salt = _b64decode(envelope.get("salt", ""), "salt")
        nonce = _b64decode(envelope.get("nonce", ""), "nonce")
        encryption_key = _derive_keys(passphrase, salt, iterations)
        associated_data = (
            BACKUP_FORMAT.encode("ascii") + b"\0" + str(iterations).encode("ascii")
        )
        try:
            cipher_module = importlib.import_module(
                "cryptography.hazmat.primitives.ciphers"
            )
            algorithms = importlib.import_module(
                "cryptography.hazmat.primitives.ciphers.algorithms"
            )
            modes = importlib.import_module(
                "cryptography.hazmat.primitives.ciphers.modes"
            )
        except ImportError as exc:
            raise BackupError("缺少备份加密依赖 cryptography: {}".format(exc)) from exc
        decryptor = cipher_module.Cipher(
            algorithms.AES(encryption_key), modes.GCM(nonce)
        ).decryptor()
        decryptor.authenticate_additional_data(associated_data)
        descriptor, plaintext_name = tempfile.mkstemp(
            prefix=".{}-".format(backup_path.name),
            suffix=".plaintext.tmp",
            dir=str(backup_path.parent),
        )
        plaintext_path = Path(plaintext_name)
        ciphertext_size = 0
        tail = b""
        remainder = b""

        def write_decoded(encoded, handle):
            nonlocal ciphertext_size, tail, remainder
            data = remainder + encoded
            usable = len(data) - (len(data) % 4)
            if usable:
                try:
                    decoded = base64.b64decode(data[:usable], validate=True)
                except Exception as exc:
                    raise BackupError("备份中的 ciphertext 格式无效") from exc
                ciphertext_size += len(decoded)
                if ciphertext_size > MAX_BACKUP_BYTES + 16:
                    raise BackupError("备份内容过大")
                tail += decoded
                if len(tail) > 16:
                    handle.write(decryptor.update(tail[:-16]))
                    tail = tail[-16:]
            remainder = data[usable:]

        try:
            encoded = header[marker_index + len(marker):]
            with os.fdopen(descriptor, "wb") as plaintext:
                while True:
                    closing_quote = encoded.find(b'"')
                    if closing_quote >= 0:
                        write_decoded(encoded[:closing_quote], plaintext)
                        break
                    write_decoded(encoded, plaintext)
                    encoded = source.read(64 * 1024)
                    if not encoded:
                        raise BackupError("备份中的 ciphertext 不完整")
                if remainder:
                    try:
                        decoded = base64.b64decode(remainder, validate=True)
                    except Exception as exc:
                        raise BackupError("备份中的 ciphertext 格式无效") from exc
                    ciphertext_size += len(decoded)
                    tail += decoded
                    remainder = b""
                if len(tail) != 16:
                    raise BackupError("备份中的 ciphertext 无效")
                try:
                    plaintext.write(decryptor.finalize_with_tag(tail))
                except Exception as exc:
                    raise BackupError("备份密码错误或文件已损坏") from exc
                plaintext.flush()
                os.fsync(plaintext.fileno())
            try:
                with plaintext_path.open("r", encoding="utf-8") as plaintext:
                    payload = json.load(plaintext)
            except (OSError, UnicodeDecodeError, ValueError) as exc:
                raise BackupError("备份解密后内容无效") from exc
            if not isinstance(payload, dict) or not isinstance(payload.get("files"), dict):
                raise BackupError("备份内容结构无效")
            return payload
        finally:
            plaintext_path.unlink(missing_ok=True)


def _safe_relative_path(value):
    text = str(value or "").replace("\\", "/").strip("/")
    path = Path(text)
    if (
        not text
        or path.is_absolute()
        or ".." in path.parts
        or text.startswith(".")
    ):
        raise BackupError("备份包含不安全路径")
    allowed = text in DATA_FILES or text.startswith("logs/")
    if not allowed:
        raise BackupError("备份包含不允许恢复的文件: {}".format(text))
    return text


def _read_file(path):
    size = path.stat().st_size
    if size > MAX_FILE_BYTES:
        raise BackupError("文件过大，未加入备份: {}".format(path.name))
    return path.read_bytes()


def collect_data_files(app_dir=APP_DIR, include_state=True, include_logs=True):
    root = Path(app_dir)
    files = {}
    total_size = 0

    def add_file(name, path):
        nonlocal total_size
        size = path.stat().st_size
        if size > MAX_FILE_BYTES:
            raise BackupError("文件过大，未加入备份: {}".format(path.name))
        total_size += size
        if total_size > MAX_BACKUP_SOURCE_BYTES:
            raise BackupError(
                "备份源文件超过 {} MiB 限制".format(
                    MAX_BACKUP_SOURCE_BYTES // 1048576
                )
            )
        data = path.read_bytes()
        files[name] = {
            "content": _b64encode(data),
            "sha256": hashlib.sha256(data).hexdigest(),
            "mode": int(path.stat().st_mode & 0o777),
        }

    selected = ["config.json", "service_backend"]
    if include_state:
        selected.extend(("state.json", "telegram-control-state.json"))
    for name in selected:
        path = root / name
        if path.is_file():
            add_file(name, path)
    if include_logs:
        log_dir = root / "logs"
        if log_dir.is_dir():
            for path in sorted(log_dir.rglob("*")):
                if not path.is_file():
                    continue
                relative = "logs/" + path.relative_to(log_dir).as_posix()
                add_file(relative, path)
    return files


def create_backup(
    passphrase,
    app_dir=APP_DIR,
    output_path=None,
    include_state=True,
    include_logs=True,
):
    root = Path(app_dir)
    files = collect_data_files(root, include_state, include_logs)
    if "config.json" not in files:
        raise BackupError("未找到 config.json，无法创建完整备份")
    payload = {
        "format": BACKUP_FORMAT,
        "created_at": _now_text(),
        "source": "Aliyun Guard",
        "files": files,
    }
    destination = Path(output_path) if output_path else root / "backups" / (
        "aliyun-guard-{}.agbackup".format(_stamp())
    )
    _write_encrypted_payload(payload, passphrase, destination)
    return destination


def load_backup(path, passphrase):
    backup_path = Path(path)
    try:
        return _load_backup_streaming(backup_path, passphrase)
    except _StreamingBackupUnavailable:
        pass
    try:
        with backup_path.open("r", encoding="utf-8") as handle:
            envelope = json.load(handle)
    except (OSError, ValueError) as exc:
        raise BackupError("无法读取备份: {}".format(exc)) from exc
    return decrypt_payload(envelope, passphrase)


def _config_summary(content):
    try:
        config = json.loads(content.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return {"valid_json": False, "instances": 0, "nodes": 0}
    users = config.get("users", []) if isinstance(config, dict) else []
    telegram = config.get("telegram", {}) if isinstance(config, dict) else {}
    nodes = telegram.get("node_urls", []) if isinstance(telegram, dict) else []
    return {
        "valid_json": isinstance(config, dict),
        "instances": len(users) if isinstance(users, list) else 0,
        "nodes": len(nodes) if isinstance(nodes, list) else 0,
        "web_enabled": bool(
            isinstance(config, dict)
            and isinstance(config.get("web_panel"), dict)
            and config["web_panel"].get("enabled")
        ),
    }


def _preview_payload(payload, app_dir=APP_DIR):
    root = Path(app_dir)
    changes = []
    config_summary = None
    for raw_name, metadata in sorted(payload["files"].items()):
        name = _safe_relative_path(raw_name)
        if not isinstance(metadata, dict):
            raise BackupError("备份文件元数据无效")
        data = _b64decode(metadata.get("content", ""), name)
        expected = str(metadata.get("sha256", "")).lower()
        if hashlib.sha256(data).hexdigest() != expected:
            raise BackupError("备份内部校验失败: {}".format(name))
        current = root / name
        if not current.exists():
            action = "add"
        elif hashlib.sha256(current.read_bytes()).hexdigest() == expected:
            action = "unchanged"
        else:
            action = "replace"
        changes.append({"path": name, "action": action, "size": len(data)})
        if name == "config.json":
            config_summary = _config_summary(data)
    return {
        "created_at": payload.get("created_at"),
        "files": changes,
        "summary": config_summary or {},
    }


def preview_restore(path, passphrase, app_dir=APP_DIR):
    return _preview_payload(load_backup(path, passphrase), app_dir)


def restore_backup(path, passphrase, app_dir=APP_DIR, include_logs=True):
    payload = load_backup(path, passphrase)
    preview = _preview_payload(payload, app_dir)
    root = Path(app_dir)
    config_entry = payload["files"].get("config.json")
    if not isinstance(config_entry, dict):
        raise BackupError("备份缺少 config.json")
    try:
        config_value = json.loads(
            _b64decode(config_entry.get("content", ""), "config.json").decode(
                "utf-8"
            )
        )
        import aliyun_guard as guard

        guard.validate_config(guard.deep_merge(guard.DEFAULT_CONFIG, config_value))
    except BackupError:
        raise
    except Exception as exc:
        raise BackupError("备份配置校验失败: {}".format(exc)) from exc
    safety = create_backup(
        passphrase,
        root,
        root / "backups" / "before-restore-{}.agbackup".format(_stamp()),
        include_state=True,
        include_logs=include_logs,
    )
    restored = []
    for raw_name, metadata in sorted(payload["files"].items()):
        name = _safe_relative_path(raw_name)
        if name.startswith("logs/") and not include_logs:
            continue
        data = _b64decode(metadata.get("content", ""), name)
        destination = root / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        temporary = destination.with_name(destination.name + ".restore.tmp")
        temporary.write_bytes(data)
        mode = int(metadata.get("mode", 0o600)) & 0o777
        os.chmod(str(temporary), mode or 0o600)
        os.replace(str(temporary), str(destination))
        restored.append(name)
    return {"preview": preview, "restored": restored, "safety_backup": str(safety)}


def create_program_snapshot(app_dir=APP_DIR, version="unknown"):
    root = Path(app_dir)
    destination = root / "backups" / "program-{}-{}.tar.gz".format(
        _stamp(), str(version or "unknown").replace("/", "-")
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    existing = [name for name in PROGRAM_FILES if (root / name).is_file()]
    if not existing:
        raise BackupError("未找到可快照的程序文件")
    manifest = {
        "format": SNAPSHOT_FORMAT,
        "created_at": _now_text(),
        "version": str(version or "unknown"),
        "files": existing,
    }
    with tarfile.open(str(destination), "w:gz") as archive:
        for name in existing:
            archive.add(str(root / name), arcname=name, recursive=False)
        encoded = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")
        with tempfile.NamedTemporaryFile(delete=False) as handle:
            handle.write(encoded)
            manifest_path = Path(handle.name)
        try:
            archive.add(str(manifest_path), arcname="snapshot-manifest.json", recursive=False)
        finally:
            manifest_path.unlink(missing_ok=True)
    os.chmod(str(destination), 0o600)
    return destination


def list_program_snapshots(backup_dir=None, app_dir=APP_DIR):
    directory = Path(backup_dir) if backup_dir else Path(app_dir) / "backups"
    if not directory.exists():
        return []
    return sorted(directory.glob("program-*.tar.gz"), reverse=True)


def restore_program_snapshot(snapshot_path=None, app_dir=APP_DIR):
    root = Path(app_dir)
    snapshots = list_program_snapshots(app_dir=root)
    snapshot_source = (
        Path(snapshot_path) if snapshot_path else (snapshots[0] if snapshots else None)
    )
    if snapshot_source is None or not snapshot_source.is_file():
        raise BackupError("没有可用的程序回滚快照")
    try:
        snapshot_source.resolve().relative_to((root / "backups").resolve())
    except (OSError, ValueError) as exc:
        raise BackupError("程序快照必须位于本机备份目录") from exc
    with tempfile.TemporaryDirectory(prefix="aliyun-guard-rollback-") as directory:
        staging = Path(directory)
        try:
            with tarfile.open(str(snapshot_source), "r:gz") as archive:
                members = archive.getmembers()
                allowed = set(PROGRAM_FILES) | {"snapshot-manifest.json"}
                names = [member.name for member in members]
                if (
                    len(names) != len(set(names))
                    or names.count("snapshot-manifest.json") != 1
                    or any(
                        member.name not in allowed
                        or not member.isfile()
                        or member.size > MAX_FILE_BYTES
                        for member in members
                    )
                ):
                    raise BackupError("程序快照包含不安全文件")
                for member in members:
                    member_source = archive.extractfile(member)
                    if member_source is None:
                        raise BackupError("程序快照文件无法读取")
                    destination = staging / member.name
                    with member_source, destination.open("wb") as handle:
                        shutil.copyfileobj(member_source, handle)
        except (OSError, tarfile.TarError) as exc:
            raise BackupError("无法读取程序快照: {}".format(exc)) from exc
        manifest_path = staging / "snapshot-manifest.json"
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise BackupError("程序快照清单无效") from exc
        if manifest.get("format") != SNAPSHOT_FORMAT:
            raise BackupError("程序快照版本不受支持")
        manifest_files = manifest.get("files")
        if (
            not isinstance(manifest_files, list)
            or not manifest_files
            or len(manifest_files) != len(set(manifest_files))
            or any(
                name not in PROGRAM_FILES or not (staging / name).is_file()
                for name in manifest_files
            )
        ):
            raise BackupError("程序快照文件列表无效")
        current_snapshot = create_program_snapshot(root, "before-rollback")
        restored = []
        for name in manifest_files:
            destination = root / name
            temporary = destination.with_name(destination.name + ".rollback.tmp")
            shutil.copy2(str(staging / name), str(temporary))
            os.chmod(str(temporary), 0o755 if name.endswith(".sh") else 0o600)
            os.replace(str(temporary), str(destination))
            restored.append(name)
    return {
        "snapshot": str(snapshot_source),
        "version": str(manifest.get("version", "unknown")),
        "restored": restored,
        "safety_snapshot": str(current_snapshot),
    }
__AG_BACKUP_PY_EOF__
    cat > "$APP_DIR/s3_backup.py" <<'__AG_S3_BACKUP_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Encrypted backup storage for AWS S3 and S3-compatible services."""

import contextlib
import datetime as dt
import importlib
import json
import os
from pathlib import Path
import re
import tempfile
import urllib.parse

boto3 = None
Config = None
TransferConfig = None
BotoCoreError = ClientError = RuntimeError
BOTO_IMPORT_ERROR = None
backup_manager = None

try:
    import fcntl
except ImportError:  # pragma: no cover - deployed targets are Linux
    fcntl = None


DEFAULT_CONFIG = {
    "enabled": False,
    "bucket": "",
    "region": "us-east-1",
    "endpoint_url": "",
    "addressing_style": "auto",
    "prefix": "aliyun-guard",
    "access_key_id": "",
    "secret_access_key": "",
    "session_token": "",
    "backup_password": "",
    "schedule": "daily",
    "time": "03:00",
    "weekday": 0,
    "retention": 30,
    "include_state": True,
    "include_logs": False,
    "notification_mode": "errors",
    "server_side_encryption": "AES256",
    "kms_key_id": "",
}

STATE_NAME = "s3-backup-state.json"
LOCK_NAME = "s3-backup.lock"
MAX_REMOTE_ITEMS = 5000
RETRY_SECONDS = 15 * 60


class S3BackupError(RuntimeError):
    pass


def _load_boto3():
    global boto3, Config, TransferConfig, BotoCoreError, ClientError, BOTO_IMPORT_ERROR
    if boto3 is not None:
        return
    if BOTO_IMPORT_ERROR is not None:
        raise S3BackupError("缺少 S3 依赖 boto3: {}".format(BOTO_IMPORT_ERROR))
    try:
        boto3 = importlib.import_module("boto3")
        Config = importlib.import_module("botocore.config").Config
        exceptions = importlib.import_module("botocore.exceptions")
        BotoCoreError = exceptions.BotoCoreError
        ClientError = exceptions.ClientError
        TransferConfig = importlib.import_module("boto3.s3.transfer").TransferConfig
    except ImportError as exc:  # pragma: no cover - installer supplies boto3
        BOTO_IMPORT_ERROR = exc
        raise S3BackupError("缺少 S3 依赖 boto3: {}".format(exc)) from exc


def _backup_manager():
    global backup_manager
    if backup_manager is None:
        backup_manager = importlib.import_module("backup_manager")
    return backup_manager


def normalized_config(value):
    result = dict(DEFAULT_CONFIG)
    if isinstance(value, dict):
        result.update(value)
    result["bucket"] = str(result.get("bucket", "") or "").strip()
    result["region"] = str(result.get("region", "") or "us-east-1").strip()
    result["endpoint_url"] = str(result.get("endpoint_url", "") or "").strip().rstrip("/")
    result["prefix"] = str(result.get("prefix", "") or "aliyun-guard").strip().strip("/")
    for field in ("access_key_id", "secret_access_key", "session_token", "backup_password", "kms_key_id"):
        result[field] = str(result.get(field, "") or "").strip()
    return result


def validate_config(value, require_ready=None):
    config = normalized_config(value)
    for field in ("enabled", "include_state", "include_logs"):
        if not isinstance(config.get(field), bool):
            raise S3BackupError("s3_backup.{} 必须是布尔值".format(field))
    if config["schedule"] not in ("hourly", "daily", "weekly"):
        raise S3BackupError("S3 备份周期必须是 hourly、daily 或 weekly")
    if not re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d", str(config.get("time", ""))):
        raise S3BackupError("S3 备份时间必须是 HH:MM")
    try:
        config["weekday"] = int(config.get("weekday", 0))
        config["retention"] = int(config.get("retention", 30))
    except (TypeError, ValueError) as exc:
        raise S3BackupError("S3 星期和保留份数必须是整数") from exc
    if config["weekday"] < 0 or config["weekday"] > 6:
        raise S3BackupError("S3 每周备份日期必须在 0 到 6 之间")
    if config["retention"] < 1 or config["retention"] > 365:
        raise S3BackupError("S3 备份保留份数必须在 1 到 365 之间")
    if config["notification_mode"] not in ("always", "errors", "none"):
        raise S3BackupError("S3 通知模式必须是 always、errors 或 none")
    if config["server_side_encryption"] not in ("", "AES256", "aws:kms"):
        raise S3BackupError("S3 服务端加密必须是 AES256、aws:kms 或关闭")
    if config["addressing_style"] not in ("auto", "path", "virtual"):
        raise S3BackupError("S3 寻址方式必须是 auto、path 或 virtual")
    if config["server_side_encryption"] == "aws:kms" and not config["kms_key_id"]:
        raise S3BackupError("使用 SSE-KMS 时必须填写 KMS Key ID")
    if bool(config["access_key_id"]) != bool(config["secret_access_key"]):
        raise S3BackupError("S3 Access Key ID 和 Secret Access Key 必须同时填写或同时留空")
    if config["session_token"] and not config["access_key_id"]:
        raise S3BackupError("S3 Session Token 需要同时配置 Access Key")
    if config["endpoint_url"]:
        parsed = urllib.parse.urlsplit(config["endpoint_url"])
        if parsed.scheme not in ("http", "https") or not parsed.netloc or parsed.username or parsed.password:
            raise S3BackupError("S3 Endpoint 必须是无账号密码的 HTTP/HTTPS 地址")
        if parsed.scheme == "http" and parsed.hostname not in (
            "127.0.0.1",
            "localhost",
            "::1",
        ):
            raise S3BackupError("远程 S3 Endpoint 必须使用 HTTPS；HTTP 仅允许本机 MinIO")
    if config["prefix"]:
        if len(config["prefix"]) > 256 or any(part in (".", "..") for part in config["prefix"].split("/")):
            raise S3BackupError("S3 对象前缀无效")
    ready = config["enabled"] if require_ready is None else bool(require_ready)
    if ready:
        if not config["bucket"]:
            raise S3BackupError("S3 Bucket 不能为空")
        if not config["region"]:
            raise S3BackupError("S3 Region 不能为空")
        if len(config["backup_password"]) < 8:
            raise S3BackupError("S3 自动备份密码至少需要 8 个字符")
    return config


def _require_boto3():
    _load_boto3()


def create_client(value):
    _require_boto3()
    config = validate_config(value, require_ready=True)
    kwargs = {
        "service_name": "s3",
        "region_name": config["region"],
        "config": Config(
            connect_timeout=10,
            read_timeout=60,
            retries={"max_attempts": 3, "mode": "standard"},
            signature_version="s3v4",
            s3={"addressing_style": config["addressing_style"]},
        ),
    }
    if config["endpoint_url"]:
        kwargs["endpoint_url"] = config["endpoint_url"]
    if config["access_key_id"]:
        kwargs["aws_access_key_id"] = config["access_key_id"]
        kwargs["aws_secret_access_key"] = config["secret_access_key"]
        if config["session_token"]:
            kwargs["aws_session_token"] = config["session_token"]
    return boto3.client(**kwargs)


def _compact_error(exc, secrets=()):
    if ClientError is not RuntimeError and isinstance(exc, ClientError):
        error = exc.response.get("Error", {})
        text = "{}: {}".format(error.get("Code", "S3Error"), error.get("Message", str(exc)))
    else:
        text = str(exc)
    for secret in secrets:
        if secret:
            text = text.replace(str(secret), "***")
    return text.replace("\r", " ").replace("\n", " ")[:600]


def _config_secrets(config):
    return tuple(
        config.get(field, "")
        for field in ("access_key_id", "secret_access_key", "session_token", "backup_password")
        if config.get(field, "")
    )


def _call(label, operation, secrets=()):
    try:
        return operation()
    except (BotoCoreError, ClientError, OSError) as exc:
        raise S3BackupError(
            "{}失败: {}".format(label, _compact_error(exc, secrets=secrets))
        ) from exc


def object_prefix(value):
    config = normalized_config(value)
    return config["prefix"] + "/" if config["prefix"] else ""


def test_connection(value):
    config = validate_config(value, require_ready=True)
    client = create_client(config)
    started = dt.datetime.now().astimezone()
    _call(
        "S3 连接测试",
        lambda: client.list_objects_v2(
            Bucket=config["bucket"], Prefix=object_prefix(config), MaxKeys=1
        ),
        secrets=_config_secrets(config),
    )
    elapsed = (dt.datetime.now().astimezone() - started).total_seconds()
    return {
        "ok": True,
        "bucket": config["bucket"],
        "region": config["region"],
        "endpoint": config["endpoint_url"] or "AWS S3",
        "latency_ms": max(0, int(elapsed * 1000)),
    }


def _extra_args(config):
    backups = _backup_manager()
    result = {
        "ContentType": "application/json",
        "Metadata": {"format": backups.BACKUP_FORMAT},
    }
    encryption = config["server_side_encryption"]
    if encryption:
        result["ServerSideEncryption"] = encryption
    if encryption == "aws:kms":
        result["SSEKMSKeyId"] = config["kms_key_id"]
    return result


def list_backups(value, limit=100, client=None):
    config = validate_config(value, require_ready=True)
    client = client or create_client(config)
    prefix = object_prefix(config)
    items = []
    token = None
    while len(items) < MAX_REMOTE_ITEMS:
        kwargs = {"Bucket": config["bucket"], "Prefix": prefix, "MaxKeys": 1000}
        if token:
            kwargs["ContinuationToken"] = token
        response = _call(
            "读取 S3 备份列表",
            lambda kwargs=kwargs: client.list_objects_v2(**kwargs),
            secrets=_config_secrets(config),
        )
        for item in response.get("Contents", []):
            key = str(item.get("Key", ""))
            name = key[len(prefix):] if key.startswith(prefix) else ""
            if name and "/" not in name and key.endswith(".agbackup"):
                modified = item.get("LastModified")
                items.append(
                    {
                        "key": key,
                        "name": name,
                        "size": int(item.get("Size", 0)),
                        "modified_at": modified.isoformat() if hasattr(modified, "isoformat") else str(modified or ""),
                        "etag": str(item.get("ETag", "")).strip('"'),
                    }
                )
        if not response.get("IsTruncated"):
            break
        token = response.get("NextContinuationToken")
        if not token:
            break
    items.sort(key=lambda item: (item["modified_at"], item["key"]), reverse=True)
    return items[: max(1, min(int(limit), MAX_REMOTE_ITEMS))]


def prune_backups(value, client=None):
    config = validate_config(value, require_ready=True)
    client = client or create_client(config)
    items = list_backups(config, limit=MAX_REMOTE_ITEMS, client=client)
    expired = items[config["retention"] :]
    for item in expired:
        _call(
            "清理旧 S3 备份",
            lambda key=item["key"]: client.delete_object(Bucket=config["bucket"], Key=key),
            secrets=_config_secrets(config),
        )
    return [item["key"] for item in expired]


def prune_local_backups(app_dir, retention):
    local_items = sorted(
        (Path(app_dir) / "backups").glob("aliyun-guard-s3-*.agbackup"),
        key=lambda path: path.stat().st_mtime,
        reverse=True,
    )
    deleted = []
    for expired in local_items[int(retention) :]:
        expired.unlink(missing_ok=True)
        deleted.append(str(expired))
    return deleted


def create_and_upload(value, app_dir, now=None):
    config = validate_config(value, require_ready=True)
    backups = _backup_manager()
    now = now or dt.datetime.now().astimezone()
    stamp = now.strftime("%Y%m%d-%H%M%S-%f")
    filename = "aliyun-guard-s3-{}.agbackup".format(stamp)
    local_path = Path(app_dir) / "backups" / filename
    backups.create_backup(
        config["backup_password"],
        app_dir=Path(app_dir),
        output_path=local_path,
        include_state=config["include_state"],
        include_logs=config["include_logs"],
    )
    client = create_client(config)
    key = object_prefix(config) + filename
    try:
        _call(
            "上传 S3 加密备份",
            lambda: client.upload_file(
                str(local_path),
                config["bucket"],
                key,
                ExtraArgs=_extra_args(config),
                Config=TransferConfig(
                    multipart_threshold=backups.MAX_BACKUP_FILE_BYTES + 1
                ),
            ),
            secrets=_config_secrets(config),
        )
        deleted = prune_backups(config, client=client)
    finally:
        local_deleted = prune_local_backups(app_dir, config["retention"])
    return {
        "ok": True,
        "key": key,
        "filename": filename,
        "size": local_path.stat().st_size,
        "local_path": str(local_path),
        "deleted": deleted,
        "local_deleted": local_deleted,
        "bucket": config["bucket"],
    }


def _validate_remote_key(value, key):
    prefix = object_prefix(value)
    key = str(key or "").strip()
    name = key[len(prefix):] if key.startswith(prefix) else ""
    if (
        not name
        or len(key) > 1024
        or len(name) > 255
        or "/" in name
        or "\\" in name
        or not name.endswith(".agbackup")
    ):
        raise S3BackupError("S3 备份对象不在当前配置前缀下")
    return key, name


def download_backup(value, key, app_dir):
    config = validate_config(value, require_ready=True)
    backups = _backup_manager()
    key, name = _validate_remote_key(config, key)
    directory = Path(app_dir) / "backups"
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        dir=str(directory), prefix=".s3-download-", suffix=".agbackup", delete=False
    ) as handle:
        destination = Path(handle.name)
    temporary = destination.with_name(destination.name + ".tmp")
    client = create_client(config)
    try:
        metadata = _call(
            "读取 S3 备份信息",
            lambda: client.head_object(Bucket=config["bucket"], Key=key),
            secrets=_config_secrets(config),
        )
        if int(metadata.get("ContentLength", 0)) > backups.MAX_BACKUP_FILE_BYTES:
            raise S3BackupError("S3 备份文件超过大小限制")
        _call(
            "下载 S3 加密备份",
            lambda: client.download_file(config["bucket"], key, str(temporary)),
            secrets=_config_secrets(config),
        )
        if temporary.stat().st_size > backups.MAX_BACKUP_FILE_BYTES:
            raise S3BackupError("S3 备份文件超过大小限制")
        os.chmod(str(temporary), 0o600)
        os.replace(str(temporary), str(destination))
    except Exception:
        destination.unlink(missing_ok=True)
        raise
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def schedule_slot(value, now=None):
    config = validate_config(value, require_ready=True)
    now = now or dt.datetime.now().astimezone()
    hour, minute = (int(part) for part in config["time"].split(":"))
    if config["schedule"] == "hourly":
        target = now.replace(minute=minute, second=0, microsecond=0)
        return now.strftime("hourly:%Y%m%d%H") if now >= target else None
    if config["schedule"] == "daily":
        target = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
        return now.strftime("daily:%Y%m%d") if now >= target else None
    week_start = (now - dt.timedelta(days=now.weekday())).replace(
        hour=0, minute=0, second=0, microsecond=0
    )
    target = week_start + dt.timedelta(
        days=config["weekday"], hours=hour, minutes=minute
    )
    return "weekly:{}".format(week_start.strftime("%Y%m%d")) if now >= target else None


def _read_state(path):
    try:
        value = json.loads(Path(path).read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def read_status(app_dir):
    return _read_state(Path(app_dir) / STATE_NAME)


def _write_state(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(str(temporary), 0o600)
    os.replace(str(temporary), str(path))


@contextlib.contextmanager
def backup_lock(app_dir):
    path = Path(app_dir) / LOCK_NAME
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = path.open("a+")
    locked = True
    if fcntl is not None:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            locked = False
    try:
        yield locked
    finally:
        if locked and fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        handle.close()


def run_if_due(value, app_dir, now=None):
    config = validate_config(value, require_ready=False)
    if not config["enabled"]:
        return None
    config = validate_config(config, require_ready=True)
    now = now or dt.datetime.now().astimezone()
    slot = schedule_slot(config, now)
    if slot is None:
        return None
    state_path = Path(app_dir) / STATE_NAME
    with backup_lock(app_dir) as locked:
        if not locked:
            return {"ok": True, "skipped": "locked", "slot": slot}
        state = _read_state(state_path)
        if state.get("last_success_slot") == slot:
            return None
        if state.get("last_attempt_slot") == slot:
            try:
                last_attempt = dt.datetime.fromisoformat(state["last_attempt_at"])
                if (now - last_attempt).total_seconds() < RETRY_SECONDS:
                    return None
            except (KeyError, TypeError, ValueError):
                pass
        state.update(
            {
                "last_attempt_slot": slot,
                "last_attempt_at": now.isoformat(timespec="seconds"),
            }
        )
        _write_state(state_path, state)
        try:
            result = create_and_upload(config, app_dir, now=now)
            state.update(
                {
                    "last_success_slot": slot,
                    "last_success_at": now.isoformat(timespec="seconds"),
                    "last_key": result["key"],
                    "last_error": None,
                }
            )
            result["slot"] = slot
        except Exception as exc:
            error = _compact_error(
                exc,
                secrets=(
                    config["access_key_id"],
                    config["secret_access_key"],
                    config["session_token"],
                    config["backup_password"],
                ),
            )
            state["last_error"] = error
            result = {"ok": False, "slot": slot, "error": error}
        _write_state(state_path, state)
        return result
__AG_S3_BACKUP_PY_EOF__
    cat > "$APP_DIR/watchdog.py" <<'__AG_WATCHDOG_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""External heartbeat watchdog for Aliyun Guard."""

import argparse
import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys
import time


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
HEARTBEAT_FILE = Path(
    os.environ.get("ALIYUN_GUARD_HEARTBEAT", APP_DIR / "heartbeat.json")
)
WATCHDOG_STATE_FILE = Path(
    os.environ.get("ALIYUN_GUARD_WATCHDOG_STATE", APP_DIR / "watchdog-state.json")
)
BACKEND_FILE = APP_DIR / "service_backend"
DISABLED_FILE = APP_DIR / "disabled"
SERVICE_NAME = "aliyun-guard"


def _atomic_write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    with temporary.open("w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.chmod(str(temporary), 0o600)
    os.replace(str(temporary), str(path))


def read_json(path):
    try:
        with Path(path).open("r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def heartbeat_age(now=None):
    now = time.time() if now is None else float(now)
    heartbeat = read_json(HEARTBEAT_FILE)
    try:
        epoch = float(heartbeat.get("epoch"))
    except (TypeError, ValueError):
        return None, heartbeat
    return max(0.0, now - epoch), heartbeat


def backend_name():
    try:
        return BACKEND_FILE.read_text(encoding="utf-8").strip() or "unknown"
    except OSError:
        return "unknown"


def restart_backend(backend=None):
    backend = backend or backend_name()
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        return False, "Docker 容器由 restart policy 负责重启"
    if backend == "systemd":
        command = ["systemctl", "restart", SERVICE_NAME + ".service"]
    elif backend == "openrc":
        command = ["rc-service", SERVICE_NAME, "restart"]
    else:
        return False, "{} 后端不支持主动重启".format(backend)
    try:
        result = subprocess.run(
            command,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=30,
        )
    except Exception as exc:
        return False, str(exc)
    output = (result.stdout or "").strip()
    return result.returncode == 0, output or "exit {}".format(result.returncode)


def _notify(text):
    import aliyun_guard as guard

    config = guard.load_config()
    telegram = config.get("telegram", {})
    if not str(telegram.get("bot_token", "")).strip() or not str(
        telegram.get("chat_id", "")
    ).strip():
        return "Telegram 未配置"
    guard.send_telegram_message(telegram, text)
    return None


def has_valid_instance(config):
    for user in config.get("users", []):
        if not isinstance(user, dict):
            continue
        if all(
            str(user.get(field, "") or "").strip()
            for field in ("ak", "sk", "region", "instance_id")
        ):
            return True
    return False


def disabled_result(reason):
    state = read_json(WATCHDOG_STATE_FILE)
    state.update(
        {
            "checked_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "failed_checks": 0,
            "outage_notified": False,
            "last_status": "disabled",
            "disabled_reason": reason,
        }
    )
    _atomic_write(WATCHDOG_STATE_FILE, state)
    return {"status": "disabled", "reason": reason, "failed_checks": 0}


def check_once(now=None, restart=True, notify=True):
    import aliyun_guard as guard

    now = time.time() if now is None else float(now)
    config = guard.load_config()
    watchdog = config.get("watchdog", {})
    if not isinstance(watchdog, dict) or not watchdog.get("enabled", True):
        return disabled_result("watchdog_disabled")
    if DISABLED_FILE.exists():
        return disabled_result("service_paused")
    if not has_valid_instance(config):
        return disabled_result("no_valid_instances")
    timeout_seconds = max(120, int(watchdog.get("timeout_seconds", 600)))
    failure_threshold = max(1, int(watchdog.get("failure_threshold", 2)))
    age, heartbeat = heartbeat_age(now)
    state = read_json(WATCHDOG_STATE_FILE)
    stale = age is None or age > timeout_seconds
    failed = int(state.get("failed_checks", 0) or 0)
    outage_notified = bool(state.get("outage_notified", False))
    result = {
        "status": "healthy",
        "heartbeat_age_seconds": age,
        "failed_checks": 0,
        "last_heartbeat": heartbeat.get("at"),
        "restart_attempted": False,
        "restart_ok": None,
        "notification_error": None,
    }
    if stale:
        failed += 1
        result["status"] = "stale"
        result["failed_checks"] = failed
        if failed >= failure_threshold:
            result["status"] = "outage"
            if restart:
                result["restart_attempted"] = True
                result["restart_ok"], result["restart_detail"] = restart_backend()
            if notify and not outage_notified:
                age_text = "尚未生成心跳" if age is None else "已失联 {:.0f} 秒".format(age)
                try:
                    result["notification_error"] = _notify(
                        "Aliyun Guard 监控失联\n"
                        "时间: {}\n"
                        "状态: {}\n"
                        "连续检查失败: {} 次\n"
                        "自动重启: {}".format(
                            dt.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S"),
                            age_text,
                            failed,
                            "成功" if result.get("restart_ok") else "未成功或不支持",
                        )
                    )
                except Exception as exc:
                    result["notification_error"] = guard.compact_error(exc)
                outage_notified = True
    else:
        if outage_notified and notify:
            try:
                result["notification_error"] = _notify(
                    "Aliyun Guard 监控已恢复\n"
                    "时间: {}\n"
                    "当前心跳延迟: {:.0f} 秒".format(
                        dt.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S"),
                        age,
                    )
                )
            except Exception as exc:
                result["notification_error"] = guard.compact_error(exc)
            result["status"] = "recovered"
        failed = 0
        outage_notified = False
    state.update(
        {
            "checked_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "failed_checks": failed,
            "outage_notified": outage_notified,
            "last_status": result["status"],
            "last_heartbeat": heartbeat.get("at"),
        }
    )
    _atomic_write(WATCHDOG_STATE_FILE, state)
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description="Aliyun Guard 外部心跳看门狗")
    parser.add_argument("--no-restart", action="store_true")
    parser.add_argument("--no-notify", action="store_true")
    args = parser.parse_args(argv)
    try:
        result = check_once(
            restart=not args.no_restart, notify=not args.no_notify
        )
        print(json.dumps(result, ensure_ascii=False, sort_keys=True))
        return 1 if result.get("status") == "outage" else 0
    except Exception as exc:
        print("看门狗检查失败: {}".format(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
__AG_WATCHDOG_PY_EOF__
    cat > "$APP_DIR/telegram_proxy.py" <<'__AG_PROXY_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Telegram proxy helpers backed by an official sing-box binary."""

import atexit
import base64
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import platform
import shutil
import socket
import ssl
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.parse
import urllib.request


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
SING_BOX_VERSION = "1.13.14"
SING_BOX_BINARY = APP_DIR / "bin" / "sing-box"
SING_BOX_RELEASE_BASE = (
    "https://github.com/SagerNet/sing-box/releases/download/v{}".format(SING_BOX_VERSION)
)
SING_BOX_ASSETS = {
    "386": (
        "sing-box-1.13.14-linux-386.tar.gz",
        "4d1c66260dfcb2120fde6c1c5ad125ce0f94769843c34aab4eef53c8d3bf3ae9",
    ),
    "amd64": (
        "sing-box-1.13.14-linux-amd64.tar.gz",
        "f48703461a15476951ac4967cdad339d986f4b8096b4eb3ff0829a500502d697",
    ),
    "arm64": (
        "sing-box-1.13.14-linux-arm64.tar.gz",
        "4742df6a4314e8ecc41736849fca6d73b8f9e91b6e8b06ee794ff17ba180579e",
    ),
    "armv7": (
        "sing-box-1.13.14-linux-armv7.tar.gz",
        "e01a58d28512b1447ab6156017afdeeaa306169a95d27abc00e112599e4ae46c",
    ),
}
SUPPORTED_NODE_SCHEMES = (
    "vless",
    "vmess",
    "ss",
    "trojan",
    "hysteria2",
    "hy2",
    "tuic",
    "anytls",
)
MAX_SUBSCRIPTION_BYTES = 2 * 1024 * 1024
SUBSCRIPTION_TIMEOUT_SECONDS = 20

_PROCESS = None
_PROCESS_KEY = None
_PROCESS_PROXY_URL = None
_PROCESS_DIR = None
_PROCESS_LOG = None
_PROCESS_LOCK = threading.RLock()


class ProxyError(RuntimeError):
    pass


def _decode_base64(value):
    value = urllib.parse.unquote(str(value or "").strip())
    value += "=" * (-len(value) % 4)
    try:
        return base64.urlsafe_b64decode(value.encode("ascii")).decode("utf-8")
    except Exception:
        raise ProxyError("节点链接包含无效的 Base64 数据")


def _query_value(query, *names, **kwargs):
    default = kwargs.get("default", "")
    for name in names:
        values = query.get(name)
        if values:
            return str(values[0])
    return default


def _truthy(value):
    return str(value or "").strip().lower() in ("1", "true", "yes", "on")


def _require_server(parsed):
    try:
        port = parsed.port
    except ValueError:
        raise ProxyError("节点端口无效")
    if not parsed.hostname or not port:
        raise ProxyError("节点链接缺少服务器地址或端口")
    return parsed.hostname, port


def _build_tls(query, server, security):
    if security not in ("tls", "reality"):
        return None
    tls = {
        "enabled": True,
        "server_name": _query_value(
            query, "sni", "serverName", "server_name", "peer", default=server
        ),
    }
    if _truthy(
        _query_value(query, "allowInsecure", "allow_insecure", "insecure")
    ):
        tls["insecure"] = True
    alpn = _query_value(query, "alpn")
    if alpn:
        tls["alpn"] = [item.strip() for item in alpn.split(",") if item.strip()]
    fingerprint = _query_value(query, "fp", "fingerprint")
    if fingerprint and fingerprint.lower() != "none":
        tls["utls"] = {"enabled": True, "fingerprint": fingerprint}
    if security == "reality":
        public_key = _query_value(query, "pbk", "publicKey")
        if not public_key:
            raise ProxyError("Reality 节点缺少 public key（pbk）")
        tls["reality"] = {
            "enabled": True,
            "public_key": public_key,
            "short_id": _query_value(query, "sid", "shortId"),
        }
    return tls


def _build_transport(network, query, host="", path=""):
    network = str(network or "tcp").strip().lower()
    if network in ("", "tcp", "raw"):
        return None
    if network == "ws":
        transport = {
            "type": "ws",
            "path": urllib.parse.unquote(path or _query_value(query, "path", default="/")),
        }
        ws_host = host or _query_value(query, "host")
        if ws_host:
            transport["headers"] = {"Host": ws_host}
        return transport
    if network == "grpc":
        return {
            "type": "grpc",
            "service_name": urllib.parse.unquote(
                path or _query_value(query, "serviceName", "service_name", "path")
            ),
        }
    if network in ("http", "h2"):
        transport = {
            "type": "http",
            "path": urllib.parse.unquote(path or _query_value(query, "path", default="/")),
        }
        http_host = host or _query_value(query, "host")
        if http_host:
            transport["host"] = [http_host]
        return transport
    if network in ("httpupgrade", "http-upgrade"):
        transport = {
            "type": "httpupgrade",
            "path": urllib.parse.unquote(path or _query_value(query, "path", default="/")),
        }
        upgrade_host = host or _query_value(query, "host")
        if upgrade_host:
            transport["host"] = upgrade_host
        return transport
    raise ProxyError("暂不支持节点传输类型: {}".format(network))


def parse_vless_link(link):
    parsed = urllib.parse.urlsplit(link)
    server, port = _require_server(parsed)
    uuid = urllib.parse.unquote(parsed.username or "").strip()
    if not uuid:
        raise ProxyError("VLESS 节点缺少 UUID")
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    outbound = {
        "type": "vless",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "uuid": uuid,
    }
    flow = _query_value(query, "flow")
    if flow:
        outbound["flow"] = flow
    packet_encoding = _query_value(query, "packetEncoding", "packet_encoding")
    if packet_encoding:
        outbound["packet_encoding"] = packet_encoding
    security = _query_value(query, "security").lower()
    tls = _build_tls(query, server, security)
    if tls:
        outbound["tls"] = tls
    transport = _build_transport(
        _query_value(query, "type", default="tcp"),
        query,
        _query_value(query, "host"),
        _query_value(query, "path"),
    )
    if transport:
        outbound["transport"] = transport
    return outbound


def parse_vmess_link(link):
    encoded = link[len("vmess://"):].split("#", 1)[0].strip()
    try:
        data = json.loads(_decode_base64(encoded))
    except ValueError:
        raise ProxyError("VMess 节点内容不是有效 JSON")
    if not isinstance(data, dict):
        raise ProxyError("VMess 节点内容格式无效")
    server = str(data.get("add", "")).strip()
    uuid = str(data.get("id", "")).strip()
    try:
        port = int(data.get("port", 0))
        alter_id = int(data.get("aid", 0) or 0)
    except (TypeError, ValueError):
        raise ProxyError("VMess 节点端口或 alterId 无效")
    if not server or not port or not uuid:
        raise ProxyError("VMess 节点缺少服务器、端口或 UUID")
    outbound = {
        "type": "vmess",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "uuid": uuid,
        "security": str(data.get("scy", "auto") or "auto"),
        "alter_id": alter_id,
    }
    query = {
        "sni": [str(data.get("sni", ""))],
        "alpn": [str(data.get("alpn", ""))],
        "fp": [str(data.get("fp", ""))],
        "allowInsecure": [str(data.get("allowInsecure", ""))],
    }
    security = "tls" if str(data.get("tls", "")).lower() in ("tls", "1", "true") else ""
    tls = _build_tls(query, server, security)
    if tls:
        outbound["tls"] = tls
    transport = _build_transport(
        data.get("net", "tcp"),
        {},
        str(data.get("host", "")),
        str(data.get("path", "")),
    )
    if transport:
        outbound["transport"] = transport
    return outbound


def parse_shadowsocks_link(link):
    raw = link[len("ss://"):]
    raw = raw.split("#", 1)[0]
    main, separator, raw_query = raw.partition("?")
    if "@" not in main:
        main = _decode_base64(main)
    userinfo, marker, server_part = main.rpartition("@")
    if not marker:
        raise ProxyError("Shadowsocks 节点格式无效")
    userinfo = urllib.parse.unquote(userinfo)
    if ":" not in userinfo:
        userinfo = _decode_base64(userinfo)
    method, marker, password = userinfo.partition(":")
    if not marker or not method or not password:
        raise ProxyError("Shadowsocks 节点缺少加密方式或密码")
    parsed = urllib.parse.urlsplit("ss://placeholder@{}".format(server_part))
    server, port = _require_server(parsed)
    outbound = {
        "type": "shadowsocks",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "method": method,
        "password": urllib.parse.unquote(password),
    }
    query = urllib.parse.parse_qs(raw_query, keep_blank_values=True)
    plugin_spec = urllib.parse.unquote(_query_value(query, "plugin"))
    if plugin_spec:
        plugin_parts = plugin_spec.split(";")
        outbound["plugin"] = plugin_parts[0]
        if len(plugin_parts) > 1:
            outbound["plugin_opts"] = ";".join(plugin_parts[1:])
    return outbound


def _parsed_password(parsed, label):
    username = urllib.parse.unquote(parsed.username or "").strip()
    password = urllib.parse.unquote(parsed.password or "").strip()
    if username and password:
        return "{}:{}".format(username, password)
    value = username or password
    if not value:
        raise ProxyError("{} 节点缺少密码或认证信息".format(label))
    return value


def parse_trojan_link(link):
    parsed = urllib.parse.urlsplit(link)
    server, port = _require_server(parsed)
    password = _parsed_password(parsed, "Trojan")
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    outbound = {
        "type": "trojan",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "password": password,
    }
    security = _query_value(query, "security", default="tls").lower()
    tls = _build_tls(query, server, security)
    if tls:
        outbound["tls"] = tls
    transport = _build_transport(
        _query_value(query, "type", "network", default="tcp"),
        query,
        _query_value(query, "host"),
        _query_value(query, "path"),
    )
    if transport:
        outbound["transport"] = transport
    return outbound


def parse_hysteria2_link(link):
    parsed = urllib.parse.urlsplit(link)
    server, port = _require_server(parsed)
    password = _parsed_password(parsed, "Hysteria2")
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    outbound = {
        "type": "hysteria2",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "password": password,
        "tls": _build_tls(query, server, "tls"),
    }
    obfs_type = _query_value(query, "obfs", "obfs_type")
    obfs_password = _query_value(
        query, "obfs-password", "obfs_password", "obfsParam"
    )
    if obfs_type:
        if not obfs_password:
            raise ProxyError("Hysteria2 混淆缺少密码")
        outbound["obfs"] = {"type": obfs_type, "password": obfs_password}
    return outbound


def parse_tuic_link(link):
    parsed = urllib.parse.urlsplit(link)
    server, port = _require_server(parsed)
    uuid = urllib.parse.unquote(parsed.username or "").strip()
    password = urllib.parse.unquote(parsed.password or "").strip()
    if not uuid or not password:
        raise ProxyError("TUIC 节点缺少 UUID 或密码")
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    outbound = {
        "type": "tuic",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "uuid": uuid,
        "password": password,
        "congestion_control": _query_value(
            query, "congestion_control", "congestion-controller", default="bbr"
        ),
        "tls": _build_tls(query, server, "tls"),
    }
    udp_relay_mode = _query_value(query, "udp_relay_mode", "udp-relay-mode")
    if udp_relay_mode:
        outbound["udp_relay_mode"] = udp_relay_mode
    if _truthy(_query_value(query, "zero_rtt_handshake", "allow_insecure_0rtt")):
        outbound["zero_rtt_handshake"] = True
    return outbound


def parse_anytls_link(link):
    parsed = urllib.parse.urlsplit(link)
    server, port = _require_server(parsed)
    password = _parsed_password(parsed, "AnyTLS")
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    return {
        "type": "anytls",
        "tag": "telegram-node",
        "server": server,
        "server_port": port,
        "password": password,
        "tls": _build_tls(query, server, "tls"),
    }


def parse_node_link(link):
    link = str(link or "").strip()
    try:
        scheme = urllib.parse.urlsplit(link).scheme.lower()
        if scheme == "vless":
            return parse_vless_link(link)
        if scheme == "vmess":
            return parse_vmess_link(link)
        if scheme == "ss":
            return parse_shadowsocks_link(link)
        if scheme == "trojan":
            return parse_trojan_link(link)
        if scheme in ("hysteria2", "hy2"):
            return parse_hysteria2_link(link)
        if scheme == "tuic":
            return parse_tuic_link(link)
        if scheme == "anytls":
            return parse_anytls_link(link)
    except ProxyError:
        raise
    except ValueError as exc:
        raise ProxyError("节点链接格式无效: {}".format(exc))
    raise ProxyError(
        "节点链接协议不受支持；可使用 VLESS、VMess、Shadowsocks、Trojan、"
        "Hysteria2、TUIC 或 AnyTLS"
    )


def is_node_link(value):
    try:
        scheme = urllib.parse.urlsplit(str(value or "").strip()).scheme.lower()
    except ValueError:
        return False
    return scheme in SUPPORTED_NODE_SCHEMES


def _subscription_target(value):
    value = str(value or "").strip()
    try:
        parsed = urllib.parse.urlsplit(value)
    except ValueError:
        raise ProxyError("订阅链接格式无效")
    if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
        raise ProxyError("订阅链接必须是有效的 HTTP 或 HTTPS 地址")
    host = parsed.hostname.rstrip(".").lower()
    if host == "localhost" or host.endswith(".localhost") or host.endswith(".local"):
        raise ProxyError("订阅链接不能指向本机或内网地址")
    try:
        port = parsed.port
    except ValueError:
        raise ProxyError("订阅链接端口无效")
    try:
        addresses = socket.getaddrinfo(
            host,
            port or (443 if parsed.scheme.lower() == "https" else 80),
            type=socket.SOCK_STREAM,
        )
    except (OSError, ValueError):
        raise ProxyError("无法解析订阅服务器地址")
    resolved = []
    for item in addresses:
        address_text = str(item[4][0]).split("%", 1)[0]
        try:
            address = ipaddress.ip_address(address_text)
        except ValueError:
            raise ProxyError("订阅服务器返回了无效地址")
        if address not in resolved:
            resolved.append(address)
    if not resolved or any(not address.is_global for address in resolved):
        raise ProxyError("订阅链接不能指向本机或内网地址")
    return value, parsed, tuple(str(address) for address in resolved)


def _subscription_url(value):
    return _subscription_target(value)[0]


class _PinnedHTTPConnection(http.client.HTTPConnection):
    def __init__(self, host, port, address, timeout):
        super().__init__(host, port=port, timeout=timeout)
        self._resolved_address = address

    def connect(self):
        self.sock = socket.create_connection(
            (self._resolved_address, self.port),
            self.timeout,
            self.source_address,
        )


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    def __init__(self, host, port, address, timeout):
        super().__init__(
            host,
            port=port,
            timeout=timeout,
            context=ssl.create_default_context(),
        )
        self._resolved_address = address

    def connect(self):
        self.sock = socket.create_connection(
            (self._resolved_address, self.port),
            self.timeout,
            self.source_address,
        )
        self.sock = self._context.wrap_socket(
            self.sock, server_hostname=self.host
        )


def _subscription_request(url, timeout):
    safe_url, parsed, addresses = _subscription_target(url)
    scheme = parsed.scheme.lower()
    port = parsed.port or (443 if scheme == "https" else 80)
    host = parsed.hostname
    host_header = "[{}]".format(host) if ":" in host else host
    if port != (443 if scheme == "https" else 80):
        host_header = "{}:{}".format(host_header, port)
    target = urllib.parse.urlunsplit(
        ("", "", parsed.path or "/", parsed.query, "")
    )
    headers = {
        "Host": host_header,
        "User-Agent": "Aliyun-Guard-Subscription/1",
        "Accept": "text/plain, application/octet-stream;q=0.9, */*;q=0.1",
        "Accept-Encoding": "identity",
        "Connection": "close",
    }
    last_error = None
    for address in addresses:
        connection = None
        try:
            connection_type = (
                _PinnedHTTPSConnection if scheme == "https" else _PinnedHTTPConnection
            )
            connection = connection_type(host, port, address, timeout)
            connection.request("GET", target, headers=headers)
            response = connection.getresponse()
            content_length = response.getheader("Content-Length")
            if content_length and int(content_length) > MAX_SUBSCRIPTION_BYTES:
                raise ProxyError("订阅内容超过 2 MiB 限制")
            content = response.read(MAX_SUBSCRIPTION_BYTES + 1)
            return (
                response.status,
                response.getheader("Location"),
                content,
                safe_url,
            )
        except ProxyError:
            raise
        except (OSError, ValueError, http.client.HTTPException) as exc:
            last_error = exc
        finally:
            if connection is not None:
                connection.close()
    raise ProxyError("订阅下载失败") from last_error


def _subscription_nodes_from_text(text):
    nodes = []
    seen_nodes = set()
    for raw_line in str(text or "").replace("\r", "\n").split("\n"):
        value = raw_line.strip().lstrip("\ufeff")
        if value.startswith("- "):
            value = value[2:].strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1].strip()
        if not is_node_link(value):
            continue
        try:
            parse_node_link(value)
        except ProxyError:
            continue
        if value not in seen_nodes:
            seen_nodes.add(value)
            nodes.append(value)
    return nodes


def parse_subscription_content(content):
    if isinstance(content, bytes):
        try:
            text = content.decode("utf-8-sig")
        except UnicodeDecodeError:
            raise ProxyError("订阅内容不是有效的 UTF-8 文本")
    else:
        text = str(content or "").lstrip("\ufeff")
    nodes = _subscription_nodes_from_text(text)
    if nodes:
        return nodes
    compact = "".join(text.split())
    if compact:
        compact += "=" * (-len(compact) % 4)
        try:
            decoded = base64.b64decode(
                compact.encode("ascii"), altchars=b"-_", validate=True
            ).decode("utf-8-sig")
        except (ValueError, UnicodeError):
            decoded = ""
        nodes = _subscription_nodes_from_text(decoded)
    if not nodes:
        raise ProxyError("订阅中没有可用的受支持节点链接")
    return nodes


def fetch_subscription_nodes(subscription_url, timeout=SUBSCRIPTION_TIMEOUT_SECONDS):
    current_url = _subscription_url(subscription_url)
    request_timeout = max(3, int(timeout))
    for _redirect in range(6):
        status, location, content, final_url = _subscription_request(
            current_url, request_timeout
        )
        if status in (301, 302, 303, 307, 308):
            if not location:
                raise ProxyError("订阅重定向缺少目标地址")
            current_url = _subscription_url(
                urllib.parse.urljoin(final_url, location)
            )
            continue
        if status < 200 or status >= 300:
            raise ProxyError("订阅下载返回 HTTP {}".format(status))
        if len(content) > MAX_SUBSCRIPTION_BYTES:
            raise ProxyError("订阅内容超过 2 MiB 限制")
        return parse_subscription_content(content)
    raise ProxyError("订阅重定向次数过多")


def _clean_display_label(value, limit=80):
    value = "".join(char if char.isprintable() else " " for char in str(value or ""))
    return " ".join(value.split())[:limit]


def _node_remark(link, outbound):
    parsed = urllib.parse.urlsplit(link)
    remark = _clean_display_label(urllib.parse.unquote(parsed.fragment))
    if not remark and outbound.get("type") == "vmess":
        encoded = link[len("vmess://"):].split("#", 1)[0].strip()
        try:
            data = json.loads(_decode_base64(encoded))
            if isinstance(data, dict):
                remark = _clean_display_label(data.get("ps"))
        except (ProxyError, ValueError):
            pass
    if remark:
        return remark
    server = _clean_display_label(outbound.get("server"))
    port = outbound.get("server_port")
    if ":" in server:
        server = "[{}]".format(server)
    return "{}:{}".format(server, port) if server and port else server


def describe_node_link(link):
    outbound = parse_node_link(link)
    remark = _node_remark(str(link or "").strip(), outbound)
    if remark:
        return "{} 节点（{}）".format(outbound["type"].upper(), remark)
    return "{} 节点".format(outbound["type"].upper())


def build_sing_box_config(node_link, listen_port):
    return {
        "log": {"level": "warn", "timestamp": True},
        "inbounds": [
            {
                "type": "socks",
                "tag": "telegram-in",
                "listen": "127.0.0.1",
                "listen_port": int(listen_port),
            }
        ],
        "outbounds": [parse_node_link(node_link)],
    }


def _architecture():
    machine = platform.machine().lower()
    mapping = {
        "x86_64": "amd64",
        "amd64": "amd64",
        "aarch64": "arm64",
        "arm64": "arm64",
        "armv7l": "armv7",
        "armv7": "armv7",
        "i386": "386",
        "i686": "386",
        "x86": "386",
    }
    architecture = mapping.get(machine)
    if not architecture:
        raise ProxyError("暂不支持当前 CPU 架构: {}".format(machine or "unknown"))
    return architecture


def find_sing_box():
    candidates = [
        os.environ.get("ALIYUN_GUARD_SING_BOX", ""),
        str(SING_BOX_BINARY),
        shutil.which("sing-box") or "",
    ]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _check_binary(path):
    try:
        result = subprocess.run(
            [str(path), "version"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=10,
            check=False,
            text=True,
        )
    except Exception as exc:
        raise ProxyError("无法执行 sing-box: {}".format(exc))
    if result.returncode != 0:
        raise ProxyError("sing-box 自检失败")


def install_sing_box(progress=None):
    existing = find_sing_box()
    if existing:
        _check_binary(existing)
        return existing
    if platform.system().lower() != "linux":
        raise ProxyError("自动安装 sing-box 仅支持 Linux")
    architecture = _architecture()
    asset_name, expected_sha256 = SING_BOX_ASSETS[architecture]
    url = "{}/{}".format(SING_BOX_RELEASE_BASE, asset_name)
    if progress:
        progress("正在下载官方 sing-box {} ({})...".format(SING_BOX_VERSION, architecture))
    APP_DIR.mkdir(parents=True, exist_ok=True)
    bin_dir = SING_BOX_BINARY.parent
    bin_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(str(bin_dir), 0o700)
    with tempfile.TemporaryDirectory(prefix="aliyun-guard-sing-box-") as directory:
        archive_path = Path(directory) / asset_name
        digest = hashlib.sha256()
        request = urllib.request.Request(url, headers={"User-Agent": "Aliyun-Guard-Installer"})
        try:
            with urllib.request.urlopen(request, timeout=90) as response, archive_path.open("wb") as handle:
                while True:
                    chunk = response.read(1024 * 1024)
                    if not chunk:
                        break
                    digest.update(chunk)
                    handle.write(chunk)
        except Exception as exc:
            raise ProxyError("sing-box 下载失败: {}".format(exc))
        if digest.hexdigest() != expected_sha256:
            raise ProxyError("sing-box SHA-256 校验失败，已拒绝安装")
        try:
            with tarfile.open(str(archive_path), "r:gz") as archive:
                members = [
                    member for member in archive.getmembers()
                    if member.isfile() and Path(member.name).name == "sing-box"
                ]
                if len(members) != 1:
                    raise ProxyError("sing-box 压缩包结构无效")
                source = archive.extractfile(members[0])
                if source is None:
                    raise ProxyError("无法读取 sing-box 可执行文件")
                temporary_binary = bin_dir / "sing-box.tmp"
                with temporary_binary.open("wb") as target:
                    shutil.copyfileobj(source, target)
                    target.flush()
                    os.fsync(target.fileno())
                os.chmod(str(temporary_binary), 0o700)
                os.replace(str(temporary_binary), str(SING_BOX_BINARY))
        except ProxyError:
            raise
        except Exception as exc:
            raise ProxyError("sing-box 解压失败: {}".format(exc))
    _check_binary(SING_BOX_BINARY)
    return str(SING_BOX_BINARY)


def _free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def _read_log(directory):
    if not directory:
        return ""
    path = Path(directory) / "sing-box.log"
    try:
        return path.read_text(encoding="utf-8", errors="replace")[-1200:].strip()
    except OSError:
        return ""


def _terminate_process(process):
    if process is None:
        return
    try:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
    except (OSError, subprocess.SubprocessError):
        pass


def _cleanup_runtime(process=None, log_handle=None, directory=None):
    try:
        _terminate_process(process)
    finally:
        if log_handle is not None:
            try:
                log_handle.close()
            except OSError:
                pass
        if directory:
            shutil.rmtree(directory, ignore_errors=True)


def stop_node_proxy():
    global _PROCESS, _PROCESS_KEY, _PROCESS_PROXY_URL, _PROCESS_DIR, _PROCESS_LOG
    with _PROCESS_LOCK:
        process = _PROCESS
        log_handle = _PROCESS_LOG
        directory = _PROCESS_DIR
        _PROCESS = None
        _PROCESS_KEY = None
        _PROCESS_PROXY_URL = None
        _PROCESS_DIR = None
        _PROCESS_LOG = None
        _cleanup_runtime(process, log_handle, directory)


def ensure_node_proxy(node_link, startup_timeout=12):
    global _PROCESS, _PROCESS_KEY, _PROCESS_PROXY_URL, _PROCESS_DIR, _PROCESS_LOG
    node_link = str(node_link or "").strip()
    key = hashlib.sha256(node_link.encode("utf-8")).hexdigest()
    with _PROCESS_LOCK:
        if _PROCESS is not None and _PROCESS.poll() is None and _PROCESS_KEY == key:
            return _PROCESS_PROXY_URL
        stop_node_proxy()
        binary = find_sing_box()
        if not binary:
            raise ProxyError("未安装 sing-box，请在 Telegram 连接设置中重新测试并安装")
        port = _free_port()
        config = build_sing_box_config(node_link, port)
        runtime_root = APP_DIR / "runtime"
        runtime_root.mkdir(parents=True, exist_ok=True)
        os.chmod(str(runtime_root), 0o700)
        directory = None
        log_handle = None
        process = None
        managed = False
        try:
            directory = tempfile.mkdtemp(prefix="telegram-node-", dir=str(runtime_root))
            os.chmod(directory, 0o700)
            config_path = Path(directory) / "config.json"
            config_path.write_text(
                json.dumps(config, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            os.chmod(str(config_path), 0o600)
            try:
                check = subprocess.run(
                    [binary, "check", "-c", str(config_path)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    timeout=15,
                    check=False,
                    text=True,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                raise ProxyError("无法执行 sing-box 节点配置校验") from exc
            if check.returncode != 0:
                raise ProxyError("sing-box 节点配置校验失败")
            log_path = Path(directory) / "sing-box.log"
            log_handle = log_path.open("a", encoding="utf-8")
            os.chmod(str(log_path), 0o600)
            try:
                process = subprocess.Popen(
                    [binary, "run", "-c", str(config_path)],
                    stdin=subprocess.DEVNULL,
                    stdout=log_handle,
                    stderr=subprocess.STDOUT,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                raise ProxyError("无法启动 sing-box 进程") from exc
            deadline = time.monotonic() + max(3, startup_timeout)
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    break
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.3):
                        _PROCESS = process
                        _PROCESS_KEY = key
                        _PROCESS_PROXY_URL = "socks5h://127.0.0.1:{}".format(port)
                        _PROCESS_DIR = directory
                        _PROCESS_LOG = log_handle
                        managed = True
                        return _PROCESS_PROXY_URL
                except OSError:
                    time.sleep(0.15)
            _terminate_process(process)
            detail = _read_log(directory)
            if detail:
                raise ProxyError("sing-box 启动失败: {}".format(detail))
            raise ProxyError("sing-box 启动失败或本地代理端口未就绪")
        finally:
            if not managed:
                _cleanup_runtime(process, log_handle, directory)


atexit.register(stop_node_proxy)
__AG_PROXY_PY_EOF__
    cat > "$APP_DIR/telegram_control.py" <<'__AG_CONTROL_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Secure Telegram command polling for Aliyun Guard."""

import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import secrets
import threading
import time

import cdt_bot


POLL_TIMEOUT_SECONDS = 20
RETRY_WAIT_SECONDS = 5
CONFIRM_TTL_SECONDS = 90
SCHEDULE_INPUT_TTL_SECONDS = 300

BOT_COMMANDS = [
    {"command": "status", "description": "查看最近检测状态"},
    {"command": "instances", "description": "查看监控实例"},
    {"command": "check", "description": "立即执行一轮检测"},
    {"command": "poweron", "description": "选择实例开机"},
    {"command": "poweroff", "description": "选择实例关机"},
    {"command": "schedule", "description": "管理定时开关机"},
    {"command": "cdt", "description": "CDT 流量调度总览"},
    {"command": "domains", "description": "查看域名与 DDNS"},
    {"command": "groups", "description": "查看分组"},
    {"command": "eip", "description": "更换实例 EIP"},
    {"command": "help", "description": "显示控制菜单"},
]


def _token_fingerprint(token):
    return hashlib.sha256(str(token or "").encode("utf-8")).hexdigest()[:24]


def _control_state_path(guard):
    configured = os.environ.get("ALIYUN_GUARD_TELEGRAM_CONTROL_STATE")
    if configured:
        return Path(configured)
    return guard.STATE_FILE.with_name("telegram-control-state.json")


def _load_offset(guard, fingerprint):
    path = _control_state_path(guard)
    try:
        data = guard.load_json(path, {})
        if data.get("token_fingerprint") != fingerprint:
            return None
        offset = int(data.get("offset", 0))
        return max(0, offset)
    except Exception:
        return None


def _save_offset(guard, fingerprint, offset):
    guard.atomic_write_json(
        _control_state_path(guard),
        {"token_fingerprint": fingerprint, "offset": max(0, int(offset))},
        mode=0o600,
    )


def _format_traffic(value):
    try:
        return "{:.2f} GB".format(float(value))
    except (TypeError, ValueError):
        return "暂无"


def build_status_text(guard, config=None, state=None):
    config = config or guard.load_config()
    state = state or guard.load_state()
    finished = state.get("last_cycle_finished_at") or "尚未完成检测"
    if state.get("last_cycle_finished_at"):
        result = "正常" if state.get("last_cycle_ok") else "存在错误"
    else:
        result = "暂无"
    lines = [
        "Aliyun Guard 状态",
        "最近检测: {}".format(finished),
        "检测结果: {}".format(result),
        "检测次数: {}".format(int(state.get("cycle_count", 0) or 0)),
        "监控实例: {} 个".format(len(config.get("users", []))),
    ]
    telegram_error = str(state.get("telegram_error", "") or "").strip()
    if telegram_error:
        lines.append("通知状态: 上次发送失败")
    return "\n".join(lines)


def build_instances_text(guard, config=None, state=None):
    config = config or guard.load_config()
    state = state or guard.load_state()
    previous = state.get("instances", {})
    if not isinstance(previous, dict):
        previous = {}
    users = config.get("users", [])
    if not users:
        return "尚未配置监控实例。"
    lines = ["监控实例"]
    for index, user in enumerate(users, 1):
        instance_id = str(user.get("instance_id", ""))
        current = previous.get(instance_id, {})
        if not isinstance(current, dict):
            current = {}
        status = current.get("status_after") or "Unknown"
        mode = "已暂停" if user.get("paused") else "监控中"
        lines.extend(
            [
                "",
                "#{:d} {}".format(index, user.get("name") or instance_id),
                "ID: {}".format(instance_id),
                "状态: {} · {}".format(status, mode),
                "流量: {} / {:.2f} GB".format(
                    _format_traffic(current.get("traffic_gb")),
                    float(user.get("traffic_limit_gb", 0) or 0),
                ),
            ]
        )
    return "\n".join(lines)


def resolve_instance(config, selector):
    users = config.get("users", [])
    selector = str(selector or "").strip()
    if selector.isdigit():
        index = int(selector) - 1
        if 0 <= index < len(users):
            return users[index]
    exact = [
        user
        for user in users
        if selector
        and selector.casefold()
        in {
            str(user.get("instance_id", "")).casefold(),
            str(user.get("name", "")).casefold(),
        }
    ]
    return exact[0] if len(exact) == 1 else None


def build_schedule_text(guard, user, now=None):
    now = now or dt.datetime.now().astimezone()
    schedule = guard.get_schedule_config(user)
    name = str(user.get("name") or user.get("instance_id", ""))
    lines = [
        "定时开关机",
        "实例: {} ({})".format(name, user.get("instance_id", "")),
        "服务器时间: {}".format(now.strftime("%Y-%m-%d %H:%M %Z%z")),
        "计划状态: {}".format("已启用" if schedule["enabled"] else "已关闭"),
        "每日开机: {}".format(schedule["start_time"]),
        "每日关机: {}".format(schedule["stop_time"]),
    ]
    if schedule["enabled"]:
        target = guard.schedule_target(user, now)
        event = guard.next_schedule_event(user, now)
        lines.append(
            "运行时段: {}".format(
                "跨午夜" if schedule["start_time"] > schedule["stop_time"] else "当日"
            )
        )
        lines.append("当前目标: {}".format("运行" if target == "running" else "关机"))
        if event:
            event_time, action = event
            lines.append(
                "下一动作: {} {}".format(
                    event_time.strftime("%Y-%m-%d %H:%M"),
                    "开机" if action == "start" else "关机",
                )
            )
    if user.get("paused"):
        lines.append("提示: 实例监控已暂停，计划暂不执行。")
    else:
        lines.append("提示: 达到流量阈值时不会执行计划开机。")
    return "\n".join(lines)


class TelegramControlService:
    def __init__(self, guard):
        self.guard = guard
        self.stop_event = threading.Event()
        self.thread = threading.Thread(
            target=self._run,
            name="aliyun-guard-telegram-control",
            daemon=True,
        )
        self.pending = {}
        self.schedule_inputs = {}
        self.offset = None
        self.fingerprint = None
        self.commands_fingerprint = None
        self.last_error = None
        self.last_inactive_reason = None
        self.drain_pending = True

    def start(self):
        self.thread.start()
        return self

    def shutdown(self):
        self.stop_event.set()
        self.thread.join(timeout=POLL_TIMEOUT_SECONDS + 5)

    def _log_inactive(self, reason):
        if reason != self.last_inactive_reason:
            self.guard.LOGGER.info("Telegram Bot 控制未运行: %s", reason)
            self.last_inactive_reason = reason

    def _poll_config(self):
        config = self.guard.load_config()
        telegram = config.get("telegram", {})
        if not telegram.get("control_enabled", True):
            self.drain_pending = True
            self._log_inactive("已在配置中关闭")
            return None, None, None
        if not str(telegram.get("bot_token", "") or "").strip():
            self.drain_pending = True
            self._log_inactive("Bot Token 未配置")
            return None, None, None
        admins = self.guard.telegram_control_admin_ids(telegram)
        if not admins:
            self.drain_pending = True
            self._log_inactive("未配置有效的管理员用户 ID")
            return None, None, None
        self.last_inactive_reason = None
        return config, telegram, set(admins)

    def _telegram_api(self, telegram, method, data=None, long_poll=False):
        candidate = dict(telegram)
        if long_poll:
            candidate["retries"] = 1
        request_timeout = POLL_TIMEOUT_SECONDS + 10 if long_poll else None
        return self.guard.telegram_api(
            candidate,
            method,
            data or {},
            request_timeout=request_timeout,
        )

    def _send(self, telegram, chat_id, text, reply_markup=None):
        chunks = self.guard.split_message(str(text or ""))
        result = None
        for index, chunk in enumerate(chunks):
            data = {"chat_id": str(chat_id), "text": chunk}
            if reply_markup is not None and index == len(chunks) - 1:
                data["reply_markup"] = json.dumps(reply_markup, ensure_ascii=False)
            result = self._telegram_api(telegram, "sendMessage", data)
        return result

    @staticmethod
    def _callback_message_ref(callback):
        message = callback.get("message", {}) if isinstance(callback, dict) else {}
        chat_id = message.get("chat", {}).get("id")
        message_id = message.get("message_id")
        if chat_id is None or message_id is None:
            return None, None
        return int(chat_id), int(message_id)

    def _edit(self, telegram, chat_id, message_id, text, reply_markup=None):
        chunks = self.guard.split_message(str(text or ""))
        if len(chunks) != 1:
            return self._send(telegram, chat_id, text, reply_markup)
        data = {
            "chat_id": str(chat_id),
            "message_id": str(message_id),
            "text": chunks[0],
            "reply_markup": json.dumps(
                reply_markup or {"inline_keyboard": []}, ensure_ascii=False
            ),
        }
        try:
            return self._telegram_api(telegram, "editMessageText", data)
        except Exception as exc:
            detail = self.guard.compact_error(exc)
            if "message is not modified" in detail.lower():
                return None
            self.guard.LOGGER.warning("Telegram 消息编辑失败，改为发送新消息: %s", detail)
            return self._send(telegram, chat_id, text, reply_markup)

    def _display(self, telegram, chat_id, text, reply_markup=None, message_id=None):
        if message_id is not None:
            return self._edit(
                telegram, chat_id, message_id, text, reply_markup=reply_markup
            )
        return self._send(telegram, chat_id, text, reply_markup)

    def _edit_callback(self, telegram, callback, text, reply_markup=None):
        chat_id, message_id = self._callback_message_ref(callback)
        if chat_id is None:
            return None
        return self._edit(
            telegram, chat_id, message_id, text, reply_markup=reply_markup
        )

    def _answer_callback(self, telegram, callback_id, text="", alert=False):
        data = {
            "callback_query_id": str(callback_id),
            "text": str(text or "")[:190],
            "show_alert": "true" if alert else "false",
        }
        try:
            self._telegram_api(telegram, "answerCallbackQuery", data)
        except Exception as exc:
            self.guard.LOGGER.warning("Telegram 回调确认失败: %s", self.guard.compact_error(exc))

    def _close_menu(self, telegram, callback):
        chat_id, message_id = self._callback_message_ref(callback)
        if chat_id is None:
            return None
        try:
            return self._telegram_api(
                telegram,
                "deleteMessage",
                {"chat_id": str(chat_id), "message_id": str(message_id)},
            )
        except Exception as exc:
            self.guard.LOGGER.warning(
                "Telegram 菜单删除失败，改为收起按钮: %s",
                self.guard.compact_error(exc),
            )
            return self._edit(
                telegram,
                chat_id,
                message_id,
                "Aliyun Guard Bot 菜单已关闭。\n\n发送 /help 可重新打开菜单。",
            )

    @staticmethod
    def _menu_markup():
        return {
            "inline_keyboard": [
                [
                    {"text": "📊 状态", "callback_data": "ag:status"},
                    {"text": "🖥 实例", "callback_data": "ag:instances"},
                ],
                [{"text": "🔍 立即检测", "callback_data": "ag:req:check"}],
                [
                    {"text": "▶ 实例开机", "callback_data": "ag:list:start"},
                    {"text": "⏹ 实例关机", "callback_data": "ag:list:stop"},
                ],
                [{"text": "🕒 定时计划", "callback_data": "ag:schedule"}],
                [
                    {"text": "📈 CDT 调度", "callback_data": "ag:cdt"},
                    {"text": "🌐 域名", "callback_data": "ag:domains"},
                ],
                [{"text": "🔄 更换 EIP", "callback_data": "ag:eip"}],
                [{"text": "✖ 关闭菜单", "callback_data": "ag:close"}],
            ]
        }

    @staticmethod
    def _main_text():
        return (
            "Aliyun Guard Bot 控制\n\n"
            "/status - 查看最近检测状态\n"
            "/instances - 查看监控实例\n"
            "/check - 立即执行一轮检测\n"
            "/poweron <序号或实例ID> - 开机\n"
            "/poweroff <序号或实例ID> - 关机\n"
            "/schedule [序号或实例ID] - 定时计划\n"
            "/cdt - CDT 流量调度总览\n"
            "/domains - 域名与 Cloudflare DDNS\n"
            "/groups - 分组与切换模式\n"
            "/eip - 更换实例 EIP\n"
            "/help - 显示控制菜单\n\n"
            "检测和关机需要确认；关机状态开机需要连续确认两次。"
        )

    @staticmethod
    def _view_markup(refresh_data):
        return {
            "inline_keyboard": [
                [
                    {"text": "刷新", "callback_data": refresh_data},
                    {"text": "返回主菜单", "callback_data": "ag:menu"},
                ]
            ]
        }

    def _send_help(self, telegram, chat_id, message_id=None):
        self._display(
            telegram,
            chat_id,
            self._main_text(),
            self._menu_markup(),
            message_id=message_id,
        )

    def _show_status(self, telegram, chat_id, config, message_id=None):
        self._display(
            telegram,
            chat_id,
            build_status_text(self.guard, config=config),
            self._view_markup("ag:status"),
            message_id=message_id,
        )

    def _show_instances(self, telegram, chat_id, config, message_id=None):
        self._display(
            telegram,
            chat_id,
            build_instances_text(self.guard, config=config),
            self._view_markup("ag:instances"),
            message_id=message_id,
        )

    def _instance_choices(self, telegram, chat_id, config, action, message_id=None):
        label = "开机" if action == "start" else "关机"
        rows = []
        for index, user in enumerate(config.get("users", [])):
            name = str(user.get("name") or user.get("instance_id"))[:32]
            rows.append(
                [
                    {
                        "text": "{} {}".format(label, name),
                        "callback_data": "ag:req:{}:{}".format(action, index),
                    }
                ]
            )
        if not rows:
            self._display(
                telegram,
                chat_id,
                "尚未配置监控实例。",
                self._view_markup("ag:list:{}".format(action)),
                message_id=message_id,
            )
            return
        rows.append([{"text": "返回主菜单", "callback_data": "ag:menu"}])
        self._display(
            telegram,
            chat_id,
            "请选择需要{}的实例：".format(label),
            {"inline_keyboard": rows},
            message_id=message_id,
        )

    def _schedule_choices(self, telegram, chat_id, config, message_id=None):
        rows = []
        for index, user in enumerate(config.get("users", [])):
            schedule = self.guard.get_schedule_config(user)
            name = str(user.get("name") or user.get("instance_id"))[:24]
            suffix = (
                "{}-{}".format(schedule["start_time"], schedule["stop_time"])
                if schedule["enabled"]
                else "已关闭"
            )
            rows.append(
                [
                    {
                        "text": "{} · {}".format(name, suffix),
                        "callback_data": "ag:sched:view:{}".format(index),
                    }
                ]
            )
        rows.append([{"text": "返回主菜单", "callback_data": "ag:menu"}])
        text = "请选择需要管理定时计划的实例："
        if not config.get("users", []):
            text = "尚未配置监控实例。"
        self._display(
            telegram,
            chat_id,
            text,
            {"inline_keyboard": rows},
            message_id=message_id,
        )

    def _schedule_detail(self, telegram, chat_id, config, index, message_id=None):
        users = config.get("users", [])
        if index < 0 or index >= len(users):
            self._display(
                telegram,
                chat_id,
                "实例不存在或配置已经变化。",
                self._view_markup("ag:schedule"),
                message_id=message_id,
            )
            return
        user = users[index]
        schedule = self.guard.get_schedule_config(user)
        toggle_label = "关闭计划" if schedule["enabled"] else "启用计划"
        markup = {
            "inline_keyboard": [
                [
                    {
                        "text": "修改时间",
                        "callback_data": "ag:sched:edit:{}".format(index),
                    },
                    {
                        "text": toggle_label,
                        "callback_data": "ag:sched:ask:{}".format(index),
                    },
                ],
                [
                    {
                        "text": "刷新",
                        "callback_data": "ag:sched:view:{}".format(index),
                    },
                    {"text": "返回实例列表", "callback_data": "ag:schedule"},
                ],
                [{"text": "返回主菜单", "callback_data": "ag:menu"}],
            ]
        }
        self._display(
            telegram,
            chat_id,
            build_schedule_text(self.guard, user),
            markup,
            message_id=message_id,
        )

    def _new_confirmation(
        self,
        telegram,
        chat_id,
        user_id,
        action,
        instance_id=None,
        stage=1,
        threshold_override=False,
        traffic_gb=None,
        limit_gb=None,
        message_id=None,
    ):
        self._expire_pending()
        self.pending = {
            token: item
            for token, item in self.pending.items()
            if item.get("user_id") != int(user_id)
        }
        token = secrets.token_urlsafe(9)
        self.pending[token] = {
            "user_id": int(user_id),
            "chat_id": int(chat_id),
            "action": action,
            "instance_id": instance_id,
            "stage": int(stage),
            "threshold_override": bool(threshold_override),
            "message_id": message_id,
            "expires": time.monotonic() + CONFIRM_TTL_SECONDS,
        }
        if action == "check":
            text = "确认立即执行一轮真实检测？检测可能根据当前规则执行开关机。"
        else:
            config = self.guard.load_config()
            user = next(
                (
                    item
                    for item in config.get("users", [])
                    if str(item.get("instance_id", "")) == str(instance_id)
                ),
                None,
            )
            if user is None:
                self.pending.pop(token, None)
                self._display(
                    telegram,
                    chat_id,
                    "实例不存在或配置已经变化。",
                    self._menu_markup(),
                    message_id=message_id,
                )
                return
            label = "开机" if action == "start" else "关机"
            if action == "start" and int(stage) == 1:
                text = "第一次确认：准备{}实例 {}（{}）？".format(
                    label,
                    user.get("name") or instance_id,
                    instance_id,
                )
            elif action == "start" and threshold_override:
                text = (
                    "第二次确认：当前 CDT 流量 {:.2f} GB 已达到 {:.2f} GB 阈值。\n"
                    "继续将强制开机，并自动暂停该实例监控。"
                ).format(float(traffic_gb), float(limit_gb))
            elif action == "start":
                text = "第二次确认：实例当前已关机，确认执行开机？"
            else:
                text = "确认{}实例 {}（{}）？".format(
                    label,
                    user.get("name") or instance_id,
                    instance_id,
                )
        markup = {
            "inline_keyboard": [
                [
                    {"text": "确认执行", "callback_data": "ag:confirm:{}".format(token)},
                    {"text": "取消", "callback_data": "ag:cancel:{}".format(token)},
                ]
            ]
        }
        self._display(
            telegram,
            chat_id,
            text,
            markup,
            message_id=message_id,
        )

    def _expire_pending(self):
        now = time.monotonic()
        self.pending = {
            token: item
            for token, item in self.pending.items()
            if float(item.get("expires", 0)) > now
        }

    def _prompt_schedule_input(
        self, telegram, chat_id, user_id, config, index, message_id
    ):
        users = config.get("users", [])
        if index < 0 or index >= len(users):
            self._display(
                telegram,
                chat_id,
                "实例不存在或配置已经变化。",
                self._view_markup("ag:schedule"),
                message_id=message_id,
            )
            return
        user = users[index]
        schedule = self.guard.get_schedule_config(user)
        self.schedule_inputs[int(user_id)] = {
            "chat_id": int(chat_id),
            "message_id": int(message_id),
            "instance_id": str(user.get("instance_id", "")),
            "expires": time.monotonic() + SCHEDULE_INPUT_TTL_SECONDS,
        }
        text = (
            "修改定时计划\n\n"
            "实例: {} ({})\n"
            "当前时间: {} 开机，{} 关机\n\n"
            "请发送新的开机和关机时间：\n"
            "格式: HH:MM HH:MM\n"
            "示例: 08:30 23:15\n\n"
            "输入有效期 5 分钟。"
        ).format(
            user.get("name") or user.get("instance_id"),
            user.get("instance_id", ""),
            schedule["start_time"],
            schedule["stop_time"],
        )
        self._display(
            telegram,
            chat_id,
            text,
            {
                "inline_keyboard": [
                    [
                        {
                            "text": "取消修改",
                            "callback_data": "ag:sched:view:{}".format(index),
                        }
                    ]
                ]
            },
            message_id=message_id,
        )

    def _handle_schedule_input(self, telegram, user_id, chat_id, text):
        pending = self.schedule_inputs.get(int(user_id))
        if pending is None or pending.get("chat_id") != int(chat_id):
            return False
        if float(pending.get("expires", 0)) <= time.monotonic():
            self.schedule_inputs.pop(int(user_id), None)
            self._display(
                telegram,
                chat_id,
                "时间输入已过期，请重新进入定时计划修改。",
                self._view_markup("ag:schedule"),
                message_id=pending.get("message_id"),
            )
            return True
        if text.startswith("/") and text.lower() != "/cancel":
            self.schedule_inputs.pop(int(user_id), None)
            return False
        message_id = pending.get("message_id")
        instance_id = str(pending.get("instance_id", ""))
        if text.lower() == "/cancel":
            self.schedule_inputs.pop(int(user_id), None)
            config = self.guard.load_config()
            index = next(
                (
                    index
                    for index, user in enumerate(config.get("users", []))
                    if str(user.get("instance_id", "")) == instance_id
                ),
                -1,
            )
            self._schedule_detail(
                telegram, chat_id, config, index, message_id=message_id
            )
            return True
        try:
            parts = text.replace(",", " ").split()
            if len(parts) != 2:
                raise self.guard.GuardError("请同时输入开机时间和关机时间")
            start_time = self.guard.normalize_schedule_time(parts[0], "开机时间")
            stop_time = self.guard.normalize_schedule_time(parts[1], "关机时间")
            if start_time == stop_time:
                raise self.guard.GuardError("开机时间和关机时间不能相同")
            with self.guard.cycle_lock() as locked, self.guard.config_lock():
                if not locked:
                    raise self.guard.GuardError("检测任务正在运行，请稍后重新输入")
                config = self.guard.load_config()
                index = next(
                    (
                        index
                        for index, user in enumerate(config.get("users", []))
                        if str(user.get("instance_id", "")) == instance_id
                    ),
                    None,
                )
                if index is None:
                    raise self.guard.GuardError("实例不存在或配置已经变化")
                user = config["users"][index]
                schedule = self.guard.get_schedule_config(user)
                user["schedule"] = {
                    "enabled": bool(schedule["enabled"]),
                    "start_time": start_time,
                    "stop_time": stop_time,
                }
                self.guard.validate_config(config)
                self.guard.atomic_write_json(self.guard.CONFIG_FILE, config, mode=0o600)
            self.schedule_inputs.pop(int(user_id), None)
            self.guard.LOGGER.info(
                "Telegram 管理员 %s 修改实例 %s 定时计划为 %s-%s",
                user_id,
                instance_id,
                start_time,
                stop_time,
            )
            self._schedule_detail(
                telegram, chat_id, config, index, message_id=message_id
            )
        except Exception as exc:
            detail = self.guard.compact_error(exc)
            self._display(
                telegram,
                chat_id,
                "定时计划保存失败: {}\n\n请重新发送，例如：08:30 23:15".format(
                    detail
                ),
                {
                    "inline_keyboard": [
                        [{"text": "取消修改", "callback_data": "ag:schedule"}]
                    ]
                },
                message_id=message_id,
            )
        return True

    def _confirm_schedule_toggle(
        self, telegram, chat_id, config, index, message_id=None
    ):
        users = config.get("users", [])
        if index < 0 or index >= len(users):
            self._schedule_choices(
                telegram, chat_id, config, message_id=message_id
            )
            return
        user = users[index]
        schedule = self.guard.get_schedule_config(user)
        enabled = not schedule["enabled"]
        action = "启用" if enabled else "关闭"
        effect = (
            "启用后，后台会在 1 分钟内按当前时段执行计划。"
            if enabled
            else "关闭后不会立即改变实例当前状态。"
        )
        text = (
            "确认{}定时计划？\n\n"
            "实例: {} ({})\n"
            "每日开机: {}\n"
            "每日关机: {}\n\n{}"
        ).format(
            action,
            user.get("name") or user.get("instance_id"),
            user.get("instance_id", ""),
            schedule["start_time"],
            schedule["stop_time"],
            effect,
        )
        self._display(
            telegram,
            chat_id,
            text,
            {
                "inline_keyboard": [
                    [
                        {
                            "text": "确认{}".format(action),
                            "callback_data": "ag:sched:set:{}:{}".format(
                                index, 1 if enabled else 0
                            ),
                        },
                        {
                            "text": "取消",
                            "callback_data": "ag:sched:view:{}".format(index),
                        },
                    ]
                ]
            },
            message_id=message_id,
        )

    def _set_schedule_enabled(
        self, telegram, chat_id, user_id, index, enabled, message_id=None
    ):
        with self.guard.cycle_lock() as locked, self.guard.config_lock():
            if not locked:
                raise self.guard.GuardError("检测任务正在运行，请稍后再试")
            config = self.guard.load_config()
            users = config.get("users", [])
            if index < 0 or index >= len(users):
                raise self.guard.GuardError("实例不存在或配置已经变化")
            user = users[index]
            schedule = self.guard.get_schedule_config(user)
            user["schedule"] = {
                "enabled": bool(enabled),
                "start_time": schedule["start_time"],
                "stop_time": schedule["stop_time"],
            }
            self.guard.validate_config(config)
            self.guard.atomic_write_json(self.guard.CONFIG_FILE, config, mode=0o600)
        self.guard.LOGGER.info(
            "Telegram 管理员 %s %s实例 %s 定时计划",
            user_id,
            "启用" if enabled else "关闭",
            user.get("instance_id", ""),
        )
        self._schedule_detail(
            telegram, chat_id, config, index, message_id=message_id
        )

    def _authorized(self, telegram, admins, source, callback_id=None):
        user_id = source.get("from", {}).get("id")
        chat = source.get("chat")
        if chat is None:
            chat = source.get("message", {}).get("chat", {})
        chat_id = chat.get("id")
        if chat.get("type") != "private":
            self.guard.LOGGER.warning("Telegram Bot 控制忽略非私聊命令: %s", chat_id)
            if callback_id:
                self._answer_callback(telegram, callback_id, "仅支持私聊", alert=True)
            return None
        if user_id not in admins:
            self.guard.LOGGER.warning("Telegram Bot 控制拒绝未授权用户: %s", user_id)
            if callback_id:
                self._answer_callback(telegram, callback_id, "无权限", alert=True)
            elif chat_id is not None:
                self._send(telegram, chat_id, "无权限。")
            return None
        return int(user_id), int(chat_id)

    def _handle_message(self, config, telegram, admins, message):
        auth = self._authorized(telegram, admins, message)
        if auth is None:
            return
        user_id, chat_id = auth
        text = str(message.get("text", "") or "").strip()
        if self._handle_schedule_input(telegram, user_id, chat_id, text):
            return
        if not text.startswith("/"):
            self._send_help(telegram, chat_id)
            return
        parts = text.split()
        command = parts[0].split("@", 1)[0].lower()
        argument = " ".join(parts[1:]).strip()
        if cdt_bot.handle_command(
            self, config, telegram, chat_id, command, argument
        ):
            return
        if command in ("/start", "/help", "/menu"):
            self._send_help(telegram, chat_id)
        elif command == "/status":
            self._show_status(telegram, chat_id, config)
        elif command in ("/instances", "/list"):
            self._show_instances(telegram, chat_id, config)
        elif command == "/check":
            self._new_confirmation(telegram, chat_id, user_id, "check")
        elif command in ("/schedule", "/plan"):
            if not argument:
                self._schedule_choices(telegram, chat_id, config)
                return
            user = resolve_instance(config, argument)
            if user is None:
                self._send(
                    telegram,
                    chat_id,
                    "实例不存在，请使用 /instances 查看序号。",
                    self._view_markup("ag:schedule"),
                )
                return
            index = config.get("users", []).index(user)
            self._schedule_detail(telegram, chat_id, config, index)
        elif command in ("/poweron", "/on", "/poweroff", "/off"):
            action = "start" if command in ("/poweron", "/on") else "stop"
            if not argument:
                self._instance_choices(telegram, chat_id, config, action)
                return
            user = resolve_instance(config, argument)
            if user is None:
                self._send(telegram, chat_id, "实例不存在，请使用 /instances 查看序号。")
                return
            self._new_confirmation(
                telegram,
                chat_id,
                user_id,
                action,
                str(user.get("instance_id", "")),
            )
        else:
            self._send_help(telegram, chat_id)

    def _execute_pending(self, telegram, pending):
        chat_id = pending["chat_id"]
        user_id = pending["user_id"]
        action = pending["action"]
        message_id = pending.get("message_id")
        if action == "check":
            self._display(
                telegram,
                chat_id,
                "正在执行检测，请稍候。",
                message_id=message_id,
            )
            with self.guard.cycle_lock() as locked:
                if not locked:
                    self._display(
                        telegram,
                        chat_id,
                        "已有检测任务正在运行，请稍后再试。",
                        self._menu_markup(),
                        message_id=message_id,
                    )
                    return
                code = self.guard.run_cycle(no_notify=True)
                summary = str(self.guard.load_state().get("last_summary", "") or "")
            self._display(
                telegram,
                chat_id,
                summary or "检测已完成，返回状态码 {}。".format(code),
                self._menu_markup(),
                message_id=message_id,
            )
            self.guard.LOGGER.info("Telegram 管理员 %s 执行了一轮检测", user_id)
            return

        if action == "start" and int(pending.get("stage", 1)) == 1:
            self._prepare_second_start_confirmation(telegram, pending)
            return

        config = self.guard.load_config()
        instance_id = str(pending.get("instance_id", ""))
        index = next(
            (
                index
                for index, user in enumerate(config.get("users", []))
                if str(user.get("instance_id", "")) == instance_id
            ),
            None,
        )
        if index is None:
            self._display(
                telegram,
                chat_id,
                "实例不存在或配置已经变化。",
                self._menu_markup(),
                message_id=message_id,
            )
            return
        import web_panel

        self.guard.LOGGER.info(
            "Telegram 管理员 %s 请求%s实例 %s",
            user_id,
            "启动" if action == "start" else "停止",
            instance_id,
        )
        self._display(
            telegram,
            chat_id,
            "正在{}实例 {}，请稍候。".format(
                "启动" if action == "start" else "停止", instance_id
            ),
            message_id=message_id,
        )
        result = web_panel.control_instance(
            self.guard,
            index,
            action,
            source="Telegram Bot",
            notify=False,
            allow_threshold_override=bool(pending.get("threshold_override", False)),
            pause_on_threshold_override=True,
        )
        self._display(
            telegram,
            chat_id,
            result["message"],
            self._menu_markup(),
            message_id=message_id,
        )

    def _prepare_second_start_confirmation(self, telegram, pending):
        chat_id = pending["chat_id"]
        user_id = pending["user_id"]
        instance_id = str(pending.get("instance_id", ""))
        message_id = pending.get("message_id")
        with self.guard.cycle_lock() as locked:
            if not locked:
                self._display(
                    telegram,
                    chat_id,
                    "已有检测任务正在运行，请稍后重新操作。",
                    self._menu_markup(),
                    message_id=message_id,
                )
                return
            config = self.guard.load_config()
            user = next(
                (
                    item
                    for item in config.get("users", [])
                    if str(item.get("instance_id", "")) == instance_id
                ),
                None,
            )
            if user is None:
                self._display(
                    telegram,
                    chat_id,
                    "实例不存在或配置已经变化。",
                    self._menu_markup(),
                    message_id=message_id,
                )
                return
            status = self.guard.query_instance_status(user)
            if status == "Running":
                self._display(
                    telegram,
                    chat_id,
                    "实例已经处于运行状态，无需开机。",
                    self._menu_markup(),
                    message_id=message_id,
                )
                return
            if status != "Stopped":
                self._display(
                    telegram,
                    chat_id,
                    "实例当前状态为 {}，暂不执行开机。".format(status),
                    self._menu_markup(),
                    message_id=message_id,
                )
                return
            traffic = self.guard.query_cdt_traffic_gb(user)
            limit = float(user.get("traffic_limit_gb", 0) or 0)
        self._new_confirmation(
            telegram,
            chat_id,
            user_id,
            "start",
            instance_id,
            stage=2,
            threshold_override=traffic >= limit,
            traffic_gb=traffic,
            limit_gb=limit,
            message_id=message_id,
        )

    def _handle_callback(self, config, telegram, admins, callback):
        callback_id = callback.get("id")
        auth = self._authorized(telegram, admins, callback, callback_id=callback_id)
        if auth is None:
            return
        user_id, chat_id = auth
        _callback_chat_id, message_id = self._callback_message_ref(callback)
        data = str(callback.get("data", "") or "")
        self.schedule_inputs.pop(int(user_id), None)
        if not data.startswith(("ag:confirm:", "ag:cancel:")):
            self.pending = {
                token: item
                for token, item in self.pending.items()
                if item.get("user_id") != int(user_id)
            }
        if data == "ag:menu":
            self._answer_callback(telegram, callback_id)
            self._send_help(telegram, chat_id, message_id=message_id)
            return
        if data == "ag:close":
            self._answer_callback(telegram, callback_id, "菜单已关闭")
            self._close_menu(telegram, callback)
            return
        if data == "ag:status":
            self._answer_callback(telegram, callback_id)
            self._show_status(telegram, chat_id, config, message_id=message_id)
            return
        if data == "ag:instances":
            self._answer_callback(telegram, callback_id)
            self._show_instances(telegram, chat_id, config, message_id=message_id)
            return
        if data == "ag:schedule":
            self._answer_callback(telegram, callback_id)
            self._schedule_choices(telegram, chat_id, config, message_id=message_id)
            return
        if cdt_bot.handle_callback(
            self, config, telegram, chat_id, data, callback_id, message_id
        ):
            return
        if data.startswith("ag:sched:view:"):
            try:
                index = int(data.rsplit(":", 1)[-1])
            except ValueError:
                self._answer_callback(telegram, callback_id, "实例序号无效", alert=True)
                return
            self._answer_callback(telegram, callback_id)
            self._schedule_detail(
                telegram, chat_id, config, index, message_id=message_id
            )
            return
        if data.startswith("ag:sched:edit:"):
            try:
                index = int(data.rsplit(":", 1)[-1])
            except ValueError:
                self._answer_callback(telegram, callback_id, "实例序号无效", alert=True)
                return
            self._answer_callback(telegram, callback_id)
            self._prompt_schedule_input(
                telegram, chat_id, user_id, config, index, message_id
            )
            return
        if data.startswith("ag:sched:ask:"):
            try:
                index = int(data.rsplit(":", 1)[-1])
            except ValueError:
                self._answer_callback(telegram, callback_id, "实例序号无效", alert=True)
                return
            self._answer_callback(telegram, callback_id)
            self._confirm_schedule_toggle(
                telegram, chat_id, config, index, message_id=message_id
            )
            return
        if data.startswith("ag:sched:set:"):
            parts = data.split(":")
            if len(parts) != 5 or parts[4] not in ("0", "1"):
                self._answer_callback(telegram, callback_id, "计划操作无效", alert=True)
                return
            try:
                index = int(parts[3])
            except ValueError:
                self._answer_callback(telegram, callback_id, "实例序号无效", alert=True)
                return
            self._answer_callback(telegram, callback_id, "正在保存")
            try:
                self._set_schedule_enabled(
                    telegram,
                    chat_id,
                    user_id,
                    index,
                    parts[4] == "1",
                    message_id=message_id,
                )
            except Exception as exc:
                detail = self.guard.compact_error(exc)
                self._display(
                    telegram,
                    chat_id,
                    "定时计划保存失败: {}".format(detail),
                    self._view_markup("ag:schedule"),
                    message_id=message_id,
                )
            return
        if data == "ag:req:check":
            self._answer_callback(telegram, callback_id)
            self._new_confirmation(
                telegram,
                chat_id,
                user_id,
                "check",
                message_id=message_id,
            )
            return
        if data.startswith("ag:list:"):
            action = data.rsplit(":", 1)[-1]
            self._answer_callback(telegram, callback_id)
            if action in ("start", "stop"):
                self._instance_choices(
                    telegram, chat_id, config, action, message_id=message_id
                )
            return
        if data.startswith("ag:req:"):
            parts = data.split(":", 3)
            self._answer_callback(telegram, callback_id)
            if len(parts) == 4 and parts[2] in ("start", "stop"):
                try:
                    index = int(parts[3])
                    if index < 0:
                        raise IndexError
                    user = config.get("users", [])[index]
                except (IndexError, TypeError, ValueError):
                    self._display(
                        telegram,
                        chat_id,
                        "实例不存在或配置已经变化。",
                        self._menu_markup(),
                        message_id=message_id,
                    )
                    return
                self._new_confirmation(
                    telegram,
                    chat_id,
                    user_id,
                    parts[2],
                    str(user.get("instance_id", "")),
                    message_id=message_id,
                )
            return
        if data.startswith("ag:cancel:"):
            token = data.split(":", 2)[-1]
            pending = self.pending.get(token)
            if pending and pending.get("user_id") == user_id:
                self.pending.pop(token, None)
                self._answer_callback(telegram, callback_id, "已取消")
                self._send_help(telegram, chat_id, message_id=message_id)
            else:
                self._answer_callback(telegram, callback_id, "操作已失效", alert=True)
            return
        if data.startswith("ag:confirm:"):
            token = data.split(":", 2)[-1]
            self._expire_pending()
            pending = self.pending.get(token)
            if (
                pending is None
                or pending.get("user_id") != user_id
                or pending.get("chat_id") != chat_id
            ):
                self._answer_callback(telegram, callback_id, "确认已过期或无效", alert=True)
                return
            self.pending.pop(token, None)
            pending["message_id"] = message_id
            self._answer_callback(telegram, callback_id, "正在执行")
            try:
                self._execute_pending(telegram, pending)
            except Exception as exc:
                detail = self.guard.compact_error(
                    exc, secrets=self.guard.telegram_secrets(telegram)
                )
                self.guard.LOGGER.exception("Telegram Bot 控制执行失败: %s", detail)
                self._display(
                    telegram,
                    chat_id,
                    "操作失败: {}".format(detail),
                    self._menu_markup(),
                    message_id=message_id,
                )
            return
        self._answer_callback(telegram, callback_id, "按钮无效", alert=True)

    def _handle_update(self, config, telegram, admins, update):
        if isinstance(update.get("message"), dict):
            self._handle_message(config, telegram, admins, update["message"])
        elif isinstance(update.get("callback_query"), dict):
            self._handle_callback(config, telegram, admins, update["callback_query"])

    def _prepare_token(self, telegram):
        fingerprint = _token_fingerprint(telegram.get("bot_token"))
        token_changed = fingerprint != self.fingerprint
        if (
            not token_changed
            and self.offset is not None
            and not self.drain_pending
        ):
            return
        if token_changed:
            self.drain_pending = True
        self.fingerprint = fingerprint
        self.offset = None if self.drain_pending else _load_offset(self.guard, fingerprint)
        if self.offset is None:
            updates = self._telegram_api(
                telegram,
                "getUpdates",
                {
                    "offset": -1,
                    "limit": 1,
                    "timeout": 0,
                    "allowed_updates": json.dumps(["message", "callback_query"]),
                },
            ) or []
            self.offset = (
                max(int(item.get("update_id", -1)) for item in updates) + 1
                if updates
                else 0
            )
            _save_offset(self.guard, fingerprint, self.offset)
            self.guard.LOGGER.info("Telegram Bot 控制已丢弃启用前的待处理消息")
        self.drain_pending = False
        if self.commands_fingerprint != fingerprint:
            try:
                self._telegram_api(
                    telegram,
                    "setMyCommands",
                    {
                        "commands": json.dumps(BOT_COMMANDS, ensure_ascii=False),
                        "scope": json.dumps({"type": "all_private_chats"}),
                    },
                )
            except Exception as exc:
                self.guard.LOGGER.warning(
                    "Telegram Bot 命令菜单注册失败，文本命令仍可使用: %s",
                    self.guard.compact_error(exc),
                )
            self.commands_fingerprint = fingerprint

    def _run(self):
        try:
            while not self.stop_event.is_set():
                try:
                    config, telegram, admins = self._poll_config()
                    if telegram is None:
                        self.stop_event.wait(RETRY_WAIT_SECONDS)
                        continue
                    self._prepare_token(telegram)
                    updates = self._telegram_api(
                        telegram,
                        "getUpdates",
                        {
                            "offset": self.offset,
                            "limit": 100,
                            "timeout": POLL_TIMEOUT_SECONDS,
                            "allowed_updates": json.dumps(["message", "callback_query"]),
                        },
                        long_poll=True,
                    ) or []
                    if updates:
                        self.offset = max(
                            int(item.get("update_id", -1)) for item in updates
                        ) + 1
                        _save_offset(self.guard, self.fingerprint, self.offset)
                        latest_config, latest_telegram, latest_admins = self._poll_config()
                        if latest_telegram is None:
                            continue
                        if _token_fingerprint(latest_telegram.get("bot_token")) != self.fingerprint:
                            self.drain_pending = True
                            continue
                        for update in updates:
                            try:
                                self._handle_update(
                                    latest_config,
                                    latest_telegram,
                                    latest_admins,
                                    update,
                                )
                            except Exception as exc:
                                self.guard.LOGGER.exception(
                                    "Telegram Bot 单条更新处理失败: %s",
                                    self.guard.compact_error(
                                        exc,
                                        secrets=self.guard.telegram_secrets(latest_telegram),
                                    ),
                                )
                    if self.last_error is not None:
                        self.guard.LOGGER.info("Telegram Bot 控制连接已恢复")
                        self.last_error = None
                except Exception as exc:
                    detail = self.guard.compact_error(exc)
                    if detail != self.last_error:
                        self.guard.LOGGER.warning("Telegram Bot 控制轮询失败: %s", detail)
                        self.last_error = detail
                    self.stop_event.wait(RETRY_WAIT_SECONDS)
        finally:
            self.guard.close_telegram_session()


def start_background(guard):
    return TelegramControlService(guard).start()
__AG_CONTROL_PY_EOF__
    cat > "$APP_DIR/cdt_engine.py" <<'__AG_CDT_ENGINE_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Multi-account flow scheduling: groups, thresholds, switch modes, DDNS.

This is the reconciliation core shared by the scheduler, the web panel and
the Telegram bot. It is pure logic plus injected operations, so the whole
decision layer is testable without touching Aliyun or Cloudflare:

    accounts + domains + config -> Plan(actions, notifications)
    Plan -> execute_plan(...)  -> calls cloud.start/stop and dns.set_record

Semantics ported from Alicloud_ECS_CDTPanel:

* allocatable = ddns_enabled and usage known and usage < threshold and
  status in (Running, Stopped, Starting, Pending) and inside daily window
* eviction uses 2% hysteresis around the protection threshold
* per-group switch modes: time / load_balance / dynamic (no "both" at
  group level; a group with no mode follows the global mode)
* switch reasons, in priority order: threshold_eviction, daily_window,
  initial_assign, fixed_time, interval_switch, dynamic_switch, traffic_diff
* execute order is strictly start -> dns -> stop, so a DNS change never
  points at a stopped instance while the old one gets stopped last
"""

import datetime as dt
import re


RECOVERY_HYSTERESIS_PCT = 2.0
IDLE_PRESTART_LEAD_SECONDS = 30
PRESTART_GB_LEAD = 1.0
PRESTART_PCT_LEAD = 1.0
THRESHOLD_ALARM_PCT = 80.0
MIN_DYNAMIC_INTERVAL_MINUTES = 30

ACTION_START = "start"
ACTION_STOP = "stop"
ACTION_DNS = "dns"
ACTION_DNS_FALLBACK = "dns_fallback"
ACTION_DNS_RESTORE = "dns_restore"

SWITCH_MODES = ("time", "load_balance", "dynamic", "both")
GROUP_SWITCH_MODES = ("", "time", "load_balance", "dynamic")
EXCLUSION_ACTIONS = ("none", "stop", "stop_charging")
RECOVERY_ACTIONS = ("start", "keep_stopped")
TIME_SWITCH_MODES = ("", "auto", "off", "interval", "fixed_time")

SWITCH_MODE_LABELS = {
    "time": "定时轮巡",
    "load_balance": "负载均衡",
    "dynamic": "动态切换",
    "both": "定时 + 负载均衡",
}

SWITCH_RULE_LABELS = {
    "threshold_eviction": "流量超阈值踢出",
    "daily_window": "每日开机窗口外",
    "initial_assign": "首次分配",
    "fixed_time": "每天固定时刻切换",
    "interval_switch": "定时轮巡切换",
    "dynamic_switch": "动态切换（切到剩余流量最多）",
    "traffic_diff": "流量差值达标切换",
    "traffic_diff_gb": "流量差值达标切换（GB 模式）",
    "ip_changed": "实例公网 IP 变化",
    "keepalive": "保活拉起",
    "keepalive_before_switch": "切换目标已停机，先保活拉起",
    "idle": "闲时停机",
    "exclusion": "流量保护停机",
    "no_allocatable": "无可分配实例",
    "group_paused": "分组已暂停",
}

DEFAULT_CDT_CONFIG = {
    "enabled": False,
    "switch_mode": "both",
    "quota_gb": 200,
    "protection_threshold_pct": 95,
    "switch_diff_pct": 10,
    "switch_diff_mode": "percent",
    "switch_diff_gb": 10,
    "exclusion_action": "none",
    "idle_action": "none",
    "check_interval_minutes": 5,
    "fixed_switch_time": "",
    "time_switch_mode": "",
    "interval_hours": 6,
    "custom_interval_minutes": 0,
    "interval_start_time": "00:00:00",
    "dynamic_interval_minutes": 30,
    "fallback_address": "fallback.example.xyz",
    "threshold_recovery_action": "start",
    "cloudflare_token": "",
    "cloudflare_zone": "",
    "cloudflare_email": "",
    "daily_report_enabled": True,
    "daily_report_time": "00:00",
    "notify_threshold_alarm": True,
    "notify_group_change": True,
    "notify_eip_replace": True,
}


class CdtEngineError(RuntimeError):
    pass


# ---------------------------------------------------------------------------
# normalization helpers
# ---------------------------------------------------------------------------


def parse_hhmm(value):
    """HH:MM -> (hour, minute); anything malformed falls back to (0, 0)."""
    parts = str(value or "").strip().split(":")
    if len(parts) != 2:
        return 0, 0
    try:
        hour, minute = int(parts[0]), int(parts[1])
    except (TypeError, ValueError):
        return 0, 0
    if not 0 <= hour <= 23 or not 0 <= minute <= 59:
        return 0, 0
    return hour, minute


def parse_hhmmss(value):
    """HH:MM[:SS] -> (hour, minute, second); empty or malformed -> None."""
    text = str(value or "").strip()
    if not text:
        return None
    parts = text.split(":")
    if len(parts) not in (2, 3):
        return None
    try:
        numbers = [int(item) for item in parts]
    except (TypeError, ValueError):
        return None
    while len(numbers) < 3:
        numbers.append(0)
    hour, minute, second = numbers
    if not 0 <= hour < 24 or not 0 <= minute < 60 or not 0 <= second < 60:
        return None
    return hour, minute, second


def normalize_switch_mode(value, allow_both=True):
    mode = str(value or "").strip().lower()
    allowed = SWITCH_MODES if allow_both else GROUP_SWITCH_MODES
    return mode if mode in allowed else ("both" if allow_both else "")


def normalize_exclusion(value):
    mode = str(value or "").strip().lower()
    if mode == "evict_ddns":
        return "none"
    return mode if mode in EXCLUSION_ACTIONS else "none"


def normalize_recovery(value):
    mode = str(value or "").strip().lower()
    return mode if mode in RECOVERY_ACTIONS else "start"


def normalize_time_switch_mode(value):
    mode = str(value or "").strip().lower()
    if mode == "night_only":
        return "off"
    return mode if mode in TIME_SWITCH_MODES else ""


def normalize_diff_mode(value):
    mode = str(value or "").strip().lower()
    return mode if mode in ("percent", "gb") else "percent"


def to_float(value, default=0.0):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return default
    return number


def to_int(value, default=0):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return default


def to_bool(value, default=False):
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return bool(value)
    text = str(value or "").strip().lower()
    if text in ("1", "true", "yes", "on"):
        return True
    if text in ("0", "false", "no", "off", ""):
        return False
    return default


def cdt_config(config):
    """Return the normalized ``cdt`` block of the daemon config."""
    raw = config.get("cdt", {}) if isinstance(config, dict) else {}
    if not isinstance(raw, dict):
        raw = {}
    merged = dict(DEFAULT_CDT_CONFIG)
    merged.update({key: value for key, value in raw.items() if value is not None})
    merged["enabled"] = to_bool(merged.get("enabled"), False)
    merged["switch_mode"] = normalize_switch_mode(merged.get("switch_mode"), True)
    merged["quota_gb"] = max(1.0, to_float(merged.get("quota_gb"), 200.0))
    threshold = to_float(merged.get("protection_threshold_pct"), 95.0)
    merged["protection_threshold_pct"] = min(100.0, max(1.0, threshold))
    merged["switch_diff_pct"] = max(0.0, to_float(merged.get("switch_diff_pct"), 10.0))
    merged["switch_diff_mode"] = normalize_diff_mode(merged.get("switch_diff_mode"))
    merged["switch_diff_gb"] = max(0.0, to_float(merged.get("switch_diff_gb"), 10.0))
    merged["exclusion_action"] = normalize_exclusion(merged.get("exclusion_action"))
    merged["idle_action"] = normalize_exclusion(merged.get("idle_action"))
    merged["check_interval_minutes"] = max(1, to_int(merged.get("check_interval_minutes"), 5))
    merged["fixed_switch_time"] = str(merged.get("fixed_switch_time") or "").strip()
    merged["time_switch_mode"] = normalize_time_switch_mode(merged.get("time_switch_mode"))
    merged["interval_hours"] = max(0, to_int(merged.get("interval_hours"), 6))
    merged["custom_interval_minutes"] = max(0, to_int(merged.get("custom_interval_minutes"), 0))
    merged["interval_start_time"] = (
        str(merged.get("interval_start_time") or "").strip() or "00:00:00"
    )
    merged["dynamic_interval_minutes"] = max(
        MIN_DYNAMIC_INTERVAL_MINUTES, to_int(merged.get("dynamic_interval_minutes"), 30)
    )
    merged["fallback_address"] = (
        str(merged.get("fallback_address") or "").strip() or "fallback.example.xyz"
    )
    merged["threshold_recovery_action"] = normalize_recovery(
        merged.get("threshold_recovery_action")
    )
    merged["daily_report_enabled"] = to_bool(merged.get("daily_report_enabled"), True)
    merged["daily_report_time"] = str(merged.get("daily_report_time") or "00:00")
    for key in ("notify_threshold_alarm", "notify_group_change", "notify_eip_replace"):
        merged[key] = to_bool(merged.get(key), True)
    return merged


def validate_cdt_config(config):
    """Raise CdtEngineError for values the scheduler cannot run with."""
    cdt = cdt_config(config)
    if cdt.get("enabled"):
        if cdt["switch_mode"] not in SWITCH_MODES:
            raise CdtEngineError("switch_mode 必须是 time、load_balance、dynamic 或 both")
        if cdt["time_switch_mode"] in ("", "auto", "fixed_time") and cdt["fixed_switch_time"]:
            if parse_hhmm(cdt["fixed_switch_time"]) == (0, 0) and cdt["fixed_switch_time"] not in (
                "00:00",
                "0:00",
            ):
                raise CdtEngineError("fixed_switch_time 必须是 HH:MM")
        if parse_hhmmss(cdt["interval_start_time"]) is None:
            raise CdtEngineError("interval_start_time 必须是 HH:MM 或 HH:MM:SS")
        if not is_plausible_fallback(cdt["fallback_address"]):
            raise CdtEngineError("fallback_address 必须是有效的 IPv4 地址或域名")
    groups = config.get("groups") if isinstance(config, dict) else None
    if groups is not None:
        if not isinstance(groups, list):
            raise CdtEngineError("groups 必须是数组")
        seen = set()
        for index, group in enumerate(groups, 1):
            if not isinstance(group, dict):
                raise CdtEngineError("第 {} 个分组不是对象".format(index))
            name = str(group.get("name") or "").strip()
            if not name:
                raise CdtEngineError("第 {} 个分组缺少 name".format(index))
            if name in seen:
                raise CdtEngineError("分组名称重复: {}".format(name))
            seen.add(name)
            mode = group.get("switch_mode", "")
            if mode and normalize_switch_mode(mode, False) != mode:
                raise CdtEngineError(
                    "第 {} 个分组的 switch_mode 非法（只允许 time/load_balance/dynamic 或留空）".format(
                        index
                    )
                )
            if group.get("fixed_switch_time"):
                hour, minute = parse_hhmm(group["fixed_switch_time"])
                if (hour, minute) == (0, 0) and str(group["fixed_switch_time"]).strip() not in (
                    "00:00",
                    "0:00",
                ):
                    raise CdtEngineError("第 {} 个分组的 fixed_switch_time 必须是 HH:MM".format(index))
    domains = config.get("domains") if isinstance(config, dict) else None
    if domains is not None:
        if not isinstance(domains, list):
            raise CdtEngineError("domains 必须是数组")
        names = set()
        for index, domain in enumerate(domains, 1):
            if not isinstance(domain, dict):
                raise CdtEngineError("第 {} 个域名不是对象".format(index))
            name = str(domain.get("name") or "").strip()
            if not name:
                raise CdtEngineError("第 {} 个域名缺少 name".format(index))
            lowered = name.lower()
            if lowered in names:
                raise CdtEngineError("域名重复配置: {}".format(name))
            names.add(lowered)
            if re.search(r"\s", name):
                raise CdtEngineError("域名不能包含空白: {}".format(name))
    return cdt


def is_plausible_fallback(value):
    text = str(value or "").strip()
    if not text:
        return False
    if re.match(r"^\d{1,3}(\.\d{1,3}){3}$", text):
        try:
            parts = [int(item) for item in text.split(".")]
        except ValueError:
            return False
        return all(0 <= part <= 255 for part in parts)
    return bool(re.match(r"^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$", text))


# ---------------------------------------------------------------------------
# views
# ---------------------------------------------------------------------------


def build_account_view(account, cdt, group_ids=None):
    """Turn one configured account entry into the scheduling view."""
    quota = to_float(account.get("quota_gb"), cdt["quota_gb"]) or cdt["quota_gb"]
    used = account.get("traffic_gb")
    if used is None:
        used = account.get("traffic_used_gb")
    view = {
        "id": str(account.get("id") or account.get("name") or ""),
        "name": str(account.get("name") or account.get("id") or "未命名"),
        "account_id": str(account.get("account_id") or ""),
        "region": str(account.get("region") or ""),
        "instance_id": str(account.get("instance_id") or ""),
        "site": str(account.get("site") or "global"),
        "quota_gb": float(quota),
        "used_gb": None if used is None else float(used),
        "status": str(account.get("status") or ""),
        "public_ip": str(account.get("public_ip") or ""),
        "priority": to_int(account.get("priority"), 0),
        "group_ids": list(group_ids if group_ids is not None else account.get("group_ids") or []),
        "daily_schedule_enabled": to_bool(account.get("daily_schedule_enabled"), False),
        "daily_on_time": str(account.get("daily_on_time") or "08:00"),
        "daily_off_time": str(account.get("daily_off_time") or "20:00"),
        "ddns_enabled": to_bool(account.get("ddns_enabled"), True),
        "stop_reason": str(account.get("stop_reason") or ""),
        "threshold_override_action": str(account.get("threshold_override_action") or ""),
        "threshold_override_month": str(account.get("threshold_override_month") or ""),
        "paused": to_bool(account.get("paused"), False),
        "last_bill": account.get("billing"),
    }
    for key in (
        "protection_threshold_pct",
        "switch_diff_pct",
        "switch_diff_gb",
        "switch_diff_mode",
        "exclusion_action",
        "recovery_action",
    ):
        if account.get(key) is not None:
            view[key] = account.get(key)
    return view


def build_group_views(config, cdt):
    groups = config.get("groups")
    if not isinstance(groups, list):
        return None
    out = []
    for group in groups:
        out.append(
            {
                "id": str(group.get("name")),
                "name": str(group.get("name") or "默认分组"),
                "switch_mode": normalize_switch_mode(group.get("switch_mode"), False),
                "interval_hours": group.get("interval_hours"),
                "custom_interval_minutes": group.get("custom_interval_minutes"),
                "interval_start_time": group.get("interval_start_time"),
                "fixed_switch_time": group.get("fixed_switch_time"),
                "switch_diff_mode": group.get("switch_diff_mode"),
                "switch_diff_gb": group.get("switch_diff_gb"),
                "switch_diff_pct": group.get("switch_diff_pct"),
                "time_switch_mode": group.get("time_switch_mode"),
                "dynamic_interval_minutes": group.get("dynamic_interval_minutes"),
                "exclusion_action": group.get("exclusion_action"),
                "recovery_action": group.get("recovery_action"),
                "idle_action": group.get("idle_action"),
                "paused": to_bool(group.get("paused"), False),
            }
        )
    return out


def build_domain_views(config):
    domains = config.get("domains")
    if not isinstance(domains, list):
        return []
    out = []
    for index, domain in enumerate(domains):
        out.append(
            {
                "id": "{}#{}".format(str(domain.get("name") or ""), index),
                "order": index,
                "name": str(domain.get("name") or ""),
                "zone": str(domain.get("zone") or ""),
                "priority": to_int(domain.get("priority"), 0),
                "record_type": str(domain.get("record_type") or "A").upper(),
                "ttl": to_int(domain.get("ttl"), 1) or 1,
                "proxied": to_bool(domain.get("proxied"), False),
                "current_account_id": domain.get("current_account_id") or None,
                "current_ip": str(domain.get("current_ip") or ""),
                "fallback_active": to_bool(domain.get("fallback_active"), False),
                "enabled": to_bool(domain.get("enabled"), True),
                "group_id": str(domain.get("group") or domain.get("group_id") or ""),
            }
        )
    return out


# ---------------------------------------------------------------------------
# effective values
# ---------------------------------------------------------------------------


def usage_rate(account):
    used = account.get("used_gb")
    quota = to_float(account.get("quota_gb"), 0.0)
    if used is None or quota <= 0:
        return None
    return (float(used) / quota) * 100.0


def eff_protection(account, cfg):
    value = account.get("protection_threshold_pct")
    return float(value) if value is not None else cfg["protection_threshold_pct"]


def eff_diff(account, cfg):
    value = account.get("switch_diff_pct")
    return float(value) if value is not None else cfg["switch_diff_pct"]


def eff_diff_mode(account, cfg):
    value = account.get("switch_diff_mode")
    return normalize_diff_mode(value if value else cfg["switch_diff_mode"])


def eff_diff_gb(account, cfg):
    value = account.get("switch_diff_gb")
    return float(value) if value is not None else cfg["switch_diff_gb"]


def eff_exclusion(account, cfg):
    value = account.get("exclusion_action")
    return normalize_exclusion(value if value else cfg["exclusion_action"])


def eff_recovery(account, cfg):
    value = account.get("recovery_action")
    return normalize_recovery(value if value else cfg["threshold_recovery_action"])


def threshold_override_active(account, now):
    if str(account.get("threshold_override_action") or "").strip().lower() != "none":
        return False
    month = str(account.get("threshold_override_month") or "").strip()
    if not month or now is None:
        return False
    return month == now.strftime("%Y-%m")


def eff_exclusion_now(account, cfg, now):
    if threshold_override_active(account, now):
        return "none"
    return eff_exclusion(account, cfg)


def keepalive_blocked(account):
    reason = str(account.get("stop_reason") or "").strip().lower()
    return reason if reason in ("manual", "threshold") else ""


def group_config(group, cfg):
    """Group fields override global ones; empty fields inherit."""
    if not group:
        return cfg
    out = dict(cfg)
    mode = group.get("switch_mode") or ""
    if mode:
        out["switch_mode"] = normalize_switch_mode(mode, False)
    for key, cast in (
        ("interval_hours", to_int),
        ("custom_interval_minutes", to_int),
        ("dynamic_interval_minutes", to_int),
    ):
        if group.get(key) is not None:
            out[key] = cast(group.get(key), out.get(key) or 0)
    for key in ("interval_start_time", "fixed_switch_time"):
        if group.get(key) is not None and str(group.get(key)).strip():
            out[key] = str(group[key]).strip()
    if group.get("switch_diff_mode"):
        out["switch_diff_mode"] = normalize_diff_mode(group["switch_diff_mode"])
    if group.get("switch_diff_gb") is not None:
        out["switch_diff_gb"] = to_float(group["switch_diff_gb"], out["switch_diff_gb"])
    if group.get("switch_diff_pct") is not None:
        out["switch_diff_pct"] = to_float(group["switch_diff_pct"], out["switch_diff_pct"])
    if group.get("time_switch_mode") is not None:
        out["time_switch_mode"] = normalize_time_switch_mode(group["time_switch_mode"])
    elif out.get("switch_mode") == "time":
        out["time_switch_mode"] = "interval"
    if group.get("idle_action"):
        out["idle_action"] = normalize_exclusion(group["idle_action"])
    if group.get("dynamic_interval_minutes") is not None:
        out["dynamic_interval_minutes"] = max(
            MIN_DYNAMIC_INTERVAL_MINUTES,
            to_int(group["dynamic_interval_minutes"], out["dynamic_interval_minutes"]),
        )
    return out


def effective_dynamic_interval(cfg):
    value = to_int(cfg.get("dynamic_interval_minutes"), 30) or 30
    return max(MIN_DYNAMIC_INTERVAL_MINUTES, value)


def effective_interval_minutes(cfg):
    if str(cfg.get("switch_mode") or "").lower() == "dynamic":
        return effective_dynamic_interval(cfg)
    custom = to_int(cfg.get("custom_interval_minutes"), 0)
    if custom > 0:
        return custom
    hours = to_int(cfg.get("interval_hours"), 0)
    if hours > 0:
        return hours * 60
    return 360


def latest_scheduled_moment(now, start, minutes):
    hour, minute, second = start
    base = now.replace(hour=hour, minute=minute, second=second, microsecond=0)
    if base > now:
        base -= dt.timedelta(days=1)
    if minutes > 0:
        step = dt.timedelta(minutes=minutes)
        steps = int((now - base).total_seconds() // step.total_seconds())
        if steps > 0:
            base += step * steps
    return base


def interval_anchor_for(now, cfg):
    start = parse_hhmmss(cfg.get("interval_start_time"))
    if start is None:
        return None
    return latest_scheduled_moment(now, start, effective_interval_minutes(cfg))


def interval_due(now, anchor, cfg):
    minutes = effective_interval_minutes(cfg)
    if anchor is None:
        start = parse_hhmmss(cfg.get("interval_start_time"))
        if start is not None:
            moment = latest_scheduled_moment(now, start, minutes)
            return (now - moment) < dt.timedelta(minutes=1)
        if to_int(cfg.get("custom_interval_minutes"), 0) > 0:
            return False
        hours = to_int(cfg.get("interval_hours"), 0) or 6
        return now.minute == 0 and now.hour % hours == 0
    return (now - anchor) >= dt.timedelta(minutes=minutes)


def in_daily_window(account, now):
    if not account.get("daily_schedule_enabled"):
        return True
    on_hour, on_minute = parse_hhmm(account.get("daily_on_time") or "08:00")
    off_hour, off_minute = parse_hhmm(account.get("daily_off_time") or "20:00")
    on_at = now.replace(hour=on_hour, minute=on_minute, second=0, microsecond=0)
    off_at = now.replace(hour=off_hour, minute=off_minute, second=0, microsecond=0)
    if off_at <= on_at:
        off_at += dt.timedelta(days=1)
    if now < on_at:
        on_at -= dt.timedelta(days=1)
        off_at -= dt.timedelta(days=1)
    return on_at <= now < off_at


def is_allocatable(account, cfg, now):
    if not account.get("ddns_enabled"):
        return False
    if usage_rate(account) is None:
        return False
    if usage_rate(account) >= eff_protection(account, cfg):
        return False
    if str(account.get("status") or "") not in ("Running", "Stopped", "Starting", "Pending"):
        return False
    if now is not None and not in_daily_window(account, now):
        return False
    return True


def sorted_accounts(accounts):
    return sorted(
        accounts,
        key=lambda item: (
            usage_rate(item) is None,
            usage_rate(item) if usage_rate(item) is not None else 0.0,
            to_int(item.get("priority"), 0),
            str(item.get("id") or ""),
        ),
    )


def assign_domains(domains, accounts, cfg, now, exclude_ids):
    pool = [
        account
        for account in sorted_accounts(accounts)
        if str(account.get("id")) not in exclude_ids and is_allocatable(account, cfg, now)
    ]
    if not pool:
        return {}
    enabled = [domain for domain in domains if domain.get("enabled")]
    enabled.sort(key=lambda item: (to_int(item.get("priority"), 0), to_int(item.get("order"), 0)))
    return {
        domain["id"]: str(pool[index % len(pool)].get("id"))
        for index, domain in enumerate(enabled)
    }


def switch_rule_text(reason):
    return SWITCH_RULE_LABELS.get(str(reason or "").lower(), str(reason or ""))


def group_change_body(group_name, current_name, target_name, reason, switch_mode):
    rule = switch_rule_text(reason)
    label = SWITCH_MODE_LABELS.get(str(switch_mode or "").lower(), "")
    suffix = rule
    if label and label != rule:
        suffix = "{}：{}".format(label, rule)
    return "【{}】{} 已替换为 {}（{}）".format(group_name, current_name, target_name, suffix)


# ---------------------------------------------------------------------------
# plan
# ---------------------------------------------------------------------------


def new_plan():
    return {
        "assignments": {},
        "actions": [],
        "notifications": [],
        "evicted_ids": [],
        "fallback_domain_ids": [],
        "paused_domain_ids": [],
        "fixed_done_by_group": {},
        "time_switch_by_group": {},
        "interval_anchor_by_group": {},
        "keepalive_skipped": [],
        "summary": "",
        "group_ids": [],
    }


def _action(kind, domain_id=None, account_id=None, target_ip="", reason="", detail="", stop_charging=False):
    return {
        "kind": kind,
        "domain_id": domain_id,
        "account_id": account_id,
        "target_ip": target_ip,
        "reason": reason,
        "detail": detail,
        "stop_charging": bool(stop_charging),
    }


def _notify(event, title, body):
    return {"event": event, "title": title, "body": body}


def _record_skip(plan, account, reason):
    for item in plan["keepalive_skipped"]:
        if item["account_id"] == account.get("id") and item["reason"] == reason:
            return
    plan["keepalive_skipped"].append({"account_id": account.get("id"), "reason": reason})


def _already_queued_stop(plan, account_id):
    key = str(account_id)
    return any(
        action["kind"] == ACTION_STOP and str(action.get("account_id")) == key
        for action in plan["actions"]
    )


def _maybe_stop_evicted(plan, account, cfg, stopped_ids, domain, now):
    key = str(account.get("id"))
    if key in stopped_ids or _already_queued_stop(plan, key):
        stopped_ids.add(key)
        return
    action = eff_exclusion_now(account, cfg, now)
    if action == "none":
        stopped_ids.add(key)
        return
    if action in ("stop", "stop_charging"):
        stopped_ids.add(key)
        rate = usage_rate(account)
        usage = ""
        if rate is not None and account.get("used_gb") is not None:
            usage = "（用量 {:.2f}% / {:.2f} G，阈值 {:.0f}%）".format(
                rate, float(account["used_gb"]), eff_protection(account, cfg)
            )
        verb = "节省停机" if action == "stop_charging" else "停机"
        plan["actions"].append(
            _action(
                ACTION_STOP,
                domain_id=domain["id"],
                account_id=key,
                reason="exclusion",
                detail="{} 排除操作：{}{}".format(account.get("name"), verb, usage),
                stop_charging=(action == "stop_charging"),
            )
        )
        plan["notifications"].append(
            _notify("exclusion", "排除操作完成", "{} 已执行{}".format(account.get("name"), verb))
        )


def _account_in_group(account, group_id):
    group_ids = account.get("group_ids") or []
    if group_ids:
        return str(group_id) in [str(item) for item in group_ids]
    return False


def _sorted_domains(domains):
    enabled = [domain for domain in domains if domain.get("enabled")]
    enabled.sort(key=lambda item: (to_int(item.get("priority"), 0), to_int(item.get("order"), 0)))
    return enabled


def plan_single(
    accounts,
    domains,
    cfg,
    now,
    fixed_done_dates,
    last_switch_at,
    grouped,
    previously_evicted,
    group_name,
    force_dynamic=False,
    shared_stopped=None,
):
    fixed_done_dates = fixed_done_dates or set()
    previously_evicted = previously_evicted or set()
    today = now.strftime("%Y-%m-%d")
    by_id = {str(account.get("id")): account for account in accounts}
    plan = new_plan()

    # --- threshold eviction with hysteresis ---
    evicted = set()
    for account in accounts:
        rate = usage_rate(account)
        if rate is None:
            continue
        threshold = eff_protection(account, cfg)
        if rate >= threshold or (
            str(account.get("id")) in previously_evicted
            and rate >= threshold - RECOVERY_HYSTERESIS_PCT
        ):
            evicted.add(str(account.get("id")))
    plan["evicted_ids"] = [
        account["id"] for account in sorted_accounts(accounts) if str(account.get("id")) in evicted
    ]

    pool = [
        account
        for account in sorted_accounts(accounts)
        if str(account.get("id")) not in evicted and is_allocatable(account, cfg, now)
    ]
    pool_ids = {str(account.get("id")) for account in pool}

    # --- switch-mode gating ---
    mode = cfg.get("switch_mode")
    time_enabled = mode in ("time", "both")
    diff_enabled = mode in ("load_balance", "both")
    dynamic_enabled = mode == "dynamic"
    tmode = normalize_time_switch_mode(cfg.get("time_switch_mode")) or "auto"

    # An explicit fixed time wins; otherwise "auto" must still switch, so it
    # degrades to interval switching. Without this, selecting 定时轮巡 with no
    # fixed time configured would silently never switch anything.
    if time_enabled and tmode == "auto" and not cfg.get("fixed_switch_time"):
        tmode = "interval"

    fixed_due = False
    if time_enabled and tmode in ("auto", "fixed_time") and cfg.get("fixed_switch_time"):
        hour, minute = parse_hhmm(cfg["fixed_switch_time"])
        fixed_due = (
            now.hour * 60 + now.minute >= hour * 60 + minute
        ) and today not in fixed_done_dates

    interval_due_flag = False
    dynamic_due_flag = False
    if time_enabled and tmode == "interval":
        if interval_due(now, last_switch_at, cfg):
            interval_due_flag = True
        elif last_switch_at is None:
            anchor = interval_anchor_for(now, cfg) or now
            plan["interval_anchor_by_group"][group_name] = anchor
    if dynamic_enabled:
        if force_dynamic or interval_due(now, last_switch_at, cfg):
            dynamic_due_flag = True
        elif last_switch_at is None:
            anchor = interval_anchor_for(now, cfg) or now
            plan["interval_anchor_by_group"][group_name] = anchor

    if grouped:
        # One group is one pool: every enabled domain in the group points at
        # the same best instance. Skipping the extra domains would leave them
        # on a stale IP forever (their ip_changed resync never runs).
        assignments = {}
        enabled = _sorted_domains(domains)
        if pool:
            best = str(pool[0].get("id"))
            for domain in enabled:
                assignments[domain["id"]] = best
    else:
        assignments = assign_domains(domains, accounts, cfg, now, evicted)

    fixed_triggered = False
    interval_triggered = False
    dynamic_triggered = False
    # ``shared_stopped`` lets the group passes agree on which accounts were
    # already queued for a stop, so one round never stops an instance twice.
    stopped_ids = shared_stopped if shared_stopped is not None else set()
    started_ids = set()

    for domain in _sorted_domains(domains):
        target_id = assignments.get(domain["id"])
        has_target = target_id is not None
        current = None
        if domain.get("current_account_id"):
            current = by_id.get(str(domain["current_account_id"]))

        if not has_target:
            plan["assignments"][domain["id"]] = None
            plan["fallback_domain_ids"].append(domain["id"])
            if not domain.get("fallback_active"):
                plan["actions"].append(
                    _action(
                        ACTION_DNS_FALLBACK,
                        domain_id=domain["id"],
                        target_ip=cfg["fallback_address"],
                        reason="no_allocatable",
                        detail="{} 无可分配实例，切备用地址".format(domain["name"]),
                    )
                )
                plan["notifications"].append(
                    _notify(
                        "fallback",
                        "备用地址已启用",
                        "{}：无可分配实例，已指向备用地址 {}".format(
                            domain["name"], cfg["fallback_address"]
                        ),
                    )
                )
            if current is not None and str(current.get("id")) in evicted:
                rate = usage_rate(current) or 0.0
                suffix = ""
                if eff_exclusion(current, cfg) == "none":
                    suffix = "；排除操作=无，不停机，用量回落后自动恢复。"
                plan["notifications"].append(
                    _notify(
                        "traffic_protection",
                        "流量保护：账户已跳出",
                        "{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，{} 已切到备用地址{}".format(
                            current.get("name"),
                            rate,
                            eff_protection(current, cfg),
                            domain["name"],
                            suffix,
                        ),
                    )
                )
                _maybe_stop_evicted(plan, current, cfg, stopped_ids, domain, now)
            continue

        target = by_id[target_id]
        plan["assignments"][domain["id"]] = target_id

        if domain.get("fallback_active"):
            plan["notifications"].append(
                _notify(
                    "fallback",
                    "备用地址已恢复",
                    "{}：已有可分配实例，恢复指向 {}".format(domain["name"], target.get("name")),
                )
            )

        # --- already the target: keepalive and IP resync only ---
        if current is not None and str(current.get("id")) == target_id:
            if current.get("status") == "Stopped" and str(current.get("id")) not in started_ids:
                blocked = keepalive_blocked(current)
                if blocked:
                    _record_skip(plan, current, blocked)
                else:
                    started_ids.add(str(current.get("id")))
                    plan["actions"].append(
                        _action(
                            ACTION_START,
                            domain_id=domain["id"],
                            account_id=str(current.get("id")),
                            reason="keepalive",
                            detail="{} 已停机，保活拉起".format(current.get("name")),
                        )
                    )
            elif (
                current.get("status") == "Running"
                and current.get("public_ip")
                and current.get("public_ip") != domain.get("current_ip")
            ):
                plan["actions"].append(
                    _action(
                        ACTION_DNS,
                        domain_id=domain["id"],
                        account_id=str(current.get("id")),
                        target_ip=current.get("public_ip"),
                        reason="ip_changed",
                        detail="{} IP 已变（{} → {}），重新同步".format(
                            domain["name"],
                            domain.get("current_ip") or "—",
                            current.get("public_ip"),
                        ),
                    )
                )
            continue

        # --- switching: decide why ---
        serving = (
            current is not None
            and str(current.get("id")) in pool_ids
            and current.get("status") == "Running"
            and usage_rate(current) is not None
        )
        reason = ""
        if current is not None and str(current.get("id")) in evicted:
            reason = "threshold_eviction"
        elif current is not None and not in_daily_window(current, now):
            reason = "daily_window"
        elif not serving:
            reason = "initial_assign"
        elif fixed_due:
            reason = "fixed_time"
            fixed_triggered = True
        elif interval_due_flag:
            reason = "interval_switch"
            interval_triggered = True
        elif dynamic_due_flag:
            reason = "dynamic_switch"
            dynamic_triggered = True
        elif diff_enabled and current is not None:
            cur_rate, tgt_rate = usage_rate(current), usage_rate(target)
            if cur_rate is not None and tgt_rate is not None:
                if eff_diff_mode(current, cfg) == "gb":
                    gap_gb = float(current.get("used_gb") or 0.0) - float(
                        target.get("used_gb") or 0.0
                    )
                    threshold_gb = eff_diff_gb(current, cfg)
                    if gap_gb >= threshold_gb:
                        reason = "traffic_diff_gb"
                    elif (
                        target.get("status") == "Stopped"
                        and str(target.get("stop_reason") or "").strip().lower() in ("", "idle")
                        and gap_gb >= threshold_gb - PRESTART_GB_LEAD
                    ):
                        if str(target.get("id")) not in started_ids:
                            started_ids.add(str(target.get("id")))
                            plan["actions"].append(
                                _action(
                                    ACTION_START,
                                    domain_id=domain["id"],
                                    account_id=str(target.get("id")),
                                    reason="idle_prestart",
                                    detail="{} 流量差值进入预启动区（差 {:.1f} GB，阈值 {:.0f} GB），提前开机".format(
                                        target.get("name"), gap_gb, threshold_gb
                                    ),
                                )
                            )
                else:
                    gap = cur_rate - tgt_rate
                    threshold_pct = eff_diff(current, cfg)
                    if gap >= threshold_pct:
                        reason = "traffic_diff"
                    elif (
                        target.get("status") == "Stopped"
                        and str(target.get("stop_reason") or "").strip().lower() in ("", "idle")
                        and gap >= threshold_pct - PRESTART_PCT_LEAD
                    ):
                        if str(target.get("id")) not in started_ids:
                            started_ids.add(str(target.get("id")))
                            plan["actions"].append(
                                _action(
                                    ACTION_START,
                                    domain_id=domain["id"],
                                    account_id=str(target.get("id")),
                                    reason="idle_prestart",
                                    detail="{} 流量差值进入预启动区（差 {:.2f}%，阈值 {:.0f}%），提前开机".format(
                                        target.get("name"), gap, threshold_pct
                                    ),
                                )
                            )
        if not reason:
            continue

        dns_queued = False
        target_status = str(target.get("status") or "")
        if target_status == "Stopped":
            blocked = keepalive_blocked(target)
            if blocked:
                _record_skip(plan, target, blocked)
                continue
            if str(target.get("id")) not in started_ids:
                started_ids.add(str(target.get("id")))
                plan["actions"].append(
                    _action(
                        ACTION_START,
                        domain_id=domain["id"],
                        account_id=str(target.get("id")),
                        reason="keepalive_before_switch",
                        detail="切换目标 {} 已停机，先保活拉起".format(target.get("name")),
                    )
                )
            if target.get("public_ip"):
                plan["actions"].append(
                    _action(
                        ACTION_DNS,
                        domain_id=domain["id"],
                        account_id=str(target.get("id")),
                        target_ip=target.get("public_ip"),
                        reason=reason,
                        detail="{} 待 {} Running 后切过去".format(domain["name"], target.get("name")),
                    )
                )
                dns_queued = True
        elif target_status == "Running":
            if not target.get("public_ip"):
                continue
            plan["actions"].append(
                _action(
                    ACTION_DNS,
                    domain_id=domain["id"],
                    account_id=str(target.get("id")),
                    target_ip=target.get("public_ip"),
                    reason=reason,
                    detail="{} → {}（{}）".format(domain["name"], target.get("name"), reason),
                )
            )
            dns_queued = True
        else:
            if not target.get("public_ip"):
                continue
            plan["actions"].append(
                _action(
                    ACTION_DNS,
                    domain_id=domain["id"],
                    account_id=str(target.get("id")),
                    target_ip=target.get("public_ip"),
                    reason=reason,
                    detail="{} → {}（{}，实例启动中）".format(
                        domain["name"], target.get("name"), reason
                    ),
                )
            )
            dns_queued = True

        if reason == "threshold_eviction" and current is not None:
            action = eff_exclusion(current, cfg)
            rate = usage_rate(current) or 0.0
            suffix = ""
            if action == "none":
                suffix = "；排除操作=无，只踢出、不停机，用量回落后自动恢复。"
            plan["notifications"].append(
                _notify(
                    "traffic_protection",
                    "流量保护：账户已跳出",
                    "{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，{} 已切到 {}{}".format(
                        current.get("name"),
                        rate,
                        eff_protection(current, cfg),
                        domain["name"],
                        target.get("name"),
                        suffix,
                    ),
                )
            )
            plan["notifications"].append(
                _notify(
                    "group_change",
                    "分组动态",
                    group_change_body(
                        group_name,
                        current.get("name"),
                        target.get("name"),
                        reason,
                        cfg.get("switch_mode"),
                    ),
                )
            )
            _maybe_stop_evicted(plan, current, cfg, stopped_ids, domain, now)
        elif reason in (
            "traffic_diff",
            "traffic_diff_gb",
            "fixed_time",
            "interval_switch",
            "dynamic_switch",
            "daily_window",
        ):
            if reason == "daily_window":
                detail = "{} → {}（当前实例 {} 不在每日开机窗口内）".format(
                    domain["name"], target.get("name"), current.get("name") if current else "—"
                )
            elif reason == "traffic_diff_gb":
                detail = "{} → {}（按流量差值切换：{:.1f} - {:.1f} = {:.1f} GB ≥ {:.0f} GB）".format(
                    domain["name"],
                    target.get("name"),
                    float(current.get("used_gb") or 0.0),
                    float(target.get("used_gb") or 0.0),
                    float(current.get("used_gb") or 0.0) - float(target.get("used_gb") or 0.0),
                    eff_diff_gb(current, cfg),
                )
            elif reason == "interval_switch":
                detail = "{} → {}（间隔切换：每 {} 分钟，不论差值切到用量最低）".format(
                    domain["name"], target.get("name"), effective_interval_minutes(cfg)
                )
            elif reason == "dynamic_switch":
                detail = "{} → {}（动态切换：每 {} 分钟，切到剩余流量最多）".format(
                    domain["name"], target.get("name"), effective_dynamic_interval(cfg)
                )
            else:
                detail = "{} → {}（{}）".format(domain["name"], target.get("name"), reason)
            plan["notifications"].append(_notify("dns_change", "DNS 指向变化", detail))
            plan["notifications"].append(
                _notify(
                    "group_change",
                    "分组动态",
                    group_change_body(
                        group_name,
                        current.get("name") if current else "—",
                        target.get("name"),
                        reason,
                        cfg.get("switch_mode"),
                    ),
                )
            )

        # --- idle action: stop the replaced instance after DNS moved ---
        if (
            dns_queued
            and reason != "threshold_eviction"
            and current is not None
            and str(current.get("id")) != target_id
            and str(current.get("id")) in pool_ids
            and current.get("status") == "Running"
        ):
            idle = normalize_exclusion(cfg.get("idle_action"))
            if idle in ("stop", "stop_charging") and str(current.get("id")) not in stopped_ids:
                stopped_ids.add(str(current.get("id")))
                verb = "节省停机" if idle == "stop_charging" else "停机"
                plan["actions"].append(
                    _action(
                        ACTION_STOP,
                        domain_id=domain["id"],
                        account_id=str(current.get("id")),
                        reason="idle",
                        detail="{} 已被 {} 接替，闲时动作：{}".format(
                            current.get("name"), target.get("name"), verb
                        ),
                        stop_charging=(idle == "stop_charging"),
                    )
                )

    # --- keepalive sweep: start every eligible stopped standby ---
    for account in sorted_accounts(accounts):
        key = str(account.get("id"))
        if key in started_ids or key in evicted:
            continue
        if account.get("status") != "Stopped":
            continue
        if not is_allocatable(account, cfg, now):
            continue
        if eff_recovery(account, cfg) == "keep_stopped":
            continue
        blocked = keepalive_blocked(account)
        if not blocked and str(account.get("stop_reason") or "").strip().lower() == "idle":
            blocked = "idle"
        if blocked:
            _record_skip(plan, account, blocked)
            continue
        started_ids.add(key)
        plan["actions"].append(
            _action(
                ACTION_START,
                account_id=key,
                reason="keepalive",
                detail="{} 已停机，保活拉起".format(account.get("name")),
            )
        )

    if fixed_triggered:
        plan["fixed_done_by_group"][group_name] = today
    if interval_triggered or dynamic_triggered:
        plan["time_switch_by_group"][group_name] = now
    plan["summary"] = "域名 {} 个，可分配实例 {} 个，踢出 {} 个，备用 {} 个，动作 {} 条".format(
        len(_sorted_domains(domains)),
        len(pool),
        len(plan["evicted_ids"]),
        len(plan["fallback_domain_ids"]),
        len(plan["actions"]),
    )
    return plan


def _threshold_apply_all(plan, accounts, cfg, previously_evicted, now):
    """Group-mode pass: apply exclusions for accounts evicted in any group."""
    # Accounts already queued for a stop by a group pass must not be stopped
    # again here, otherwise one round sends several StopInstance calls.
    stopped_ids = {
        str(action.get("account_id"))
        for action in plan["actions"]
        if action["kind"] == ACTION_STOP and action.get("account_id")
    }
    for account in accounts:
        key = str(account.get("id"))
        if key not in [str(item) for item in plan["evicted_ids"]]:
            continue
        rate = usage_rate(account)
        if rate is None:
            continue
        action = eff_exclusion_now(account, cfg, now)
        if action == "none" or key in stopped_ids:
            continue
        if account.get("status") != "Running":
            continue
        stopped_ids.add(key)
        verb = "节省停机" if action == "stop_charging" else "停机"
        plan["actions"].append(
            _action(
                ACTION_STOP,
                account_id=key,
                reason="exclusion",
                detail="{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，阈值动作：{}".format(
                    account.get("name"), rate, eff_protection(account, cfg), verb
                ),
                stop_charging=(action == "stop_charging"),
            )
        )


def plan_reconcile(accounts, domains, cfg, now, groups=None, flags=None, force_dynamic=False):
    """Entry point. ``groups=None`` keeps the legacy single-group behaviour."""
    flags = flags or {}
    previously_evicted = {str(item) for item in flags.get("previously_evicted") or []}
    fixed_done_by_group = {
        str(key): set(value) for key, value in (flags.get("fixed_done_by_group") or {}).items()
    }
    switch_by_group = dict(flags.get("switch_by_group") or {})
    legacy_fixed = {str(item) for item in flags.get("fixed_done") or []}
    legacy_switch = flags.get("last_switch_at")

    if groups is None:
        plan = plan_single(
            accounts,
            domains,
            cfg,
            now,
            legacy_fixed,
            legacy_switch,
            False,
            previously_evicted,
            "__legacy__",
            force_dynamic,
        )
        _threshold_apply_all(plan, accounts, cfg, previously_evicted, now)
        return plan

    by_group = {str(group["id"]): group for group in groups}
    ordered_ids = sorted(by_group)
    merged = new_plan()
    merged["group_ids"] = ordered_ids
    shared_stopped = set()

    # Domains and accounts without a group are not part of any pool. They must
    # still get a defined outcome, otherwise their DNS record silently keeps
    # pointing at a stale IP forever.
    orphan_domains = [
        d for d in domains if not str(d.get("group_id") or "").strip()
    ]
    for domain in orphan_domains:
        if not domain.get("enabled"):
            continue
        merged["fallback_domain_ids"].append(domain["id"])
        if not domain.get("fallback_active"):
            merged["actions"].append(
                _action(
                    ACTION_DNS_FALLBACK,
                    domain_id=domain["id"],
                    target_ip=cfg["fallback_address"],
                    reason="ungrouped",
                    detail="{} 未加入分组，切备用地址 {}".format(
                        domain["name"], cfg["fallback_address"]
                    ),
                )
            )
            merged["notifications"].append(
                _notify(
                    "fallback",
                    "未分组域名已切备用",
                    "{} 未加入任何分组，已指向 {}".format(
                        domain["name"], cfg["fallback_address"]
                    ),
                )
            )
    for group_id in ordered_ids:
        group = by_group[group_id]
        gcfg = group_config(group, cfg)
        group_accounts = [a for a in accounts if _account_in_group(a, group_id)]
        group_domains = [d for d in domains if str(d.get("group_id") or "") == group_id]
        if not group_accounts and not group_domains:
            continue
        if group.get("paused"):
            for domain in group_domains:
                if not domain.get("enabled"):
                    continue
                merged["paused_domain_ids"].append(domain["id"])
                if domain.get("current_ip") != "0.0.0.0":
                    merged["actions"].append(
                        _action(
                            ACTION_DNS,
                            domain_id=domain["id"],
                            target_ip="0.0.0.0",
                            reason="group_paused",
                            detail="分组 {} 已暂停，{} 指向 0.0.0.0".format(
                                group["name"], domain["name"]
                            ),
                        )
                    )
            continue
        sub = plan_single(
            group_accounts,
            group_domains,
            gcfg,
            now,
            fixed_done_by_group.get(group_id, set()),
            switch_by_group.get(group_id),
            True,
            previously_evicted,
            group["name"],
            force_dynamic,
            shared_stopped,
        )
        merged["assignments"].update(sub["assignments"])
        merged["actions"].extend(sub["actions"])
        merged["notifications"].extend(sub["notifications"])
        merged["evicted_ids"].extend(sub["evicted_ids"])
        # An account can belong to several groups; keep the list unique so the
        # summary count and per-account handling stay accurate.
        merged["evicted_ids"] = list(dict.fromkeys(merged["evicted_ids"]))
        merged["fallback_domain_ids"].extend(sub["fallback_domain_ids"])
        merged["keepalive_skipped"].extend(sub["keepalive_skipped"])
        merged["fixed_done_by_group"].update(sub["fixed_done_by_group"])
        merged["time_switch_by_group"].update(sub["time_switch_by_group"])
        merged["interval_anchor_by_group"].update(sub["interval_anchor_by_group"])

    _threshold_apply_all(merged, accounts, cfg, previously_evicted, now)
    enabled_count = len([domain for domain in domains if domain.get("enabled")])
    allocatable = len([a for a in accounts if is_allocatable(a, cfg, now)])
    merged["summary"] = "分组 {} 个，域名 {} 个，可分配实例 {} 个，踢出 {} 个，备用 {} 个，动作 {} 条".format(
        len(groups),
        enabled_count,
        allocatable,
        len(merged["evicted_ids"]),
        len(merged["fallback_domain_ids"]),
        len(merged["actions"]),
    )
    return merged


# ---------------------------------------------------------------------------
# execution
# ---------------------------------------------------------------------------


def execution_order(actions):
    """start -> dns/dns_fallback -> stop, so stop is always last."""
    rank = {ACTION_START: 0, ACTION_DNS: 1, ACTION_DNS_FALLBACK: 1, ACTION_DNS_RESTORE: 1, ACTION_STOP: 2}
    return sorted(actions, key=lambda item: rank.get(item["kind"], 1))


def execute_plan(plan, accounts, domains, cloud, dns_ops, notify=None, dry_run=False):
    """Run a plan. Each action failure is recorded; the round continues."""
    by_account = {str(item.get("id")): item for item in accounts}
    by_domain = {item["id"]: item for item in domains}
    report = {"executed": [], "failed": [], "dry_run": bool(dry_run), "summary": plan.get("summary", "")}
    if dry_run:
        report["planned"] = [dict(action) for action in plan.get("actions", [])]
        return report

    started = set()
    stopped = set()
    for action in execution_order(plan.get("actions", [])):
        kind = action["kind"]
        try:
            if kind == ACTION_START:
                account = by_account.get(str(action.get("account_id")))
                if account is None:
                    raise CdtEngineError("账目不存在: {}".format(action.get("account_id")))
                key = str(account.get("id"))
                if key in started:
                    continue
                cloud.start(account)
                started.add(key)
                report["executed"].append(action["detail"] or "开机 {}".format(account.get("name")))
            elif kind == ACTION_STOP:
                account = by_account.get(str(action.get("account_id")))
                if account is None:
                    raise CdtEngineError("账目不存在: {}".format(action.get("account_id")))
                key = str(account.get("id"))
                if key in stopped:
                    continue
                cloud.stop(account, bool(action.get("stop_charging")))
                stopped.add(key)
                report["executed"].append(action["detail"] or "关机 {}".format(account.get("name")))
            elif kind in (ACTION_DNS, ACTION_DNS_FALLBACK, ACTION_DNS_RESTORE):
                domain = by_domain.get(action.get("domain_id"))
                if domain is None:
                    raise CdtEngineError("域名不存在: {}".format(action.get("domain_id")))
                changed, detail = dns_ops.set_record(
                    domain, action.get("target_ip") or "", action.get("reason") or ""
                )
                report["executed"].append(
                    detail or "{} → {}".format(domain.get("name"), action.get("target_ip"))
                )
        except Exception as exc:  # one action never aborts the round
            report["failed"].append(
                {
                    "kind": kind,
                    "detail": action.get("detail", ""),
                    "error": str(exc)[:300],
                }
            )
    if notify is not None:
        for item in plan.get("notifications", []):
            try:
                notify(item["event"], item["title"], item["body"])
            except Exception:
                continue
    return report


def threshold_alarm(account, cfg):
    """Return an alarm body when usage first lands in [80%, threshold)."""
    rate = usage_rate(account)
    if rate is None:
        return None
    threshold = eff_protection(account, cfg)
    if rate < THRESHOLD_ALARM_PCT or rate >= threshold:
        return None
    return "{} 使用率 {:.2f}% 已达到 {:.0f}%，阈值 {:.0f}%（已用 {:.2f} / {:.0f} G），请注意流量余量".format(
        account.get("name"),
        rate,
        THRESHOLD_ALARM_PCT,
        threshold,
        float(account.get("used_gb") or 0.0),
        to_float(account.get("quota_gb"), 0.0),
    )


def apply_assignments_to_config(config, plan, accounts, domains, now=None):
    """Persist assignment results back onto ``config["domains"]``.

    ``current_ip`` is only written when the target instance has a known
    public IP; a pending DNS action therefore leaves the old value until
    the next round reads the real record back.
    """
    account_ip = {str(item.get("id")): str(item.get("public_ip") or "") for item in accounts}
    assignments = plan.get("assignments") or {}
    fallback_ids = set(plan.get("fallback_domain_ids") or [])
    paused_ids = set(plan.get("paused_domain_ids") or [])
    views_by_name = {}
    for view in domains:
        views_by_name.setdefault(view["name"].lower(), []).append(view)
    entries = config.get("domains")
    if not isinstance(entries, list):
        return config
    for entry in entries:
        name = str(entry.get("name") or "").lower()
        views = views_by_name.get(name) or []
        view = views[0] if views else None
        if view is None:
            continue
        domain_id = view["id"]
        target = assignments.get(domain_id)
        if target:
            entry["current_account_id"] = target
            entry["fallback_active"] = False
            ip = account_ip.get(str(target)) or ""
            if ip:
                entry["current_ip"] = ip
        elif domain_id in fallback_ids:
            entry["current_account_id"] = None
            entry["fallback_active"] = True
            entry["current_ip"] = ""
        elif domain_id in paused_ids:
            entry["fallback_active"] = False
    if now is not None:
        config["cdt_last_planned_at"] = now.isoformat(timespec="seconds")
    return config


def _parse_anchor(value):
    """State round-trips datetimes as ISO strings; turn them back into aware
    datetimes so interval arithmetic does not blow up on the second round."""
    if isinstance(value, dt.datetime):
        return value
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip())
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
    return parsed


def state_flags(state):
    """Extract reconciliation flags from persisted daemon state."""
    cdt = state.get("cdt") if isinstance(state, dict) else None
    if not isinstance(cdt, dict):
        return {}
    anchors = {}
    for name, value in (cdt.get("interval_anchor_by_group") or {}).items():
        parsed = _parse_anchor(value)
        if parsed is not None:
            anchors[str(name)] = parsed
    switches = {}
    for name, value in (cdt.get("switch_by_group") or {}).items():
        parsed = _parse_anchor(value)
        if parsed is not None:
            switches[str(name)] = parsed
    fixed = {}
    for name, value in (cdt.get("fixed_done_by_group") or {}).items():
        if isinstance(value, str) and value.strip():
            fixed[str(name)] = value.strip()
    return {
        "fixed_done_by_group": fixed,
        "switch_by_group": switches,
        "interval_anchor_by_group": anchors,
        "previously_evicted": cdt.get("evicted_ids") or [],
    }


def persist_plan_state(state, plan, now):
    """Write anchors/flags back into the daemon state dict."""
    if not isinstance(state, dict):
        return state
    cdt = state.setdefault("cdt", {})
    if not isinstance(cdt, dict):
        cdt = {}
        state["cdt"] = cdt
    key_map = {
        "fixed_done_by_group": "fixed_done_by_group",
        "time_switch_by_group": "switch_by_group",
        "interval_anchor_by_group": "interval_anchor_by_group",
    }
    for plan_key, state_key in key_map.items():
        merged = dict(cdt.get(state_key) or {})
        for name, value in (plan.get(plan_key) or {}).items():
            merged[str(name)] = (
                value.isoformat(timespec="seconds") if isinstance(value, dt.datetime) else value
            )
        cdt[state_key] = merged
    cdt["evicted_ids"] = list(plan.get("evicted_ids") or [])
    cdt["last_planned_at"] = now.isoformat(timespec="seconds")
    cdt["last_summary"] = plan.get("summary", "")
    return state
__AG_CDT_ENGINE_EOF__
    cat > "$APP_DIR/cdt_panel.py" <<'__AG_CDT_PANEL_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Runtime glue for flow scheduling: refresh, reconcile, DDNS, EIP swap.

The pure decision logic lives in :mod:`cdt_engine`. This module is the
part that talks to Aliyun and Cloudflare and persists results:
``config["accounts"]`` carries the live values, ``config["domains"]`` the
current DNS target, ``state["cdt"]`` the anchors and eviction memory.
"""

import datetime as dt
import hashlib

import aliyun_rpc
import cdt_engine
import ddns
import notify_templates


BILLING_CACHE_SECONDS = 3600
STATUS_CONCURRENCY_LIMIT = 100


class CdtPanelError(RuntimeError):
    pass


def _credential_key(account):
    raw = "{}\0{}".format(
        str(account.get("access_key_id") or account.get("ak") or "").strip(),
        str(account.get("access_key_secret") or account.get("sk") or "").strip(),
    )
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]


def _account_credentials(account):
    ak = str(account.get("access_key_id") or account.get("ak") or "").strip()
    sk = str(account.get("access_key_secret") or account.get("sk") or "").strip()
    if not ak or not sk:
        raise CdtPanelError("实例 {} 缺少 AccessKey".format(account.get("name") or account.get("id")))
    return ak, sk


def client_for(account, opener=None, sleep=None):
    ak, sk = _account_credentials(account)
    return aliyun_rpc.RpcClient(
        ak,
        sk,
        region=str(account.get("region") or "cn-hongkong"),
        opener=opener,
        sleep=sleep,
    )


def _now():
    return dt.datetime.now().astimezone()


def configured_accounts(config):
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        # Fall back to the classic per-instance list so an upgraded config
        # keeps working before the panel page is opened.
        accounts = []
        for index, user in enumerate(config.get("users") or []):
            accounts.append(
                {
                    "id": str(user.get("instance_id") or index),
                    "name": str(user.get("name") or user.get("instance_id") or ""),
                    "access_key_id": str(user.get("ak") or ""),
                    "access_key_secret": str(user.get("sk") or ""),
                    "region": str(user.get("region") or ""),
                    "instance_id": str(user.get("instance_id") or ""),
                    "site": aliyun_guard.normalize_site(
                        user.get("site")
                        or aliyun_guard.site_from_billing(user.get("billing"))
                    ),
                }
            )
        config["accounts"] = accounts
    if not isinstance(config.get("domains"), list):
        config["domains"] = []
    if not isinstance(config.get("groups"), list):
        config["groups"] = []
    return accounts


def account_view(account, cdt):
    groups = account.get("group_ids")
    if groups is None and account.get("group"):
        groups = [account["group"]]
    return cdt_engine.build_account_view(account, cdt, groups or [])


# ---------------------------------------------------------------------------
# cloud refresh
# ---------------------------------------------------------------------------


def refresh_accounts(config, opener=None, sleep=None, now=None, billing_cache=None,
                     native_site_cache=None):
    """Refresh traffic / status / IP / billing for every account.

    Returns ``{"updated": int, "errors": [str], "billing_errors": [str]}``.
    Errors are per account and never abort the whole refresh.

    ``native_site_cache`` maps a credential key to ``(site, currency)`` as
    reported by 阿里云, so a config whose stored site drifted from the real
    account gets corrected on the next refresh instead of displaying a
    mismatched currency forever.
    """
    accounts = configured_accounts(config)
    now = now or _now()
    report = {"updated": 0, "errors": [], "billing_errors": []}

    if native_site_cache is None:
        native_site_cache = {}

    traffic_cache = {}
    status_cache = {}
    clients = {}

    for account in accounts:
        key = _credential_key(account)
        try:
            client = clients.get(key)
            if client is None:
                client = client_for(account, opener=opener, sleep=sleep)
                clients[key] = client
        except CdtPanelError as exc:
            report["errors"].append(str(exc))
            account["status"] = account.get("status") or ""
            continue

        # --- traffic (account level, one call per credential) ---
        if key not in traffic_cache:
            try:
                traffic_cache[key] = (client.cdt_traffic_gb(), None)
            except Exception as exc:
                traffic_cache[key] = (None, exc)
        traffic, error = traffic_cache[key]
        if error is not None:
            report["errors"].append(
                "{} CDT 流量查询失败：{}".format(account.get("name"), aliyun_rpc.brief_error(error))
            )
        else:
            account["traffic_gb"] = round(float(traffic), 4)

        # --- status + public IP (one call per credential + region) ---
        status_key = (key, str(account.get("region") or ""))
        status_cache.setdefault(status_key, []).append(account)
        report["updated"] += 1

        # --- 站点校准 ---
        # QueryAccountBalance 只在该账号所属站点的域名下成功，跨站返回
        # AuthSiteFail，所以它比任何本地默认值都可靠。这一步与账单开关无关：
        # 关掉账单只表示不看费用，不表示站点可以继续显示错的。
        if key not in native_site_cache:
            try:
                native_site_cache[key] = client.native_site()
            except Exception:
                native_site_cache[key] = (None, None)
        claimed_site, native_currency = native_site_cache.get(key, (None, None))
        if claimed_site:
            account["site"] = claimed_site
        native_currency = native_currency or aliyun_rpc.currency_for_site(account.get("site"))

        # --- billing ---
        if not cdt_engine.to_bool(account.get("billing_enabled"), True):
            account["billing"] = None
            continue
        currency = native_currency
        bill_key = "{}|{}".format(key, currency)
        cached = (billing_cache or {}).get(bill_key)
        if cached and _cache_fresh(cached, now):
            account["billing"] = dict(cached.get("value") or {})
            continue
        try:
            value = client.billing(currency=currency)
        except Exception as exc:
            account["billing"] = _previous_billing(account)
            report["billing_errors"].append(
                "{} 账单查询失败：{}".format(account.get("name"), aliyun_rpc.brief_error(exc))
            )
            continue
        account["billing"] = value
        if billing_cache is not None:
            billing_cache[bill_key] = {"at": now.isoformat(timespec="seconds"), "value": value}

    # batch status per credential + region
    for (key, region), batch in status_cache.items():
        ids = [str(item.get("instance_id") or "") for item in batch if item.get("instance_id")]
        if not ids:
            continue
        client = clients.get(key)
        if client is None:
            continue
        try:
            result = client.describe_instances(ids, region=region or None)
        except Exception as exc:
            report["errors"].append(
                "ECS 状态查询失败（{} / {}）：{}".format(
                    batch[0].get("name"), region, aliyun_rpc.brief_error(exc)
                )
            )
            continue
        for account in batch:
            info = result.get(str(account.get("instance_id") or ""))
            if not info:
                account["status"] = "Unknown"
                report["errors"].append(
                    "实例 {} 在区域 {} 未找到".format(
                        account.get("instance_id"), region or account.get("region")
                    )
                )
                continue
            account["status"] = info["status"]
            if info.get("public_ip"):
                account["public_ip"] = info["public_ip"]
            if info.get("instance_type"):
                account["instance_type"] = info["instance_type"]
            if info.get("zone_id"):
                account["zone_id"] = info["zone_id"]
            account["last_seen_at"] = now.isoformat(timespec="seconds")

    return report


def _cache_fresh(entry, now):
    try:
        at = dt.datetime.fromisoformat(str(entry.get("at")))
    except (TypeError, ValueError):
        return False
    return (now - at).total_seconds() < BILLING_CACHE_SECONDS


def _previous_billing(account):
    value = account.get("billing")
    return value if isinstance(value, dict) else None


# ---------------------------------------------------------------------------
# DDNS
# ---------------------------------------------------------------------------


def ddns_client(config, opener=None, sleep=None):
    cdt = cdt_engine.cdt_config(config)
    token = str(cdt.get("cloudflare_token") or "").strip()
    if not token:
        raise CdtPanelError("Cloudflare API Token 未配置")
    return ddns.CloudflareClient(token, opener=opener, sleep=sleep)


def sync_domain(config, domain_entry, new_ip, client=None):
    """Point one configured domain at ``new_ip``; returns the DDNS result."""
    cdt = cdt_engine.cdt_config(config)
    client = client or ddns_client(config)
    cached = domain_entry.get("ddns_cache")
    if not isinstance(cached, dict):
        cached = {}
    if cdt.get("cloudflare_zone"):
        cached.setdefault("zone", cdt["cloudflare_zone"])
    target = str(new_ip or "")
    record_type = str(domain_entry.get("record_type") or "A").upper()
    # A/AAAA cannot hold the hostname fallback address. Fall back to a CNAME
    # write for this domain instead of failing every round with invalid_ip.
    if not ddns.is_valid_target(target, record_type) and ddns.is_valid_target(target, "CNAME"):
        record_type = "CNAME"
    result = client.sync(
        str(domain_entry.get("name") or ""),
        target,
        zone=str(domain_entry.get("zone") or ""),
        record_type=record_type,
        ttl=cdt_engine.to_int(domain_entry.get("ttl"), 1) or 1,
        proxied=cdt_engine.to_bool(domain_entry.get("proxied"), False),
        cached=cached,
    )
    if result.get("status") in (ddns.STATUS_SYNCED, ddns.STATUS_UNCHANGED):
        if result.get("zone_id") or result.get("record_id"):
            domain_entry["ddns_cache"] = {
                "zone": str(domain_entry.get("zone") or cached.get("zone") or ""),
                "zone_id": result.get("zone_id") or cached.get("zone_id", ""),
                "record_id": result.get("record_id") or cached.get("record_id", ""),
            }
        if result.get("status") == ddns.STATUS_SYNCED:
            domain_entry["current_ip"] = target
            domain_entry["last_synced_at"] = _now().isoformat(timespec="seconds")
    return result


def domain_by_id(config, domain_id):
    views = cdt_engine.build_domain_views(config)
    for view in views:
        if view["id"] == domain_id:
            for entry in config.get("domains") or []:
                if str(entry.get("name") or "").lower() == view["name"].lower():
                    return entry, view
    return None, None


def sync_plan_domains(config, plan, accounts, client=None, opener=None, sleep=None):
    """Execute every DNS action in a plan; returns per-domain results."""
    results = []
    views = cdt_engine.build_domain_views(config)
    by_id = {view["id"]: view for view in views}
    account_ip = {str(a.get("id")): str(a.get("public_ip") or "") for a in accounts}
    if client is None:
        try:
            client = ddns_client(config, opener=opener, sleep=sleep)
        except CdtPanelError as exc:
            client = None
            client_error = str(exc)
        else:
            client_error = ""
    else:
        client_error = ""
    for action in plan.get("actions") or []:
        if action["kind"] not in (
            cdt_engine.ACTION_DNS,
            cdt_engine.ACTION_DNS_FALLBACK,
            cdt_engine.ACTION_DNS_RESTORE,
        ):
            continue
        view = by_id.get(action.get("domain_id"))
        if view is None:
            continue
        entry = None
        for candidate in config.get("domains") or []:
            if str(candidate.get("name") or "").lower() == view["name"].lower():
                entry = candidate
                break
        if entry is None:
            continue
        target_ip = str(action.get("target_ip") or "")
        if not target_ip and action.get("account_id"):
            target_ip = account_ip.get(str(action["account_id"]), "")
        if client is None:
            results.append(
                {
                    "domain": view["name"],
                    "status": ddns.STATUS_FAILED,
                    "detail": client_error or "Cloudflare 未配置",
                    "ip": target_ip,
                }
            )
            continue
        result = sync_domain(config, entry, target_ip, client=client)
        result["domain"] = view["name"]
        result["reason"] = action.get("reason", "")
        results.append(result)
    return results


# ---------------------------------------------------------------------------
# EIP replacement
# ---------------------------------------------------------------------------


def replace_eip(account, config, opener=None, sleep=None, notify=None):
    """Swap one instance's EIP with full rollback.

    Sequence: allocate new -> unbind old -> wait -> bind new -> copy
    bandwidth -> refresh IP -> DNS -> share-bandwidth package -> release
    old. Any failure before DNS rolls back; after DNS it only warns.
    """
    instance_id = str(account.get("instance_id") or "")
    if not instance_id:
        raise CdtPanelError("实例 ID 为空，无法更换 EIP")
    if aliyun_rpc.is_swas_instance_id(instance_id):
        raise CdtPanelError("轻量应用服务器没有 EIP，不能更换 EIP")
    client = client_for(account, opener=opener, sleep=sleep)
    name = str(account.get("name") or instance_id)

    old = client.describe_eip_for_instance(instance_id)
    if not old or not old.get("allocation_id") or not old.get("ip"):
        raise CdtPanelError("该实例当前未绑定 EIP，不能更换 EIP")
    old_ip = old["ip"]
    old_allocation = old["allocation_id"]
    old_bandwidth = old.get("bandwidth") or 0
    old_package = old.get("bandwidth_package_id") or ""

    allocation = client.allocate_eip()
    new_ip = allocation["ip"]
    new_allocation = allocation["allocation_id"]
    state = {"old_unbound": False, "new_bound": False}

    def rollback(reason):
        notes = []
        if state["new_bound"]:
            try:
                client.unassociate_eip(new_allocation, instance_id)
                notes.append("新 EIP 已解绑")
                client.wait_eip_unassociated(instance_id)
            except Exception:
                notes.append("新 EIP 解绑失败")
        try:
            client.release_eip(new_allocation)
            notes.append("新 EIP 已释放")
        except Exception:
            notes.append("新 EIP 释放失败，请到阿里云控制台手动释放")
        if state["old_unbound"]:
            try:
                client.associate_eip(old_allocation, instance_id)
                notes.append("旧 EIP {} 已重新绑回，实例恢复使用旧 IP".format(old_ip))
            except Exception:
                notes.append(
                    "旧 EIP {} 未释放但已解绑，实例当前无公网 IP，请手动处理".format(old_ip)
                )
        else:
            notes.append("旧 EIP {} 未动，实例仍使用旧 IP".format(old_ip))
        note = "；".join(notes)
        detail = notify_templates.eip_rollback_text(name, reason, note)
        if notify is not None:
            try:
                notify("eip_replace", "更换 EIP 失败", detail)
            except Exception:
                pass
        raise CdtPanelError(detail)

    try:
        client.unassociate_eip(old_allocation, instance_id)
        state["old_unbound"] = True
        client.wait_eip_unassociated(instance_id)
    except CdtPanelError as exc:
        rollback("解绑旧 EIP 失败：{}".format(exc))
    except Exception as exc:
        rollback("解绑旧 EIP 失败：{}".format(aliyun_rpc.brief_error(exc)))

    try:
        client.associate_eip(new_allocation, instance_id)
        state["new_bound"] = True
    except Exception as exc:
        rollback("绑定新 EIP 失败：{}".format(aliyun_rpc.brief_error(exc)))

    if old_bandwidth:
        try:
            client.set_eip_bandwidth(new_allocation, int(old_bandwidth))
        except Exception as exc:
            rollback("设置新 EIP 带宽失败：{}".format(aliyun_rpc.brief_error(exc)))

    try:
        info = client.describe_instances([instance_id]).get(instance_id) or {}
    except Exception as exc:
        rollback("刷新实例 IP 失败：{}".format(aliyun_rpc.brief_error(exc)))
        info = {}
    public_ip = str(info.get("public_ip") or "")
    if public_ip != new_ip:
        rollback("刷新后实例 IP 仍为 {}，不是新 EIP {}".format(public_ip or "空", new_ip))

    # Deliberately not written to the account yet: if the DNS step below fails
    # we roll back and the stored IP must still describe the old EIP.
    dns_domains = []
    dns_error = ""
    for entry in config.get("domains") or []:
        if str(entry.get("current_account_id") or "") != str(account.get("id") or ""):
            continue
        try:
            result = sync_domain(config, entry, new_ip)
        except Exception as exc:
            dns_error = "DNS 同步失败：{} 未指向新 IP {}（{}）".format(
                entry.get("name"), new_ip, aliyun_rpc.brief_error(exc)
            )
            break
        if result.get("status") in (ddns.STATUS_SYNCED, ddns.STATUS_UNCHANGED):
            dns_domains.append(str(entry.get("name") or ""))
        else:
            dns_error = "DNS 同步失败：{} 未指向新 IP {}（{}）".format(
                entry.get("name"), new_ip, result.get("detail", result.get("status"))
            )
            break
    if dns_error:
        rollback(dns_error)

    # DNS now points at the new EIP, so the account record can follow.
    account["public_ip"] = new_ip
    account["eip_allocation_id"] = new_allocation

    warnings = []
    package_note = ""
    if old_package:
        try:
            client.remove_eip_from_package(old_package, old_allocation)
        except Exception as exc:
            warnings.append(
                "旧 EIP 移出共享带宽包失败（{}），请手动移出".format(aliyun_rpc.brief_error(exc))
            )
        try:
            client.add_eip_to_package(old_package, new_allocation)
            package_note = "；新 EIP 已加入共享带宽包 {}".format(old_package)
        except Exception as exc:
            warnings.append(
                "新 EIP 加入共享带宽包失败（{}），请手动加入".format(aliyun_rpc.brief_error(exc))
            )

    try:
        client.release_eip(old_allocation)
    except Exception as exc:
        warnings.append(
            "旧 EIP {} 释放失败（{}），请手动释放".format(old_ip, aliyun_rpc.brief_error(exc))
        )

    warning = "；".join(warnings)
    detail = notify_templates.eip_replace_text(
        name, old_ip, new_ip, dns_domains, package_note, warning
    )
    if notify is not None:
        try:
            notify("eip_replace", "EIP 已更换", detail)
        except Exception:
            pass
    return {
        "old_ip": old_ip,
        "new_ip": new_ip,
        "dns_domains": dns_domains,
        "warning": warning,
        "detail": detail,
    }


# ---------------------------------------------------------------------------
# one reconciliation round
# ---------------------------------------------------------------------------


def run_round(config, state, now=None, opener=None, sleep=None, notify=None, dry_run=False):
    """Refresh, reconcile, execute, sync DNS. Returns a result dict."""
    cdt = cdt_engine.cdt_config(config)
    now = now or _now()
    accounts_cfg = configured_accounts(config)
    billing_cache = (state.get("cdt") or {}).get("billing") if isinstance(state, dict) else None
    if not isinstance(billing_cache, dict):
        billing_cache = {}

    # A dry run still has to read traffic/status to build a meaningful plan;
    # what it must not do is persist anything or touch the cloud's state.
    native_site_cache = {}
    refresh = refresh_accounts(
        config,
        opener=opener,
        sleep=sleep,
        now=now,
        billing_cache=billing_cache,
        native_site_cache=native_site_cache,
    )
    if isinstance(state, dict):
        cdt_state = state.setdefault("cdt", {})
        if isinstance(cdt_state, dict):
            cdt_state["billing"] = billing_cache
            cdt_state["last_refresh_at"] = now.isoformat(timespec="seconds")
            cdt_state["refresh_errors"] = list(refresh["errors"])
            if not dry_run:
                cdt_state["native_site"] = {
                    key: {"site": site, "currency": currency}
                    for key, (site, currency) in native_site_cache.items()
                    if site or currency
                }

    if not cdt.get("enabled"):
        return {
            "enabled": False,
            "dry_run": dry_run,
            "summary": "CDT 调度未启用",
            "refresh": refresh,
            "plan": None,
            "execution": None,
            "ddns": [],
            "alarms": [],
        }

    groups = cdt_engine.build_group_views(config, cdt)
    account_views = [account_view(account, cdt) for account in accounts_cfg]
    domains = cdt_engine.build_domain_views(config)
    flags = cdt_engine.state_flags(state)

    # No groups configured means one implicit pool: use the legacy path so
    # every account and domain is scheduled by the global settings.
    use_groups = groups if groups and cdt.get("use_groups", True) else None
    plan = cdt_engine.plan_reconcile(
        account_views, domains, cdt, now, groups=use_groups, flags=flags
    )

    class _Cloud:
        def start(self, account):
            entry = _entry_for(account["id"])
            client_for(entry, opener=opener, sleep=sleep).start_instance(
                entry.get("instance_id")
            )

        def stop(self, account, stop_charging):
            entry = _entry_for(account["id"])
            client_for(entry, opener=opener, sleep=sleep).stop_instance(
                entry.get("instance_id"), stop_charging=stop_charging
            )

    lookup = {str(account.get("id")): account for account in accounts_cfg}

    def _entry_for(account_id):
        return lookup[str(account_id)]

    class _Dns:
        def set_record(self, domain, ip, reason):
            entry = None
            for candidate in config.get("domains") or []:
                if str(candidate.get("name") or "").lower() == domain["name"].lower():
                    entry = candidate
                    break
            if entry is None:
                return False, "域名 {} 未在配置中找到".format(domain["name"])
            result = sync_domain(config, entry, ip)
            if result.get("status") == ddns.STATUS_SYNCED:
                return True, "{} → {}（{}）".format(domain["name"], ip, result.get("status"))
            if result.get("status") == ddns.STATUS_UNCHANGED:
                return False, "{} 已是 {}（跳过）".format(domain["name"], ip)
            return False, "{} → {} 失败：{}".format(
                domain["name"], ip, result.get("detail", result.get("status"))
            )

    execution = cdt_engine.execute_plan(
        plan,
        account_views,
        domains,
        _Cloud(),
        _Dns(),
        notify=(lambda event, title, body: notify(event, title, body)) if notify else None,
        dry_run=dry_run,
    )

    alarms = []
    # A dry run is a read-only rehearsal: it may compute alarms but must not
    # re-arm them, push messages, or persist anything.
    if dry_run:
        for account in account_views:
            body = cdt_engine.threshold_alarm(account, cdt)
            if body:
                alarms.append(body)
        return {
            "enabled": True,
            "dry_run": True,
            "summary": plan.get("summary", ""),
            "refresh": refresh,
            "plan": plan,
            "execution": execution,
            "alarms": alarms,
            "groups": groups,
        }

    cdt_state = state.setdefault("cdt", {}) if isinstance(state, dict) else {}
    if not isinstance(cdt_state, dict):
        cdt_state = {}
        if isinstance(state, dict):
            state["cdt"] = cdt_state
    alarm_armed = set(str(item) for item in (cdt_state.get("threshold_alarm_armed") or []))
    for account in account_views:
        body = cdt_engine.threshold_alarm(account, cdt)
        key = str(account.get("id"))
        rate = cdt_engine.usage_rate(account)
        if body:
            alarms.append(body)
            # Re-arm only after the usage falls back under the alarm line, so a
            # crossing is reported once instead of every cycle.
            if key not in alarm_armed:
                alarm_armed.add(key)
                if notify is not None and cdt.get("notify_threshold_alarm", True):
                    try:
                        notify("threshold_alarm", "流量告警", body)
                    except Exception:
                        pass
        elif rate is not None and rate < cdt_engine.THRESHOLD_ALARM_PCT:
            alarm_armed.discard(key)
    if isinstance(state, dict):
        cdt_state["threshold_alarm_armed"] = sorted(alarm_armed)

    cdt_engine.apply_assignments_to_config(config, plan, account_views, domains, now)
    cdt_engine.persist_plan_state(state, plan, now)

    return {
        "enabled": True,
        "dry_run": dry_run,
        "summary": plan.get("summary", ""),
        "refresh": refresh,
        "plan": plan,
        "execution": execution,
        "alarms": alarms,
        "groups": groups,
    }


def build_report_accounts(config, evicted_ids=None):
    """Account rows for the daily report, mirroring the panel's fields.

    ``evicted_ids`` comes from the daemon state so the report can print
    「超阈值已跳出」 for accounts currently out of the pool.
    """
    cdt = cdt_engine.cdt_config(config)
    evicted = {str(item) for item in (evicted_ids or [])}
    rows = []
    for account in configured_accounts(config):
        view = account_view(account, cdt)
        rate = cdt_engine.usage_rate(view)
        billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
        rows.append(
            {
                "name": view["name"],
                "status": view["status"],
                "public_ip": view["public_ip"],
                "traffic_used_gb": view["used_gb"],
                "quota_gb": view["quota_gb"],
                "usage_rate": rate,
                "billing_cost": billing.get("cost"),
                "billing_currency": billing.get("currency") or "",
                "billing_balance": billing.get("balance"),
                "billing_balance_currency": billing.get("balance_currency") or "",
                "evicted": str(view["id"]) in evicted,
            }
        )
    return rows


def daily_report_chunks(config, now=None, state=None):
    now = now or _now()
    evicted_ids = []
    if isinstance(state, dict):
        cdt_state = state.get("cdt")
        if isinstance(cdt_state, dict):
            evicted_ids = cdt_state.get("evicted_ids") or []
    accounts = build_report_accounts(config, evicted_ids)
    site_name = cdt_engine.cdt_config(config).get("site_name") or "AliCloud"
    return notify_templates.build_daily_report(
        accounts, now.strftime("%Y-%m-%d"), site_name
    )
__AG_CDT_PANEL_EOF__
    cat > "$APP_DIR/cdt_actions.py" <<'__AG_CDT_ACTIONS_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Management operations for CDT flow scheduling (accounts/groups/domains).

Split from :mod:`web_actions` because the scheduling surface is large and
changes independently; the panel and the bot both call into here.
"""

import aliyun_rpc
import cdt_engine
import cdt_panel


class CdtActionError(RuntimeError):
    def __init__(self, message, status=400, details=None):
        super().__init__(message)
        self.status = status
        self.details = details


EXTRA_ACCOUNT_NUMBERS = {
    "quota_gb": (1.0, 100000.0),
    "priority": (0, 10000),
}
ACCOUNT_OVERRIDES = {
    "protection_threshold_pct": (1.0, 100.0),
    "switch_diff_pct": (0.0, 100.0),
    "switch_diff_gb": (0.0, 100000.0),
}
GROUP_NUMBERS = {
    "interval_hours": (0, 24),
    "custom_interval_minutes": (0, 1440),
    "switch_diff_pct": (0.0, 100.0),
    "switch_diff_gb": (0.0, 100000.0),
    "dynamic_interval_minutes": (30, 1440),
}


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------


def _require_text(data, name, current="", label=None):
    value = str(data.get(name, current) or "").strip()
    if not value:
        raise CdtActionError("{}不能为空".format(label or name))
    return value


def _resolve_index(index, rows, label):
    """Validate an edit index. ``None`` means create; anything else must
    address an existing row, so a negative index cannot silently hit the
    last entry and overwrite it."""
    if index is None:
        return None
    try:
        value = int(index)
    except (TypeError, ValueError):
        raise CdtActionError("{}序号无效".format(label))
    if value < 0 or value >= len(rows):
        raise CdtActionError("{}序号无效: {}".format(label, index), 404)
    return value


def _keep_secret(data, name, current=""):
    value = str(data.get(name, "") or "").strip()
    return value or str(current or "").strip()


def _bool(data, name, current):
    value = data.get(name, current)
    if not isinstance(value, bool):
        raise CdtActionError("{}必须是布尔值".format(name))
    return value


def _number(data, name, current, minimum, maximum):
    try:
        value = float(data.get(name, current))
    except (TypeError, ValueError):
        raise CdtActionError("{}必须是数字".format(name))
    if value < minimum or value > maximum:
        raise CdtActionError("{}必须在 {} 到 {} 之间".format(name, minimum, maximum))
    return value


def _integer(data, name, current, minimum, maximum):
    try:
        value = int(float(data.get(name, current)))
    except (TypeError, ValueError):
        raise CdtActionError("{}必须是整数".format(name))
    if value < minimum or value > maximum:
        raise CdtActionError("{}必须在 {} 到 {} 之间".format(name, minimum, maximum))
    return value


def _hhmm(data, name, current, label):
    value = str(data.get(name, current) or "").strip() or current
    parts = value.split(":")
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        raise CdtActionError("{}必须使用 HH:MM 格式".format(label))
    hour, minute = int(parts[0]), int(parts[1])
    if hour > 23 or minute > 59:
        raise CdtActionError("{}超出有效范围".format(label))
    return "{:02d}:{:02d}".format(hour, minute)


def _save(guard, config):
    try:
        # accounts was just edited here: mirror it into users so the classic
        # console, the daemon cycle and the bot see the same instances.
        guard.sync_account_views(config, source="accounts")
        guard.validate_config(config)
        guard.atomic_write_json(guard.CONFIG_FILE, config, mode=0o600)
    except CdtActionError:
        raise
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc))


# ---------------------------------------------------------------------------
# payload
# ---------------------------------------------------------------------------


_STATUS_DOTS = {
    "Running": ("green", "在线"),
    "Starting": ("green_pulse", "启动中"),
    "Pending": ("green_pulse", "启动中"),
    "Stopping": ("red_pulse", "停止中"),
    "Stopped": ("red", "停机"),
}


def status_dot(account, evicted=False, threshold=None):
    """Map an instance row to the panel's status dot + label pair.

    The reference UI is built around colored dots, so the backend computes
    them once instead of letting every view re-derive the mapping.
    """
    status = str(account.get("status") or "").strip()
    if evicted:
        return "gray", "已跳出"
    if not account.get("ddns_enabled", True):
        return "gray", "未参与"
    dot, label = _STATUS_DOTS.get(status, ("gray", "未知"))
    rate = account.get("traffic_percent")
    if dot == "green" and threshold is not None and rate is not None:
        try:
            if float(rate) >= float(threshold) - 5:
                return "yellow", "排队"
        except (TypeError, ValueError):
            pass
    return dot, label


def account_public(account, cdt):
    billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
    used = account.get("traffic_gb")
    quota = float(account.get("quota_gb") or cdt["quota_gb"])
    percent = None
    if used is not None and quota > 0:
        percent = round(float(used) / quota * 100.0, 2)
    return {
        "id": str(account.get("id") or ""),
        "name": str(account.get("name") or ""),
        "region": str(account.get("region") or ""),
        "instance_id": str(account.get("instance_id") or ""),
        "site": aliyun_rpc.normalize_site(account.get("site")),
        "quota_gb": quota,
        "priority": int(account.get("priority") or 0),
        "group_ids": [str(item) for item in account.get("group_ids") or []],
        "ddns_enabled": bool(account.get("ddns_enabled", True)),
        "billing_enabled": bool(account.get("billing_enabled", True)),
        "daily_schedule_enabled": bool(account.get("daily_schedule_enabled", False)),
        "daily_on_time": str(account.get("daily_on_time") or "08:00"),
        "daily_off_time": str(account.get("daily_off_time") or "20:00"),
        "protection_threshold_pct": account.get("protection_threshold_pct"),
        "switch_diff_pct": account.get("switch_diff_pct"),
        "switch_diff_mode": account.get("switch_diff_mode"),
        "switch_diff_gb": account.get("switch_diff_gb"),
        "exclusion_action": account.get("exclusion_action"),
        "recovery_action": account.get("recovery_action"),
        "stop_reason": str(account.get("stop_reason") or ""),
        "access_key_configured": bool(str(account.get("access_key_id") or "").strip()),
        "secret_key_configured": bool(str(account.get("access_key_secret") or "").strip()),
        "traffic_gb": used,
        "traffic_percent": percent,
        "status": str(account.get("status") or "Unknown"),
        "public_ip": str(account.get("public_ip") or ""),
        "billing_cost": billing.get("cost"),
        "billing_currency": billing.get("currency") or "",
        "billing_balance": billing.get("balance"),
        "billing_balance_currency": billing.get("balance_currency") or "",
        "last_seen_at": account.get("last_seen_at"),
        "instance_type": str(account.get("instance_type") or ""),
        "zone_id": str(account.get("zone_id") or ""),
    }


def group_public(group, index):
    return {
        "index": index,
        "name": str(group.get("name") or ""),
        "switch_mode": str(group.get("switch_mode") or ""),
        "interval_hours": group.get("interval_hours"),
        "custom_interval_minutes": group.get("custom_interval_minutes"),
        "interval_start_time": str(group.get("interval_start_time") or ""),
        "fixed_switch_time": str(group.get("fixed_switch_time") or ""),
        "switch_diff_mode": group.get("switch_diff_mode") or "",
        "switch_diff_gb": group.get("switch_diff_gb"),
        "switch_diff_pct": group.get("switch_diff_pct"),
        "time_switch_mode": group.get("time_switch_mode") or "",
        "dynamic_interval_minutes": group.get("dynamic_interval_minutes"),
        "exclusion_action": group.get("exclusion_action") or "",
        "recovery_action": group.get("recovery_action") or "",
        "idle_action": group.get("idle_action") or "",
        "paused": bool(group.get("paused", False)),
    }


def domain_public(domain, index):
    return {
        "index": index,
        "name": str(domain.get("name") or ""),
        "zone": str(domain.get("zone") or ""),
        "priority": int(domain.get("priority") or 0),
        "record_type": str(domain.get("record_type") or "A"),
        "ttl": int(domain.get("ttl") or 1),
        "proxied": bool(domain.get("proxied", False)),
        "enabled": bool(domain.get("enabled", True)),
        "group": str(domain.get("group") or ""),
        "current_account_id": str(domain.get("current_account_id") or ""),
        "current_ip": str(domain.get("current_ip") or ""),
        "fallback_active": bool(domain.get("fallback_active", False)),
        "last_synced_at": domain.get("last_synced_at"),
    }


def payload(guard):
    config = guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    state = guard.load_state()
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    accounts = cdt_panel.configured_accounts(config)
    accounts_public = [account_public(account, cdt) for account in accounts]
    known = {item["id"] for item in accounts_public}
    evicted_ids = [item for item in (cdt_state.get("evicted_ids") or []) if item in known]
    evicted_set = set(evicted_ids)

    # Status dots and pool totals: the reference UI is built around them, so
    # they are computed here instead of being re-derived in every view.
    groups = config.get("groups") or []
    domains = config.get("domains") or []
    members = {}
    for group in groups:
        name = str(group.get("name") or "")
        members[name] = [
            item["id"] for item in accounts_public if name in (item.get("group_ids") or [])
        ]
    total_used = 0.0
    total_quota = 0.0
    cost_totals = {}
    for item in accounts_public:
        if item.get("traffic_gb") is not None:
            total_used += float(item["traffic_gb"])
        if item.get("quota_gb"):
            total_quota += float(item["quota_gb"])
        currency = str(item.get("billing_currency") or "").strip()
        cost = item.get("billing_cost")
        if currency and cost is not None:
            cost_totals[currency] = round(cost_totals.get(currency, 0.0) + float(cost), 6)
    dot_map = {}
    for item in accounts_public:
        dot, label = status_dot(
            item,
            evicted=item["id"] in evicted_set,
            threshold=item.get("protection_threshold_pct") or cdt["protection_threshold_pct"],
        )
        dot_map[item["id"]] = (dot, label)
    for item in accounts_public:
        dot, label = dot_map[item["id"]]
        item["status_dot"] = dot
        item["status_label"] = label
        item["evicted"] = item["id"] in evicted_set
        item["fallback_active"] = any(
            str(domain.get("current_account_id") or "") == item["id"]
            and domain.get("fallback_active")
            for domain in domains
        )
    return {
        "enabled": bool(cdt.get("enabled")),
        "summary": {
            "accounts": len(accounts_public),
            "online": sum(1 for d, _l in dot_map.values() if d == "green"),
            "starting": sum(1 for d, _l in dot_map.values() if d == "green_pulse"),
            "queued": sum(1 for d, _l in dot_map.values() if d == "yellow"),
            "stopped": sum(1 for d, _l in dot_map.values() if d in ("red", "red_pulse")),
            "evicted": len(evicted_ids),
            "idle": sum(1 for _l in dot_map.values() if _l == "未参与"),
            "total_used_gb": round(total_used, 2),
            "total_quota_gb": round(total_quota, 2),
            "total_cost": cost_totals,
            "groups": len(groups),
            "domains": len(domains),
            "members": members,
        },
        "settings": {
            "switch_mode": cdt["switch_mode"],
            "quota_gb": cdt["quota_gb"],
            "protection_threshold_pct": cdt["protection_threshold_pct"],
            "switch_diff_pct": cdt["switch_diff_pct"],
            "switch_diff_mode": cdt["switch_diff_mode"],
            "switch_diff_gb": cdt["switch_diff_gb"],
            "exclusion_action": cdt["exclusion_action"],
            "idle_action": cdt["idle_action"],
            "check_interval_minutes": cdt["check_interval_minutes"],
            "fixed_switch_time": cdt["fixed_switch_time"],
            "time_switch_mode": cdt["time_switch_mode"],
            "interval_hours": cdt["interval_hours"],
            "custom_interval_minutes": cdt["custom_interval_minutes"],
            "interval_start_time": cdt["interval_start_time"],
            "dynamic_interval_minutes": cdt["dynamic_interval_minutes"],
            "fallback_address": cdt["fallback_address"],
            "threshold_recovery_action": cdt["threshold_recovery_action"],
            "cloudflare_configured": bool(str(cdt.get("cloudflare_token") or "").strip()),
            "cloudflare_zone": str(cdt.get("cloudflare_zone") or ""),
            "cloudflare_email": str(cdt.get("cloudflare_email") or ""),
            "daily_report_enabled": bool(cdt.get("daily_report_enabled", True)),
            "daily_report_time": cdt.get("daily_report_time") or "00:00",
            "notify_threshold_alarm": bool(cdt.get("notify_threshold_alarm", True)),
            "notify_group_change": bool(cdt.get("notify_group_change", True)),
            "notify_eip_replace": bool(cdt.get("notify_eip_replace", True)),
        },
        "accounts": accounts_public,
        "groups": [group_public(group, index) for index, group in enumerate(config.get("groups") or [])],
        "domains": [domain_public(domain, index) for index, domain in enumerate(config.get("domains") or [])],
        "state": {
            "last_planned_at": cdt_state.get("last_planned_at"),
            "last_summary": cdt_state.get("last_summary"),
            "evicted_ids": [item for item in (cdt_state.get("evicted_ids") or []) if item in known],
            "daily_report_date": cdt_state.get("daily_report_date"),
            "last_refresh_at": cdt_state.get("last_refresh_at"),
            "refresh_errors": list(cdt_state.get("refresh_errors") or []),
        },
    }


# ---------------------------------------------------------------------------
# settings
# ---------------------------------------------------------------------------


def update_settings(guard, data):
    with guard.config_lock():
        config = guard.load_config()
        cdt = cdt_engine.cdt_config(config)
        if "enabled" in data:
            cdt["enabled"] = _bool(data, "enabled", cdt["enabled"])
        if "switch_mode" in data:
            mode = str(data.get("switch_mode") or "").strip().lower()
            if mode not in cdt_engine.SWITCH_MODES:
                raise CdtActionError("切换模式必须是 time、load_balance、dynamic 或 both")
            cdt["switch_mode"] = mode
        for field, (minimum, maximum) in (
            ("quota_gb", (1.0, 100000.0)),
            ("protection_threshold_pct", (1.0, 100.0)),
            ("switch_diff_pct", (0.0, 100.0)),
            ("switch_diff_gb", (0.0, 100000.0)),
        ):
            if field in data:
                cdt[field] = _number(data, field, cdt[field], minimum, maximum)
        if "switch_diff_mode" in data:
            mode = str(data.get("switch_diff_mode") or "").strip().lower()
            if mode not in ("percent", "gb"):
                raise CdtActionError("差值模式必须是 percent 或 gb")
            cdt["switch_diff_mode"] = mode
        for field in ("exclusion_action", "idle_action"):
            if field in data:
                value = str(data.get(field) or "").strip().lower()
                if value not in cdt_engine.EXCLUSION_ACTIONS:
                    raise CdtActionError("{} 必须是 none、stop 或 stop_charging".format(field))
                cdt[field] = value
        for field, (minimum, maximum) in (
            ("check_interval_minutes", (1, 1440)),
            ("interval_hours", (0, 24)),
            ("custom_interval_minutes", (0, 1440)),
            ("dynamic_interval_minutes", (30, 1440)),
        ):
            if field in data:
                cdt[field] = _integer(data, field, cdt[field], minimum, maximum)
        if "fixed_switch_time" in data:
            value = str(data.get("fixed_switch_time") or "").strip()
            if value:
                _hhmm({"fixed_switch_time": value}, "fixed_switch_time", value, "固定切换时间")
            cdt["fixed_switch_time"] = value
        if "time_switch_mode" in data:
            value = str(data.get("time_switch_mode") or "").strip().lower()
            if value not in cdt_engine.TIME_SWITCH_MODES:
                raise CdtActionError("按时间切换模式非法")
            cdt["time_switch_mode"] = value
        if "interval_start_time" in data:
            value = str(data.get("interval_start_time") or "").strip() or "00:00:00"
            if cdt_engine.parse_hhmmss(value) is None:
                raise CdtActionError("间隔起点必须是 HH:MM 或 HH:MM:SS")
            cdt["interval_start_time"] = value
        if "fallback_address" in data:
            value = str(data.get("fallback_address") or "").strip()
            if not cdt_engine.is_plausible_fallback(value):
                raise CdtActionError("备用地址必须是 IPv4 或域名")
            cdt["fallback_address"] = value
        if "threshold_recovery_action" in data:
            value = str(data.get("threshold_recovery_action") or "").strip().lower()
            if value not in cdt_engine.RECOVERY_ACTIONS:
                raise CdtActionError("阈值恢复动作必须是 start 或 keep_stopped")
            cdt["threshold_recovery_action"] = value
        if "cloudflare_token" in data:
            token = str(data.get("cloudflare_token") or "").strip()
            if token:
                cdt["cloudflare_token"] = token
        if data.get("clear_cloudflare_token"):
            cdt["cloudflare_token"] = ""
        for field in ("cloudflare_zone", "cloudflare_email"):
            if field in data:
                cdt[field] = str(data.get(field) or "").strip()
        if "daily_report_time" in data:
            cdt["daily_report_time"] = _hhmm(
                data, "daily_report_time", cdt["daily_report_time"], "日报时间"
            )
        for field in (
            "daily_report_enabled",
            "notify_threshold_alarm",
            "notify_group_change",
            "notify_eip_replace",
        ):
            if field in data:
                cdt[field] = _bool(data, field, cdt[field])
        config["cdt"] = cdt
        _save(guard, config)
    return payload(guard)


# ---------------------------------------------------------------------------
# accounts
# ---------------------------------------------------------------------------


def save_account(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.setdefault("accounts", [])
        index = _resolve_index(index, accounts, "账号")
        existing = accounts[index] if index is not None else None
        candidate = dict(existing or {})
        candidate["name"] = _require_text(data, "name", candidate.get("name", ""), "名称")
        candidate["region"] = _require_text(data, "region", candidate.get("region", ""), "地域")
        candidate["instance_id"] = _require_text(
            data, "instance_id", candidate.get("instance_id", ""), "实例 ID"
        )
        candidate["access_key_id"] = _require_text(
            data, "access_key_id", candidate.get("access_key_id", ""), "AccessKey ID"
        )
        candidate["access_key_secret"] = _keep_secret(
            data, "access_key_secret", candidate.get("access_key_secret", "")
        )
        if not candidate["access_key_secret"]:
            raise CdtActionError("AccessKey Secret 不能为空")
        candidate["id"] = str(candidate.get("id") or candidate["instance_id"])
        candidate["site"] = guard.normalize_site(
            data.get("site", candidate.get("site")), default="global"
        )
        for field, (minimum, maximum) in EXTRA_ACCOUNT_NUMBERS.items():
            candidate[field] = _number(
                data, field, candidate.get(field, minimum), minimum, maximum
            )
        for field, (minimum, maximum) in ACCOUNT_OVERRIDES.items():
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                candidate[field] = _number(data, field, raw, minimum, maximum)
        for field, default in (
            ("ddns_enabled", True),
            ("billing_enabled", True),
            ("daily_schedule_enabled", False),
        ):
            candidate[field] = _bool(data, field, bool(candidate.get(field, default)))
        for field, default in (("daily_on_time", "08:00"), ("daily_off_time", "20:00")):
            candidate[field] = _hhmm(data, field, candidate.get(field, default) or default, field)
        raw = data.get("switch_diff_mode", candidate.get("switch_diff_mode"))
        if raw in ("", None):
            candidate["switch_diff_mode"] = None
        else:
            value = str(raw).strip().lower()
            if value not in ("percent", "gb"):
                raise CdtActionError("switch_diff_mode 必须是 percent 或 gb")
            candidate["switch_diff_mode"] = value
        for field, allowed in (
            ("exclusion_action", cdt_engine.EXCLUSION_ACTIONS),
            ("recovery_action", cdt_engine.RECOVERY_ACTIONS),
        ):
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                value = str(raw).strip().lower()
                if value not in allowed:
                    raise CdtActionError("{} 取值非法".format(field))
                candidate[field] = value
        groups = data.get("group_ids", candidate.get("group_ids", []))
        if groups is None:
            groups = []
        if not isinstance(groups, list):
            raise CdtActionError("group_ids 必须是数组")
        known = {str(item.get("name")) for item in config.get("groups") or []}
        candidate["group_ids"] = [str(item) for item in groups if str(item) in known]
        if index is None:
            accounts.append(candidate)
        else:
            accounts[index] = candidate
        _save(guard, config)
    return {
        "index": index if index is not None else len(accounts) - 1,
        "account": account_public(candidate, cdt_engine.cdt_config(config)),
    }


def delete_account(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.get("accounts") or []
        if index < 0 or index >= len(accounts):
            raise CdtActionError("账号不存在", 404)
        removed = accounts.pop(index)
        for domain in config.get("domains") or []:
            if str(domain.get("current_account_id") or "") == str(removed.get("id")):
                domain["current_account_id"] = None
                domain["fallback_active"] = True
        _save(guard, config)
    return {"deleted": removed.get("name")}


def set_account_groups(guard, index, group_ids):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.get("accounts") or []
        if index < 0 or index >= len(accounts):
            raise CdtActionError("账号不存在", 404)
        if not isinstance(group_ids, list):
            raise CdtActionError("group_ids 必须是数组")
        known = {str(item.get("name")) for item in config.get("groups") or []}
        accounts[index]["group_ids"] = [str(item) for item in group_ids if str(item) in known]
        _save(guard, config)
        return account_public(accounts[index], cdt_engine.cdt_config(config))


# ---------------------------------------------------------------------------
# groups
# ---------------------------------------------------------------------------


def save_group(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.setdefault("groups", [])
        index = _resolve_index(index, groups, "分组")
        existing = groups[index] if index is not None else None
        candidate = dict(existing or {})
        name = _require_text(data, "name", candidate.get("name", ""), "分组名称")
        for other_index, other in enumerate(groups):
            if other_index == index:
                continue
            if str(other.get("name")) == name:
                raise CdtActionError("分组名称已存在")
        previous_name = str(candidate.get("name") or "")
        candidate["name"] = name
        mode = str(data.get("switch_mode", candidate.get("switch_mode", "")) or "").strip().lower()
        if mode and mode not in ("time", "load_balance", "dynamic"):
            raise CdtActionError("分组切换模式必须是 time、load_balance、dynamic 或留空")
        candidate["switch_mode"] = mode
        for field, (minimum, maximum) in GROUP_NUMBERS.items():
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                candidate[field] = _integer(data, field, raw, minimum, maximum)
        for field in ("interval_start_time", "fixed_switch_time"):
            raw = str(data.get(field, candidate.get(field, "")) or "").strip()
            candidate[field] = (
                _hhmm({"value": raw}, "value", raw, field) if raw else ""
            )
        raw_mode = str(
            data.get("switch_diff_mode", candidate.get("switch_diff_mode", "")) or ""
        ).strip().lower()
        if raw_mode and raw_mode not in ("percent", "gb"):
            raise CdtActionError("分组 switch_diff_mode 必须是 percent 或 gb")
        candidate["switch_diff_mode"] = raw_mode
        for field, allowed in (
            ("exclusion_action", cdt_engine.EXCLUSION_ACTIONS),
            ("recovery_action", cdt_engine.RECOVERY_ACTIONS),
            ("idle_action", cdt_engine.EXCLUSION_ACTIONS),
        ):
            raw = str(data.get(field, candidate.get(field, "")) or "").strip().lower()
            if raw and raw not in allowed:
                raise CdtActionError("分组 {} 取值非法".format(field))
            candidate[field] = raw
        raw_tmode = str(
            data.get("time_switch_mode", candidate.get("time_switch_mode", "")) or ""
        ).strip().lower()
        if raw_tmode and raw_tmode not in cdt_engine.TIME_SWITCH_MODES:
            raise CdtActionError("分组 time_switch_mode 非法")
        candidate["time_switch_mode"] = raw_tmode
        candidate["paused"] = _bool(data, "paused", bool(candidate.get("paused", False)))
        if index is None:
            groups.append(candidate)
        else:
            groups[index] = candidate
        if previous_name and previous_name != name:
            for account in config.get("accounts") or []:
                account["group_ids"] = [
                    name if str(item) == previous_name else str(item)
                    for item in account.get("group_ids") or []
                ]
            for domain in config.get("domains") or []:
                if str(domain.get("group") or "") == previous_name:
                    domain["group"] = name
        _save(guard, config)
        resolved = index if index is not None else len(groups) - 1
    return {"index": resolved, "group": group_public(candidate, resolved)}


def delete_group(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.get("groups") or []
        if index < 0 or index >= len(groups):
            raise CdtActionError("分组不存在", 404)
        removed = groups.pop(index)
        name = str(removed.get("name") or "")
        for account in config.get("accounts") or []:
            account["group_ids"] = [
                item for item in account.get("group_ids") or [] if str(item) != name
            ]
        for domain in config.get("domains") or []:
            if str(domain.get("group") or "") == name:
                domain["group"] = ""
        _save(guard, config)
    return {"deleted": name}


def toggle_group(guard, index, paused):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.get("groups") or []
        if index < 0 or index >= len(groups):
            raise CdtActionError("分组不存在", 404)
        groups[index]["paused"] = bool(paused)
        _save(guard, config)
        return group_public(groups[index], index)


# ---------------------------------------------------------------------------
# domains
# ---------------------------------------------------------------------------


def save_domain(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        domains = config.setdefault("domains", [])
        index = _resolve_index(index, domains, "域名")
        existing = domains[index] if index is not None else None
        candidate = dict(existing or {})
        name = _require_text(data, "name", candidate.get("name", ""), "域名").lower()
        if any(char.isspace() for char in name):
            raise CdtActionError("域名不能包含空白")
        for other_index, other in enumerate(domains):
            if other_index == index:
                continue
            if str(other.get("name") or "").lower() == name:
                raise CdtActionError("域名已存在")
        candidate["name"] = name
        candidate["zone"] = str(data.get("zone", candidate.get("zone", "")) or "").strip()
        candidate["priority"] = _integer(
            data, "priority", candidate.get("priority", 0), 0, 10000
        )
        record_type = str(
            data.get("record_type", candidate.get("record_type", "A")) or "A"
        ).upper()
        if record_type not in ("A", "AAAA", "CNAME"):
            raise CdtActionError("记录类型只支持 A、AAAA、CNAME")
        candidate["record_type"] = record_type
        candidate["ttl"] = _integer(data, "ttl", candidate.get("ttl", 1), 1, 86400)
        candidate["proxied"] = _bool(data, "proxied", bool(candidate.get("proxied", False)))
        candidate["enabled"] = _bool(data, "enabled", bool(candidate.get("enabled", True)))
        group = str(data.get("group", candidate.get("group", "")) or "").strip()
        if group:
            known = {str(item.get("name")) for item in config.get("groups") or []}
            if group not in known:
                raise CdtActionError("分组不存在: {}".format(group))
        candidate["group"] = group
        candidate.setdefault("current_account_id", None)
        candidate.setdefault("current_ip", "")
        candidate.setdefault("fallback_active", False)
        if index is None:
            domains.append(candidate)
        else:
            domains[index] = candidate
        _save(guard, config)
        resolved = index if index is not None else len(domains) - 1
    return {"index": resolved, "domain": domain_public(candidate, resolved)}


def delete_domain(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        domains = config.get("domains") or []
        if index < 0 or index >= len(domains):
            raise CdtActionError("域名不存在", 404)
        removed = domains.pop(index)
        _save(guard, config)
    return {"deleted": removed.get("name")}


def assign_domain(guard, index, account_id):
    """Manually point a domain at one account (or release it)."""
    with _exclusive(guard, "域名指定"):
        with guard.config_lock():
            config = guard.load_config()
            domains = config.get("domains") or []
            index = _resolve_index(index, domains, "域名")
            entry = domains[index]
            target = None
            for account in config.get("accounts") or []:
                if account_id and str(account.get("id")) == str(account_id):
                    target = account
                    break
            entry["current_account_id"] = str(target.get("id")) if target else None
            entry["fallback_active"] = False
            if target and target.get("public_ip"):
                entry["current_ip"] = str(target["public_ip"])
            _save(guard, config)
        if target is None:
            return {"domain": entry.get("name"), "account": None}
        try:
            client = cdt_panel.ddns_client(config)
            result = cdt_panel.sync_domain(
                config, entry, str(target.get("public_ip") or ""), client=client
            )
        except cdt_panel.CdtPanelError as exc:
            raise CdtActionError(str(exc), 409)
        with guard.config_lock():
            current = guard.load_config()
            current["domains"] = config.get("domains", current.get("domains", []))
            _save(guard, current)
        return {"domain": entry.get("name"), "account": target.get("name"), "ddns": result}


def _exclusive(guard, label):
    """Take the scheduler's cycle lock so manual operations cannot race a
    running round and overwrite config.json with stale account/domain data."""
    return _Exclusive(guard, label)


class _Exclusive:
    def __init__(self, guard, label):
        self.guard = guard
        self.label = label
        self.context = None

    def __enter__(self):
        self.context = self.guard.cycle_lock()
        locked = self.context.__enter__()
        if not locked:
            self.context.__exit__(None, None, None)
            raise CdtActionError("{} 正在执行调度，请稍后重试".format(self.label), 409)
        return self

    def __exit__(self, *args):
        return self.context.__exit__(*args)


def sync_domains(guard):
    """Force one Cloudflare sync round for every enabled domain."""
    with _exclusive(guard, "DNS 同步"):
        return _sync_domains_locked(guard)


def _sync_domains_locked(guard):
    config = guard.load_config()
    accounts = cdt_panel.configured_accounts(config)
    views = cdt_engine.build_domain_views(config)
    if not views:
        raise CdtActionError("没有配置域名", 409)
    try:
        client = cdt_panel.ddns_client(config)
    except cdt_panel.CdtPanelError as exc:
        raise CdtActionError(str(exc), 409)
    by_account = {str(item.get("id")): item for item in accounts}
    results = []
    for view in views:
        if not view.get("enabled"):
            continue
        entry = None
        for candidate in config.get("domains") or []:
            if str(candidate.get("name") or "").lower() == view["name"].lower():
                entry = candidate
                break
        if entry is None:
            continue
        ip = str(entry.get("current_ip") or "")
        account_id = str(entry.get("current_account_id") or "")
        if account_id and account_id in by_account:
            ip = str(by_account[account_id].get("public_ip") or ip)
        if not ip:
            results.append({"domain": view["name"], "status": "skipped", "detail": "无目标 IP"})
            continue
        result = cdt_panel.sync_domain(config, entry, ip, client=client)
        result["domain"] = view["name"]
        results.append(result)
    with guard.config_lock():
        current = guard.load_config()
        current["domains"] = config.get("domains", current.get("domains", []))
        _save(guard, current)
    return {"results": results}


# ---------------------------------------------------------------------------
# runtime operations
# ---------------------------------------------------------------------------


def run_round(guard, dry_run=False):
    """Manual scheduling round.

    ``run_cdt_round`` already serialises through the cycle lock, so this must
    not take it again: the lock is non-reentrant and a nested acquisition
    always fails, which surfaced as a 500 on ``/api/cdt/run``.
    """
    try:
        result = guard.run_cdt_round(dry_run=dry_run, force=True)
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    if result is None:
        raise CdtActionError("CDT 调度未启用或未到检查间隔", 409)
    return result


def refresh_accounts(guard):
    with _exclusive(guard, "账号刷新"):
        config = guard.load_config()
        state = guard.load_state()
        cache = (state.get("cdt") or {}).get("billing")
        if not isinstance(cache, dict):
            cache = {}
        report = cdt_panel.refresh_accounts(config, billing_cache=cache)
        state.setdefault("cdt", {})["billing"] = cache
        guard.save_state(state)
        with guard.config_lock():
            current = guard.load_config()
            current["accounts"] = config.get("accounts", current.get("accounts", []))
            _save(guard, current)
    return report


def replace_eip(guard, account_id):
    try:
        return guard.replace_instance_eip(None, account_id)
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)


def probe_account(guard, index):
    config = guard.load_config()
    accounts = config.get("accounts") or []
    if index < 0 or index >= len(accounts):
        raise CdtActionError("账号不存在", 404)
    account = accounts[index]
    try:
        client = cdt_panel.client_for(account)
        instance_id = str(account.get("instance_id") or "")
        status = client.describe_instances([instance_id]).get(instance_id, {})
        traffic = client.cdt_traffic_gb()
        eip = None
        if instance_id.startswith("i-"):
            eip = client.describe_eip_for_instance(instance_id)
        try:
            bill = client.billing(currency=aliyun_rpc.currency_for_site(account.get("site")))
        except Exception as exc:
            bill = {"error": aliyun_rpc.brief_error(exc)}
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    return {
        "instance": status,
        "traffic_gb": round(float(traffic), 4),
        "eip": eip,
        "billing": bill,
    }


def send_daily_report(guard):
    config = guard.load_config()
    chunks = cdt_panel.daily_report_chunks(config, state=guard.load_state())
    if not chunks:
        raise CdtActionError("没有可发送的日报内容", 409)
    telegram = config.get("telegram", {})
    try:
        for chunk in chunks:
            guard.send_telegram_message(telegram, chunk["text"])
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    return {"chunks": len(chunks), "preview": chunks[0]["text"]}
__AG_CDT_ACTIONS_EOF__
    cat > "$APP_DIR/cdt_bot.py" <<'__AG_CDT_BOT_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Telegram views and commands for CDT flow scheduling.

Kept apart from :mod:`telegram_control` so the bot's core state machine
stays readable; the service calls these builders and handlers.
"""

import datetime as dt

import cdt_actions
import cdt_engine
import cdt_panel


def _fmt(value, digits=2, unit=""):
    if value is None:
        return "--"
    try:
        number = float(value)
    except (TypeError, ValueError):
        return "--"
    text = "{:.{d}f}".format(number, d=digits)
    return text + unit if unit else text


def _mode_label(mode):
    return cdt_engine.SWITCH_MODE_LABELS.get(str(mode or "").lower(), "跟随全局")


def _status_label(status):
    mapping = {
        "Running": "🟢 运行中",
        "Stopped": "🔴 已停机",
        "Starting": "🟡 启动中",
        "Stopping": "🟡 停止中",
        "Pending": "🟡 创建中",
    }
    return mapping.get(str(status or ""), "⚪ 未知")


def build_overview(guard, config=None):
    """Panel-style overview: global mode, quota, pool size, per-group rows."""
    config = config or guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    data = cdt_actions.payload(guard)
    accounts = data["accounts"]
    groups = data["groups"]
    domains = data["domains"]
    accounts_cfg = cdt_panel.configured_accounts(config)
    views = [cdt_panel.account_view(account, cdt) for account in accounts_cfg]
    pool = [view for view in views if cdt_engine.is_allocatable(view, cdt, dt.datetime.now().astimezone())]
    evicted = set(data["state"]["evicted_ids"])
    mode = _mode_label(cdt["switch_mode"])

    lines = [
        "📈 CDT 流量调度",
        "状态: {}".format("已启用" if cdt["enabled"] else "已关闭"),
        "模式: {}".format(mode),
        "额度: {:.0f} GB · 保护阈值 {:.0f}% · 差值 {} {}".format(
            cdt["quota_gb"],
            cdt["protection_threshold_pct"],
            _fmt(cdt["switch_diff_gb" if cdt["switch_diff_mode"] == "gb" else "switch_diff_pct"], 0),
            "GB" if cdt["switch_diff_mode"] == "gb" else "%",
        ),
        "账号 {} 个 · 可分配 {} 个 · 分组 {} 个 · 域名 {} 个".format(
            len(accounts), len(pool), len(groups), len(domains)
        ),
        "排除动作: {} · 闲时动作: {}".format(
            _action_label(cdt["exclusion_action"]), _action_label(cdt["idle_action"])
        ),
    ]
    if data["state"]["last_planned_at"]:
        lines.append("上次调度: {}".format(data["state"]["last_planned_at"]))
    if data["state"]["last_summary"]:
        lines.append("结果: {}".format(data["state"]["last_summary"]))
    if evicted:
        names = [item["name"] for item in accounts if item["id"] in evicted]
        lines.append("已踢出: {}".format("、".join(names) or "-"))
    if groups:
        lines.append("")
        lines.append("分组:")
        for group in groups:
            members = [a for a in accounts if group["name"] in a["group_ids"]]
            doms = [d for d in domains if d["group"] == group["name"]]
            lines.append(
                "· {} {}｜{}｜实例 {} 域名 {}".format(
                    group["name"],
                    "（已暂停）" if group["paused"] else "",
                    _mode_label(group["switch_mode"]) if group["switch_mode"] else _mode_label(cdt["switch_mode"]),
                    len(members),
                    len(doms),
                )
            )
    else:
        lines.append("")
        lines.append("尚未创建分组，全部账号按全局模式调度。")
    return "\n".join(lines)


def _action_label(value):
    return {"none": "无", "stop": "停机", "stop_charging": "节省停机"}.get(
        str(value or "none"), str(value or "none")
    )


def build_domains(guard, config=None):
    config = config or guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    data = cdt_actions.payload(guard)
    accounts = {item["id"]: item for item in data["accounts"]}
    domains = data["domains"]
    lines = ["🌐 域名与 DDNS", "Cloudflare: {}".format(
        "已配置" if cdt["cloudflare_token"] else "未配置 Token"
    )]
    if cdt.get("cloudflare_zone"):
        lines.append("默认 Zone: {}".format(cdt["cloudflare_zone"]))
    lines.append("")
    if not domains:
        lines.append("尚未添加域名。")
        return "\n".join(lines)
    for domain in domains:
        account = accounts.get(domain["current_account_id"]) or {}
        state = []
        if not domain["enabled"]:
            state.append("已停用")
        if domain["fallback_active"]:
            state.append("备用地址")
        if domain["proxied"]:
            state.append("已代理")
        lines.append(
            "{} {}｜{}｜{}".format(
                "①" if domain["index"] == 0 else "·",
                domain["name"],
                account.get("name") or "未分配",
                domain["current_ip"] or "无 IP",
            )
        )
        meta = "   {} · {} · TTL {} · 优先级 {}{}".format(
            domain["record_type"],
            domain["group"] or "未分组",
            domain["ttl"],
            domain["priority"],
            (" · " + "、".join(state)) if state else "",
        )
        lines.append(meta)
    return "\n".join(lines)


def build_eip_choices(guard, config=None):
    data = cdt_actions.payload(guard)
    accounts = data["accounts"]
    if not accounts:
        return "尚未配置账号。", None
    rows = []
    lines = ["🔄 更换 EIP", "选择实例（ECS 专用，会分配新 IP 并释放旧 IP）："]
    for account in accounts:
        if not str(account["instance_id"]).startswith("i-"):
            continue
        rows.append(
            [
                {
                    "text": "{} · {}".format(account["name"], account["public_ip"] or "无 EIP"),
                    "callback_data": "ag:eip:do:{}".format(account["id"]),
                }
            ]
        )
        lines.append(
            "· {}（{}）：{}".format(
                account["name"], account["instance_id"], account["public_ip"] or "无 EIP"
            )
        )
    if not rows:
        return "没有可更换 EIP 的 ECS 实例（轻量服务器不支持）。", None
    rows.append([{"text": "⬅️ 返回调度面板", "callback_data": "ag:cdt"}])
    return "\n".join(lines), {"inline_keyboard": rows}


def build_account_detail(guard, account_id):
    config = guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    accounts = cdt_panel.configured_accounts(config)
    for account in accounts:
        if str(account.get("id")) != str(account_id):
            continue
        view = cdt_panel.account_view(account, cdt)
        rate = cdt_engine.usage_rate(view)
        billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
        lines = [
            "🖥 {}".format(view["name"]),
            "实例: {}（{}）".format(view["instance_id"], view["region"]),
            "状态: {}".format(_status_label(view["status"])),
            "公网 IP: {}".format(view["public_ip"] or "无"),
            "流量: {} / {:.0f} GB（{}）".format(
                _fmt(view["used_gb"]), view["quota_gb"],
                ("{:.2f}%".format(rate) if rate is not None else "--"),
            ),
        ]
        if billing:
            lines.append(
                "账单: {} {}".format(
                    _fmt(billing.get("cost")),
                    billing.get("currency") or "",
                )
            )
            if billing.get("balance") is not None:
                lines.append("余额: {}".format(_fmt(billing.get("balance"))))
        if view["stop_reason"]:
            lines.append("停机原因: {}".format(view["stop_reason"]))
        return "\n".join(lines)
    return "实例不存在。"


def handle_command(service, config, telegram, chat_id, command, argument, message_id=None):
    """Return True when the command was a CDT command and got handled."""
    guard = service.guard
    if command in ("/cdt", "/traffic"):
        service._display(
            telegram,
            chat_id,
            build_overview(guard, config),
            cdt_menu_markup(),
            message_id=message_id,
        )
        return True
    if command in ("/domains", "/ddns"):
        service._display(
            telegram,
            chat_id,
            build_domains(guard, config),
            cdt_menu_markup(),
            message_id=message_id,
        )
        return True
    if command == "/groups":
        cdt = cdt_engine.cdt_config(config)
        groups = config.get("groups") or []
        lines = ["🗂 分组（激活模式：{}）".format(_mode_label(cdt["switch_mode"]))]
        if not groups:
            lines.append("尚未创建分组。")
        for index, group in enumerate(groups, 1):
            lines.append(
                "{}. {} {}｜{}｜间隔 {} 分钟".format(
                    index,
                    group.get("name"),
                    "（已暂停）" if group.get("paused") else "",
                    _mode_label(group.get("switch_mode")) if group.get("switch_mode") else "跟随全局",
                    cdt_engine.effective_interval_minutes(
                        cdt_engine.group_config(group, cdt)
                    ),
                )
            )
        service._display(telegram, chat_id, "\n".join(lines), cdt_menu_markup(), message_id=message_id)
        return True
    if command == "/eip":
        text, markup = build_eip_choices(guard, config)
        service._send(telegram, chat_id, text, markup)
        return True
    if command in ("/trafficrun", "/cdtrun"):
        result = cdt_actions.run_round(guard, dry_run=(argument or "").strip() == "dry")
        service._send(
            telegram,
            chat_id,
            "调度完成：{}".format(result.get("summary") or "无动作"),
            cdt_menu_markup(),
        )
        return True
    return False


def cdt_menu_markup():
    return {
        "inline_keyboard": [
            [
                {"text": "🔄 立即调度", "callback_data": "ag:cdt:run"},
                {"text": "📊 刷新数据", "callback_data": "ag:cdt:refresh"},
            ],
            [
                {"text": "🌐 同步 DNS", "callback_data": "ag:cdt:dns"},
                {"text": "📝 发日报", "callback_data": "ag:cdt:report"},
            ],
            [
                {"text": "🔄 更换 EIP", "callback_data": "ag:eip"},
                {"text": "⬅️ 主菜单", "callback_data": "ag:menu"},
            ],
        ]
    }


def handle_callback(service, config, telegram, chat_id, data, callback_id, message_id):
    """Return True when the callback was a CDT callback and got handled."""
    guard = service.guard
    if data == "ag:cdt":
        service._answer_callback(telegram, callback_id)
        service._display(
            telegram, chat_id, build_overview(guard, config), cdt_menu_markup(), message_id=message_id
        )
        return True
    if data == "ag:domains":
        service._answer_callback(telegram, callback_id)
        service._display(
            telegram, chat_id, build_domains(guard, config), cdt_menu_markup(), message_id=message_id
        )
        return True
    if data == "ag:cdt:run":
        service._answer_callback(telegram, callback_id, "开始调度")
        try:
            result = cdt_actions.run_round(guard, dry_run=False)
            text = "调度完成\n{}\n动作 {} 条，失败 {} 条".format(
                result.get("summary") or "-",
                len((result.get("execution") or {}).get("executed") or []),
                len((result.get("execution") or {}).get("failed") or []),
            )
        except Exception as exc:
            text = "调度失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:refresh":
        service._answer_callback(telegram, callback_id, "刷新中")
        try:
            report = cdt_actions.refresh_accounts(guard)
            text = "刷新完成：账号 {} 个，错误 {} 条，账单错误 {} 条".format(
                report.get("updated", 0),
                len(report.get("errors") or []),
                len(report.get("billing_errors") or []),
            )
            errors = (report.get("errors") or [])[:3]
            if errors:
                text += "\n" + "\n".join("· " + item for item in errors)
        except Exception as exc:
            text = "刷新失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:dns":
        service._answer_callback(telegram, callback_id, "同步中")
        try:
            result = cdt_actions.sync_domains(guard)
            results = result.get("results") or []
            lines = ["DNS 同步：{} 条".format(len(results))]
            for item in results[:10]:
                lines.append(
                    "· {} {} {}".format(
                        item.get("domain"), item.get("status"), item.get("detail") or ""
                    ).strip()
                )
            text = "\n".join(lines)
        except Exception as exc:
            text = "同步失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:report":
        service._answer_callback(telegram, callback_id, "发送中")
        try:
            result = cdt_actions.send_daily_report(guard)
            text = "日报已发送（{} 条消息）".format(result.get("chunks", 1))
        except Exception as exc:
            text = "日报发送失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:eip":
        service._answer_callback(telegram, callback_id)
        text, markup = build_eip_choices(guard, config)
        if markup is None:
            service._send(telegram, chat_id, text, cdt_menu_markup())
        else:
            service._display(telegram, chat_id, text, markup, message_id=message_id)
        return True
    if data.startswith("ag:eip:do:"):
        account_id = data.rsplit(":", 1)[-1]
        service._answer_callback(telegram, callback_id, "开始更换")
        try:
            result = cdt_actions.replace_eip(guard, account_id)
            text = "EIP 已更换：{} → {}{}".format(
                result.get("old_ip"),
                result.get("new_ip"),
                ("\n" + result["warning"]) if result.get("warning") else "",
            )
        except Exception as exc:
            text = "更换 EIP 失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    return False
__AG_CDT_BOT_EOF__
    cat > "$APP_DIR/aliyun_rpc.py" <<'__AG_ALIYUN_RPC_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Minimal Aliyun RPC client (Signature Version 1.0, HMAC-SHA1).

The scheduling panel needs VPC/EIP and BSS calls that the installed
aliyun-python-sdk-* packages do not wrap conveniently. This module signs
and sends the same requests with urllib only, so the panel also works in
containers where the SDK is absent.
"""

import base64
import datetime as dt
import hashlib
import hmac
import json
import random
import socket
import string
import time
import urllib.error
import urllib.parse
import urllib.request


CDT_DOMAIN = "cdt.aliyuncs.com"
CDT_REGION = "cn-hongkong"
CDT_VERSION = "2021-08-13"
ECS_DOMAIN = "ecs.aliyuncs.com"
ECS_VERSION = "2014-05-26"
VPC_VERSION = "2016-04-28"
BSS_DOMAIN = "business.aliyuncs.com"
BSS_DOMAIN_INTL = "business.ap-southeast-1.aliyuncs.com"
BSS_VERSION = "2017-12-14"

CONNECT_TIMEOUT_SECONDS = 5
READ_TIMEOUT_SECONDS = 15
DEFAULT_RETRIES = 3
EIP_BANDWIDTH_TRIES = (5000, 2000, 1000, 200)
EIP_UNASSOCIATE_TIMEOUT_SECONDS = 60
EIP_UNASSOCIATE_POLL_SECONDS = 2


class AliyunRpcError(RuntimeError):
    """One Aliyun API call failed."""


def percent_encode(value):
    """RFC 3986 encoding used by Aliyun RPC signing (space -> %20)."""
    return urllib.parse.quote(str(value), safe="-_.~")


def signature_nonce():
    return "".join(random.choice(string.ascii_letters + string.digits) for _ in range(32))


def sign_params(ak, sk, action, version, params, now=None, nonce=None):
    signed = {str(k): str(v) for k, v in (params or {}).items()}
    signed["Format"] = "JSON"
    signed["Version"] = version
    signed["AccessKeyId"] = ak
    signed["SignatureMethod"] = "HMAC-SHA1"
    signed["SignatureVersion"] = "1.0"
    signed["SignatureNonce"] = nonce or signature_nonce()
    timestamp = now or dt.datetime.now(dt.timezone.utc)
    signed["Timestamp"] = timestamp.strftime("%Y-%m-%dT%H:%M:%SZ")
    signed["Action"] = action
    canonical = "&".join(
        "{}={}".format(percent_encode(key), percent_encode(signed[key]))
        for key in sorted(signed)
    )
    string_to_sign = "GET&{}&{}".format(percent_encode("/"), percent_encode(canonical))
    digest = hmac.new(
        (sk + "&").encode("utf-8"), string_to_sign.encode("utf-8"), hashlib.sha1
    ).digest()
    signed["Signature"] = base64.b64encode(digest).decode("ascii")
    return signed


def build_url(domain, signed):
    query = "&".join(
        "{}={}".format(percent_encode(key), percent_encode(signed[key]))
        for key in sorted(signed)
    )
    return "https://{}?{}".format(domain, query)


def brief_error(exc, limit=300):
    text = str(exc or "").strip()
    if "RequestID" in text:
        text = text.split("RequestID", 1)[0].strip()
    if len(text) > limit:
        text = text[:limit]
    return text or exc.__class__.__name__


def is_retryable(exc):
    if isinstance(exc, (socket.timeout, TimeoutError, ConnectionError)):
        return True
    text = str(exc).lower()
    for marker in (
        "connection aborted",
        "connection reset",
        "connection refused",
        "timed out",
        "temporarily unavailable",
        "remote end closed",
        "ssl",
    ):
        if marker in text:
            return True
    return False


class RpcClient:
    """Signed RPC client bound to one credential pair."""

    def __init__(self, ak, sk, region="cn-hongkong", opener=None, sleep=None):
        self.ak = str(ak or "").strip()
        self.sk = str(sk or "").strip()
        self.region = str(region or "").strip() or "cn-hongkong"
        self.opener = opener or urllib.request.urlopen
        self.sleep = sleep or time.sleep

    def call(self, domain, version, action, params=None, region=None, retries=DEFAULT_RETRIES):
        payload = dict(params or {})
        region = self.region if region is None else region
        if region and "RegionId" not in payload:
            payload["RegionId"] = region
        last_error = None
        for attempt in range(1, max(1, retries) + 1):
            signed = sign_params(self.ak, self.sk, action, version, payload)
            url = build_url(domain, signed)
            try:
                request = urllib.request.Request(
                    url, headers={"User-Agent": "aliyun-guard-cdt/1.0"}
                )
                with self.opener(request, timeout=READ_TIMEOUT_SECONDS) as response:
                    body = response.read()
                data = json.loads(body.decode("utf-8"))
                if isinstance(data, dict) and data.get("Success") is False:
                    raise AliyunRpcError(
                        str(data.get("Message") or data.get("Code") or "接口返回 Success=false")
                    )
                return data
            except urllib.error.HTTPError as exc:
                raw = b""
                try:
                    raw = exc.read()
                except Exception:
                    raw = b""
                message = raw.decode("utf-8", "replace").strip()
                try:
                    parsed = json.loads(message)
                    message = "{}: {}".format(
                        parsed.get("Code", ""), parsed.get("Message", "")
                    ).strip(": ")
                except ValueError:
                    pass
                raise AliyunRpcError(
                    "阿里云接口错误（HTTP {}）：{}".format(
                        exc.code, brief_error(message) or exc.reason
                    )
                )
            except AliyunRpcError:
                raise
            except Exception as exc:
                last_error = exc
                if attempt >= retries or not is_retryable(exc):
                    raise AliyunRpcError("阿里云网络请求失败：{}".format(brief_error(exc)))
                self.sleep(min(2 ** attempt, 8))
        raise AliyunRpcError("阿里云网络请求失败：{}".format(brief_error(last_error)))

    # ---- ECS ----

    def describe_instances(self, instance_ids, region=None):
        region = region or self.region
        data = self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "DescribeInstances",
            {
                "RegionId": region,
                "InstanceIds": json.dumps(list(instance_ids)),
                "PageSize": min(100, max(1, len(list(instance_ids)))),
            },
            region=region,
        )
        items = ((data or {}).get("Instances") or {}).get("Instance") or []
        out = {}
        for item in items:
            eip = (item.get("EipAddress") or {}).get("IpAddress") or ""
            public = eip
            if not public:
                ips = (item.get("PublicIpAddress") or {}).get("IpAddress") or []
                if ips:
                    public = ips[0]
            out[str(item.get("InstanceId", ""))] = {
                "status": str(item.get("Status", "") or ""),
                "public_ip": str(public or ""),
                "instance_type": str(item.get("InstanceType", "") or ""),
                "zone_id": str(item.get("ZoneId", "") or ""),
            }
        return out

    def start_instance(self, instance_id, region=None):
        region = region or self.region
        return self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "StartInstance",
            {"RegionId": region, "InstanceId": instance_id},
            region=region,
        )

    def stop_instance(self, instance_id, stop_charging=False, region=None):
        region = region or self.region
        return self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "StopInstance",
            {
                "RegionId": region,
                "InstanceId": instance_id,
                "StoppedMode": "StopCharging" if stop_charging else "KeepCharging",
                "Force": "true",
            },
            region=region,
        )

    # ---- CDT ----

    def cdt_traffic_gb(self):
        data = self.call(CDT_DOMAIN, CDT_VERSION, "ListCdtInternetTraffic", {}, region="")
        total = 0.0
        for item in (data or {}).get("TrafficDetails") or []:
            try:
                total += float(item.get("Traffic") or 0)
            except (TypeError, ValueError):
                continue
        return total / (1024.0 ** 3)

    # ---- EIP (VPC) ----

    def _vpc(self, action, params, region=None):
        region = region or self.region
        return self.call(
            "vpc.{}.aliyuncs.com".format(region),
            VPC_VERSION,
            action,
            params,
            region=region,
        )

    def describe_eip_for_instance(self, instance_id, region=None):
        region = region or self.region
        data = self._vpc(
            "DescribeEipAddresses",
            {
                "RegionId": region,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
                "PageSize": "100",
            },
            region=region,
        )
        for item in ((data or {}).get("EipAddresses") or {}).get("EipAddress") or []:
            if str(item.get("InstanceId", "")) != str(instance_id):
                continue
            bandwidth = item.get("Bandwidth")
            try:
                bandwidth = int(bandwidth) if bandwidth is not None else None
            except (TypeError, ValueError):
                bandwidth = None
            package = str(item.get("BandwidthPackageId", "") or "") or None
            return {
                "allocation_id": str(item.get("AllocationId", "") or ""),
                "ip": str(item.get("IpAddress", "") or ""),
                "bandwidth": bandwidth,
                "bandwidth_package_id": package,
                "instance_id": str(item.get("InstanceId", "") or ""),
                "status": str(item.get("Status", "") or ""),
            }
        return None

    def _bandwidth_ladder(self, label, build_params):
        last_error = None
        for bandwidth in EIP_BANDWIDTH_TRIES:
            try:
                return self._vpc("AllocateEipAddress", build_params(bandwidth))
            except AliyunRpcError as exc:
                last_error = exc
                if "SaleValidate" not in str(exc):
                    raise AliyunRpcError("{}失败：{}".format(label, brief_error(exc)))
        raise AliyunRpcError("{}失败：{}".format(label, brief_error(last_error)))

    def allocate_eip(self):
        def build(bandwidth):
            return {
                "RegionId": self.region,
                "InstanceChargeType": "PostPaid",
                "InternetChargeType": "PayByTraffic",
                "Bandwidth": str(bandwidth),
            }

        data = self._bandwidth_ladder("申请 EIP", build)
        allocation_id = str((data or {}).get("AllocationId", "") or "")
        ip = str((data or {}).get("EipAddress", "") or "")
        if not allocation_id or not ip:
            raise AliyunRpcError("申请 EIP 失败：阿里云未返回 EIP 信息")
        return {"allocation_id": allocation_id, "ip": ip}

    def unassociate_eip(self, allocation_id, instance_id):
        self._vpc(
            "UnassociateEipAddress",
            {
                "RegionId": self.region,
                "AllocationId": allocation_id,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
            },
        )

    def associate_eip(self, allocation_id, instance_id):
        self._vpc(
            "AssociateEipAddress",
            {
                "RegionId": self.region,
                "AllocationId": allocation_id,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
            },
        )

    def wait_eip_unassociated(self, instance_id, timeout=EIP_UNASSOCIATE_TIMEOUT_SECONDS):
        deadline = time.time() + max(1, timeout)
        while True:
            try:
                if self.describe_eip_for_instance(instance_id) is None:
                    return
            except AliyunRpcError:
                pass
            if time.time() >= deadline:
                raise AliyunRpcError(
                    "解绑旧 EIP 后 {} 秒实例仍显示已绑定，超时".format(timeout)
                )
            self.sleep(EIP_UNASSOCIATE_POLL_SECONDS)

    def set_eip_bandwidth(self, allocation_id, bandwidth):
        last_error = None
        for candidate in EIP_BANDWIDTH_TRIES:
            try:
                self._vpc(
                    "ModifyEipAddressAttribute",
                    {
                        "RegionId": self.region,
                        "AllocationId": allocation_id,
                        "Bandwidth": str(candidate),
                    },
                )
                return
            except AliyunRpcError as exc:
                last_error = exc
                if "SaleValidate" not in str(exc):
                    raise AliyunRpcError("设置 EIP 带宽失败：{}".format(brief_error(exc)))
        raise AliyunRpcError("设置 EIP 带宽失败：{}".format(brief_error(last_error)))

    def remove_eip_from_package(self, package_id, allocation_id):
        self._vpc(
            "RemoveCommonBandwidthPackageIp",
            {
                "RegionId": self.region,
                "BandwidthPackageId": package_id,
                "IpInstanceId": allocation_id,
            },
        )

    def add_eip_to_package(self, package_id, allocation_id):
        self._vpc(
            "AddCommonBandwidthPackageIp",
            {
                "RegionId": self.region,
                "BandwidthPackageId": package_id,
                "IpInstanceId": allocation_id,
                "IpType": "EIP",
            },
        )

    def release_eip(self, allocation_id):
        self._vpc(
            "ReleaseEipAddress",
            {"RegionId": self.region, "AllocationId": allocation_id},
        )

    # ---- BSS billing ----

    def native_site(self):
        """账号实际所属站点，由阿里云自己回答。

        ``QueryAccountBalance`` 只在该账号所属站点的域名下成功，跨站返回
        ``AuthSiteFail: auth site failed``。这比任何本地默认值可靠：旧版本给
        香港实例写死过 global，结果「国际站 / $」与真实的中国站 CNY 账户不符。
        返回 (site, currency)；两个域名都失败时返回 (None, None)。
        """
        for domain, site, currency in (
            (BSS_DOMAIN, "cn", "CNY"),
            (BSS_DOMAIN_INTL, "global", "USD"),
        ):
            try:
                data = self.call(domain, BSS_VERSION, "QueryAccountBalance", {}, region="")
            except AliyunRpcError:
                continue
            payload = (data or {}).get("Data")
            if not isinstance(payload, dict):
                continue
            native = str(payload.get("Currency") or "").strip().upper()
            if native in ("CNY", "USD"):
                currency = native
            return site, currency
        return None, None

    def billing(self, currency="USD", cycle=None):
        cycle = cycle or dt.datetime.now(dt.timezone(dt.timedelta(hours=8))).strftime("%Y-%m")
        domains = [BSS_DOMAIN_INTL, BSS_DOMAIN]
        if str(currency).upper() == "CNY":
            domains = [BSS_DOMAIN, BSS_DOMAIN_INTL]
        cost = None
        last_error = None
        for action in ("DescribeInstanceBill", "QueryBillOverview"):
            for domain in domains:
                try:
                    data = self.call(
                        domain, BSS_VERSION, action, {"BillingCycle": cycle}, region=""
                    )
                except AliyunRpcError as exc:
                    last_error = exc
                    continue
                container = (data or {}).get("Data")
                if not isinstance(container, dict):
                    last_error = AliyunRpcError("BSS 返回缺少 Data 字段")
                    continue
                items = container.get("Items")
                if isinstance(items, dict):
                    items = items.get("Item") or []
                total = 0.0
                for item in items or []:
                    try:
                        total += float(item.get("PretaxAmount") or 0)
                    except (TypeError, ValueError):
                        continue
                cost = total
                if container.get("BillingCycle"):
                    cycle = str(container["BillingCycle"])
                break
            if cost is not None:
                break
        if cost is None:
            detail = brief_error(last_error) if last_error is not None else "无可用账单接口"
            raise AliyunRpcError("BSS 账单查询失败：{}".format(detail))
        result = {
            "cost": round(cost, 6),
            "currency": str(currency).upper(),
            "cycle": cycle,
            "balance": None,
            "balance_currency": str(currency).upper(),
        }
        for domain in domains:
            try:
                data = self.call(domain, BSS_VERSION, "QueryAccountBalance", {}, region="")
            except AliyunRpcError:
                continue
            payload = (data or {}).get("Data") or {}
            available = payload.get("AvailableAmount")
            if available is None:
                continue
            try:
                result["balance"] = round(float(available), 2)
            except (TypeError, ValueError):
                continue
            if payload.get("Currency"):
                result["balance_currency"] = str(payload["Currency"])
            break
        return result


SITE_KEYS = ("cn", "global")

SITE_ALIASES = {
    "cn": "cn",
    "china": "cn",
    "zh": "cn",
    "global": "global",
    "international": "global",
    "intl": "global",
}

SITE_BILLING_PRESETS = {
    "cn": {
        "site": "china",
        "endpoint": "business.aliyuncs.com",
        "region": "cn-hangzhou",
        "currency_code": "CNY",
        "currency_symbol": "¥",
    },
    "global": {
        "site": "international",
        "endpoint": "business.ap-southeast-1.aliyuncs.com",
        "region": "ap-southeast-1",
        "currency_code": "USD",
        "currency_symbol": "$",
    },
}


def site_key(value):
    """把任意站点写法折成 cn / global；认不出时返回 None。"""
    return SITE_ALIASES.get(str(value or "").strip().lower())


def normalize_site(value, default="global"):
    key = site_key(value)
    if key:
        return key
    return default if default in SITE_KEYS else "global"


def site_from_billing(billing):
    """账单配置里能读出的站点。

    ``site="custom"`` 表示用户自己配了端点（可能是任意区域/币种），它不携带
    站点信息，直接返回 None —— 否则反推出来的币种会反过来改写实例的真实站点。
    """
    if not isinstance(billing, dict):
        return None
    raw_site = str(billing.get("site") or "").strip().lower()
    key = site_key(raw_site)
    if key:
        return key
    if raw_site == "custom":
        return None
    currency = str(billing.get("currency_code") or "").strip().upper()
    if currency == "CNY":
        return "cn"
    if currency == "USD":
        return "global"
    return None


def billing_for_site(site):
    return dict(SITE_BILLING_PRESETS[normalize_site(site)])


# 地域是事实，站点是可配置项。中国站地域都以 cn- 开头，但香港属国际站，
# 所以单列出来。配置两侧冲突时用地域裁决，避免旧版本写死的默认站点压过真实值。
GLOBAL_CN_REGIONS = ("cn-hongkong",)


def site_for_region(region):
    value = str(region or "").strip().lower()
    if not value:
        return None
    for prefix in GLOBAL_CN_REGIONS:
        if value == prefix or value.startswith(prefix + "-"):
            return "global"
    if value.startswith("cn-"):
        return "cn"
    return "global"


def currency_for_site(site):
    return "CNY" if normalize_site(site) == "cn" else "USD"


def is_swas_instance_id(instance_id):
    """Lightweight servers use UUID-shaped ids; ECS ids always start with i-."""
    value = str(instance_id or "").strip()
    return bool(value) and not value.startswith("i-")
__AG_ALIYUN_RPC_EOF__
    cat > "$APP_DIR/ddns.py" <<'__AG_DDNS_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Cloudflare DDNS client used by the flow-scheduling groups."""

import ipaddress
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request


CF_API = "https://api.cloudflare.com/client/v4"
CF_TIMEOUT_SECONDS = 12
CF_RETRIES = 2

STATUS_SYNCED = "synced"
STATUS_UNCHANGED = "unchanged"
STATUS_INVALID_IP = "invalid_ip"
STATUS_NO_RECORD = "no_record"
STATUS_FAILED = "failed"
STATUS_CONFLICT = "conflict"


class CloudflareError(RuntimeError):
    pass


def is_valid_ip(value):
    try:
        ipaddress.ip_address(str(value or "").strip())
        return True
    except ValueError:
        return False


def is_valid_target(value, record_type="A"):
    """A/AAAA need a literal address; CNAME takes a hostname.

    ``fallback_address`` is allowed to be a hostname, so a group whose record
    type is A would otherwise fail forever with ``invalid_ip`` whenever it
    fell back.
    """
    record_type = str(record_type or "A").upper()
    if record_type == "CNAME":
        text = str(value or "").strip().rstrip(".")
        return bool(text) and bool(
            re.match(r"^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$", text)
        )
    return is_valid_ip(value)


def derive_zone(domain):
    """example.com -> example.com; a.b.example.com -> example.com."""
    value = str(domain or "").strip()
    parts = value.split(".", 1)
    if len(parts) < 2:
        return value
    if "." not in parts[1]:
        return value
    return parts[1]


class CloudflareClient:
    def __init__(self, token, opener=None, sleep=None, base_url=None):
        self.token = str(token or "").strip()
        self.opener = opener or urllib.request.urlopen
        self.sleep = sleep or time.sleep
        self.base_url = (base_url or CF_API).rstrip("/")

    def _request(self, method, path, params=None, payload=None):
        if not self.token:
            raise CloudflareError("Cloudflare API Token 未配置")
        url = self.base_url + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        data = None
        headers = {
            "Authorization": "Bearer " + self.token,
            "Content-Type": "application/json",
        }
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
        last_error = None
        for attempt in range(1, CF_RETRIES + 1):
            request = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with self.opener(request, timeout=CF_TIMEOUT_SECONDS) as response:
                    body = response.read()
                break
            except urllib.error.HTTPError as exc:
                raw = b""
                try:
                    raw = exc.read()
                except Exception:
                    raw = b""
                raise CloudflareError(
                    "Cloudflare HTTP {}: {}".format(
                        exc.code, raw.decode("utf-8", "replace")[:300]
                    )
                )
            except Exception as exc:
                last_error = exc
                if attempt >= CF_RETRIES:
                    raise CloudflareError("Cloudflare 请求失败：{}".format(exc))
                self.sleep(1)
        else:  # pragma: no cover - loop always breaks or raises
            raise CloudflareError("Cloudflare 请求失败：{}".format(last_error))
        try:
            envelope = json.loads(body.decode("utf-8"))
        except ValueError:
            raise CloudflareError("Cloudflare 返回解析失败")
        if not envelope.get("success"):
            raise CloudflareError(
                "Cloudflare API 错误：{}".format(envelope.get("errors"))
            )
        return envelope.get("result")

    def find_zone_id(self, zone):
        zones = self._request("GET", "/zones", {"name": zone, "per_page": "5"}) or []
        for item in zones:
            if item.get("name") == zone:
                return item.get("id")
        raise CloudflareError("Zone 未找到: {}".format(zone))

    def find_record(self, zone_id, name, record_type="A"):
        records = (
            self._request(
                "GET",
                "/zones/{}/dns_records".format(zone_id),
                {"name": name, "type": record_type, "per_page": "10"},
            )
            or []
        )
        if len(records) > 1:
            raise CloudflareError("同名存在多条记录，请先手动整理：{} {}".format(record_type, name))
        return records[0] if records else None

    def get_record(self, zone_id, record_id):
        try:
            record = self._request("GET", "/zones/{}/dns_records/{}".format(zone_id, record_id))
        except CloudflareError:
            return None
        if not isinstance(record, dict) or not record.get("id"):
            return None
        return record

    def sync(self, domain, new_ip, zone="", record_type="A", ttl=1, proxied=False, cached=None):
        record_type = str(record_type or "A").upper()
        if not is_valid_target(new_ip, record_type):
            return {
                "status": STATUS_INVALID_IP,
                "ip": new_ip,
                "detail": "{} 记录不接受该值 {}".format(record_type, new_ip),
            }
        ttl = int(ttl or 1) or 1
        try:
            return self._sync_once(domain, new_ip, zone, record_type, ttl, proxied, cached)
        except CloudflareError as exc:
            status = STATUS_CONFLICT if "多条记录" in str(exc) else STATUS_FAILED
            return {"status": status, "ip": new_ip, "detail": str(exc)[:300]}

    def _sync_once(self, domain, new_ip, zone, record_type, ttl, proxied, cached):
        zone_id = ""
        record = None
        cached = cached if isinstance(cached, dict) else {}
        if cached.get("zone_id") and cached.get("record_id"):
            zone_id = str(cached["zone_id"])
            got = self.get_record(zone_id, str(cached["record_id"]))
            if got and str(got.get("name", "")).lower() == str(domain).lower():
                record = got
        if record is None:
            zone_name = (
                str(zone or "").strip()
                or str(cached.get("zone") or "").strip()
                or derive_zone(domain)
            )
            zone_id = self.find_zone_id(zone_name)
            record = self.find_record(zone_id, domain, record_type)
        if record is None:
            return {
                "status": STATUS_NO_RECORD,
                "ip": new_ip,
                "zone_id": zone_id,
                "detail": "Cloudflare 上没有该记录，请先创建",
            }
        record_id = str(record.get("id"))
        current = str(record.get("content", "") or "")
        if current == new_ip:
            return {
                "status": STATUS_UNCHANGED,
                "changed": False,
                "ip": new_ip,
                "previous": current,
                "zone_id": zone_id,
                "record_id": record_id,
            }
        self._request(
            "PUT",
            "/zones/{}/dns_records/{}".format(zone_id, record_id),
            None,
            {
                "type": record_type,
                "name": domain,
                "content": new_ip,
                "ttl": ttl,
                "proxied": bool(proxied),
            },
        )
        after = self.get_record(zone_id, record_id) or self.find_record(zone_id, domain, record_type)
        if after and str(after.get("content", "") or "") == new_ip:
            return {
                "status": STATUS_SYNCED,
                "changed": True,
                "ip": new_ip,
                "previous": current,
                "zone_id": zone_id,
                "record_id": record_id,
            }
        return {
            "status": STATUS_FAILED,
            "ip": new_ip,
            "previous": current,
            "zone_id": zone_id,
            "record_id": record_id,
            "detail": "PUT 已发但回读不一致",
        }
__AG_DDNS_EOF__
    cat > "$APP_DIR/notify_templates.py" <<'__AG_NOTIFY_TEMPLATES_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Notification templates ported from Alicloud_ECS_CDTPanel.

Two families:

* daily report  — one message per 5 accounts, 4000-char cap, parts are
  numbered 「（第 x/y 部分）」; each account block carries name / status /
  masked IP / traffic / bill / balance / verdict.
* event push    — one short line per event (threshold alarm, group change,
  EIP swap, exclusion, fallback, keepalive), same Chinese wording as the
  panel's notifier.

All builders return plain text plus an HTML variant for Telegram
parse_mode=HTML. Escaping is done here, callers never pre-escape.
"""

import html as html_lib


DAILY_MAX_ACCOUNTS_PER_MESSAGE = 5
DAILY_MAX_CHARS = 4000
DAILY_SEPARATOR = "──────"
MASKED_IP_SUFFIX = ".*.*"

DOT_EMOJI = {
    "green": "🟢",
    "yellow": "🟡",
    "gray": "⚪",
    "red": "🔴",
    "green_pulse": "🟢",
    "red_pulse": "🔴",
}

STATUS_LABELS = {
    "Running": ("🟢", "在线"),
    "Starting": ("🟢", "启动中"),
    "Pending": ("🟢", "启动中"),
    "Stopping": ("🔴", "停止中"),
    "Stopped": ("🔴", "已停机"),
}


def daily_title(site_name):
    name = str(site_name or "").strip() or "AliCloud"
    return "[{}每日报告]".format(name)


def escape(value):
    return html_lib.escape(str(value if value is not None else ""))


def format_money(amount, currency):
    if amount is None:
        return "—"
    try:
        value = float(amount)
    except (TypeError, ValueError):
        return "—"
    code = str(currency or "").strip().upper()
    if code == "CNY":
        return "¥{:.2f}".format(value)
    if code in ("USD", ""):
        return "${:.2f}".format(value)
    return "{:.2f} {}".format(value, currency)


def mask_ip(value):
    text = str(value or "").strip()
    if not text:
        return "—"
    parts = text.split(".")
    if len(parts) == 4:
        return parts[0] + "." + parts[1] + MASKED_IP_SUFFIX
    return text


def status_text(dot, label, status):
    dot = str(dot or "").strip()
    label = str(label or "").strip()
    if dot:
        emoji = DOT_EMOJI.get(dot, "⚪")
        return emoji, label or str(status or "未知")
    status = str(status or "").strip()
    if status in STATUS_LABELS:
        return STATUS_LABELS[status]
    return "🔴", "离线"


def account_warnings(account):
    """Collect the 「评价」 reasons for one account, in panel order."""
    reasons = []
    status = str(account.get("status") or "").strip()
    if account.get("evicted"):
        rate = account.get("usage_rate")
        if rate is not None:
            reasons.append("超阈值已跳出（使用率 {:.2f}% ≥ 阈值）".format(float(rate)))
        else:
            reasons.append("超阈值已跳出")
    if status == "Stopped":
        reasons.append("已停机")
    elif status and status not in ("Running", "Starting", "Pending"):
        reasons.append("离线")
    elif not status:
        reasons.append("状态未知")
    if account.get("traffic_used_gb") is None:
        reasons.append("流量未知")
    bill = account.get("billing_cost")
    if bill is not None:
        try:
            if float(bill) < 0:
                reasons.append("费用异常")
        except (TypeError, ValueError):
            pass
    return reasons


def account_block(account):
    """Render one report block. Returns ``{"html": [...], "text": [...]}``."""
    name = str(account.get("name") or "").strip() or "未命名"
    emoji, label = status_text(
        account.get("status_dot"), account.get("status_label"), account.get("status")
    )
    ip = mask_ip(account.get("public_ip"))

    used = account.get("traffic_used_gb")
    if used is None:
        traffic_html = "📊 流量：<b>—（未知）</b>"
        traffic_text = "📊 流量：—（未知）"
    else:
        percent = ""
        rate = account.get("usage_rate")
        if rate is not None:
            percent = " ({:.2f}%)".format(float(rate))
        traffic_html = "📊 流量：<b>{:.2f}</b> G{}".format(float(used), percent)
        traffic_text = "📊 流量：{:.2f} G{}".format(float(used), percent)

    currency = str(account.get("billing_currency") or "USD").strip() or "USD"
    balance_currency = (
        str(account.get("billing_balance_currency") or "").strip() or currency
    )
    cost = format_money(account.get("billing_cost"), currency)
    balance = format_money(account.get("billing_balance"), balance_currency)

    reasons = account_warnings(account)
    verdict = "✅" if not reasons else "⚠️ " + "、".join(reasons)

    html_lines = [
        "👤 名称：<b>{}</b>".format(escape(name)),
        "💻 状态：<b>{}（{}）</b>".format(label, emoji),
        "🌐 IP：<b>{}</b>".format(escape(ip)),
        traffic_html,
        "💰 账单：<b>{}</b>".format(escape(cost)),
        "💰 余额：<b>{}</b>".format(escape(balance)),
        "💬 评价：<b>{}</b>".format(escape(verdict)),
    ]
    text_lines = [
        "👤 名称：{}".format(name),
        "💻 状态：{}（{}）".format(label, emoji),
        "🌐 IP：{}".format(ip),
        traffic_text,
        "💰 账单：{}".format(cost),
        "💰 余额：{}".format(balance),
        "💬 评价：{}".format(verdict),
    ]
    return {"html": html_lines, "text": text_lines}


def _chunk_length(blocks, date_text, title):
    header = "<b>{}</b>\n日期：{}".format(title, date_text)
    bodies = ["\n".join(block["html"]) for block in blocks]
    body = "\n\n" + ("\n\n" + DAILY_SEPARATOR + "\n\n").join(bodies)
    return len(header + body)


def build_daily_report(accounts, date_text, site_name=""):
    """Return a list of chunks: {html, text, email_html, accounts}."""
    title = daily_title(site_name)
    blocks = [account_block(account) for account in accounts]

    groups = []
    current = []
    for block in blocks:
        if len(current) >= DAILY_MAX_ACCOUNTS_PER_MESSAGE:
            groups.append(current)
            current = []
        current.append(block)
    if current:
        groups.append(current)

    sized = []
    for group in groups:
        remaining = list(group)
        while remaining:
            take = list(remaining)
            while take and _chunk_length(take, date_text, title) > DAILY_MAX_CHARS:
                take.pop()
            if not take:
                take = remaining[:1]
            sized.append(take)
            remaining = remaining[len(take):]

    total = len(sized)
    chunks = []
    for index, group in enumerate(sized):
        part = "（第 {}/{} 部分）".format(index + 1, total) if total > 1 else ""
        html_bodies = ["\n".join(block["html"]) for block in group]
        text_bodies = ["\n".join(block["text"]) for block in group]
        email_parts = "".join(
            '<div style="font-size:14px;line-height:1.6;margin:12px 0">'
            + "<br>".join(block["html"])
            + "</div><hr>"
            for block in group
        )
        chunks.append(
            {
                "html": "<b>{}</b>\n日期：{}{}\n\n{}".format(
                    title, date_text, part, ("\n\n" + DAILY_SEPARATOR + "\n\n").join(html_bodies)
                ),
                "text": "{}\n日期：{}{}\n\n{}".format(
                    title, date_text, part, ("\n\n" + DAILY_SEPARATOR + "\n\n").join(text_bodies)
                ),
                "email_html": (
                    '<div style="font-size:16px;font-weight:700">{}</div>'
                    '<div style="font-size:12px;color:#666">日期：{}{}</div>{}'
                ).format(escape(title), escape(date_text), escape(part), email_parts),
                "accounts": len(group),
            }
        )
    return chunks


# ---------------------------------------------------------------------------
# event templates
# ---------------------------------------------------------------------------


def event_message(event, title, body):
    """Event push body: 「标题\n正文」 exactly like the panel's notifier."""
    head = str(title or "").strip()
    text = str(body or "").strip()
    if not head:
        return text
    if not text:
        return head
    return "{}\n{}".format(head, text)


def threshold_alarm_text(account_name, rate, threshold, used_gb, quota_gb):
    return (
        "{} 使用率 {:.2f}% 已达到 80%，阈值 {:.0f}%（已用 {:.2f} / {:.0f} G），请注意流量余量"
    ).format(account_name, rate, threshold, used_gb, quota_gb)


def eip_replace_text(account_name, old_ip, new_ip, dns_domains=None, package_note="", warning=""):
    dns_note = ""
    if dns_domains:
        dns_note = "；DNS 已切：{}".format(", ".join(dns_domains))
    warn_note = "；{}".format(warning) if warning else ""
    return "{} EIP 已更换：{} → {}{}{}{}".format(
        account_name, old_ip, new_ip, dns_note, package_note, warn_note
    )


def eip_rollback_text(account_name, error, note):
    return "{} 更换 EIP 失败：{}；{}".format(account_name, error, note)


def dns_change_text(domain_name, target_name, reason_label):
    return "{} → {}（{}）".format(domain_name, target_name, reason_label)


def exclusion_text(account_name, verb, rate=None, used_gb=None, threshold=None):
    usage = ""
    if rate is not None and used_gb is not None and threshold is not None:
        usage = "（用量 {:.2f}% / {:.2f} G，阈值 {:.0f}%）".format(
            float(rate), float(used_gb), float(threshold)
        )
    return "{} 已执行{}{}".format(account_name, verb, usage)


def fallback_text(domain_name, fallback_address):
    return "{}：无可分配实例，已指向备用地址 {}".format(domain_name, fallback_address)


def fallback_restore_text(domain_name, target_name):
    return "{}：已有可分配实例，恢复指向 {}".format(domain_name, target_name)


def group_paused_text(group_name, domain_name):
    return "分组 {} 已暂停，{} 指向 0.0.0.0".format(group_name, domain_name)


def keepalive_text(account_name):
    return "{} 已停机，保活拉起".format(account_name)


def prestart_text(target_name, gap, threshold, mode="percent"):
    if mode == "gb":
        return "{} 流量差值进入预启动区（差 {:.1f} GB，阈值 {:.0f} GB），提前开机".format(
            target_name, gap, threshold
        )
    return "{} 流量差值进入预启动区（差 {:.2f}%，阈值 {:.0f}%），提前开机".format(
        target_name, gap, threshold
    )


def idle_stop_text(current_name, target_name, verb):
    return "{} 已被 {} 接替，闲时动作：{}".format(current_name, target_name, verb)
__AG_NOTIFY_TEMPLATES_EOF__
    cat > "$APP_DIR/cdt_menu.py" <<'__AG_CDT_MENU_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Interactive terminal menu for CDT flow scheduling.

Reached from ``aliyun-guard`` menu item 22. Mirrors the web page: global
rules, accounts, groups, domains, immediate reconcile and the daily report.
"""

import cdt_actions
import cdt_engine


def _say(text=""):
    print(text)


def _pause():
    try:
        input("按回车继续")
    except (EOFError, KeyboardInterrupt):
        _say()


def _choose(options, prompt_text="请选择", allow_empty=True):
    """options: list of (label, value). Returns the chosen value or None."""
    for index, (label, _value) in enumerate(options, 1):
        _say(" {:>2}) {}".format(index, label))
    raw = input("{}: ".format(prompt_text)).strip()
    if not raw and allow_empty:
        return None
    try:
        index = int(raw)
    except ValueError:
        _say("序号无效")
        return None
    if index < 1 or index > len(options):
        _say("序号超出范围")
        return None
    return options[index - 1][1]


def _show_rules(guard):
    data = cdt_actions.payload(guard)
    settings = data["settings"]
    _say("启用: {}".format("是" if data["enabled"] else "否"))
    _say("全局模式: {}".format(settings["switch_mode"]))
    _say(
        "额度 {:.0f} GB · 保护阈值 {:.0f}% · 差值 {} {}".format(
            settings["quota_gb"],
            settings["protection_threshold_pct"],
            settings["switch_diff_pct"]
            if settings["switch_diff_mode"] == "percent"
            else settings["switch_diff_gb"],
            "%" if settings["switch_diff_mode"] == "percent" else "GB",
        )
    )
    _say(
        "超阈值动作 {} · 闲时动作 {} · 恢复动作 {}".format(
            settings["exclusion_action"],
            settings["idle_action"],
            settings["threshold_recovery_action"],
        )
    )
    _say(
        "间隔 {} 小时 / 自定义 {} 分钟 / 动态 {} 分钟".format(
            settings["interval_hours"],
            settings["custom_interval_minutes"],
            settings["dynamic_interval_minutes"],
        )
    )
    _say("固定切换: {}".format(settings["fixed_switch_time"] or "未设置"))
    _say("备用地址: {}".format(settings["fallback_address"]))
    _say("Cloudflare: {}".format("已配置" if settings["cloudflare_configured"] else "未配置"))
    _say("日报: {} {}".format(
        "启用" if settings["daily_report_enabled"] else "关闭",
        settings["daily_report_time"],
    ))
    _say("账号 {} · 分组 {} · 域名 {}".format(
        len(data["accounts"]), len(data["groups"]), len(data["domains"])
    ))


def _edit_rules(guard):
    data = cdt_actions.payload(guard)
    settings = data["settings"]
    payload = {"enabled": not data["enabled"]}
    _say("当前模式: {}".format(settings["switch_mode"]))
    _say(" 1) both（定时+负载均衡） 2) time 3) load_balance 4) dynamic  回车跳过")
    raw = input("切换模式: ").strip()
    if raw in ("1", "2", "3", "4"):
        payload["switch_mode"] = {
            "1": "both",
            "2": "time",
            "3": "load_balance",
            "4": "dynamic",
        }[raw]
    for field, label in (
        ("quota_gb", "默认额度 GB"),
        ("protection_threshold_pct", "保护阈值 %"),
        ("switch_diff_pct", "差值阈值 %"),
        ("switch_diff_gb", "差值阈值 GB"),
        ("check_interval_minutes", "检查间隔分钟"),
    ):
        raw = input("{} [{}]: ".format(label, settings[field])).strip()
        if raw:
            payload[field] = raw
    for field, label in (
        ("exclusion_action", "超阈值动作 none/stop/stop_charging"),
        ("idle_action", "闲时动作 none/stop/stop_charging"),
    ):
        raw = input("{} [{}]: ".format(label, settings[field])).strip()
        if raw:
            payload[field] = raw
    raw = input("备用地址 [{}]: ".format(settings["fallback_address"])).strip()
    if raw:
        payload["fallback_address"] = raw
    raw = input("Cloudflare Token（留空不改）: ").strip()
    if raw:
        payload["cloudflare_token"] = raw
    cdt_actions.update_settings(guard, payload)
    _say("已保存。")


def _list_accounts(guard):
    data = cdt_actions.payload(guard)
    if not data["accounts"]:
        _say("尚未配置账号。")
        return
    for index, account in enumerate(data["accounts"], 1):
        _say(
            "{:>2}. {} · {} · {} · 流量 {:.2f}/{:.0f} GB · {} · IP {}".format(
                index,
                account["name"],
                account["region"],
                account["instance_id"],
                float(account["traffic_gb"] or 0),
                account["quota_gb"],
                account["status"],
                account["public_ip"] or "无",
            )
        )


def _add_account(guard):
    data = cdt_actions.payload(guard)
    body = {
        "name": input("名称: ").strip(),
        "region": input("Region [cn-hongkong]: ").strip() or "cn-hongkong",
        "instance_id": input("实例 ID: ").strip(),
        "access_key_id": input("AccessKey ID: ").strip(),
        "access_key_secret": input("AccessKey Secret: ").strip(),
        "site": input("账单站点 global/cn [global]: ").strip() or "global",
        "quota_gb": input("月度额度 GB [200]: ").strip() or 200,
        "priority": input("优先级 [0]: ").strip() or 0,
        "daily_on_time": input("每日开机 [08:00]: ").strip() or "08:00",
        "daily_off_time": input("每日关机 [20:00]: ").strip() or "20:00",
        "ddns_enabled": (input("参与 DDNS 分配池 y/n [y]: ").strip().lower() or "y") == "y",
        "billing_enabled": (input("查询 BSS 账单 y/n [y]: ").strip().lower() or "y") == "y",
        "group_ids": [],
    }
    if data["groups"]:
        _say("可用分组: {}".format("、".join(group["name"] for group in data["groups"])))
        raw = input("加入分组（逗号分隔，可留空）: ").strip()
        known = {group["name"] for group in data["groups"]}
        body["group_ids"] = [
            item.strip() for item in raw.split(",") if item.strip() in known
        ]
    result = cdt_actions.save_account(guard, body)
    _say("已添加 {}。".format(result["account"]["name"]))


def _edit_account(guard):
    data = cdt_actions.payload(guard)
    if not data["accounts"]:
        _say("尚未配置账号。")
        return
    options = [(item["name"], index) for index, item in enumerate(data["accounts"])]
    index = _choose(options, "选择账号")
    if index is None:
        return
    account = data["accounts"][index]
    body = {
        "name": input("名称 [{}]: ".format(account["name"])).strip() or account["name"],
        "quota_gb": input("额度 GB [{}]: ".format(account["quota_gb"])).strip()
        or account["quota_gb"],
        "priority": account["priority"],
        "daily_on_time": account["daily_on_time"],
        "daily_off_time": account["daily_off_time"],
        "ddns_enabled": (input("参与 DDNS y/n [{}]: ".format(
            "y" if account["ddns_enabled"] else "n"
        )).strip().lower() or ("y" if account["ddns_enabled"] else "n")) == "y",
        "billing_enabled": account["billing_enabled"],
        "daily_schedule_enabled": account["daily_schedule_enabled"],
        "group_ids": account["group_ids"],
    }
    result = cdt_actions.save_account(guard, body, index)
    _say("已保存 {}。".format(result["account"]["name"]))


def _list_groups(guard):
    data = cdt_actions.payload(guard)
    if not data["groups"]:
        _say("尚未创建分组。")
        return
    for index, group in enumerate(data["groups"], 1):
        _say(
            "{:>2}. {} · {} · {} · 间隔 {} 分钟{}".format(
                index,
                group["name"],
                group["switch_mode"] or "跟随全局",
                "已暂停" if group["paused"] else "启用",
                cdt_engine.effective_interval_minutes(
                    cdt_engine.group_config(group, cdt_engine.cdt_config({"cdt": data["settings"]}))
                ),
                " · 固定 {}".format(group["fixed_switch_time"])
                if group["fixed_switch_time"]
                else "",
            )
        )


def _add_group(guard):
    body = {
        "name": input("分组名称: ").strip(),
        "switch_mode": input("模式 time/load_balance/dynamic（留空跟随）: ").strip(),
        "interval_hours": input("间隔小时（可空）: ").strip() or None,
        "custom_interval_minutes": input("自定义间隔分钟（可空）: ").strip() or None,
        "dynamic_interval_minutes": input("动态间隔分钟（可空）: ").strip() or None,
        "fixed_switch_time": input("每天固定切换 HH:MM（可空）: ").strip(),
        "paused": (input("暂停该分组 y/n [n]: ").strip().lower() or "n") == "y",
    }
    result = cdt_actions.save_group(guard, body)
    _say("已创建分组 {}。".format(result["group"]["name"]))


def _list_domains(guard):
    data = cdt_actions.payload(guard)
    if not data["domains"]:
        _say("尚未添加域名。")
        return
    accounts = {item["id"]: item["name"] for item in data["accounts"]}
    for index, domain in enumerate(data["domains"], 1):
        _say(
            "{:>2}. {} → {} · IP {} · 分组 {}{}".format(
                index,
                domain["name"],
                accounts.get(domain["current_account_id"], "未分配"),
                domain["current_ip"] or "无",
                domain["group"] or "未分组",
                " · 备用地址" if domain["fallback_active"] else "",
            )
        )


def _add_domain(guard):
    data = cdt_actions.payload(guard)
    body = {
        "name": input("域名: ").strip(),
        "zone": input("Zone（可空自动推导）: ").strip(),
        "record_type": input("记录类型 A/AAAA/CNAME [A]: ").strip().upper() or "A",
        "ttl": input("TTL（1=自动）[1]: ").strip() or 1,
        "priority": input("优先级 [0]: ").strip() or 0,
        "proxied": (input("Cloudflare 代理 y/n [n]: ").strip().lower() or "n") == "y",
        "enabled": True,
        "group": "",
    }
    if data["groups"]:
        _say("可用分组: {}".format("、".join(group["name"] for group in data["groups"])))
        raw = input("所属分组（可空）: ").strip()
        known = {group["name"] for group in data["groups"]}
        if raw in known:
            body["group"] = raw
    result = cdt_actions.save_domain(guard, body)
    _say("已添加域名 {}。".format(result["domain"]["name"]))


def cdt_menu(guard_module):
    guard = guard_module
    while True:
        _say("")
        _say("=" * 62)
        _say("CDT 流量调度")
        _say("=" * 62)
        _say(" 1) 查看调度规则与概况")
        _say(" 2) 修改调度规则 / Cloudflare")
        _say(" 3) 查看账号")
        _say(" 4) 添加账号")
        _say(" 5) 编辑账号（名称/额度/阈值）")
        _say(" 6) 删除账号")
        _say(" 7) 查看分组")
        _say(" 8) 新建分组")
        _say(" 9) 查看域名")
        _say("10) 添加域名")
        _say("11) 删除域名")
        _say("12) 立即调度一轮")
        _say("13) 演练调度（不执行）")
        _say("14) 刷新账号数据")
        _say("15) 同步 Cloudflare DNS")
        _say("16) 更换实例 EIP")
        _say("17) 发送每日报告")
        _say("18) 返回主菜单")
        raw = input("请输入序号: ").strip()
        if raw == "18" or raw == "":
            return
        try:
            if raw == "1":
                _show_rules(guard)
            elif raw == "2":
                _edit_rules(guard)
            elif raw == "3":
                _list_accounts(guard)
            elif raw == "4":
                _add_account(guard)
            elif raw == "5":
                _edit_account(guard)
            elif raw == "6":
                _list_accounts(guard)
                index = _choose(
                    [("删除账号 {}".format(item["name"]), item_index)
                     for item_index, item in enumerate(cdt_actions.payload(guard)["accounts"])],
                    "选择要删除的账号",
                )
                if index is not None:
                    if (input("确认删除 y/n [n]: ").strip().lower() or "n") == "y":
                        cdt_actions.delete_account(guard, index)
                        _say("已删除。")
            elif raw == "7":
                _list_groups(guard)
            elif raw == "8":
                _add_group(guard)
            elif raw == "9":
                _list_domains(guard)
            elif raw == "10":
                _add_domain(guard)
            elif raw == "11":
                _list_domains(guard)
                options = [
                    (item["name"], item_index)
                    for item_index, item in enumerate(cdt_actions.payload(guard)["domains"])
                ]
                index = _choose(options, "选择要删除的域名")
                if index is not None:
                    cdt_actions.delete_domain(guard, index)
                    _say("已删除。")
            elif raw == "12":
                # run_cdt_round takes the cycle lock itself; wrapping it would
                # deadlock the non-reentrant lock.
                result = guard.run_cdt_round(force=True)
                _say(result["summary"] if result else "CDT 调度未启用或正在运行。")
            elif raw == "13":
                result = guard.run_cdt_round(dry_run=True, force=True)
                if not result:
                    _say("CDT 调度未启用或正在运行。")
                else:
                    for action in (result.get("plan") or {}).get("actions") or []:
                        _say("· {} {}".format(action["kind"], action["detail"]))
            elif raw == "14":
                report = cdt_actions.refresh_accounts(guard)
                _say(
                    "刷新完成：{} 个账号，错误 {} 条".format(
                        report["updated"], len(report["errors"])
                    )
                )
                for item in report["errors"][:5]:
                    _say("· " + item)
            elif raw == "15":
                result = cdt_actions.sync_domains(guard)
                for item in result["results"]:
                    _say("· {} {} {}".format(
                        item.get("domain"), item.get("status"), item.get("detail") or ""
                    ).strip())
            elif raw == "16":
                data = cdt_actions.payload(guard)
                options = [
                    (
                        "{} · {}".format(item["name"], item["public_ip"] or "无 EIP"),
                        item["id"],
                    )
                    for item in data["accounts"]
                    if str(item["instance_id"]).startswith("i-")
                ]
                if not options:
                    _say("没有可更换 EIP 的 ECS 实例。")
                else:
                    account_id = _choose(options, "选择实例")
                    if account_id:
                        if (input("确认更换 EIP y/n [n]: ").strip().lower() or "n") == "y":
                            result = guard.replace_instance_eip(None, account_id)
                            _say("{} → {}".format(result["old_ip"], result["new_ip"]))
                            if result.get("warning"):
                                _say("告警: " + result["warning"])
            elif raw == "17":
                result = cdt_actions.send_daily_report(guard)
                _say("已发送 {} 条消息。".format(result["chunks"]))
            else:
                _say("序号无效。")
        except Exception as exc:  # keep the menu alive on API errors
            _say("操作失败: {}".format(exc))
        _pause()
__AG_CDT_MENU_EOF__
    cat > "$APP_DIR/web_actions.py" <<'__AG_WEB_ACTIONS_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Management operations exposed by the authenticated web panel."""

import copy
import base64
import functools
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import urllib.parse

import telegram_proxy
import backup_manager
import s3_backup


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
DATA_DIR = Path(
    os.environ.get("ALIYUN_GUARD_CONFIG", APP_DIR / "config.json")
).parent
UPDATE_LOG_NAME = "web-update.log"
UPDATE_STATE_NAME = "web-update-state.json"
UPDATE_EXIT_MARKER = "__AG_UPDATE_EXIT_CODE="
MAX_SUBSCRIPTION_FAILURE_DETAILS = 20

CONNECTION_LABELS = {
    "direct": "直连",
    "socks5": "SOCKS5 代理",
    "http": "HTTP/HTTPS 代理",
    "node": "节点链接",
    "api_proxy": "Telegram API 反向代理",
}

BILLING_PRESETS = {
    "china": {
        "enabled": True,
        "site": "china",
        "endpoint": "business.aliyuncs.com",
        "region": "cn-hangzhou",
        "currency_code": "CNY",
        "currency_symbol": "¥",
    },
    "international": {
        "enabled": True,
        "site": "international",
        "endpoint": "business.ap-southeast-1.aliyuncs.com",
        "region": "ap-southeast-1",
        "currency_code": "USD",
        "currency_symbol": "$",
    },
}


class ManagementError(RuntimeError):
    def __init__(self, message, status=400, details=None):
        super().__init__(message)
        self.status = status
        self.details = details


def _config_transaction(function):
    @functools.wraps(function)
    def wrapped(guard, *args, **kwargs):
        with guard.config_lock():
            return function(guard, *args, **kwargs)

    return wrapped


def _copy(value):
    return copy.deepcopy(value)


def _required_text(data, name, current="", label=None):
    value = data.get(name, current)
    value = str(value or "").strip()
    if not value:
        raise ManagementError("{}不能为空".format(label or name))
    return value


def _optional_secret(data, name, current="", label=None):
    value = str(data.get(name, "") or "").strip()
    if value:
        return value
    current = str(current or "").strip()
    if not current:
        raise ManagementError("{}不能为空".format(label or name))
    return current


def _boolean(data, name, current=False):
    value = data.get(name, current)
    if not isinstance(value, bool):
        raise ManagementError("{}必须是布尔值".format(name))
    return value


def _integer(data, name, current, minimum, maximum):
    try:
        value = int(data.get(name, current))
    except (TypeError, ValueError):
        raise ManagementError("{}必须是整数".format(name))
    if value < minimum or value > maximum:
        raise ManagementError(
            "{}必须在 {} 到 {} 之间".format(name, minimum, maximum)
        )
    return value


def _number(data, name, current, minimum):
    try:
        value = float(data.get(name, current))
    except (TypeError, ValueError):
        raise ManagementError("{}必须是数字".format(name))
    if value < minimum:
        raise ManagementError("{}不能小于 {}".format(name, minimum))
    return value


def _save_config(guard, config):
    try:
        # users was just edited here: mirror it into accounts so the
        # scheduling panel shows the same instances and thresholds.
        guard.sync_account_views(config, source="users")
        guard.validate_config(config)
        config["telegram"]["node_urls"] = guard.telegram_node_urls(
            config.get("telegram", {})
        )
        guard.atomic_write_json(guard.CONFIG_FILE, config, mode=0o600)
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc))


def _node_description(node_url):
    try:
        return telegram_proxy.describe_node_link(node_url)
    except telegram_proxy.ProxyError:
        return "无效节点"


def _billing_payload(guard, user):
    billing = guard.get_billing_config(user)
    return {
        "enabled": bool(billing.get("enabled", True)),
        "site": str(billing.get("site", "china")),
        "endpoint": str(billing.get("endpoint", "")),
        "region": str(billing.get("region", "")),
        "currency_code": str(billing.get("currency_code", "")),
        "currency_symbol": str(billing.get("currency_symbol", "")),
    }


def _instance_payload(guard, user, index, config=None):
    schedule = guard.get_schedule_config(user)
    if config is None:
        config = guard.load_config()
    return {
        "index": index,
        "name": str(user.get("name", "")),
        "access_key_configured": bool(str(user.get("ak", "")).strip()),
        "secret_key_configured": bool(str(user.get("sk", "")).strip()),
        "region": str(user.get("region", "")),
        "instance_id": str(user.get("instance_id", "")),
        "traffic_limit_gb": float(user.get("traffic_limit_gb", 0) or 0),
        "actions_enabled": bool(user.get("actions_enabled", True)),
        "instance_log_enabled": bool(user.get("instance_log_enabled", False)),
        "paused": bool(user.get("paused", False)),
        "stop_mode": guard.get_stop_mode(user, config),
        "stop_mode_inherited": not str(user.get("stop_mode", "") or "").strip(),
        "billing": _billing_payload(guard, user),
        "schedule": {
            "enabled": schedule["enabled"],
            "start_time": schedule["start_time"],
            "stop_time": schedule["stop_time"],
        },
    }


def telegram_payload(guard, telegram):
    nodes = guard.telegram_node_urls(telegram)
    active = str(telegram.get("node_url", "") or "").strip()
    mode = str(telegram.get("connection_mode", "direct") or "direct")
    explicit_admins = guard.normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", [])
    )
    effective_admins = guard.telegram_control_admin_ids(telegram)
    return {
        "bot_token_configured": bool(str(telegram.get("bot_token", "")).strip()),
        "chat_id": str(telegram.get("chat_id", "")),
        "timeout_seconds": int(telegram.get("timeout_seconds", 12)),
        "retries": int(telegram.get("retries", 3)),
        "control_enabled": bool(telegram.get("control_enabled", True)),
        "control_admin_ids": explicit_admins,
        "control_effective_admin_ids": effective_admins,
        "control_uses_chat_id": bool(effective_admins and not explicit_admins),
        "connection_mode": mode,
        "connection_label": CONNECTION_LABELS.get(mode, "未知"),
        "connection_description": guard.telegram_connection_description(telegram),
        "proxy_configured": bool(str(telegram.get("proxy_url", "")).strip()),
        "api_base_configured": bool(str(telegram.get("api_base_url", "")).strip()),
        "subscription_configured": bool(
            str(telegram.get("subscription_url", "") or "").strip()
        ),
        "subscription_last_refresh_epoch": float(
            telegram.get("subscription_last_refresh_epoch", 0) or 0
        ),
        "subscription_refresh_seconds": guard.SUBSCRIPTION_REFRESH_SECONDS,
        "nodes": [
            {
                "index": index,
                "description": _node_description(node_url),
                "active": mode == "node" and node_url == active,
            }
            for index, node_url in enumerate(nodes)
        ],
    }


def management_payload(guard, backend="unknown"):
    config = guard.load_config()
    raw_web = config.get("web_panel", {})
    web = raw_web if isinstance(raw_web, dict) else {}
    return {
        "instances": [
            _instance_payload(guard, user, index, config)
            for index, user in enumerate(config.get("users", []))
        ],
        "telegram": telegram_payload(guard, config.get("telegram", {})),
        "settings": {
            "interval_seconds": int(config.get("interval_seconds", 300)),
            "billing_cache_seconds": int(config.get("billing_cache_seconds", 3600)),
            "notification_mode": str(config.get("notification_mode", "always")),
            "force_ipv4": bool(config.get("force_ipv4", True)),
            "notify_on_daemon_start": bool(config.get("notify_on_daemon_start", False)),
            "start_wait_seconds": int(config.get("start_wait_seconds", 90)),
            "stop_wait_seconds": int(config.get("stop_wait_seconds", 45)),
            "start_poll_seconds": int(config.get("start_poll_seconds", 5)),
            "stop_mode": str(
                config.get(
                    "stop_mode",
                    guard.DEFAULT_STOP_MODE,
                )
            ),
            "watchdog": {
                "enabled": bool(config.get("watchdog", {}).get("enabled", True)),
                "timeout_seconds": int(
                    config.get("watchdog", {}).get("timeout_seconds", 600)
                ),
                "failure_threshold": int(
                    config.get("watchdog", {}).get("failure_threshold", 2)
                ),
            },
        },
        "web": {
            "enabled": bool(web.get("enabled", False)),
            "host": str(web.get("host", "127.0.0.1")),
            "port": int(web.get("port", 8765)),
            "username": str(web.get("username", "admin")),
            "password_configured": bool(str(web.get("password_hash", "")).strip()),
        },
        "backend": backend,
        "s3_backup": s3_backup_payload(config.get("s3_backup", {})),
        "rollback_snapshots": [
            {
                "name": path.name,
                "size": path.stat().st_size,
                "modified_at": int(path.stat().st_mtime),
            }
            for path in backup_manager.list_program_snapshots(app_dir=APP_DIR)
        ],
    }


def s3_backup_payload(value):
    config = s3_backup.normalized_config(value)
    status = s3_backup.read_status(DATA_DIR)
    return {
        "enabled": bool(config.get("enabled", False)),
        "bucket": config["bucket"],
        "region": config["region"],
        "endpoint_url": config["endpoint_url"],
        "prefix": config["prefix"],
        "addressing_style": config["addressing_style"],
        "access_key_configured": bool(config["access_key_id"]),
        "uses_iam_role": not bool(config["access_key_id"]),
        "session_token_configured": bool(config["session_token"]),
        "backup_password_configured": bool(config["backup_password"]),
        "schedule": config["schedule"],
        "time": config["time"],
        "weekday": int(config["weekday"]),
        "retention": int(config["retention"]),
        "include_state": bool(config["include_state"]),
        "include_logs": bool(config["include_logs"]),
        "notification_mode": config["notification_mode"],
        "server_side_encryption": config["server_side_encryption"],
        "kms_key_configured": bool(config["kms_key_id"]),
        "status": {
            "last_attempt_at": status.get("last_attempt_at"),
            "last_success_at": status.get("last_success_at"),
            "last_key": status.get("last_key"),
            "last_error": status.get("last_error"),
        },
    }


def _s3_candidate(guard, data, save=False):
    if not isinstance(data, dict):
        raise ManagementError("S3 配置必须是对象")
    config = guard.load_config()
    current = s3_backup.normalized_config(config.get("s3_backup", {}))
    candidate = dict(current)
    for field in (
        "bucket",
        "region",
        "endpoint_url",
        "prefix",
        "schedule",
        "time",
        "notification_mode",
        "server_side_encryption",
        "addressing_style",
    ):
        if field in data:
            candidate[field] = str(data.get(field, "") or "").strip()
    for field in ("enabled", "include_state", "include_logs"):
        if field in data:
            candidate[field] = _boolean(data, field, candidate[field])
    candidate["weekday"] = _integer(
        data, "weekday", candidate["weekday"], 0, 6
    )
    candidate["retention"] = _integer(
        data, "retention", candidate["retention"], 1, 365
    )
    use_iam_role = _boolean(
        data, "use_iam_role", not bool(current["access_key_id"])
    )
    if use_iam_role:
        candidate["access_key_id"] = ""
        candidate["secret_access_key"] = ""
        candidate["session_token"] = ""
    else:
        for field in ("access_key_id", "secret_access_key", "session_token"):
            entered = str(data.get(field, "") or "").strip()
            if entered:
                candidate[field] = entered
        if _boolean(data, "clear_session_token", False):
            candidate["session_token"] = ""
        if (
            (candidate["enabled"] or not save)
            and (not candidate["access_key_id"] or not candidate["secret_access_key"])
        ):
            raise ManagementError("未使用 IAM Role 时必须填写 S3 Access Key 和 Secret")
    entered_password = str(data.get("backup_password", "") or "").strip()
    if entered_password:
        candidate["backup_password"] = entered_password
    entered_kms = str(data.get("kms_key_id", "") or "").strip()
    if entered_kms:
        candidate["kms_key_id"] = entered_kms
    elif candidate.get("server_side_encryption") != "aws:kms":
        candidate["kms_key_id"] = ""
    try:
        candidate = s3_backup.validate_config(
            candidate, require_ready=bool(candidate.get("enabled")) or not save
        )
    except s3_backup.S3BackupError as exc:
        raise ManagementError(str(exc))
    if save:
        config["s3_backup"] = candidate
        _save_config(guard, config)
    return candidate


@_config_transaction
def save_s3_backup_settings(guard, data):
    candidate = _s3_candidate(guard, data, save=True)
    return s3_backup_payload(candidate)


def test_s3_backup_settings(guard, data):
    candidate = _s3_candidate(guard, data, save=False)
    try:
        return s3_backup.test_connection(candidate)
    except s3_backup.S3BackupError as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(
                    candidate["access_key_id"],
                    candidate["secret_access_key"],
                    candidate["session_token"],
                    candidate["backup_password"],
                ),
            ),
            502,
        )


def run_s3_backup_now(guard):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    try:
        return s3_backup.create_and_upload(
            backup, DATA_DIR
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(
                    backup["access_key_id"],
                    backup["secret_access_key"],
                    backup["session_token"],
                    backup["backup_password"],
                ),
            ),
            502,
        )


def list_s3_backups(guard):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    try:
        return s3_backup.list_backups(backup, limit=100)
    except s3_backup.S3BackupError as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"]),
            ),
            502,
        )


def preview_s3_backup(guard, key):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    path = None
    try:
        path = s3_backup.download_backup(backup, key, DATA_DIR)
        return backup_manager.preview_restore(
            path, backup["backup_password"], DATA_DIR
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"], backup["backup_password"]),
            ),
            502,
        )
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


@_config_transaction
def restore_s3_backup(guard, key, include_logs=True):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    path = None
    try:
        path = s3_backup.download_backup(backup, key, DATA_DIR)
        return backup_manager.restore_backup(
            path,
            backup["backup_password"],
            DATA_DIR,
            include_logs=bool(include_logs),
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"], backup["backup_password"]),
            ),
            502,
        )
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


def _decode_backup(data):
    encoded = str(data.get("backup_base64", "") or "").strip()
    if not encoded:
        raise ManagementError("请选择备份文件")
    try:
        content = base64.b64decode(encoded.encode("ascii"), validate=True)
    except Exception as exc:
        raise ManagementError("备份文件编码无效") from exc
    if len(content) > backup_manager.MAX_BACKUP_FILE_BYTES:
        raise ManagementError("备份文件过大", 413)
    return content


def _backup_tempfile(content):
    directory = DATA_DIR / "backups"
    directory.mkdir(parents=True, exist_ok=True)
    temporary = directory / ".web-upload-{}-{}.agbackup".format(
        os.getpid(), int(time.time() * 1000)
    )
    temporary.write_bytes(content)
    os.chmod(str(temporary), 0o600)
    return temporary


def create_encrypted_backup(data):
    password = str(data.get("password", "") or "")
    include_state = _boolean(data, "include_state", True)
    include_logs = _boolean(data, "include_logs", True)
    try:
        path = backup_manager.create_backup(
            password,
            app_dir=DATA_DIR,
            include_state=include_state,
            include_logs=include_logs,
        )
        content = path.read_bytes()
        return {
            "filename": path.name,
            "backup_base64": base64.b64encode(content).decode("ascii"),
            "size": len(content),
        }
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))


def preview_encrypted_backup(data):
    content = _decode_backup(data)
    temporary = _backup_tempfile(content)
    try:
        return backup_manager.preview_restore(
            temporary, str(data.get("password", "") or ""), app_dir=DATA_DIR
        )
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))
    finally:
        temporary.unlink(missing_ok=True)


def restore_encrypted_backup(data):
    content = _decode_backup(data)
    include_logs = _boolean(data, "include_logs", True)
    temporary = _backup_tempfile(content)
    try:
        return backup_manager.restore_backup(
            temporary,
            str(data.get("password", "") or ""),
            app_dir=DATA_DIR,
            include_logs=include_logs,
        )
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))
    finally:
        temporary.unlink(missing_ok=True)


def rollback_program(snapshot_name=None):
    snapshot = None
    if snapshot_name:
        name = Path(str(snapshot_name)).name
        if name != str(snapshot_name) or not name.startswith("program-"):
            raise ManagementError("程序快照名称无效")
        snapshot = APP_DIR / "backups" / name
    try:
        return backup_manager.restore_program_snapshot(snapshot, app_dir=APP_DIR)
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc), 409)


def discover_instances(guard, data):
    if not isinstance(data, dict):
        raise ManagementError("实例发现参数无效")
    ak = _required_text(data, "ak", label="AccessKey ID")
    sk = _required_text(data, "sk", label="AccessKey Secret")
    regions = data.get("regions", [])
    if isinstance(regions, str):
        regions = [item.strip() for item in regions.replace(";", ",").split(",") if item.strip()]
    if not isinstance(regions, list):
        raise ManagementError("Region 列表格式无效")
    if not regions:
        try:
            regions = guard.discover_ecs_regions(ak, sk)
        except Exception as exc:
            raise ManagementError(
                "自动获取 Region 失败: {}".format(
                    guard.compact_error(exc, secrets=(ak, sk))
                ),
                502,
            )
    try:
        result = guard.discover_ecs_instances(
            ak,
            sk,
            regions,
            tag_key=str(data.get("tag_key", "") or "").strip(),
            tag_value=str(data.get("tag_value", "") or "").strip(),
        )
    except Exception as exc:
        raise ManagementError(
            guard.compact_error(exc, secrets=(ak, sk)), 502
        )
    existing = {
        (str(item.get("ak", "")), str(item.get("region", "")), str(item.get("instance_id", "")))
        for item in guard.load_config().get("users", [])
    }
    for item in result.get("instances", []):
        item["already_configured"] = (ak, item["region"], item["instance_id"]) in existing
    return result


@_config_transaction
def import_discovered_instances(guard, data):
    ak = _required_text(data, "ak", label="AccessKey ID")
    sk = _required_text(data, "sk", label="AccessKey Secret")
    selected = data.get("instances", [])
    if not isinstance(selected, list) or not selected:
        raise ManagementError("请选择至少一个实例")
    if len(selected) > 100:
        raise ManagementError("一次最多导入 100 个实例")
    limit = _number(data, "traffic_limit_gb", 180, 0.01)
    actions_enabled = _boolean(data, "actions_enabled", True)
    billing_site = str(data.get("billing_site", "china") or "china")
    billing = _copy(BILLING_PRESETS.get(billing_site, BILLING_PRESETS["china"]))
    config = guard.load_config()
    users = config.setdefault("users", [])
    identities = {
        (str(item.get("ak", "")), str(item.get("region", "")), str(item.get("instance_id", "")))
        for item in users
    }
    imported = []
    skipped = []
    for raw in selected:
        if not isinstance(raw, dict):
            continue
        region = str(raw.get("region", "") or "").strip()
        instance_id = str(raw.get("instance_id", "") or "").strip()
        identity = (ak, region, instance_id)
        if not region or not instance_id or identity in identities:
            skipped.append(instance_id or "无效实例")
            continue
        user = {
            "name": str(raw.get("name", "") or instance_id).strip()[:80],
            "ak": ak,
            "sk": sk,
            "region": region,
            "instance_id": instance_id,
            "traffic_limit_gb": limit,
            "actions_enabled": actions_enabled,
            "instance_log_enabled": False,
            "paused": False,
            "billing": _copy(billing),
            "schedule": _copy(guard.DEFAULT_SCHEDULE),
        }
        users.append(user)
        identities.add(identity)
        imported.append(instance_id)
    if not imported:
        raise ManagementError("所选实例均已存在或数据无效", 409)
    _save_config(guard, config)
    return {"imported": imported, "skipped": skipped, "count": len(imported)}


def _normalize_billing(guard, raw, existing):
    raw = raw if isinstance(raw, dict) else {}
    current = guard.get_billing_config(existing)
    enabled = _boolean(raw, "enabled", bool(current.get("enabled", True)))
    site = str(raw.get("site", current.get("site", "china")) or "china")
    if not enabled:
        result = _copy(current)
        result["enabled"] = False
        return result
    if site in BILLING_PRESETS:
        return _copy(BILLING_PRESETS[site])
    if site != "custom":
        raise ManagementError("账单站点无效")
    return {
        "enabled": True,
        "site": "custom",
        "endpoint": _required_text(raw, "endpoint", current.get("endpoint"), "BSS Endpoint"),
        "region": _required_text(raw, "region", current.get("region"), "BSS 签名 Region"),
        "currency_code": _required_text(
            raw, "currency_code", current.get("currency_code"), "币种代码"
        ).upper(),
        "currency_symbol": _required_text(
            raw, "currency_symbol", current.get("currency_symbol"), "币种符号"
        ),
    }


def _normalize_schedule(guard, raw, existing):
    raw = raw if isinstance(raw, dict) else {}
    current = guard.get_schedule_config(existing)
    enabled = _boolean(raw, "enabled", current["enabled"])
    try:
        start_time = guard.normalize_schedule_time(
            raw.get("start_time", current["start_time"]), "开机时间"
        )
        stop_time = guard.normalize_schedule_time(
            raw.get("stop_time", current["stop_time"]), "关机时间"
        )
    except Exception as exc:
        raise ManagementError(str(exc))
    if enabled and start_time == stop_time:
        raise ManagementError("开机时间和关机时间不能相同")
    return {
        "enabled": enabled,
        "start_time": start_time,
        "stop_time": stop_time,
    }


def build_instance_candidate(guard, data, existing=None):
    if not isinstance(data, dict):
        raise ManagementError("实例配置格式无效")
    existing = _copy(existing or {})
    candidate = _copy(existing)
    candidate["name"] = _required_text(data, "name", existing.get("name"), "备注名称")
    candidate["ak"] = _optional_secret(
        data, "ak", existing.get("ak"), "AccessKey ID"
    )
    candidate["sk"] = _optional_secret(
        data, "sk", existing.get("sk"), "AccessKey Secret"
    )
    candidate["region"] = _required_text(
        data, "region", existing.get("region"), "Region ID"
    )
    candidate["instance_id"] = _required_text(
        data, "instance_id", existing.get("instance_id"), "实例 ID"
    )
    candidate["traffic_limit_gb"] = _number(
        data, "traffic_limit_gb", existing.get("traffic_limit_gb", 180), 0.01
    )
    candidate["actions_enabled"] = _boolean(
        data, "actions_enabled", bool(existing.get("actions_enabled", True))
    )
    candidate["instance_log_enabled"] = _boolean(
        data,
        "instance_log_enabled",
        bool(existing.get("instance_log_enabled", False)),
    )
    candidate["paused"] = bool(existing.get("paused", False))
    if "stop_mode" in data:
        raw_stop_mode = str(data.get("stop_mode", "") or "").strip()
        if raw_stop_mode:
            candidate["stop_mode"] = guard.normalize_stop_mode(raw_stop_mode)
        else:
            candidate.pop("stop_mode", None)
    elif "stop_mode" in existing:
        candidate["stop_mode"] = guard.normalize_stop_mode(
            existing.get("stop_mode")
        )
    candidate["billing"] = _normalize_billing(
        guard, data.get("billing"), existing
    )
    # 站点同时写顶层 site，让调度面板读到同一个值；billing.site 只作为
    # 兼容旧配置的账单预设别名保留。
    candidate["site"] = guard.normalize_site(
        guard.site_from_billing(candidate["billing"])
        or guard.site_key(existing.get("site") if isinstance(existing, dict) else None)
    )
    candidate["schedule"] = _normalize_schedule(
        guard, data.get("schedule"), existing
    )
    for legacy in ("bill_endpoint", "currency", "billing_enabled"):
        candidate.pop(legacy, None)
    return candidate


def _validate_candidate_config(guard, config):
    try:
        guard.validate_config(config)
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc))


@_config_transaction
def save_instance(guard, data, index=None):
    config = guard.load_config()
    users = config.setdefault("users", [])
    if index is None:
        existing = None
    elif index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    else:
        existing = users[index]
    candidate = build_instance_candidate(guard, data, existing)
    candidate_config = _copy(config)
    if index is None:
        candidate_config["users"].append(candidate)
        candidate_index = len(candidate_config["users"]) - 1
    else:
        candidate_config["users"][index] = candidate
        candidate_index = index
    _validate_candidate_config(guard, candidate_config)
    try:
        result = guard.validate_user_connection(
            candidate, bool(config.get("force_ipv4", True))
        )
    except Exception as exc:
        raise ManagementError(
            "实例校验失败: {}".format(
                guard.compact_error(exc, secrets=(candidate.get("ak"), candidate.get("sk")))
            ),
            502,
        )
    force_save = data.get("force_save", False)
    if not isinstance(force_save, bool):
        raise ManagementError("force_save 必须是布尔值")
    if not result.get("ok") and not force_save:
        raise ManagementError("实例校验未通过，配置尚未保存", 422, result)
    _save_config(guard, candidate_config)
    return {
        "saved": True,
        "index": candidate_index,
        "validation": result,
        "instance": _instance_payload(guard, candidate, candidate_index),
    }


def validate_instance(guard, index):
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    user = users[index]
    try:
        return guard.validate_user_connection(
            user, bool(config.get("force_ipv4", True))
        )
    except Exception as exc:
        raise ManagementError(
            guard.compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            502,
        )


@_config_transaction
def update_instance_logging(guard, index, enabled):
    if not isinstance(enabled, bool):
        raise ManagementError("enabled 必须是布尔值")
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    users[index]["instance_log_enabled"] = enabled
    _save_config(guard, config)
    return {
        "enabled": enabled,
        "instance": _instance_payload(guard, users[index], index),
    }


@_config_transaction
def delete_instance(guard, index, instance_id):
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    current_id = str(users[index].get("instance_id", ""))
    if str(instance_id or "") != current_id:
        raise ManagementError("删除确认信息不匹配", 409)
    deleted = users.pop(index)
    _save_config(guard, config)
    return {"name": deleted.get("name"), "instance_id": current_id}


@_config_transaction
def update_global_settings(guard, data):
    config = guard.load_config()
    mode = str(data.get("notification_mode", config.get("notification_mode", "always")))
    if mode not in ("always", "events", "errors"):
        raise ManagementError("通知模式无效")
    config["interval_seconds"] = _integer(
        data, "interval_seconds", config.get("interval_seconds", 300), 60, 86400
    )
    config["billing_cache_seconds"] = _integer(
        data,
        "billing_cache_seconds",
        config.get("billing_cache_seconds", 3600),
        300,
        86400,
    )
    config["notification_mode"] = mode
    config["force_ipv4"] = _boolean(
        data, "force_ipv4", bool(config.get("force_ipv4", True))
    )
    config["notify_on_daemon_start"] = _boolean(
        data,
        "notify_on_daemon_start",
        bool(config.get("notify_on_daemon_start", False)),
    )
    config["start_wait_seconds"] = _integer(
        data, "start_wait_seconds", config.get("start_wait_seconds", 90), 0, 600
    )
    config["stop_wait_seconds"] = _integer(
        data, "stop_wait_seconds", config.get("stop_wait_seconds", 45), 0, 600
    )
    config["start_poll_seconds"] = _integer(
        data, "start_poll_seconds", config.get("start_poll_seconds", 5), 1, 60
    )
    if "stop_mode" in data:
        config["stop_mode"] = guard.normalize_stop_mode(data.get("stop_mode"))
    watchdog_data = data.get("watchdog", {})
    if not isinstance(watchdog_data, dict):
        raise ManagementError("watchdog 必须是对象")
    current_watchdog = config.get("watchdog", {})
    if not isinstance(current_watchdog, dict):
        current_watchdog = {}
    config["watchdog"] = {
        "enabled": _boolean(
            watchdog_data,
            "enabled",
            bool(current_watchdog.get("enabled", True)),
        ),
        "timeout_seconds": _integer(
            watchdog_data,
            "timeout_seconds",
            current_watchdog.get("timeout_seconds", 600),
            120,
            86400,
        ),
        "failure_threshold": _integer(
            watchdog_data,
            "failure_threshold",
            current_watchdog.get("failure_threshold", 2),
            1,
            10,
        ),
    }
    _save_config(guard, config)
    return management_payload(guard)["settings"]


def refresh_billing(guard):
    try:
        with guard.cycle_lock() as locked:
            if not locked:
                raise ManagementError("检测任务正在运行，请稍后刷新账单", 409)
            result = guard.refresh_billing_cache()
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc), 502)
    if not result.get("ok"):
        raise ManagementError(
            "账单刷新完成，但有 {} 个实例失败".format(result.get("failed", 0)),
            502,
            result,
        )
    return result


@_config_transaction
def update_web_settings(guard, data):
    import web_panel

    config = guard.load_config()
    current = web_panel.get_web_config(config)
    enabled = _boolean(data, "enabled", current["enabled"])
    host = str(data.get("host", current["host"]) or "").strip()
    if host not in ("127.0.0.1", "0.0.0.0"):
        raise ManagementError("网页监听地址无效")
    container = os.environ.get("ALIYUN_GUARD_CONTAINER") == "1"
    container_port = int(
        os.environ.get("ALIYUN_GUARD_CONTAINER_WEB_PORT", "8765")
    )
    requested_port = _integer(data, "port", current["port"], 1024, 65535)
    if container and (host != "0.0.0.0" or requested_port != container_port):
        raise ManagementError(
            "Docker 内网页固定监听 0.0.0.0:{}；外部端口请修改 Compose 映射".format(
                container_port
            ),
            409,
        )
    if (
        host == "0.0.0.0"
        and current["host"] != "0.0.0.0"
        and data.get("confirm_public") is not True
    ):
        raise ManagementError("监听所有网卡需要确认 HTTP 明文传输风险", 409)
    candidate = dict(current)
    candidate.update(
        {
            "enabled": enabled,
            "host": host,
            "port": requested_port,
            "username": _required_text(
                data, "username", current["username"], "网页登录用户名"
            ),
            "cookie_secure": False,
        }
    )
    password = str(data.get("password", "") or "")
    confirmation = str(data.get("password_confirm", "") or "")
    if password or confirmation:
        if password != confirmation:
            raise ManagementError("两次输入的网页登录密码不一致")
        try:
            candidate["password_hash"] = web_panel.hash_password(password)
        except ValueError as exc:
            raise ManagementError(str(exc))
    if enabled and not str(candidate.get("password_hash", "")).strip():
        raise ManagementError("启用网页面板前必须设置登录密码")
    config["web_panel"] = candidate
    _save_config(guard, config)
    persisted = web_panel.get_web_config(guard.load_config())
    if (
        persisted.get("password_hash") != candidate.get("password_hash")
        or (
            password
            and not web_panel.verify_password(
                password, persisted.get("password_hash", "")
            )
        )
    ):
        raise ManagementError("网页密码未能持久保存，请检查配置文件所在磁盘", 500)
    return {
        "enabled": candidate["enabled"],
        "host": candidate["host"],
        "port": candidate["port"],
        "username": candidate["username"],
        "password_configured": bool(candidate.get("password_hash")),
        "restart_required": any(
            candidate.get(field) != current.get(field)
            for field in ("enabled", "host", "port", "username", "password_hash")
        ),
    }


@_config_transaction
def update_telegram_identity(guard, data):
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    token = str(data.get("bot_token", "") or "").strip()
    if token:
        telegram["bot_token"] = token
    if not str(telegram.get("bot_token", "")).strip():
        raise ManagementError("Telegram Bot Token 不能为空")
    telegram["chat_id"] = _required_text(
        data, "chat_id", telegram.get("chat_id"), "Telegram Chat ID"
    )
    telegram["timeout_seconds"] = _integer(
        data, "timeout_seconds", telegram.get("timeout_seconds", 12), 3, 60
    )
    telegram["retries"] = _integer(
        data, "retries", telegram.get("retries", 3), 1, 5
    )
    telegram["control_enabled"] = _boolean(
        data,
        "control_enabled",
        bool(telegram.get("control_enabled", True)),
    )
    if "control_admin_ids" in data:
        try:
            telegram["control_admin_ids"] = guard.normalize_telegram_control_admin_ids(
                data.get("control_admin_ids")
            )
        except Exception as exc:
            raise ManagementError(str(exc))
    _save_config(guard, config)
    return telegram_payload(guard, telegram)


def _telegram_test(
    guard, telegram, force_ipv4=True, install_core=True, latency_attempts=3
):
    try:
        guard.validate_telegram_config(telegram)
        if telegram.get("connection_mode") == "node" and not telegram_proxy.find_sing_box():
            if not install_core:
                raise ManagementError("节点模式需要先安装 sing-box", 409)
            telegram_proxy.install_sing_box()
        if force_ipv4:
            guard.enable_ipv4_only()
        details = {}
        username = guard.test_telegram(
            telegram,
            latency_attempts=max(1, min(5, int(latency_attempts))),
            result_details=details,
        )
        return {
            "username": username,
            "latency_ms": round(float(details.get("latency_ms", 0)), 1),
            "latency_attempts": int(details.get("latency_attempts", 3)),
            "connection": guard.telegram_connection_description(telegram),
        }
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(
            "Telegram 测试失败: {}".format(
                guard.compact_error(exc, secrets=guard.telegram_secrets(telegram))
            ),
            502,
        )


def test_current_telegram(guard):
    config = guard.load_config()
    return _telegram_test(
        guard,
        config.get("telegram", {}),
        bool(config.get("force_ipv4", True)),
    )


def _connection_candidate(guard, data, config):
    telegram = _copy(config.get("telegram", {}))
    mode = str(data.get("connection_mode", "") or "").strip()
    if mode not in CONNECTION_LABELS:
        raise ManagementError("Telegram 连接方式无效")
    telegram["connection_mode"] = mode
    if mode in ("socks5", "http"):
        proxy_url = str(data.get("proxy_url", "") or "").strip()
        if proxy_url:
            telegram["proxy_url"] = proxy_url
    elif mode == "api_proxy":
        api_base_url = str(data.get("api_base_url", "") or "").strip()
        if api_base_url:
            telegram["api_base_url"] = api_base_url.rstrip("/")
    elif mode == "node":
        try:
            index = int(data.get("node_index"))
        except (TypeError, ValueError):
            raise ManagementError("请选择节点")
        nodes = guard.telegram_node_urls(telegram)
        if index < 0 or index >= len(nodes):
            raise ManagementError("节点不存在", 404)
        telegram["node_url"] = nodes[index]
    telegram["node_urls"] = guard.telegram_node_urls(telegram)
    return telegram


@_config_transaction
def configure_telegram_connection(guard, data):
    config = guard.load_config()
    candidate = _connection_candidate(guard, data, config)
    result = _telegram_test(
        guard,
        candidate,
        bool(config.get("force_ipv4", True)),
        bool(data.get("install_core", True)),
    )
    save = data.get("save", True)
    if not isinstance(save, bool):
        raise ManagementError("save 必须是布尔值")
    if save:
        config["telegram"] = candidate
        _save_config(guard, config)
    result["saved"] = save
    result["telegram"] = telegram_payload(guard, candidate)
    return result


@_config_transaction
def add_telegram_node(guard, data):
    node_url = str(data.get("node_url", "") or "").strip()
    if not node_url:
        raise ManagementError("节点或订阅链接不能为空")
    try:
        scheme = urllib.parse.urlsplit(node_url).scheme.lower()
    except ValueError:
        raise ManagementError("节点或订阅链接格式无效")
    if scheme in ("http", "https"):
        return _add_telegram_subscription(guard, data, node_url)
    try:
        description = telegram_proxy.describe_node_link(node_url)
    except telegram_proxy.ProxyError as exc:
        raise ManagementError("节点链接无效: {}".format(exc))
    config = guard.load_config()
    current = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(current)
    if node_url in nodes:
        raise ManagementError("该节点已经保存", 409)
    candidate = _copy(current)
    candidate["node_url"] = node_url
    candidate["node_urls"] = nodes + [node_url]
    candidate["connection_mode"] = "node"
    result = _telegram_test(
        guard,
        candidate,
        bool(config.get("force_ipv4", True)),
        bool(data.get("install_core", True)),
    )
    current["node_urls"] = nodes + [node_url]
    config["telegram"] = current
    _save_config(guard, config)
    telegram_proxy.stop_node_proxy()
    result.update(
        {"saved": True, "description": description, "source": "single"}
    )
    return result


def _add_telegram_subscription(guard, data, subscription_url):
    try:
        subscription_nodes = telegram_proxy.fetch_subscription_nodes(
            subscription_url
        )
    except telegram_proxy.ProxyError as exc:
        raise ManagementError("订阅导入失败: {}".format(exc), 400)
    except Exception as exc:
        guard.LOGGER.warning(
            "Unexpected subscription import error: %s", type(exc).__name__
        )
        raise ManagementError("订阅导入失败: 无法下载或解析订阅", 502)
    config = guard.load_config()
    current = config.setdefault("telegram", {})
    existing_nodes = guard.telegram_node_urls(current)
    merged_nodes = guard.set_telegram_subscription_nodes(
        current, subscription_url, subscription_nodes
    )
    refreshed_at = time.time()
    current["subscription_last_attempt_epoch"] = refreshed_at
    current["subscription_last_refresh_epoch"] = refreshed_at
    config["telegram"] = current
    _save_config(guard, config)
    failures = []
    failed_count = 0
    selected_node = None
    selected_result = None
    for node_url in subscription_nodes:
        candidate = _copy(current)
        candidate["node_url"] = node_url
        candidate["node_urls"] = merged_nodes
        candidate["connection_mode"] = "node"
        candidate["timeout_seconds"] = min(
            8, max(3, int(candidate.get("timeout_seconds", 12)))
        )
        candidate["retries"] = 1
        try:
            selected_result = _telegram_test(
                guard,
                candidate,
                bool(config.get("force_ipv4", True)),
                bool(data.get("install_core", True)),
                latency_attempts=1,
            )
            selected_node = node_url
            break
        except ManagementError as exc:
            failed_count += 1
            if len(failures) < MAX_SUBSCRIPTION_FAILURE_DETAILS:
                failures.append(
                    {
                        "description": _node_description(node_url),
                        "error": str(exc)[:300],
                    }
                )
            telegram_proxy.stop_node_proxy()
    if selected_node is None:
        telegram_proxy.stop_node_proxy()
        tested = len(subscription_nodes)
        current["connection_mode"] = "direct"
        config["telegram"] = current
        _save_config(guard, config)
        notification_sent = False
        notification_error = None
        notification_text = (
            "Telegram 节点订阅降级通知\n"
            "订阅解析到 {} 个节点，但全部检测均无法连接 Telegram。\n"
            "已自动切换为直连；已保存节点未删除。"
        ).format(len(subscription_nodes))
        try:
            guard.send_telegram_message(current, notification_text)
            notification_sent = True
        except Exception as exc:
            notification_error = guard.compact_error(
                exc, secrets=guard.telegram_secrets(current)
            )
            guard.LOGGER.warning(
                "Subscription fallback Telegram notification failed: %s",
                notification_error,
            )
        message = (
            "订阅解析到 {} 个节点，但全数检测的 {} 个节点均无法连接 Telegram；"
            "已自动切换为直连{}".format(
                len(subscription_nodes),
                tested,
                "，并已通过 Telegram Bot 发送通知"
                if notification_sent
                else "，但 Telegram Bot 通知发送失败",
            )
        )
        raise ManagementError(
            message,
            502,
            details={
                "subscription_nodes": len(subscription_nodes),
                "tested_nodes": tested,
                "failed_nodes": failed_count,
                "failures": failures,
                "fallback_connection_mode": "direct",
                "fallback_notification_sent": notification_sent,
                "fallback_notification_error": notification_error,
            },
        )
    current["node_urls"] = merged_nodes
    current["node_url"] = selected_node
    current["connection_mode"] = "node"
    config["telegram"] = current
    _save_config(guard, config)
    imported_count = len(merged_nodes) - len(existing_nodes)
    selected_result.update(
        {
            "saved": True,
            "source": "subscription",
            "subscription_count": len(subscription_nodes),
            "imported_count": imported_count,
            "duplicate_count": len(subscription_nodes) - imported_count,
            "tested_count": failed_count + 1,
            "description": _node_description(selected_node),
            "telegram": telegram_payload(guard, current),
        }
    )
    return selected_result


@_config_transaction
def delete_all_telegram_nodes(guard):
    """Remove every saved Telegram node and its subscription in one call.

    Node deletion used to be one-at-a-time; clearing a long list meant
    clicking through each row. This drops the node list, the subscription and
    its cached import, and falls back to a direct connection when the active
    node was one of them.
    """
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(telegram)
    subscription_nodes = guard.telegram_subscription_node_urls(telegram)
    total = len(nodes)
    active = str(telegram.get("node_url", "") or "").strip()
    was_node_mode = str(telegram.get("connection_mode", "") or "") == "node"

    telegram["node_urls"] = []
    telegram["subscription_node_urls"] = []
    telegram["subscription_url"] = ""
    telegram["subscription_last_refresh_epoch"] = 0
    telegram["subscription_last_attempt_epoch"] = 0
    telegram["node_url"] = ""
    if was_node_mode:
        telegram["connection_mode"] = "direct"
    _save_config(guard, config)
    if was_node_mode or active:
        telegram_proxy.stop_node_proxy()
    return {
        "deleted_nodes": total,
        "deleted_subscription_nodes": len(subscription_nodes),
        "connection_mode": str(telegram.get("connection_mode", "direct")),
        "was_node_mode": was_node_mode,
    }


def telegram_node_action(guard, index, action):
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(telegram)
    if index < 0 or index >= len(nodes):
        raise ManagementError("节点不存在", 404)
    node_url = nodes[index]
    if action == "delete":
        remaining = [value for value in nodes if value != node_url]
        telegram["node_urls"] = remaining
        subscription_nodes = [
            value
            for value in guard.telegram_subscription_node_urls(telegram)
            if value != node_url
        ]
        telegram["subscription_node_urls"] = subscription_nodes
        if not subscription_nodes:
            telegram["subscription_url"] = ""
            telegram["subscription_last_refresh_epoch"] = 0
            telegram["subscription_last_attempt_epoch"] = 0
        if str(telegram.get("node_url", "")) == node_url:
            telegram["node_url"] = ""
            telegram["connection_mode"] = "direct"
        _save_config(guard, config)
        telegram_proxy.stop_node_proxy()
        return {"deleted": _node_description(node_url)}
    if action not in ("test", "select"):
        raise ManagementError("节点操作无效")
    candidate = _copy(telegram)
    candidate["node_url"] = node_url
    candidate["connection_mode"] = "node"
    result = _telegram_test(
        guard, candidate, bool(config.get("force_ipv4", True)), True
    )
    if action == "select":
        config["telegram"] = candidate
        _save_config(guard, config)
        result["saved"] = True
    else:
        result["saved"] = False
        telegram_proxy.stop_node_proxy()
    return result


def check_update():
    try:
        import manager

        remote = manager.check_for_github_update()
    except Exception as exc:
        raise ManagementError("无法检查 GitHub 更新: {}".format(exc), 502)
    return {
        "current_version": manager.APP_VERSION,
        "available": bool(remote and remote.get("available")),
        "latest_version": remote.get("version") if remote else None,
        "deployment": "docker"
        if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1"
        else "native",
    }


def _update_paths():
    log_dir = APP_DIR / "logs"
    return log_dir / UPDATE_LOG_NAME, log_dir / UPDATE_STATE_NAME


def _write_update_state(data):
    _log_path, state_path = _update_paths()
    state_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = state_path.with_name(state_path.name + ".tmp")
    temporary.write_text(
        json.dumps(data, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )
    os.chmod(temporary, 0o600)
    os.replace(str(temporary), str(state_path))


def _read_update_state():
    _log_path, state_path = _update_paths()
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _prepare_update_tracking(target_version=None, backend=""):
    log_path, _state_path = _update_paths()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.write_text("网页更新任务已启动。\n", encoding="utf-8")
    os.chmod(log_path, 0o600)
    version = str(target_version or "").strip()
    if len(version) > 32 or any(
        character not in "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"
        for character in version
    ):
        version = ""
    state = {
        "status": "running",
        "started_at": int(time.time()),
        "target_version": version or None,
        "backend": str(backend or ""),
        "job": None,
    }
    _write_update_state(state)
    return state


def _update_log_text(limit=262144):
    log_path, _state_path = _update_paths()
    try:
        with log_path.open("rb") as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - int(limit)), os.SEEK_SET)
            return handle.read().decode("utf-8", "replace")
    except OSError:
        return ""


def update_progress():
    state = _read_update_state()
    text = _update_log_text()
    if not state and not text:
        return {
            "status": "idle",
            "progress": 0,
            "message": "尚未启动更新",
            "target_version": None,
        }

    stages = [
        ("网页更新任务已启动", 3, "正在启动更新任务"),
        ("正在下载更新和校验文件", 12, "正在下载正式版文件"),
        ("SHA-256 校验通过", 25, "文件校验通过"),
        ("[1/6]", 35, "正在检查系统依赖"),
        ("[2/6]", 48, "正在更新 Python 环境"),
        ("[3/6]", 62, "正在写入程序文件"),
        ("[4/6]", 74, "正在恢复本机配置"),
        ("[5/6]", 86, "正在重启后台服务"),
        ("[6/6]", 95, "正在验证更新结果"),
        ("安装完成。", 98, "程序文件已安装"),
    ]
    progress = 0
    message = "等待更新进程输出"
    for marker, value, label in stages:
        if marker in text and value >= progress:
            progress = value
            message = label

    exit_code = None
    if UPDATE_EXIT_MARKER in text:
        tail = text.rsplit(UPDATE_EXIT_MARKER, 1)[-1].splitlines()[0].strip()
        try:
            exit_code = int(tail)
        except ValueError:
            exit_code = None
    success = "GitHub 最新版本已安装，后台服务已重启" in text or exit_code == 0
    started_at = int(state.get("started_at", 0) or 0)
    timed_out = bool(started_at and time.time() - started_at > 3600)
    failure = (
        state.get("status") == "error"
        or timed_out
        or exit_code not in (None, 0)
        or any(
            marker in text
            for marker in (
                "更新下载失败:",
                "执行更新失败:",
                "更新安装器退出码:",
                "错误:",
            )
        )
    )
    if success:
        status = "success"
        progress = 100
        message = "更新完成，后台服务已重新加载"
    elif failure:
        status = "error"
        message = "更新失败，请查看 web-update.log"
    else:
        status = "running"

    return {
        "status": status,
        "progress": max(0, min(100, int(progress))),
        "message": message,
        "target_version": state.get("target_version"),
        "started_at": state.get("started_at"),
        "job": state.get("job"),
    }


def detached_process(command, log_name):
    log_path = APP_DIR / "logs" / log_name
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_handle = log_path.open("ab", buffering=0)
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=log_handle,
            stderr=subprocess.STDOUT,
            close_fds=True,
            start_new_session=True,
        )
    except Exception:
        raise
    finally:
        log_handle.close()
    return process.pid


def _update_wrapper_command(command, log_path):
    shell_command = (
        'log_path=$1; shift; "$@" >>"$log_path" 2>&1; '
        'rc=$?; printf "\\n{}%s\\n" "$rc" >>"$log_path"; exit "$rc"'
    ).format(UPDATE_EXIT_MARKER)
    return [
        "/bin/sh",
        "-c",
        shell_command,
        "aliyun-guard-update",
        str(log_path),
        *command,
    ]


def systemd_update_process(command, log_name):
    systemd_run = shutil.which("systemd-run")
    if not systemd_run:
        raise ManagementError(
            "当前 systemd 环境缺少 systemd-run，无法从网页安全更新；"
            "请通过 SSH 执行 aliyun-guard update",
            500,
        )
    log_path = APP_DIR / "logs" / log_name
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.touch(mode=0o600, exist_ok=True)
    os.chmod(log_path, 0o600)
    unit = "aliyun-guard-update-{}-{}".format(os.getpid(), int(time.time() * 1000))
    launcher = [
        systemd_run,
        "--quiet",
        "--no-block",
        "--property=StandardInput=null",
        "--unit={}".format(unit),
        *_update_wrapper_command(command, log_path),
    ]
    try:
        result = subprocess.run(
            launcher,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=10,
            check=False,
        )
    except Exception as exc:
        raise ManagementError("启动独立更新服务失败: {}".format(exc), 500)
    if result.returncode != 0:
        detail = str(result.stdout or "systemd-run 返回错误").strip()
        raise ManagementError("启动独立更新服务失败: {}".format(detail), 500)
    return unit


def service_command(action):
    if action != "restart":
        raise ManagementError("服务操作无效")
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        try:
            return detached_process(
                ["/bin/sh", "-c", "sleep 1; kill -TERM 1"],
                "web-service.log",
            )
        except Exception as exc:
            raise ManagementError("容器重启请求失败: {}".format(exc), 500)
    control = APP_DIR / "control.sh"
    if not control.exists():
        raise ManagementError("控制脚本不存在", 500)
    try:
        return detached_process([str(control), action], "web-service.log")
    except Exception as exc:
        raise ManagementError("服务重启失败: {}".format(exc), 500)


def install_update(target_version=None):
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        raise ManagementError(
            "Docker 部署请在宿主机执行 git pull && docker compose up -d --build",
            409,
        )
    manager_path = APP_DIR / "manager.py"
    if not manager_path.exists():
        raise ManagementError("更新程序不存在", 500)
    if update_progress().get("status") == "running":
        raise ManagementError("已有更新任务正在运行，请等待当前任务完成", 409)
    command = [sys.executable, "-u", str(manager_path), "update", "--yes"]
    backend_path = APP_DIR / "service_backend"
    try:
        backend = backend_path.read_text(encoding="utf-8").strip().lower()
    except OSError:
        backend = ""
    state = _prepare_update_tracking(target_version=target_version, backend=backend)
    try:
        if backend == "systemd":
            job = systemd_update_process(command, UPDATE_LOG_NAME)
        else:
            log_path, _state_path = _update_paths()
            job = detached_process(
                _update_wrapper_command(command, log_path), UPDATE_LOG_NAME
            )
        state["job"] = str(job)
        _write_update_state(state)
        return job
    except ManagementError as exc:
        state["status"] = "error"
        state["message"] = str(exc)
        _write_update_state(state)
        raise
    except Exception as exc:
        state["status"] = "error"
        state["message"] = str(exc)
        _write_update_state(state)
        raise ManagementError("启动更新失败: {}".format(exc), 500)
__AG_WEB_ACTIONS_PY_EOF__
    cat > "$APP_DIR/web_panel.py" <<'__AG_WEB_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Authenticated web control panel for Aliyun Guard."""

import argparse
import contextlib
import datetime as dt
import hashlib
import hmac
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.parse

import web_actions
import cdt_actions

try:
    import fcntl
except ImportError:  # pragma: no cover - cron supervision runs on Linux
    fcntl = None


APP_VERSION = "1.8.6"
APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
HTML_FILE = APP_DIR / "web_panel.html"
CDT_HTML_FILE = APP_DIR / "web_panel_cdt.html"
CDT_CSS_FILE = APP_DIR / "web_panel_cdt.css"
CDT_JS_FILE = APP_DIR / "web_panel_cdt.js"
STATIC_TYPES = {
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
}
PID_FILE = APP_DIR / "web-panel.pid"
SUPERVISOR_LOCK_FILE = APP_DIR / "web-panel-supervisor.lock"
DISABLED_FILE = APP_DIR / "disabled"
BACKEND_FILE = APP_DIR / "service_backend"
MAX_BODY_BYTES = 128 * 1024 * 1024
MAX_REQUEST_THREADS = 32
REQUEST_SOCKET_TIMEOUT_SECONDS = 15
SESSION_SECONDS = 12 * 60 * 60
PASSWORD_ITERATIONS = 260000

DEFAULT_WEB_CONFIG = {
    "enabled": False,
    "host": "127.0.0.1",
    "port": 8765,
    "username": "admin",
    "password_hash": "",
    "cookie_secure": False,
}


class WebPanelError(RuntimeError):
    def __init__(self, message, status=400, details=None):
        super().__init__(message)
        self.status = status
        self.details = details


def hash_password(password, iterations=PASSWORD_ITERATIONS):
    password = str(password or "")
    if len(password) < 8:
        raise ValueError("网页面板密码至少需要 8 个字符")
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac(
        "sha256", password.encode("utf-8"), salt, int(iterations)
    )
    return "pbkdf2_sha256${}${}${}".format(
        int(iterations), salt.hex(), digest.hex()
    )


def verify_password(password, encoded):
    try:
        algorithm, iterations, salt_hex, expected_hex = str(encoded).split("$", 3)
        if algorithm != "pbkdf2_sha256":
            return False
        salt = bytes.fromhex(salt_hex)
        expected = bytes.fromhex(expected_hex)
        actual = hashlib.pbkdf2_hmac(
            "sha256", str(password or "").encode("utf-8"), salt, int(iterations)
        )
        return hmac.compare_digest(actual, expected)
    except (TypeError, ValueError):
        return False


def get_web_config(config):
    result = dict(DEFAULT_WEB_CONFIG)
    configured = config.get("web_panel", {}) if isinstance(config, dict) else {}
    if isinstance(configured, dict):
        result.update(configured)
    result["enabled"] = bool(result.get("enabled", False))
    result["host"] = str(result.get("host", "127.0.0.1") or "127.0.0.1").strip()
    result["username"] = str(result.get("username", "admin") or "admin").strip()
    result["password_hash"] = str(result.get("password_hash", "") or "")
    result["cookie_secure"] = bool(result.get("cookie_secure", False))
    try:
        result["port"] = int(result.get("port", 8765))
    except (TypeError, ValueError):
        result["port"] = 0
    return result


def validate_web_config(config):
    web = get_web_config(config)
    if web["host"] not in ("127.0.0.1", "0.0.0.0"):
        raise WebPanelError("网页面板监听地址只能是 127.0.0.1 或 0.0.0.0")
    if web["port"] < 1024 or web["port"] > 65535:
        raise WebPanelError("网页面板端口必须在 1024 到 65535 之间")
    if not web["username"] or len(web["username"]) > 64:
        raise WebPanelError("网页面板用户名不能为空且不能超过 64 个字符")
    if web["enabled"]:
        if not web["password_hash"] or not web["password_hash"].startswith(
            "pbkdf2_sha256$"
        ):
            raise WebPanelError("网页面板尚未设置有效登录密码")
    return web


def _usable_ipv4(value):
    try:
        address = ipaddress.ip_address(str(value or ""))
    except ValueError:
        return False
    return (
        isinstance(address, ipaddress.IPv4Address)
        and not address.is_loopback
        and not address.is_unspecified
        and not address.is_link_local
        and not address.is_multicast
    )


def detect_primary_ipv4():
    for destination in (("1.1.1.1", 80), ("8.8.8.8", 80)):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as connection:
                connection.connect(destination)
                candidate = connection.getsockname()[0]
            if _usable_ipv4(candidate):
                return candidate
        except OSError:
            continue
    try:
        addresses = socket.getaddrinfo(
            socket.gethostname(), None, socket.AF_INET, socket.SOCK_DGRAM
        )
    except OSError:
        addresses = []
    for address in addresses:
        candidate = address[4][0]
        if _usable_ipv4(candidate):
            return candidate
    return ""


def container_public_ipv4():
    candidate = str(os.environ.get("ALIYUN_GUARD_PUBLIC_IP", "") or "").strip()
    return candidate if _usable_ipv4(candidate) else ""


def container_public_web_port(default):
    try:
        port = int(os.environ.get("ALIYUN_GUARD_PUBLIC_WEB_PORT", default))
    except (TypeError, ValueError):
        return int(default)
    return port if 1 <= port <= 65535 else int(default)


def container_host_bind_ip():
    candidate = str(
        os.environ.get("ALIYUN_GUARD_HOST_BIND_IP", "0.0.0.0") or "0.0.0.0"
    ).strip()
    if candidate == "127.0.0.1":
        return candidate
    return candidate if _usable_ipv4(candidate) else "0.0.0.0"


def browser_access_url(web, local_ip=None):
    host = str(web.get("host", "127.0.0.1"))
    port = int(web.get("port", 8765))
    if host == "0.0.0.0":
        if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
            bind_ip = container_host_bind_ip()
            if bind_ip == "127.0.0.1":
                host = bind_ip
            elif bind_ip != "0.0.0.0":
                host = bind_ip
            else:
                host = container_public_ipv4() or "服务器公网IP"
            port = container_public_web_port(port)
        else:
            host = detect_primary_ipv4() if local_ip is None else local_ip
            host = host or "服务器IP"
    return "http://{}:{}".format(host, port)


def service_backend():
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        return "docker"
    try:
        value = BACKEND_FILE.read_text(encoding="utf-8").strip()
    except OSError:
        value = "unknown"
    return value or "unknown"


def _safe_instances(state):
    instances = state.get("instances", {}) if isinstance(state, dict) else {}
    return instances if isinstance(instances, dict) else {}


def _safe_history(state):
    history = state.get("history", []) if isinstance(state, dict) else []
    return history if isinstance(history, list) else []


def dashboard_payload(guard, config=None, state=None, job=None):
    config = config or guard.load_config()
    state = state or guard.load_state()
    now = dt.datetime.now().astimezone()
    states = _safe_instances(state)
    history = _safe_history(state)
    users = []
    for index, user in enumerate(config.get("users", [])):
        instance_id = str(user.get("instance_id", ""))
        current = states.get(instance_id, {})
        if not isinstance(current, dict):
            current = {}
        billing = guard.get_billing_config(user)
        schedule = guard.get_schedule_config(user)
        next_event = guard.next_schedule_event(user, now) if schedule["enabled"] else None
        points = []
        for sample in history[-96:]:
            if not isinstance(sample, dict):
                continue
            values = sample.get("instances", {})
            value = values.get(instance_id, {}) if isinstance(values, dict) else {}
            if isinstance(value, dict) and value.get("traffic_gb") is not None:
                points.append(
                    {
                        "at": sample.get("at"),
                        "value": value.get("traffic_gb"),
                        "status": value.get("status_after") or value.get("status"),
                        "status_before": value.get("status_before"),
                        "action": value.get("action", "none"),
                        "action_performed": bool(
                            value.get("action_performed", False)
                        ),
                        "message": value.get("message", ""),
                        "level": value.get("level", "unknown"),
                    }
                )
        traffic = current.get("traffic_gb")
        limit = float(user.get("traffic_limit_gb", 0) or 0)
        percent = None
        if traffic is not None and limit > 0:
            percent = round((float(traffic) / limit) * 100.0, 2)
        users.append(
            {
                "index": index,
                "name": str(user.get("name") or instance_id),
                "instance_id": instance_id,
                "region": str(user.get("region", "")),
                "paused": bool(user.get("paused", False)),
                "actions_enabled": bool(user.get("actions_enabled", True)),
                "instance_log_enabled": bool(
                    user.get("instance_log_enabled", False)
                ),
                "stop_mode": guard.get_stop_mode(user, config),
                "traffic_gb": traffic,
                "traffic_limit_gb": limit,
                "traffic_percent": percent,
                "status": current.get("status_after") or "Unknown",
                "level": current.get("level") or "unknown",
                "message": current.get("message") or "尚未完成检测",
                "checked_at": current.get("checked_at"),
                "bill_amount": current.get("bill_amount"),
                "bill_currency": current.get("bill_currency"),
                "bill_error": current.get("bill_error"),
                "bill_checked_at": current.get("bill_checked_at"),
                "bill_from_cache": bool(current.get("bill_from_cache", False)),
                "bill_symbol": str(billing.get("currency_symbol", "")),
                "billing_enabled": bool(billing.get("enabled", True)),
                "schedule": {
                    "enabled": schedule["enabled"],
                    "start_time": schedule["start_time"],
                    "stop_time": schedule["stop_time"],
                    "target": guard.schedule_target(user, now)
                    if schedule["enabled"]
                    else None,
                    "next_at": next_event[0].isoformat(timespec="minutes")
                    if next_event
                    else None,
                    "next_action": next_event[1] if next_event else None,
                },
                "history": points,
            }
        )
    finished = state.get("last_cycle_finished_at")
    stale = True
    if finished:
        try:
            age = now.timestamp() - dt.datetime.fromisoformat(finished).timestamp()
            stale = age > max(180, int(config.get("interval_seconds", 300)) * 2)
        except (TypeError, ValueError):
            pass
    web = get_web_config(config)
    next_cdt_reset = guard.next_cdt_reset_at(now)
    return {
        "version": APP_VERSION,
        "now": now.isoformat(timespec="seconds"),
        "cdt_reset": {
            "next_at": next_cdt_reset.isoformat(timespec="seconds"),
            "timezone": "UTC+8",
        },
        "users": users,
        "service": {
            "cycle_count": int(state.get("cycle_count", 0) or 0),
            "last_finished_at": finished,
            "last_ok": bool(state.get("last_cycle_ok", False)),
            "last_error_count": int(state.get("last_cycle_error_count", 0) or 0),
            "telegram_error": state.get("telegram_error"),
            "stale": stale,
        },
        "settings": {
            "interval_seconds": int(config.get("interval_seconds", 300)),
            "notification_mode": str(config.get("notification_mode", "always")),
            "force_ipv4": bool(config.get("force_ipv4", True)),
            "web_host": web["host"],
            "web_port": web["port"],
        },
        "job": dict(job or {}),
    }


def management_payload(guard):
    payload = web_actions.management_payload(guard, service_backend())
    payload["version"] = APP_VERSION
    web = payload["web"]
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        bind_ip = container_host_bind_ip()
        web["local_ip"] = (
            bind_ip if bind_ip != "0.0.0.0" else container_public_ipv4()
        )
    else:
        web["local_ip"] = detect_primary_ipv4()
    web["browser_url"] = browser_access_url(web, web["local_ip"])
    web["http_warning"] = web["host"] == "0.0.0.0"
    return payload


def _json_safe(value):
    """Convert datetimes (and anything else json cannot encode) to text.

    The CDT scheduling reply carries plan anchors as datetimes; without this
    the whole response would fail to serialise and surface as a 500.
    """
    if isinstance(value, dict):
        return {str(key): _json_safe(item) for key, item in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_json_safe(item) for item in value]
    if isinstance(value, dt.datetime):
        return value.isoformat(timespec="seconds")
    if isinstance(value, dt.date):
        return value.isoformat()
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    return str(value)


def _read_recent_log_path(path, limit):
    if not path.exists():
        return []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            lines = handle.readlines()
    except OSError as exc:
        raise WebPanelError("无法读取日志: {}".format(exc), 500)
    return [line.rstrip("\r\n") for line in lines[-limit:]]


def logs_payload(guard, limit=200, instance_index=None):
    try:
        limit = max(20, min(500, int(limit)))
    except (TypeError, ValueError):
        raise WebPanelError("日志行数必须是整数")
    if instance_index in (None, "", "system"):
        return {
            "lines": _read_recent_log_path(Path(guard.LOG_FILE), limit),
            "source": "system",
            "name": "系统总日志",
            "instance_id": None,
            "index": None,
            "enabled": True,
            "toggle_available": False,
        }
    try:
        index = int(instance_index)
    except (TypeError, ValueError):
        raise WebPanelError("实例日志序号无效")
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise WebPanelError("实例不存在", 404)
    user = users[index]
    return {
        "lines": _read_recent_log_path(guard.instance_log_path(user), limit),
        "source": "instance",
        "name": str(user.get("name") or user.get("instance_id")),
        "instance_id": str(user.get("instance_id", "")),
        "index": index,
        "enabled": guard.instance_log_enabled(user),
        "toggle_available": True,
    }


def save_config(guard, config):
    guard.validate_config(config)
    validate_web_config(config)
    guard.atomic_write_json(guard.CONFIG_FILE, config, mode=0o600)


@web_actions._config_transaction
def update_schedule(guard, index, data):
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise WebPanelError("实例不存在", 404)
    enabled = data.get("enabled")
    if not isinstance(enabled, bool):
        raise WebPanelError("enabled 必须是布尔值")
    current = guard.get_schedule_config(users[index])
    start_time = guard.normalize_schedule_time(
        data.get("start_time", current["start_time"]), "开机时间"
    )
    stop_time = guard.normalize_schedule_time(
        data.get("stop_time", current["stop_time"]), "关机时间"
    )
    if enabled and start_time == stop_time:
        raise WebPanelError("开机时间和关机时间不能相同")
    users[index]["schedule"] = {
        "enabled": enabled,
        "start_time": start_time,
        "stop_time": stop_time,
    }
    save_config(guard, config)
    return users[index]["schedule"]


@web_actions._config_transaction
def update_pause(guard, index, paused):
    if not isinstance(paused, bool):
        raise WebPanelError("paused 必须是布尔值")
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise WebPanelError("实例不存在", 404)
    users[index]["paused"] = paused
    save_config(guard, config)
    return paused


def _set_instance_monitor_state(guard, user, paused):
    """Persist the monitor state coupled to a manual power operation."""
    instance_id = str(user.get("instance_id", ""))
    region = str(user.get("region", ""))
    with guard.config_lock():
        latest_config = guard.load_config()
        latest_user = next(
            (
                item
                for item in latest_config.get("users", [])
                if str(item.get("instance_id", "")) == instance_id
                and str(item.get("region", "")) == region
            ),
            None,
        )
        if latest_user is None:
            raise WebPanelError("实例配置已经变化，请重新操作", 409)
        changed = bool(latest_user.get("paused", False)) != bool(paused)
        latest_user["paused"] = bool(paused)
        if changed:
            guard.validate_config(latest_config)
            guard.atomic_write_json(
                guard.CONFIG_FILE, latest_config, mode=0o600
            )
        user["paused"] = bool(paused)
        return changed


@web_actions._config_transaction
def update_settings(guard, data):
    config = guard.load_config()
    try:
        interval = int(data.get("interval_seconds"))
    except (TypeError, ValueError):
        raise WebPanelError("检测间隔必须是整数")
    if interval < 60 or interval > 86400:
        raise WebPanelError("检测间隔必须在 60 到 86400 秒之间")
    mode = str(data.get("notification_mode", ""))
    if mode not in ("always", "events", "errors"):
        raise WebPanelError("通知模式无效")
    config["interval_seconds"] = interval
    config["notification_mode"] = mode
    save_config(guard, config)
    return {"interval_seconds": interval, "notification_mode": mode}


def _write_manual_instance_log(
    guard,
    user,
    action,
    before=None,
    after=None,
    traffic=None,
    performed=False,
    message="",
    errors=None,
    level="error",
    source="网页",
):
    guard.write_instance_log(
        user,
        {
            "name": str(user.get("name") or user.get("instance_id")),
            "instance_id": str(user.get("instance_id", "")),
            "traffic_gb": traffic,
            "limit_gb": float(user.get("traffic_limit_gb", 0) or 0),
            "status_before": before,
            "status_after": after or before,
            "billing_enabled": bool(
                guard.get_billing_config(user).get("enabled", True)
            ),
            "billing_checked": False,
            "action": "manual_{}".format(action),
            "action_performed": performed,
            "level": level,
            "message": message,
            "errors": list(errors or []),
        },
        event="{}手动{}".format(source, "开机" if action == "start" else "关机"),
    )


def control_instance(
    guard,
    index,
    action,
    source="网页控制台",
    notify=True,
    allow_threshold_override=False,
    pause_on_threshold_override=False,
):
    if action not in ("start", "stop"):
        raise WebPanelError("开关机动作无效")
    with guard.cycle_lock() as locked:
        if not locked:
            raise WebPanelError("检测任务正在运行，请稍后再试", 409)
        config = guard.load_config()
        users = config.get("users", [])
        if index < 0 or index >= len(users):
            raise WebPanelError("实例不存在", 404)
        user = users[index]
        name = str(user.get("name") or user.get("instance_id"))
        secrets_to_hide = (user.get("ak"), user.get("sk"))
        before = None
        after = None
        traffic = None
        performed = False
        poll_error = None
        threshold_overridden = False
        monitor_paused = False
        monitor_resumed = False
        try:
            before = guard.query_instance_status(user)
            if action == "start":
                traffic = guard.query_cdt_traffic_gb(user)
                limit = float(user.get("traffic_limit_gb", 0) or 0)
                if traffic >= limit:
                    if not allow_threshold_override:
                        raise WebPanelError(
                            "当前 CDT 流量 {:.2f} GB 已达到 {:.2f} GB 阈值，请二次确认后强制开机".format(
                                traffic, limit
                            ),
                            409,
                            details={
                                "reason": "threshold",
                                "traffic_gb": round(traffic, 2),
                                "limit_gb": limit,
                                "instance_id": str(user.get("instance_id", "")),
                                "name": name,
                            },
                        )
                    threshold_overridden = True
                if threshold_overridden and pause_on_threshold_override:
                    _set_instance_monitor_state(guard, user, True)
                    monitor_paused = True
                if before != "Running":
                    guard.start_instance(user)
                    performed = True
                    if not threshold_overridden:
                        monitor_resumed = _set_instance_monitor_state(
                            guard, user, False
                        )
                    after, poll_error = guard.wait_for_status(
                        user,
                        "Running",
                        int(config.get("start_wait_seconds", 90)),
                        int(config.get("start_poll_seconds", 5)),
                    )
                else:
                    after = before
                    if not threshold_overridden:
                        monitor_resumed = _set_instance_monitor_state(
                            guard, user, False
                        )
            elif before != "Stopped":
                guard.stop_instance(user, guard.get_stop_mode(user, config))
                performed = True
                monitor_paused = _set_instance_monitor_state(
                    guard, user, True
                )
                after, poll_error = guard.wait_for_status(
                    user,
                    "Stopped",
                    int(config.get("stop_wait_seconds", 45)),
                    int(config.get("start_poll_seconds", 5)),
                )
            else:
                after = before
                monitor_paused = _set_instance_monitor_state(
                    guard, user, True
                )
        except WebPanelError as exc:
            message = "{}手动{}未执行: {}".format(
                source, "开机" if action == "start" else "关机", exc
            )
            _write_manual_instance_log(
                guard,
                user,
                action,
                before=before,
                after=after,
                traffic=traffic,
                performed=performed,
                message=message,
                errors=[str(exc)],
                source="网页" if source == "网页控制台" else source,
            )
            raise
        except Exception as exc:
            error = guard.compact_error(exc, secrets=secrets_to_hide)
            message = "实例{}失败: {}".format(
                "开机" if action == "start" else "关机", error
            )
            if monitor_paused:
                message += "；该实例监控已自动暂停，请处理后按需恢复"
            elif monitor_resumed:
                message += "；该实例监控已自动恢复"
            _write_manual_instance_log(
                guard,
                user,
                action,
                before=before,
                after=after,
                traffic=traffic,
                performed=performed,
                message=message,
                errors=[error],
                source="网页" if source == "网页控制台" else source,
            )
            raise WebPanelError(message, 502)

        message = "{}手动{}\n实例: {} ({})\n状态: {} -> {}".format(
            source,
            "开机" if action == "start" else "关机",
            name,
            user.get("instance_id"),
            before,
            after or "Unknown",
        )
        if poll_error:
            message += "\n状态复查: {}".format(poll_error)
        if monitor_paused:
            if threshold_overridden:
                message += "\n监控: 已自动暂停（流量阈值强制开机）"
            else:
                message += "\n监控: 已自动暂停（手动关机后不会被自动开机）"
        elif monitor_resumed:
            message += "\n监控: 已自动恢复"
        notify_error = None
        if notify:
            try:
                guard.send_telegram_message(config.get("telegram", {}), message)
            except Exception as exc:
                notify_error = guard.compact_error(
                    exc, secrets=guard.telegram_secrets(config.get("telegram", {}))
                )
        log_errors = []
        if poll_error:
            log_errors.append("ECS 状态复查失败: {}".format(poll_error))
        if notify_error:
            log_errors.append("Telegram 通知失败: {}".format(notify_error))
        level = "warning" if log_errors else ("action" if performed else "ok")
        checked_at = dt.datetime.now().astimezone().isoformat(timespec="seconds")
        state = guard.load_state()
        instances = state.setdefault("instances", {})
        previous = instances.get(str(user.get("instance_id", "")), {})
        if not isinstance(previous, dict):
            previous = {}
        if traffic is None:
            traffic = previous.get("traffic_gb")
        _write_manual_instance_log(
            guard,
            user,
            action,
            before=before,
            after=after,
            traffic=traffic,
            performed=performed,
            message=message,
            errors=log_errors,
            level=level,
            source="网页" if source == "网页控制台" else source,
        )
        instances[str(user.get("instance_id", ""))] = dict(
            previous,
            name=name,
            traffic_gb=traffic,
            status_after=after or before or "Unknown",
            level=level,
            message=message.replace("\n", "；"),
            checked_at=checked_at,
        )
        history = state.get("history", [])
        if not isinstance(history, list):
            history = []
        history.append(
            {
                "at": checked_at,
                "instances": {
                    str(user.get("instance_id", "")): {
                        "traffic_gb": traffic,
                        "status": after or before or "Unknown",
                        "status_before": before,
                        "status_after": after or before or "Unknown",
                        "action": "manual_{}".format(action),
                        "action_performed": performed,
                        "message": message.replace("\n", "；"),
                        "level": level,
                    }
                },
            }
        )
        state["history"] = history[-576:]
        guard.save_state(state)
        return {
            "before": before,
            "after": after or "Unknown",
            "message": message,
            "notification_error": notify_error,
            "threshold_overridden": threshold_overridden,
            "monitor_paused": monitor_paused,
            "monitor_resumed": monitor_resumed,
        }


class PanelServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def __init__(self, address, handler, guard, config, html):
        super().__init__(address, handler)
        self.guard = guard
        self.initial_config = config
        self.html = html
        self.sessions = {}
        self.session_lock = threading.Lock()
        self.login_attempts = {}
        self.login_attempt_lock = threading.Lock()
        self.mutation_lock = threading.RLock()
        self.request_slots = threading.BoundedSemaphore(MAX_REQUEST_THREADS)
        self.job_lock = threading.Lock()
        self.job = {"running": False, "started_at": None, "finished_at": None, "error": None}

    def process_request(self, request, client_address):
        if not self.request_slots.acquire(False):
            try:
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\n"
                    b"Connection: close\r\nContent-Length: 0\r\n\r\n"
                )
            except OSError:
                pass
            self.shutdown_request(request)
            return
        request.settimeout(REQUEST_SOCKET_TIMEOUT_SECONDS)
        try:
            super().process_request(request, client_address)
        except Exception:
            self.request_slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.request_slots.release()

    def delayed_restart(self, delay=0.6):
        def restart():
            try:
                web_actions.service_command("restart")
            except Exception as exc:
                try:
                    self.guard.LOGGER.error("Web requested restart failed: %s", exc)
                except Exception:
                    pass

        timer = threading.Timer(delay, restart)
        timer.daemon = True
        timer.start()

    def create_session(self):
        session_id = secrets.token_urlsafe(32)
        now = time.time()
        data = {
            "csrf": secrets.token_urlsafe(24),
            "expires": now + SESSION_SECONDS,
        }
        with self.session_lock:
            self.sessions = {
                key: value
                for key, value in self.sessions.items()
                if value.get("expires", 0) >= now
            }
            self.sessions[session_id] = data
        return session_id, data

    def get_session(self, session_id):
        if not session_id:
            return None
        with self.session_lock:
            data = self.sessions.get(session_id)
            if not data:
                return None
            if data["expires"] < time.time():
                self.sessions.pop(session_id, None)
                return None
            data["expires"] = time.time() + SESSION_SECONDS
            return dict(data)

    def delete_session(self, session_id):
        with self.session_lock:
            self.sessions.pop(session_id, None)

    def login_allowed(self, address):
        now = time.time()
        with self.login_attempt_lock:
            attempts = [
                value
                for value in self.login_attempts.get(address, [])
                if now - value < 300
            ]
            self.login_attempts[address] = attempts
            return len(attempts) < 5

    def record_login_failure(self, address):
        with self.login_attempt_lock:
            self.login_attempts.setdefault(address, []).append(time.time())

    def clear_login_failures(self, address):
        with self.login_attempt_lock:
            self.login_attempts.pop(address, None)

    def start_cycle_job(self, dry_run=False):
        if not isinstance(dry_run, bool):
            raise WebPanelError("dry_run 必须是布尔值")
        with self.job_lock:
            if self.job.get("running"):
                raise WebPanelError("检测任务已经在运行", 409)
            self.job = {
                "running": True,
                "started_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                "finished_at": None,
                "error": None,
                "dry_run": dry_run,
            }

        def worker():
            error = None
            try:
                with self.guard.cycle_lock() as locked:
                    if not locked:
                        raise WebPanelError("其他检测任务正在运行", 409)
                    self.guard.run_cycle(dry_run=dry_run)
            except Exception as exc:
                error = self.guard.compact_error(exc)
            with self.job_lock:
                self.job["running"] = False
                self.job["finished_at"] = dt.datetime.now().astimezone().isoformat(
                    timespec="seconds"
                )
                self.job["error"] = error

        threading.Thread(target=worker, name="aliyun-guard-web-cycle", daemon=True).start()
        return dict(self.job)

    def start_billing_job(self):
        with self.job_lock:
            if self.job.get("running"):
                raise WebPanelError("已有后台任务正在运行", 409)
            self.job = {
                "running": True,
                "started_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                "finished_at": None,
                "error": None,
                "type": "billing",
            }

        def worker():
            error = None
            result = None
            try:
                result = web_actions.refresh_billing(self.guard)
            except Exception as exc:
                error = self.guard.compact_error(exc)
            with self.job_lock:
                self.job["running"] = False
                self.job["finished_at"] = dt.datetime.now().astimezone().isoformat(
                    timespec="seconds"
                )
                self.job["error"] = error
                self.job["result"] = result

        threading.Thread(
            target=worker, name="aliyun-guard-web-billing", daemon=True
        ).start()
        return dict(self.job)


class PanelHandler(BaseHTTPRequestHandler):
    server_version = "AliyunGuardWeb"
    sys_version = ""

    def log_message(self, fmt, *args):
        try:
            self.server.guard.LOGGER.info("Web %s - %s", self.client_address[0], fmt % args)
        except Exception:
            pass

    def _base_headers(self, content_type, length, status=200, extra=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'self' 'unsafe-inline'; "
            "script-src 'self' 'unsafe-inline'; img-src 'self' data:; "
            "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
        )
        for key, value in extra or []:
            self.send_header(key, value)
        self.end_headers()

    def _json(self, value, status=200, extra=None):
        body = json.dumps(
            _json_safe(value), ensure_ascii=False, separators=(",", ":")
        ).encode("utf-8")
        self._base_headers("application/json; charset=utf-8", len(body), status, extra)
        self.wfile.write(body)

    def _html(self):
        body = self.server.html.encode("utf-8")
        self._base_headers("text/html; charset=utf-8", len(body))
        self.wfile.write(body)

    def _cdt_html(self):
        """Serve the Alicloud ECS CDT Panel replica UI."""
        try:
            body = CDT_HTML_FILE.read_text(encoding="utf-8").encode("utf-8")
        except OSError as exc:
            raise WebPanelError("无法读取 CDTPanel 界面文件: {}".format(exc), 500)
        self._base_headers("text/html; charset=utf-8", len(body))
        self.wfile.write(body)

    def _static(self, path):
        """Serve the replica UI's stylesheet and script."""
        target = {"/web_panel_cdt.css": CDT_CSS_FILE, "/web_panel_cdt.js": CDT_JS_FILE}.get(path)
        if target is None:
            raise WebPanelError("资源不存在", 404)
        try:
            body = target.read_bytes()
        except OSError as exc:
            raise WebPanelError("无法读取资源: {}".format(exc), 500)
        suffix = target.suffix.lower()
        self._base_headers(STATIC_TYPES.get(suffix, "text/plain; charset=utf-8"), len(body))
        self.wfile.write(body)

    def _empty(self, status=204):
        self._base_headers("image/x-icon", 0, status)

    def _read_json(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise WebPanelError("请求长度无效")
        route = urllib.parse.urlsplit(self.path).path
        backup_upload = route in ("/api/backup/preview", "/api/backup/restore")
        maximum = MAX_BODY_BYTES if backup_upload else 1024 * 1024
        if length <= 0 or length > maximum:
            raise WebPanelError("请求内容为空或过大", 413)
        try:
            value = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            raise WebPanelError("JSON 请求格式无效")
        if not isinstance(value, dict):
            raise WebPanelError("JSON 顶层必须是对象")
        return value

    def _session_id(self):
        raw = self.headers.get("Cookie", "")
        jar = cookies.SimpleCookie()
        try:
            jar.load(raw)
        except cookies.CookieError:
            return ""
        morsel = jar.get(self._session_cookie_name())
        return morsel.value if morsel else ""

    def _session_cookie_name(self):
        return "ag_session_secure" if self._browser_uses_https() else "ag_session"

    def _session_cookie_header(self, value, max_age=SESSION_SECONDS):
        secure = self._browser_uses_https()
        cookie = "{}={}; Path=/; Max-Age={}; HttpOnly; SameSite=Strict".format(
            self._session_cookie_name(), value, int(max_age)
        )
        if secure:
            cookie += "; Secure"
        return cookie

    def _authenticated(self, require_csrf=False):
        session_id = self._session_id()
        session = self.server.get_session(session_id)
        if not session:
            raise WebPanelError("请先登录", 401)
        if require_csrf and not hmac.compare_digest(
            str(self.headers.get("X-CSRF-Token", "")), str(session["csrf"])
        ):
            raise WebPanelError("CSRF 校验失败", 403)
        return session_id, session

    def _route_parts(self):
        path = urllib.parse.urlsplit(self.path).path
        return [urllib.parse.unquote(value) for value in path.strip("/").split("/") if value]

    def do_GET(self):
        try:
            parts = self._route_parts()
            if parts in (["web_panel_cdt.css"], ["web_panel_cdt.js"]):
                self._static("/" + parts[0])
                return
            if parts == ["cdt-panel"]:
                self._cdt_html()
                return
            if not parts or parts == ["index.html"]:
                self._html()
                return
            if parts == ["favicon.ico"]:
                self._empty()
                return
            if parts == ["healthz"]:
                self._json({"ok": True, "version": APP_VERSION})
                return
            if parts == ["api", "session"]:
                session = self.server.get_session(self._session_id())
                self._json(
                    {
                        "authenticated": bool(session),
                        "csrf": session.get("csrf") if session else None,
                        "version": APP_VERSION,
                        "secure_cookie": self._browser_uses_https(),
                    }
                )
                return
            if parts == ["api", "update", "progress"]:
                self._json(web_actions.update_progress())
                return
            self._authenticated()
            if parts == ["api", "dashboard"]:
                with self.server.job_lock:
                    job = dict(self.server.job)
                self._json(dashboard_payload(self.server.guard, job=job))
                return
            if parts == ["api", "management"]:
                self._json(management_payload(self.server.guard))
                return
            if parts == ["api", "update"]:
                self._json(web_actions.check_update())
                return
            if parts == ["api", "s3-backup", "list"]:
                self._json(
                    {"ok": True, "backups": web_actions.list_s3_backups(self.server.guard)}
                )
                return
            if parts == ["api", "logs"]:
                query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                limit = query.get("limit", ["200"])[0]
                instance_index = query.get("instance", [None])[0]
                self._json(
                    logs_payload(
                        self.server.guard,
                        limit=limit,
                        instance_index=instance_index,
                    )
                )
                return
            if parts == ["api", "job"]:
                with self.server.job_lock:
                    self._json(dict(self.server.job))
                return
            if parts == ["api", "cdt"]:
                self._json({"ok": True, "cdt": cdt_actions.payload(self.server.guard)})
                return
            if parts == ["api", "cdt", "report", "preview"]:
                config = self.server.guard.load_config()
                try:
                    chunks = self.server.guard.cdt_panel.daily_report_chunks(
                        config, state=self.server.guard.load_state()
                    )
                except Exception as exc:
                    raise cdt_actions.CdtActionError(
                        self.server.guard.compact_error(exc), 502
                    )
                self._json(
                    {
                        "ok": True,
                        "chunks": [
                            {"text": chunk["text"], "html": chunk["html"], "accounts": chunk["accounts"]}
                            for chunk in chunks
                        ],
                    }
                )
                return
            raise WebPanelError("接口不存在", 404)
        except cdt_actions.CdtActionError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except web_actions.ManagementError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except WebPanelError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except Exception as exc:
            self._json({"ok": False, "error": "服务器内部错误"}, 500)
            self.server.guard.LOGGER.exception("Web GET error: %s", exc)

    def do_POST(self):
        mutation_acquired = False
        try:
            parts = self._route_parts()
            if parts == ["api", "login"]:
                self._handle_login()
                return
            session_id, _session = self._authenticated(require_csrf=True)
            self.server.mutation_lock.acquire()
            mutation_acquired = True
            if parts == ["api", "logout"]:
                self.server.delete_session(session_id)
                self._json(
                    {"ok": True},
                    extra=[("Set-Cookie", self._session_cookie_header("", max_age=0))],
                )
                return
            if parts == ["api", "run"]:
                data = self._read_json()
                self._json(
                    {
                        "ok": True,
                        "job": self.server.start_cycle_job(
                            data.get("dry_run", False)
                        ),
                    },
                    202,
                )
                return
            if parts == ["api", "billing", "refresh"]:
                self._read_json()
                self._json(
                    {"ok": True, "job": self.server.start_billing_job()}, 202
                )
                return
            if parts == ["api", "settings"]:
                result = web_actions.update_global_settings(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "settings": result})
                return
            if parts == ["api", "web-settings"]:
                result = web_actions.update_web_settings(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "web": result})
                if result.get("restart_required"):
                    self.server.delayed_restart()
                return
            if parts == ["api", "telegram", "identity"]:
                result = web_actions.update_telegram_identity(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "telegram": result})
                return
            if parts == ["api", "telegram", "test"]:
                self._read_json()
                result = web_actions.test_current_telegram(self.server.guard)
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "telegram", "connection"]:
                result = web_actions.configure_telegram_connection(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "telegram", "nodes"]:
                result = web_actions.add_telegram_node(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "telegram", "nodes", "delete-all"]:
                self._read_json()
                result = web_actions.delete_all_telegram_nodes(self.server.guard)
                self._json({"ok": True, "result": result})
                return
            if (
                len(parts) == 5
                and parts[:3] == ["api", "telegram", "nodes"]
            ):
                try:
                    node_index = int(parts[3])
                except ValueError:
                    raise WebPanelError("节点序号无效")
                self._read_json()
                result = web_actions.telegram_node_action(
                    self.server.guard, node_index, parts[4]
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "instances"]:
                result = web_actions.save_instance(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "backup", "create"]:
                self._authenticated(require_csrf=True)
                result = web_actions.create_encrypted_backup(self._read_json())
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "s3-backup", "settings"]:
                result = web_actions.save_s3_backup_settings(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "s3_backup": result})
                return
            if parts == ["api", "s3-backup", "test"]:
                result = web_actions.test_s3_backup_settings(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "s3-backup", "run"]:
                self._read_json()
                result = web_actions.run_s3_backup_now(self.server.guard)
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "s3-backup", "preview"]:
                data = self._read_json()
                result = web_actions.preview_s3_backup(
                    self.server.guard, data.get("key")
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "s3-backup", "restore"]:
                data = self._read_json()
                result = web_actions.restore_s3_backup(
                    self.server.guard,
                    data.get("key"),
                    include_logs=web_actions._boolean(data, "include_logs", True),
                )
                self.server.delayed_restart()
                self._json({"ok": True, "result": result}, 202)
                return
            if parts == ["api", "backup", "preview"]:
                self._authenticated(require_csrf=True)
                result = web_actions.preview_encrypted_backup(self._read_json())
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "backup", "restore"]:
                self._authenticated(require_csrf=True)
                with self.server.guard.config_lock():
                    result = web_actions.restore_encrypted_backup(self._read_json())
                self.server.delayed_restart()
                self._json({"ok": True, "result": result}, 202)
                return
            if parts == ["api", "rollback"]:
                self._authenticated(require_csrf=True)
                data = self._read_json()
                result = web_actions.rollback_program(data.get("snapshot"))
                self.server.delayed_restart()
                self._json({"ok": True, "result": result}, 202)
                return
            if parts == ["api", "discovery", "scan"]:
                self._authenticated(require_csrf=True)
                result = web_actions.discover_instances(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "discovery", "import"]:
                self._authenticated(require_csrf=True)
                result = web_actions.import_discovered_instances(
                    self.server.guard, self._read_json()
                )
                self._json({"ok": True, "result": result})
                return
            if len(parts) == 3 and parts[:2] == ["api", "instances"]:
                try:
                    index = int(parts[2])
                except ValueError:
                    raise WebPanelError("实例序号无效")
                result = web_actions.save_instance(
                    self.server.guard, self._read_json(), index
                )
                self._json({"ok": True, "result": result})
                return
            if parts == ["api", "service", "restart"]:
                self._read_json()
                self.server.delayed_restart()
                self._json({"ok": True, "message": "后台服务重启已安排"}, 202)
                return
            if parts == ["api", "update", "install"]:
                data = self._read_json()
                pid = web_actions.install_update(data.get("target_version"))
                self._json({"ok": True, "pid": pid}, 202)
                return
            if len(parts) == 4 and parts[:2] == ["api", "instances"]:
                try:
                    index = int(parts[2])
                except ValueError:
                    raise WebPanelError("实例序号无效")
                data = self._read_json()
                if parts[3] == "validate":
                    result = web_actions.validate_instance(self.server.guard, index)
                    self._json({"ok": True, "result": result})
                    return
                if parts[3] == "delete":
                    result = web_actions.delete_instance(
                        self.server.guard, index, data.get("instance_id")
                    )
                    self._json({"ok": True, "result": result})
                    return
                if parts[3] == "schedule":
                    result = update_schedule(self.server.guard, index, data)
                    self._json({"ok": True, "schedule": result})
                    return
                if parts[3] == "pause":
                    result = update_pause(self.server.guard, index, data.get("paused"))
                    self._json({"ok": True, "paused": result})
                    return
                if parts[3] == "logging":
                    result = web_actions.update_instance_logging(
                        self.server.guard, index, data.get("enabled")
                    )
                    self._json({"ok": True, "result": result})
                    return
                if parts[3] == "power":
                    force = bool(data.get("force", False))
                    result = control_instance(
                        self.server.guard,
                        index,
                        data.get("action"),
                        allow_threshold_override=force,
                        pause_on_threshold_override=force,
                    )
                    self._json({"ok": True, "result": result})
                    return
            cdt_response = self._handle_cdt_post(parts)
            if cdt_response:
                return
            raise WebPanelError("接口不存在", 404)
        except cdt_actions.CdtActionError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except web_actions.ManagementError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except WebPanelError as exc:
            payload = {"ok": False, "error": str(exc)}
            if exc.details is not None:
                payload["details"] = exc.details
            self._json(payload, exc.status)
        except Exception as exc:
            self._json({"ok": False, "error": "服务器内部错误"}, 500)
            self.server.guard.LOGGER.exception("Web POST error: %s", exc)
        finally:
            if mutation_acquired:
                self.server.mutation_lock.release()

    def _handle_cdt_post(self, parts):
        """CDT scheduling endpoints. Returns True when the route matched."""
        guard = self.server.guard
        if not parts or parts[:2] != ["api", "cdt"]:
            return False
        rest = parts[2:]
        if rest == ["settings"]:
            self._json({"ok": True, "cdt": cdt_actions.update_settings(guard, self._read_json())})
            return True
        if rest == ["run"]:
            data = self._read_json()
            result = cdt_actions.run_round(guard, dry_run=bool(data.get("dry_run", False)))
            self._json({"ok": True, "result": result})
            return True
        if rest == ["refresh"]:
            self._read_json()
            self._json({"ok": True, "result": cdt_actions.refresh_accounts(guard)})
            return True
        if rest == ["dns", "sync"]:
            self._read_json()
            self._json({"ok": True, "result": cdt_actions.sync_domains(guard)})
            return True
        if rest == ["report", "send"]:
            self._read_json()
            self._json({"ok": True, "result": cdt_actions.send_daily_report(guard)})
            return True
        if rest == ["accounts"]:
            data = self._read_json()
            index = data.get("index")
            if index in ("", None):
                index = None
            else:
                try:
                    index = int(index)
                except (TypeError, ValueError):
                    raise WebPanelError("账号序号无效")
            self._json({"ok": True, "result": cdt_actions.save_account(guard, data, index)})
            return True
        if len(rest) == 3 and rest[0] == "accounts":
            index = self._index(rest[1], "账号")
            data = self._read_json()
            if rest[2] == "delete":
                self._json({"ok": True, "result": cdt_actions.delete_account(guard, index)})
                return True
            if rest[2] == "eip":
                self._json({"ok": True, "result": cdt_actions.replace_eip(guard, data.get("account_id") or data.get("id"))})
                return True
            if rest[2] == "probe":
                self._json({"ok": True, "result": cdt_actions.probe_account(guard, index)})
                return True
            if rest[2] == "groups":
                self._json({"ok": True, "result": cdt_actions.set_account_groups(guard, index, data.get("group_ids") or [])})
                return True
            if rest[2] == "save":
                self._json({"ok": True, "result": cdt_actions.save_account(guard, data, index)})
                return True
            return False
        if rest == ["groups"]:
            self._json({"ok": True, "result": cdt_actions.save_group(guard, self._read_json())})
            return True
        if len(rest) == 3 and rest[0] == "groups":
            index = self._index(rest[1], "分组")
            data = self._read_json()
            if rest[2] == "delete":
                self._json({"ok": True, "result": cdt_actions.delete_group(guard, index)})
                return True
            if rest[2] == "pause":
                self._json({"ok": True, "result": cdt_actions.toggle_group(guard, index, data.get("paused"))})
                return True
            if rest[2] == "save":
                self._json({"ok": True, "result": cdt_actions.save_group(guard, data, index)})
                return True
            return False
        if rest == ["domains"]:
            self._json({"ok": True, "result": cdt_actions.save_domain(guard, self._read_json())})
            return True
        if len(rest) == 3 and rest[0] == "domains":
            index = self._index(rest[1], "域名")
            data = self._read_json()
            if rest[2] == "delete":
                self._json({"ok": True, "result": cdt_actions.delete_domain(guard, index)})
                return True
            if rest[2] == "assign":
                self._json({"ok": True, "result": cdt_actions.assign_domain(guard, index, data.get("account_id"))})
                return True
            if rest[2] == "save":
                self._json({"ok": True, "result": cdt_actions.save_domain(guard, data, index)})
                return True
            return False
        return False

    @staticmethod
    def _index(value, label):
        try:
            return int(value)
        except (TypeError, ValueError):
            raise WebPanelError("{}序号无效".format(label))

    def _handle_login(self):
        address = self.client_address[0]
        if not self.server.login_allowed(address):
            raise WebPanelError("登录失败次数过多，请 5 分钟后再试", 429)
        data = self._read_json()
        config = self.server.guard.load_config()
        web = get_web_config(config)
        username_ok = hmac.compare_digest(
            str(data.get("username", "")), web["username"]
        )
        password_ok = verify_password(data.get("password", ""), web["password_hash"])
        if not username_ok or not password_ok:
            self.server.record_login_failure(address)
            raise WebPanelError("用户名或密码错误", 401)
        self.server.clear_login_failures(address)
        session_id, session = self.server.create_session()
        secure = self._browser_uses_https()
        self._json(
            {
                "ok": True,
                "csrf": session["csrf"],
                "secure_cookie": secure,
            },
            extra=[("Set-Cookie", self._session_cookie_header(session_id))],
        )

    def _browser_uses_https(self):
        forwarded_proto = self.headers.get("X-Forwarded-Proto", "")
        if forwarded_proto.split(",", 1)[0].strip().lower() == "https":
            return True
        for name in ("Origin", "Referer"):
            value = self.headers.get(name, "")
            if value and urllib.parse.urlsplit(value).scheme.lower() == "https":
                return True
        return False


def create_server(guard, config=None, host=None, port=None, html=None):
    config = config or guard.load_config()
    web = get_web_config(config)
    bind_host = host if host is not None else web["host"]
    bind_port = int(port if port is not None else web["port"])
    if html is None:
        try:
            html = HTML_FILE.read_text(encoding="utf-8")
        except OSError as exc:
            raise WebPanelError("无法读取网页文件: {}".format(exc), 500)
    return PanelServer((bind_host, bind_port), PanelHandler, guard, config, html)


def start_background(guard, config=None):
    config = config or guard.load_config()
    web = validate_web_config(config)
    if not web["enabled"]:
        return None
    server = create_server(guard, config)
    thread = threading.Thread(
        target=server.serve_forever,
        kwargs={"poll_interval": 0.5},
        name="aliyun-guard-web",
        daemon=True,
    )
    thread.start()
    guard.LOGGER.info("网页控制面板已启动: http://%s:%s", web["host"], web["port"])
    return server


def _load_guard():
    import aliyun_guard

    return aliyun_guard


def _pid_is_web_process(pid):
    if pid <= 1:
        return False
    path = Path("/proc") / str(pid) / "cmdline"
    try:
        command = path.read_bytes().decode("utf-8", errors="ignore")
    except OSError:
        return False
    return "web_panel.py" in command and "serve" in command


def _read_pid():
    try:
        return int(PID_FILE.read_text(encoding="ascii").strip())
    except (OSError, ValueError):
        return 0


def stop_supervised():
    pid = _read_pid()
    if not _pid_is_web_process(pid):
        try:
            PID_FILE.unlink()
        except OSError:
            pass
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return False
    deadline = time.time() + 8
    while time.time() < deadline and _pid_is_web_process(pid):
        time.sleep(0.2)
    if _pid_is_web_process(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        deadline = time.time() + 2
        while time.time() < deadline and _pid_is_web_process(pid):
            time.sleep(0.1)
    stopped = not _pid_is_web_process(pid)
    try:
        PID_FILE.unlink()
    except OSError:
        pass
    return stopped


@contextlib.contextmanager
def supervisor_lock():
    SUPERVISOR_LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    handle = SUPERVISOR_LOCK_FILE.open("a+")
    locked = True
    try:
        if fcntl is not None:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                locked = False
        yield locked
    finally:
        if locked and fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        handle.close()


def serve_foreground():
    guard = _load_guard()
    guard.configure_logging(console=True)
    config = guard.load_config()
    web = validate_web_config(config)
    if not web["enabled"]:
        print("网页控制面板尚未启用。")
        return 2
    server = create_server(guard, config)
    PID_FILE.write_text(str(os.getpid()), encoding="ascii")
    os.chmod(str(PID_FILE), 0o600)

    def stop(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    print("网页控制面板: http://{}:{}".format(web["host"], web["port"]))
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        try:
            PID_FILE.unlink()
        except OSError:
            pass
    return 0


def ensure_supervised():
    with supervisor_lock() as locked:
        if not locked:
            return 0
        guard = _load_guard()
        if BACKEND_FILE.exists() and BACKEND_FILE.read_text(encoding="utf-8").strip() != "cron":
            return 0
        config = guard.load_config()
        web = get_web_config(config)
        if DISABLED_FILE.exists() or not web["enabled"]:
            stop_supervised()
            return 0
        pid = _read_pid()
        if _pid_is_web_process(pid):
            return 0
        log_path = APP_DIR / "logs" / "web.log"
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with log_path.open("ab", buffering=0) as log_handle:
            subprocess.Popen(
                [sys.executable, str(Path(__file__).resolve()), "serve"],
                stdin=subprocess.DEVNULL,
                stdout=log_handle,
                stderr=subprocess.STDOUT,
                close_fds=True,
                start_new_session=True,
            )
    return 0


def show_status():
    guard = _load_guard()
    config = guard.load_config()
    web = get_web_config(config)
    print("网页面板: {}".format("已启用" if web["enabled"] else "已关闭"))
    print("监听地址: http://{}:{}".format(web["host"], web["port"]))
    print("浏览器访问: {}".format(browser_access_url(web)))
    print("HTTPS 反向代理: 支持（会话 Cookie 自动适配）")
    backend = BACKEND_FILE.read_text(encoding="utf-8").strip() if BACKEND_FILE.exists() else "unknown"
    if backend == "cron":
        print("进程状态: {}".format("运行中" if _pid_is_web_process(_read_pid()) else "未运行"))
    else:
        print("进程状态: 随 aliyun-guard 后台服务运行")
    return 0


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description="Aliyun Guard 网页控制面板")
    parser.add_argument("command", choices=("serve", "ensure", "stop", "restart", "status"))
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if args.command == "serve":
        return serve_foreground()
    if args.command == "ensure":
        return ensure_supervised()
    if args.command == "stop":
        stop_supervised()
        return 0
    if args.command == "restart":
        stop_supervised()
        return ensure_supervised()
    return show_status()


if __name__ == "__main__":
    sys.exit(main())
__AG_WEB_PY_EOF__
    cat > "$APP_DIR/web_panel.html" <<'__AG_WEB_HTML_EOF__'
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
  <meta name="color-scheme" content="dark light">
  <title>Aliyun Guard</title>
  <link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%232dd4bf' stroke-width='2.2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M22 12h-4l-3 9L9 3l-3 9H2'/%3E%3C/svg%3E">
  <script>
    (function () {
      var theme = null;
      try { theme = localStorage.getItem("ag-theme"); } catch (_) {}
      if (theme !== "light" && theme !== "dark") {
        theme = window.matchMedia && matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark";
      }
      document.documentElement.dataset.theme = theme;
      // Interface choice persists across sessions: if the replica panel was
      // last used, go straight there instead of flashing the classic console.
      //
      // Escape hatch: ?ui=console (or ?ui=cdt) forces the choice and updates
      // the stored value. Without it a stale "cdt" plus a cached replica page
      // would bounce the user between the two panels with no way out.
      try {
        var forced = null;
        var match = /[?&]ui=(console|cdt)(?:$|[&#])/.exec(location.search);
        if (match) {
          forced = match[1];
          localStorage.setItem("ag-ui", forced);
        }
        var ui = forced || localStorage.getItem("ag-ui");
        if (ui === "cdt" && location.pathname !== "/cdt-panel") {
          window.__agRedirecting = true;
          location.replace("/cdt-panel");
        }
      } catch (_) {}
    })();
  </script>
  <style>
    /* ---------- Design tokens ---------- */
    :root {
      --radius-s: 9px;
      --radius: 13px;
      --radius-l: 18px;
      --pill: 999px;
      --font: "Inter", "Segoe UI", "Microsoft YaHei UI", "Microsoft YaHei", "PingFang SC", sans-serif;
      --mono: "Cascadia Mono", "JetBrains Mono", Consolas, "Courier New", monospace;
      --ok: #34d399;
      --warn: #fbbf24;
      --bad: #f87171;
      --chart: #2dd4bf;
    }
    :root, [data-theme="dark"] {
      color-scheme: dark;
      --bg: #0a0e16;
      --bg-glow-1: rgba(45, 212, 191, .08);
      --bg-glow-2: rgba(56, 189, 248, .07);
      --surface: #101725;
      --surface-2: #16203530;
      --raise: #182338;
      --line: #26325066;
      --line-strong: #33436b;
      --ink: #e8eef8;
      --ink-soft: #c3cddd;
      --muted: #8b98b0;
      --faint: #5f6d87;
      --brand: #2dd4bf;
      --brand-2: #38bdf8;
      --brand-ink: #06251f;
      --brand-soft: rgba(45, 212, 191, .13);
      --brand-line: rgba(45, 212, 191, .38);
      --danger-soft: rgba(248, 113, 113, .13);
      --danger-line: rgba(248, 113, 113, .4);
      --warn-soft: rgba(251, 191, 36, .12);
      --warn-line: rgba(251, 191, 36, .38);
      --shadow: 0 18px 44px rgba(2, 6, 14, .5);
      --shadow-soft: 0 6px 20px rgba(2, 6, 14, .35);
      --input-bg: #0d1320;
      --tip-bg: #101b2e;
    }
    [data-theme="light"] {
      color-scheme: light;
      --bg: #eef2f8;
      --bg-glow-1: rgba(13, 148, 136, .1);
      --bg-glow-2: rgba(2, 132, 199, .08);
      --surface: #ffffff;
      --surface-2: #f4f7fb;
      --raise: #ffffff;
      --line: #dbe3ee;
      --line-strong: #c3cfe0;
      --ink: #101a2c;
      --ink-soft: #33415a;
      --muted: #5d6b84;
      --faint: #8593ab;
      --brand: #0d9488;
      --brand-2: #0284c7;
      --brand-ink: #ffffff;
      --brand-soft: rgba(13, 148, 136, .1);
      --brand-line: rgba(13, 148, 136, .42);
      --danger-soft: rgba(220, 38, 38, .08);
      --danger-line: rgba(220, 38, 38, .38);
      --warn-soft: rgba(180, 83, 9, .09);
      --warn-line: rgba(180, 83, 9, .35);
      --shadow: 0 18px 40px rgba(15, 30, 60, .12);
      --shadow-soft: 0 6px 18px rgba(15, 30, 60, .08);
      --input-bg: #ffffff;
      --tip-bg: #10213a;
    }

    /* ---------- Accent colors (applies to both styles) ----------
       Only the brand/emphasis color changes; backgrounds, cards and glass
       stay as the active style defines them. Mirrors the reference panel's
       five palettes so users can keep their habitual color. */
    html[data-accent="teal"]    { --accent: #2dd4bf; --accent-2: #38bdf8; }
    html[data-accent="emerald"] { --accent: #10b981; --accent-2: #34d399; }
    html[data-accent="deepblue"]{ --accent: #3b82f6; --accent-2: #60a5fa; }
    html[data-accent="warmsun"] { --accent: #f97316; --accent-2: #fbbf24; }
    html[data-accent="nebula"]  { --accent: #8b5cf6; --accent-2: #a78bfa; }
    html[data-accent="crimson"] { --accent: #ef4444; --accent-2: #f87171; }

    /* ---------- Style: glass (Alicloud_ECS_CDTPanel look) ----------
       Frosted cards on a flat canvas, accent used only for borders and
       text. Layout and behaviour are untouched; this only re-colors and
       adds the blur, so every existing view keeps working. */
    html[data-style="glass"][data-theme="dark"] {
      --bg: #0b1220;
      --bg-glow-1: transparent;
      --bg-glow-2: transparent;
      --surface: rgba(71, 85, 105, .5);
      --surface-2: rgba(71, 85, 105, .34);
      --raise: rgba(71, 85, 105, .62);
      --line: rgba(148, 163, 184, .35);
      --line-strong: rgba(148, 163, 184, .5);
      --ink: #e6edf7;
      --ink-soft: #cfdaea;
      --muted: #8ea0bf;
      --faint: #6b7d9c;
      --input-bg: rgba(11, 21, 38, .55);
      --tip-bg: #101b2e;
      --card-blur: blur(14px) saturate(1.2);
      --shadow: 0 18px 44px rgba(2, 6, 14, .45);
      --shadow-soft: 0 6px 20px rgba(2, 6, 14, .3);
    }
    html[data-style="glass"][data-theme="light"] {
      --bg: #ffffff;
      --bg-glow-1: transparent;
      --bg-glow-2: transparent;
      --surface: rgba(255, 255, 255, .3);
      --surface-2: rgba(255, 255, 255, .55);
      --raise: rgba(255, 255, 255, .75);
      --line: rgba(37, 99, 235, .25);
      --line-strong: rgba(37, 99, 235, .42);
      --ink: #0f172a;
      --ink-soft: #24324b;
      --muted: #64748b;
      --faint: #8593ab;
      --input-bg: rgba(255, 255, 255, .75);
      --tip-bg: #10213a;
      --card-blur: blur(14px) saturate(1.2);
      --shadow: 0 18px 40px rgba(15, 30, 60, .1);
      --shadow-soft: 0 6px 18px rgba(15, 30, 60, .07);
    }

    /* Accent overrides win over each style's own brand pair. */
    html[data-accent] {
      --brand: var(--accent);
      --brand-2: var(--accent-2);
      --brand-soft: color-mix(in srgb, var(--accent) 14%, transparent);
      --brand-line: color-mix(in srgb, var(--accent) 42%, transparent);
      --chart: var(--accent);
    }
    html[data-theme="light"][data-accent] { --brand-ink: #ffffff; }
    html[data-theme="dark"][data-accent] { --brand-ink: #06251f; }

    /* Glass style: cards become frosted, borders carry the accent, and the
       decorative background glows are removed (flat canvas). */
    html[data-style="glass"] .body-glow { display: none; }
    html[data-style="glass"] .instance-card,
    html[data-style="glass"] .panel,
    html[data-style="glass"] .stat,
    html[data-style="glass"] .node-row,
    html[data-style="glass"] .login-card,
    html[data-style="glass"] .sidenav,
    html[data-style="glass"] .topbar {
      backdrop-filter: var(--card-blur, blur(14px));
      -webkit-backdrop-filter: var(--card-blur, blur(14px));
    }
    html[data-style="glass"] .instance-card,
    html[data-style="glass"] .panel,
    html[data-style="glass"] .stat {
      border-color: var(--line);
      box-shadow: var(--shadow-soft);
    }
    html[data-style="glass"] .nav-item.active {
      border: 1px solid var(--brand-line);
      box-shadow: none;
    }
    html[data-style="glass"] .button.primary {
      background: var(--brand-soft);
      color: var(--brand);
      border: 1.5px solid var(--brand-line);
    }
    html[data-style="glass"] .button.primary:hover {
      background: color-mix(in srgb, var(--brand) 22%, transparent);
    }

    /* ---------- Base ---------- */
    * { box-sizing: border-box; }
    html { min-width: 320px; background: var(--bg); }
    body {
      margin: 0;
      min-height: 100vh;
      color: var(--ink);
      background: var(--bg);
      font-family: var(--font);
      font-size: 14px;
      line-height: 1.55;
      -webkit-font-smoothing: antialiased;
    }
    button, input, select, textarea { font: inherit; color: inherit; letter-spacing: 0; }
    button { cursor: pointer; }
    [hidden] { display: none !important; }
    ::selection { background: var(--brand-soft); }
    :focus-visible { outline: 2px solid var(--brand); outline-offset: 2px; border-radius: 4px; }
    ::-webkit-scrollbar { width: 10px; height: 10px; }
    ::-webkit-scrollbar-thumb { background: var(--line-strong); border-radius: var(--pill); border: 2px solid transparent; background-clip: content-box; }
    ::-webkit-scrollbar-track { background: transparent; }
    .icon { width: 18px; height: 18px; flex: 0 0 18px; stroke-width: 2; }
    .muted { color: var(--muted); }
    .small { font-size: 12px; }
    .num { font-variant-numeric: tabular-nums; }
    .warning-text { color: var(--warn); }
    .danger-text { color: var(--bad); }
    .spin { animation: spin .8s linear infinite; }
    @keyframes spin { to { transform: rotate(360deg); } }

    /* ---------- Buttons ---------- */
    .button {
      min-height: 38px;
      border: 1px solid transparent;
      border-radius: var(--radius-s);
      padding: 8px 15px;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 8px;
      font-weight: 600;
      font-size: 13px;
      white-space: nowrap;
      transition: background .16s ease, border-color .16s ease, color .16s ease, transform .1s ease, box-shadow .16s ease;
    }
    .button:active { transform: translateY(1px); }
    .button.primary {
      background: linear-gradient(135deg, var(--brand), var(--brand-2));
      color: var(--brand-ink);
      box-shadow: 0 4px 14px var(--brand-line);
    }
    .button.primary:hover { filter: brightness(1.07); }
    .button.secondary { background: var(--surface); border-color: var(--line-strong); color: var(--ink-soft); }
    .button.secondary:hover { border-color: var(--brand); color: var(--brand); background: var(--brand-soft); }
    .button.danger { background: transparent; border-color: var(--danger-line); color: var(--bad); }
    .button.danger:hover { background: var(--danger-soft); }
    .button.warning { background: transparent; border-color: var(--warn-line); color: var(--warn); }
    .button.warning:hover { background: var(--warn-soft); }
    .button.ghost { background: transparent; color: var(--muted); border-color: transparent; }
    .button.ghost:hover { background: var(--surface-2); color: var(--ink); }
    .button.small { min-height: 32px; padding: 5px 11px; font-size: 12px; border-radius: var(--radius-s); }
    .button:disabled { cursor: not-allowed; opacity: .5; transform: none; box-shadow: none; }
    .icon-button {
      width: 38px;
      height: 38px;
      border: 1px solid var(--line);
      border-radius: var(--radius-s);
      background: var(--surface);
      color: var(--muted);
      display: grid;
      place-items: center;
      padding: 0;
      transition: color .15s ease, border-color .15s ease, background .15s ease;
    }
    .icon-button:hover { color: var(--brand); border-color: var(--brand-line); background: var(--brand-soft); }

    /* ---------- Fields ---------- */
    .field { display: grid; gap: 7px; margin-bottom: 15px; min-width: 0; }
    .field label { font-size: 12.5px; font-weight: 650; color: var(--muted); }
    input, select, textarea {
      width: 100%;
      min-height: 42px;
      border: 1px solid var(--line-strong);
      border-radius: var(--radius-s);
      background: var(--input-bg);
      color: var(--ink);
      padding: 9px 12px;
      outline: none;
      transition: border-color .15s ease, box-shadow .15s ease;
    }
    textarea { min-height: 84px; resize: vertical; }
    input:focus, select:focus, textarea:focus { border-color: var(--brand); box-shadow: 0 0 0 3px var(--brand-soft); }
    input::placeholder, textarea::placeholder { color: var(--faint); }
    .input-wrap { position: relative; }
    .input-wrap input { padding-right: 46px; }
    .input-icon {
      position: absolute;
      right: 4px;
      top: 4px;
      width: 34px;
      height: 34px;
      border: 0;
      border-radius: var(--radius-s);
      background: transparent;
      color: var(--faint);
      display: grid;
      place-items: center;
    }
    .input-icon:hover { color: var(--brand); background: var(--brand-soft); }
    .check-row { min-height: 42px; display: flex; align-items: center; gap: 10px; color: var(--ink-soft); font-weight: 550; }
    .check-row input { width: 18px; min-height: 18px; margin: 0; accent-color: var(--brand); }
    .check-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(140px, 1fr)); gap: 2px 14px; }
    .check-grid .check-row { min-height: 34px; font-weight: 500; }
    .switch { position: relative; width: 44px; height: 25px; flex: 0 0 44px; }
    .switch input { position: absolute; opacity: 0; width: 1px; height: 1px; }
    .switch span { position: absolute; inset: 0; background: var(--line-strong); border-radius: var(--pill); transition: .18s ease; }
    .switch span::after { content: ""; position: absolute; width: 19px; height: 19px; left: 3px; top: 3px; border-radius: 50%; background: #fff; transition: .18s ease; box-shadow: 0 1px 4px rgba(0, 0, 0, .3); }
    .switch input:checked + span { background: linear-gradient(135deg, var(--brand), var(--brand-2)); }
    .switch input:checked + span::after { transform: translateX(19px); }
    .switch input:focus-visible + span { outline: 2px solid var(--brand); outline-offset: 2px; }

    /* ---------- Login ---------- */
    .login-view {
      min-height: 100vh;
      display: grid;
      place-items: center;
      padding: 26px;
      position: relative;
      overflow: hidden;
    }
    .login-view::before, .login-view::after {
      content: "";
      position: absolute;
      width: 560px;
      height: 560px;
      border-radius: 50%;
      filter: blur(110px);
      opacity: .8;
      pointer-events: none;
    }
    .login-view::before { background: var(--bg-glow-1); top: -180px; left: -140px; }
    .login-view::after { background: var(--bg-glow-2); bottom: -200px; right: -140px; }
    .login-grid {
      position: absolute;
      inset: 0;
      background-image:
        linear-gradient(var(--line) 1px, transparent 1px),
        linear-gradient(90deg, var(--line) 1px, transparent 1px);
      background-size: 44px 44px;
      mask-image: radial-gradient(ellipse 70% 60% at 50% 42%, #000 20%, transparent 75%);
      -webkit-mask-image: radial-gradient(ellipse 70% 60% at 50% 42%, #000 20%, transparent 75%);
      opacity: .55;
      pointer-events: none;
    }
    .login-card {
      position: relative;
      width: min(420px, 100%);
      background: var(--surface);
      border: 1px solid var(--line);
      border-radius: var(--radius-l);
      box-shadow: var(--shadow);
      padding: 34px 30px 28px;
    }
    .login-card .brand { margin-bottom: 30px; }
    .login-title { margin: 0 0 4px; font-size: 24px; font-weight: 750; letter-spacing: -.01em; }
    .login-meta { margin: 0 0 24px; color: var(--muted); font-size: 13px; }
    .login-submit { width: 100%; min-height: 44px; border-radius: var(--radius); font-size: 14px; margin-top: 4px; }
    .form-error { min-height: 22px; color: var(--bad); margin: 10px 0 0; font-size: 13px; }
    .login-foot { margin-top: 22px; padding-top: 16px; border-top: 1px dashed var(--line); color: var(--faint); font-size: 12px; display: flex; align-items: center; gap: 8px; }

    /* ---------- Brand ---------- */
    .brand { display: flex; align-items: center; gap: 12px; min-width: 0; }
    .brand-mark {
      width: 38px;
      height: 38px;
      display: grid;
      place-items: center;
      background: linear-gradient(135deg, var(--brand), var(--brand-2));
      color: var(--brand-ink);
      border-radius: 11px;
      flex: 0 0 38px;
      box-shadow: 0 4px 12px var(--brand-line);
    }
    .brand-name { font-size: 17px; font-weight: 750; line-height: 1.15; overflow-wrap: anywhere; letter-spacing: -.01em; }
    .brand-sub { color: var(--muted); font-size: 11px; margin-top: 2px; font-weight: 600; letter-spacing: .04em; }

    /* ---------- App shell ---------- */
    .shell {
      min-height: 100vh;
      display: grid;
      grid-template-columns: 236px minmax(0, 1fr);
      grid-template-rows: auto 1fr;
      grid-template-areas: "side top" "side main";
    }
    .sidenav {
      grid-area: side;
      position: sticky;
      top: 0;
      height: 100vh;
      display: flex;
      flex-direction: column;
      gap: 8px;
      padding: 20px 14px;
      background: var(--surface);
      border-right: 1px solid var(--line);
    }
    .sidenav .brand { padding: 2px 8px 18px; }
    .nav-list { display: flex; flex-direction: column; gap: 8px; }
    .nav-item {
      display: flex;
      align-items: center;
      gap: 11px;
      min-height: 42px;
      padding: 0 13px;
      border: 1px solid transparent;
      border-radius: var(--radius);
      background: transparent;
      color: var(--muted);
      font-weight: 600;
      font-size: 13.5px;
      text-align: left;
      transition: background .15s ease, color .15s ease;
    }
    .nav-item:hover { color: var(--ink); background: var(--surface-2); }
    .nav-item.active {
      color: var(--brand);
      background: var(--brand-soft);
      border-color: var(--brand-line);
    }
    .sidenav-foot { margin-top: auto; display: grid; gap: 10px; padding: 0 6px; }
    .service-chip {
      height: 32px;
      display: inline-flex;
      align-items: center;
      gap: 8px;
      padding: 0 12px;
      border: 1px solid var(--line);
      border-radius: var(--pill);
      color: var(--ink-soft);
      background: var(--surface-2);
      font-size: 12px;
      font-weight: 600;
      white-space: nowrap;
      width: fit-content;
    }
    .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--ok); box-shadow: 0 0 0 3px color-mix(in srgb, var(--ok) 22%, transparent); }
    .dot.bad { background: var(--bad); box-shadow: 0 0 0 3px color-mix(in srgb, var(--bad) 22%, transparent); }
    .topbar {
      grid-area: top;
      position: sticky;
      top: 0;
      z-index: 30;
      min-height: 62px;
      display: flex;
      align-items: center;
      justify-content: flex-end;
      gap: 10px;
      padding: 10px 26px;
      background: color-mix(in srgb, var(--bg) 78%, transparent);
      backdrop-filter: blur(12px);
      -webkit-backdrop-filter: blur(12px);
      border-bottom: 1px solid var(--line);
    }
    .topbar-actions { display: flex; align-items: center; gap: 8px; }
    a.icon-button { text-decoration: none; }
    /* Desktop keeps the brand in the sidebar; the topbar copy exists only for
       the narrow layout where the sidebar collapses. */
    .topbar .brand { display: none; }

    /* ---------- Palette (theme + accent picker) ---------- */
    .theme-menu-wrap { position: relative; }
    .palette-panel {
      position: absolute;
      top: calc(100% + 8px);
      right: 0;
      z-index: 40;
      width: 268px;
      padding: 14px;
      background: var(--raise);
      border: 1px solid var(--line-strong);
      border-radius: var(--radius);
      box-shadow: var(--shadow);
    }
    html[data-style="glass"] .palette-panel {
      /* Opaque enough that page content never bleeds through the labels. */
      background: var(--bg);
      border-color: var(--line-strong);
      backdrop-filter: var(--card-blur, blur(14px));
      -webkit-backdrop-filter: var(--card-blur, blur(14px));
      box-shadow: 0 24px 60px rgba(2, 6, 14, .55);
    }
    .palette-section + .palette-section { margin-top: 14px; }
    .palette-label { font-size: 11px; font-weight: 700; letter-spacing: .08em; text-transform: uppercase; color: var(--faint); margin-bottom: 8px; }
    .palette-options { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; }
    .palette-option {
      padding: 8px 10px;
      border: 1.5px solid var(--line);
      border-radius: var(--radius-s);
      background: transparent;
      color: var(--ink-soft);
      font: inherit;
      font-size: 12.5px;
      font-weight: 550;
      cursor: pointer;
      text-align: left;
    }
    .palette-option:hover { border-color: var(--brand-line); color: var(--ink); }
    .palette-option.active { border-color: var(--brand); color: var(--brand); font-weight: 700; }
    .palette-swatches { display: flex; gap: 8px; }
    .palette-swatch {
      width: 30px;
      height: 30px;
      padding: 0;
      border-radius: 50%;
      border: 2px solid transparent;
      cursor: pointer;
      box-shadow: inset 0 0 0 1px rgba(0, 0, 0, .18);
    }
    .palette-swatch.active { border-color: var(--ink); box-shadow: inset 0 0 0 2px var(--raise); }
    .palette-swatch:focus-visible, .palette-option:focus-visible { outline: 2px solid var(--brand); outline-offset: 2px; }
    .main {
      grid-area: main;
      width: min(1280px, 100%);
      margin: 0 auto;
      padding: 26px 28px 48px;
    }

    /* ---------- Section heads ---------- */
    .tab-panel { animation: fadeUp .22s ease; }
    @keyframes fadeUp { from { opacity: 0; transform: translateY(6px); } }
    .section-heading { display: flex; align-items: flex-end; justify-content: space-between; gap: 16px; margin-bottom: 18px; flex-wrap: wrap; }
    .section-heading h1 { font-size: 22px; margin: 0; font-weight: 750; letter-spacing: -.015em; }
    .section-heading p { margin: 3px 0 0; color: var(--muted); font-size: 12.5px; }
    .section-actions { display: flex; align-items: center; justify-content: flex-end; gap: 8px; flex-wrap: wrap; }

    /* ---------- Stat band ---------- */
    .stat-band { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 14px; margin-bottom: 18px; }
    .stat {
      display: flex;
      align-items: center;
      gap: 13px;
      background: var(--surface);
      border: 1px solid var(--line);
      border-radius: var(--radius);
      padding: 16px 18px;
      box-shadow: var(--shadow-soft);
      min-width: 0;
    }
    .stat-icon {
      width: 40px;
      height: 40px;
      flex: 0 0 40px;
      display: grid;
      place-items: center;
      border-radius: 12px;
      background: var(--brand-soft);
      color: var(--brand);
      border: 1px solid var(--brand-line);
    }
    .stat-icon.tone-ok { background: color-mix(in srgb, var(--ok) 12%, transparent); color: var(--ok); border-color: color-mix(in srgb, var(--ok) 35%, transparent); }
    .stat-icon.tone-warn { background: var(--warn-soft); color: var(--warn); border-color: var(--warn-line); }
    .stat-icon.tone-neutral { background: var(--surface-2); color: var(--muted); border-color: var(--line); }
    .stat-label { color: var(--muted); font-size: 12px; font-weight: 600; }
    .stat-value { margin-top: 2px; font-size: 22px; font-weight: 750; font-variant-numeric: tabular-nums; overflow-wrap: anywhere; letter-spacing: -.01em; }

    .notice {
      display: flex;
      align-items: flex-start;
      gap: 10px;
      border: 1px solid var(--warn-line);
      background: var(--warn-soft);
      padding: 12px 15px;
      margin-bottom: 18px;
      border-radius: var(--radius);
      color: var(--ink-soft);
      font-size: 13px;
    }
    .notice .icon { color: var(--warn); flex: 0 0 auto; margin-top: 1px; }

    /* ---------- Instance cards ---------- */
    .instances { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; }
    .instance-card {
      min-width: 0;
      display: flex;
      flex-direction: column;
      position: relative;
      z-index: 1;
      background: var(--surface);
      border: 1px solid var(--line);
      border-radius: var(--radius-l);
      box-shadow: var(--shadow-soft);
      overflow: hidden;
      transition: border-color .18s ease, box-shadow .18s ease, transform .18s ease;
    }
    .instance-card:hover { border-color: var(--brand-line); box-shadow: var(--shadow); transform: translateY(-2px); }
    .instance-card:only-child { grid-column: 1 / -1; }
    .card-head {
      min-height: 68px;
      padding: 15px 18px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      border-bottom: 1px solid var(--line);
      background: linear-gradient(180deg, var(--surface-2), transparent);
    }
    .instance-name { margin: 0; font-size: 16px; font-weight: 700; overflow-wrap: anywhere; letter-spacing: -.01em; }
    .instance-meta { margin-top: 2px; color: var(--muted); font-size: 12px; overflow-wrap: anywhere; }
    .card-tools { display: flex; align-items: center; gap: 8px; flex: 0 0 auto; }
    .status-badge {
      flex: 0 0 auto;
      min-width: 78px;
      height: 28px;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 7px;
      border-radius: var(--pill);
      padding: 0 12px;
      font-size: 12px;
      font-weight: 700;
      border: 1px solid color-mix(in srgb, var(--ok) 38%, transparent);
      color: var(--ok);
      background: color-mix(in srgb, var(--ok) 11%, transparent);
    }
    .status-badge .dot { width: 7px; height: 7px; box-shadow: none; }
    .status-badge.stopped, .status-badge.error { color: var(--bad); border-color: var(--danger-line); background: var(--danger-soft); }
    .status-badge.stopped .dot, .status-badge.error .dot { background: var(--bad); }
    .status-badge.transition { color: var(--warn); border-color: var(--warn-line); background: var(--warn-soft); }
    .status-badge.transition .dot { background: var(--warn); }
    .status-badge.unknown { color: var(--muted); border-color: var(--line-strong); background: var(--surface-2); }
    .status-badge.unknown .dot { background: var(--muted); }

    .menu { position: relative; }
    .menu summary { list-style: none; cursor: pointer; }
    .menu summary::-webkit-details-marker { display: none; }
    .menu[open] summary { color: var(--brand); border-color: var(--brand-line); background: var(--brand-soft); }
    .menu-list {
      position: absolute;
      z-index: 24;
      top: 46px;
      right: 0;
      width: 208px;
      padding: 6px;
      background: var(--raise);
      border: 1px solid var(--line-strong);
      border-radius: var(--radius);
      box-shadow: var(--shadow);
      animation: pop .16s ease;
    }
    @keyframes pop { from { opacity: 0; transform: translateY(-4px) scale(.98); } }
    .menu-button {
      width: 100%;
      min-height: 38px;
      padding: 8px 10px;
      display: flex;
      align-items: center;
      gap: 10px;
      border: 0;
      border-radius: var(--radius-s);
      background: transparent;
      color: var(--ink-soft);
      text-align: left;
      font-weight: 600;
      font-size: 12.5px;
      transition: background .13s ease, color .13s ease;
    }
    .menu-button:hover, .menu-button:focus-visible { background: var(--surface-2); color: var(--ink); outline: none; }
    .menu-button.warning { color: var(--warn); }
    .menu-button.danger { color: var(--bad); border-top: 1px solid var(--line); border-radius: 0 0 var(--radius-s) var(--radius-s); margin-top: 4px; padding-top: 10px; }
    .menu-button:disabled { opacity: .5; cursor: not-allowed; }

    .card-body { padding: 16px 18px 12px; display: flex; flex-direction: column; flex: 1 0 auto; }
    .metric-grid { display: grid; grid-template-columns: repeat(6, minmax(0, 1fr)); gap: 12px; }
    .metric { min-width: 0; background: var(--surface-2); border: 1px solid var(--line); border-radius: var(--radius-s); padding: 9px 11px; }
    .metric-label { color: var(--faint); font-size: 11px; font-weight: 600; }
    .metric-value { margin-top: 3px; font-weight: 700; font-size: 13.5px; overflow-wrap: anywhere; font-variant-numeric: tabular-nums; }
    .traffic-row { display: flex; justify-content: space-between; align-items: baseline; gap: 12px; margin-top: 15px; font-size: 12px; color: var(--muted); }
    .traffic-row strong { font-variant-numeric: tabular-nums; font-size: 13px; color: var(--ink); }
    .progress { height: 8px; margin-top: 8px; background: var(--surface-2); border: 1px solid var(--line); border-radius: var(--pill); overflow: hidden; }
    .progress > span {
      display: block;
      height: 100%;
      background: linear-gradient(90deg, var(--brand), var(--brand-2));
      border-radius: var(--pill);
      transition: width .4s ease;
    }
    .progress > span.warn { background: linear-gradient(90deg, #f59e0b, #fbbf24); }
    .progress > span.danger { background: linear-gradient(90deg, #ef4444, #f87171); }

    .sparkline { position: relative; margin-top: 14px; flex: 1 0 auto; }
    .sparkline svg { width: 100%; height: 64px; display: block; overflow: visible; }
    .chart-baseline { stroke: var(--line-strong); stroke-width: 1; stroke-dasharray: 3 5; vector-effect: non-scaling-stroke; }
    .chart-area { fill: url(#agArea); stroke: none; }
    /* CSS can style SVG stops, so the sparkline fill follows --chart. */
    .chart-stop-a { stop-color: var(--chart); }
    .chart-stop-b { stop-color: var(--chart); }
    .chart-line { fill: none; stroke: var(--chart); stroke-width: 2.5; stroke-linejoin: round; stroke-linecap: round; vector-effect: non-scaling-stroke; }
    .chart-point { fill: none; stroke: var(--chart); stroke-width: 3; stroke-linecap: round; vector-effect: non-scaling-stroke; animation: chartPulse 2.6s ease-out infinite; }
    @keyframes chartPulse { 0% { stroke-width: 3; opacity: 1; } 70% { stroke-width: 10; opacity: .18; } 100% { stroke-width: 3; opacity: 1; } }
    .chart-focus { fill: none; stroke: var(--chart); stroke-width: 6; stroke-linecap: round; vector-effect: non-scaling-stroke; opacity: 0; pointer-events: none; transition: opacity .12s ease; }
    .chart-hit { fill: transparent; stroke: transparent; cursor: crosshair; outline: none; }
    .chart-hit:hover, .chart-hit:focus { fill: color-mix(in srgb, var(--chart) 8%, transparent); }
    .chart-hit:focus-visible { fill: color-mix(in srgb, var(--chart) 12%, transparent); }
    .chart-hit:hover + .chart-focus, .chart-hit:focus + .chart-focus { opacity: 1; }
    .chart-empty {
      position: absolute;
      inset: 0;
      display: grid;
      place-items: center;
      color: var(--faint);
      font-size: 12px;
      pointer-events: none;
    }
    .chart-tooltip {
      /* Fixed so it escapes the card's overflow clipping and every sibling
         stacking context. JS sets left/top in viewport coordinates. */
      position: fixed;
      z-index: 320;
      left: 0;
      top: 0;
      transform: translate(-50%, calc(-100% - 10px));
      width: min(290px, calc(100vw - 24px));
      padding: 11px 13px;
      color: var(--ink-soft);
      background: var(--tip-bg);
      border: 1px solid var(--line-strong);
      border-radius: var(--radius);
      box-shadow: var(--shadow);
      pointer-events: none;
      font-size: 11.5px;
      line-height: 1.5;
    }
    /* The tooltip is reparented to <body> and always sits on the dark --tip-bg
       panel, so its text colours are fixed rather than theme-driven. */
    .chart-tooltip, [data-theme="light"] .chart-tooltip { color: #dbe7f5; }
    .chart-tooltip::after {
      content: "";
      position: absolute;
      bottom: -6px;
      left: var(--tip-arrow, 50%);
      width: 10px;
      height: 10px;
      background: var(--tip-bg);
      border-right: 1px solid var(--line-strong);
      border-bottom: 1px solid var(--line-strong);
      transform: translateX(-50%) rotate(45deg);
    }
    .tooltip-title { font-size: 12px; font-weight: 750; margin-bottom: 6px; color: #ffffff; }
    .tooltip-row { display: grid; grid-template-columns: 60px minmax(0, 1fr); gap: 8px; }
    .tooltip-row span { color: #93a7c4; }
    .tooltip-row strong { font-weight: 600; overflow-wrap: anywhere; }

    .next-line { margin-top: 10px; color: var(--muted); font-size: 12px; display: flex; align-items: center; gap: 7px; }
    .result-line {
      min-height: 42px;
      padding: 11px 18px;
      color: var(--muted);
      font-size: 12.5px;
      background: var(--surface-2);
      border-top: 1px solid var(--line);
      overflow-wrap: anywhere;
    }

    .empty {
      grid-column: 1 / -1;
      min-height: 280px;
      display: grid;
      place-items: center;
      text-align: center;
      color: var(--muted);
      background: var(--surface);
      border: 1px dashed var(--line-strong);
      border-radius: var(--radius-l);
    }
    .empty .icon { width: 34px; height: 34px; color: var(--faint); }

    .sk-card { min-height: 300px; border-radius: var(--radius-l); border: 1px solid var(--line); background: var(--surface); position: relative; overflow: hidden; }
    .sk-card::after {
      content: "";
      position: absolute;
      inset: 0;
      background: linear-gradient(100deg, transparent 30%, var(--surface-2) 50%, transparent 70%);
      animation: shimmer 1.4s infinite;
    }
    @keyframes shimmer { from { transform: translateX(-100%); } to { transform: translateX(100%); } }

    /* ---------- Panels & forms ---------- */
    .panel-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; align-items: start; }
    .panel { min-width: 0; background: var(--surface); border: 1px solid var(--line); border-radius: var(--radius-l); box-shadow: var(--shadow-soft); overflow: hidden; }
    .panel.full { grid-column: 1 / -1; }
    .panel > summary { cursor: pointer; list-style: none; }
    .panel > summary::-webkit-details-marker { display: none; }
    .panel-head {
      min-height: 60px;
      padding: 14px 18px;
      border-bottom: 1px solid var(--line);
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      transition: background .15s ease;
    }
    .panel > summary:hover { background: var(--surface-2); }
    .panel > summary:focus-visible { outline: 2px solid var(--brand); outline-offset: -3px; border-radius: var(--radius-l); }
    .panel-head h2 { margin: 0; font-size: 15px; font-weight: 700; letter-spacing: -.01em; }
    .panel-head p { margin: 2px 0 0; color: var(--muted); font-size: 11.5px; }
    .panel-chev { color: var(--faint); flex: 0 0 auto; transition: transform .18s ease; }
    .panel[open] > summary .panel-chev { transform: rotate(180deg); color: var(--brand); }
    .panel[open] > summary { border-bottom-color: var(--line); }
    .panel:not([open]) > summary { border-bottom: 0; }
    .panel-head-meta { display: grid; justify-items: end; gap: 2px; margin-left: auto; text-align: right; }
    .panel-head-meta strong { font-size: 13px; }
    .panel-head-meta span { color: var(--muted); font-size: 11px; }
    .panel-body { padding: 18px; }
    .panel-actions { padding: 13px 18px; border-top: 1px solid var(--line); display: flex; justify-content: flex-end; gap: 8px; flex-wrap: wrap; background: var(--surface-2); }
    .form-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 0 16px; }
    .form-grid .wide { grid-column: 1 / -1; }
    .settings-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 14px; }
    .toggle-row { min-height: 42px; display: flex; align-items: center; justify-content: space-between; gap: 16px; margin-bottom: 15px; }

    .mode-grid { display: grid; grid-template-columns: repeat(5, minmax(0, 1fr)); gap: 9px; }
    .mode-option { position: relative; min-width: 0; }
    .mode-option input { position: absolute; opacity: 0; width: 1px; height: 1px; }
    .mode-option span {
      min-height: 58px;
      display: grid;
      place-items: center;
      text-align: center;
      padding: 8px;
      border: 1.5px solid var(--line-strong);
      border-radius: var(--radius);
      color: var(--muted);
      background: var(--input-bg);
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      overflow-wrap: anywhere;
      transition: border-color .15s ease, color .15s ease, background .15s ease, box-shadow .15s ease;
    }
    .mode-option:hover span { border-color: var(--brand-line); color: var(--ink-soft); }
    .mode-option input:checked + span {
      color: var(--brand);
      border-color: var(--brand);
      background: var(--brand-soft);
      box-shadow: 0 0 0 3px var(--brand-soft);
      font-weight: 700;
    }
    .mode-option input:focus-visible + span { outline: 2px solid var(--brand); outline-offset: 2px; }
    .connection-fields { margin-top: 16px; }

    .inline-result {
      min-height: 42px;
      margin-top: 14px;
      padding: 11px 13px;
      border: 1px solid var(--brand-line);
      border-radius: var(--radius-s);
      background: var(--brand-soft);
      color: var(--ink-soft);
      font-size: 12.5px;
      overflow-wrap: anywhere;
    }
    .inline-result.error { border-color: var(--danger-line); background: var(--danger-soft); color: var(--bad); }

    .node-list { display: grid; border-top: 1px solid var(--line); }
    .node-row {
      min-width: 0;
      padding: 13px 18px;
      display: grid;
      grid-template-columns: minmax(0, 1fr) auto;
      align-items: center;
      gap: 12px;
      border-bottom: 1px solid var(--line);
      transition: background .14s ease;
    }
    .node-row:last-child { border-bottom: 0; }
    .node-row:hover { background: var(--surface-2); }
    .node-name { font-weight: 650; overflow-wrap: anywhere; }
    .node-actions { display: flex; gap: 7px; flex-wrap: wrap; }
    .active-mark { color: var(--brand); font-size: 11px; font-weight: 700; }

    /* ---------- Logs ---------- */
    .log-toolbar { display: flex; justify-content: space-between; align-items: center; gap: 10px; margin-bottom: 12px; flex-wrap: wrap; }
    .log-actions { display: flex; align-items: center; justify-content: flex-end; gap: 8px; flex-wrap: wrap; }
    .log-source { width: min(320px, 100%); min-height: 38px; padding-block: 7px; border-radius: var(--radius-s); }
    .log-view {
      min-height: 520px;
      max-height: calc(100vh - 235px);
      overflow: auto;
      margin: 0;
      padding: 18px;
      color: var(--log-ink, #d9efe6);
      background: var(--log-bg, #0b1220);
      border: 1px solid var(--line);
      border-radius: var(--radius-l);
      font: 12px/1.7 var(--mono);
      white-space: pre-wrap;
      overflow-wrap: anywhere;
      box-shadow: var(--shadow-soft);
    }
    [data-theme="light"] .log-view { color: var(--log-ink, #d3e6de); }

    /* ---------- System rows ---------- */
    .system-list { display: grid; gap: 11px; }
    .system-row { display: flex; justify-content: space-between; gap: 16px; padding-bottom: 11px; border-bottom: 1px dashed var(--line); font-size: 13px; }
    .system-row:last-child { padding-bottom: 0; border-bottom: 0; }
    .system-row span { color: var(--muted); }
    .system-row strong { text-align: right; overflow-wrap: anywhere; font-variant-numeric: tabular-nums; }

    .update-progress { margin-top: 12px; display: grid; gap: 8px; }
    .update-progress-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; color: var(--muted); font-size: 12px; }
    .update-progress-head span { min-width: 0; overflow-wrap: anywhere; }
    .update-progress-head strong { color: var(--ink); flex: 0 0 auto; font-variant-numeric: tabular-nums; }
    .update-progress progress {
      width: 100%;
      height: 10px;
      display: block;
      border: 0;
      border-radius: var(--pill);
      overflow: hidden;
      background: var(--surface-2);
      accent-color: var(--brand);
    }
    .update-progress progress::-webkit-progress-bar { background: var(--surface-2); border-radius: var(--pill); }
    .update-progress progress::-webkit-progress-value { background: linear-gradient(90deg, var(--brand), var(--brand-2)); border-radius: var(--pill); transition: width .25s ease; }
    .update-progress progress::-moz-progress-bar { background: var(--brand); border-radius: var(--pill); }
    .update-progress.error progress { accent-color: var(--bad); }
    .update-progress.error progress::-webkit-progress-value { background: var(--bad); }
    .update-progress.error progress::-moz-progress-bar { background: var(--bad); }

    /* ---------- Dialogs ---------- */
    dialog {
      width: min(470px, calc(100vw - 28px));
      border: 1px solid var(--line-strong);
      border-radius: var(--radius-l);
      padding: 0;
      color: var(--ink);
      background: var(--surface);
      box-shadow: var(--shadow);
    }
    dialog[open] { animation: pop .18s ease; }
    dialog.wide-dialog { width: min(780px, calc(100vw - 28px)); }
    dialog::backdrop { background: rgba(3, 7, 14, .58); backdrop-filter: blur(3px); }
    .dialog-head {
      min-height: 60px;
      padding: 14px 18px;
      border-bottom: 1px solid var(--line);
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
    }
    .dialog-head h2 { margin: 0; font-size: 16px; font-weight: 700; letter-spacing: -.01em; }
    .dialog-body { padding: 20px 18px; max-height: min(66vh, 620px); overflow: auto; }
    .dialog-actions { padding: 13px 18px; border-top: 1px solid var(--line); display: flex; justify-content: flex-end; gap: 8px; background: var(--surface-2); border-radius: 0 0 var(--radius-l) var(--radius-l); }
    .confirm-message { margin: 0; color: var(--ink-soft); font-size: 13.5px; line-height: 1.6; white-space: pre-line; }

    /* ---------- Toasts ---------- */
    .toasts {
      position: fixed;
      right: 18px;
      bottom: 18px;
      z-index: 300;
      display: grid;
      gap: 10px;
      width: min(400px, calc(100vw - 36px));
    }
    .toast {
      display: flex;
      align-items: flex-start;
      gap: 10px;
      padding: 12px 13px;
      color: var(--ink);
      background: var(--raise);
      border: 1px solid var(--line-strong);
      border-left: 3px solid var(--brand);
      border-radius: var(--radius);
      box-shadow: var(--shadow);
      font-size: 13px;
      animation: toastIn .22s ease;
    }
    .toast .icon { color: var(--brand); flex: 0 0 auto; margin-top: 1px; }
    .toast.error { border-left-color: var(--bad); }
    .toast.error .icon { color: var(--bad); }
    .toast-close { margin-left: auto; border: 0; background: transparent; color: var(--faint); border-radius: 6px; width: 26px; height: 26px; display: grid; place-items: center; flex: 0 0 26px; }
    .toast-close:hover { color: var(--ink); background: var(--surface-2); }
    .toast-close .icon { width: 14px; height: 14px; color: inherit; }
    @keyframes toastIn { from { opacity: 0; transform: translateY(10px); } }

    /* ---------- Responsive ---------- */
    @media (max-width: 1080px) {
      .metric-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); }
      .mode-grid { grid-template-columns: repeat(3, minmax(0, 1fr)); }
    }
    @media (max-width: 980px) {
      .stat-band { grid-template-columns: 1fr 1fr; }
      .instances { grid-template-columns: 1fr; }
      .instance-card:only-child { grid-column: auto; }
      .panel-grid { grid-template-columns: 1fr; }
      .settings-grid { grid-template-columns: 1fr; }
      .form-grid { grid-template-columns: 1fr; }
      .panel.full { grid-column: auto; }
      .shell { grid-template-columns: 1fr; grid-template-areas: "top" "main"; }
      .topbar { justify-content: space-between; }
      .topbar .brand { display: flex; }
      .sidenav {
        position: fixed;
        z-index: 40;
        top: auto;
        bottom: 0;
        left: 0;
        right: 0;
        height: auto;
        flex-direction: row;
        gap: 4px;
        padding: 8px 10px calc(8px + env(safe-area-inset-bottom));
        border-right: 0;
        border-top: 1px solid var(--line);
        background: color-mix(in srgb, var(--surface) 92%, transparent);
        backdrop-filter: blur(14px);
        -webkit-backdrop-filter: blur(14px);
      }
      .sidenav .brand, .sidenav-foot { display: none; }
      .nav-list { flex-direction: row; flex: 1 1 auto; align-items: stretch; }
      .nav-item { flex: 1 1 0; flex-direction: column; gap: 3px; min-height: 52px; padding: 6px 2px; justify-content: center; font-size: 11px; border-radius: var(--radius-s); }
      .nav-item .icon { width: 20px; height: 20px; }
      .main { padding: 20px 16px calc(92px + env(safe-area-inset-bottom)); }
      .toasts { bottom: calc(84px + env(safe-area-inset-bottom)); }
      .section-heading { align-items: flex-start; }
      .section-actions { width: 100%; justify-content: flex-start; }
      .log-actions { width: 100%; justify-content: flex-start; }
      .log-source { flex: 1 1 220px; width: auto; }
      .metric-grid { grid-template-columns: 1fr 1fr; }
      .card-head { align-items: flex-start; flex-wrap: wrap; }
    }
    @media (max-width: 430px) {
      .stat-band { gap: 10px; }
      .stat { padding: 13px 14px; }
      .stat-value { font-size: 19px; }
      .button .optional-label { display: none; }
      .section-heading h1 { font-size: 19px; }
      .mode-grid { grid-template-columns: 1fr 1fr; }
      .node-row { grid-template-columns: 1fr; }
      .metric-grid { gap: 9px; }
      .brand-name { font-size: 16px; }
      .login-card { padding: 28px 22px 22px; }
    }
    @media (prefers-reduced-motion: reduce) {
      *, *::before, *::after { animation-duration: .01ms !important; animation-iteration-count: 1 !important; transition-duration: .01ms !important; }
    }
  </style>
</head>
<body>
  <svg width="0" height="0" style="position:absolute" aria-hidden="true" focusable="false">
    <defs>
      <linearGradient id="agArea" x1="0" y1="0" x2="0" y2="1">
        <stop class="chart-stop-a" offset="0" stop-opacity=".3"/>
        <stop class="chart-stop-b" offset="1" stop-opacity="0"/>
      </linearGradient>
    </defs>
  </svg>

  <section id="loginView" class="login-view" hidden>
    <div class="login-grid" aria-hidden="true"></div>
    <div class="login-card">
      <div class="brand">
        <div class="brand-mark" data-icon="activity"></div>
        <div><div class="brand-name">Aliyun Guard</div><div class="brand-sub">ECS CONTROL CONSOLE</div></div>
      </div>
      <h1 class="login-title">登录控制台</h1>
      <p class="login-meta" id="loginVersion">受保护的运维入口</p>
      <form id="loginForm" autocomplete="on">
        <div class="field">
          <label for="username">用户名</label>
          <input id="username" name="username" autocomplete="username" required>
        </div>
        <div class="field">
          <label for="password">密码</label>
          <div class="input-wrap">
            <input id="password" name="password" type="password" autocomplete="current-password" required>
            <button class="input-icon" id="togglePassword" type="button" title="显示或隐藏密码" aria-label="显示或隐藏密码" data-icon="eye"></button>
          </div>
        </div>
        <button class="button primary login-submit" type="submit"><span data-icon="log-in"></span>登录</button>
        <p id="loginError" class="form-error" role="alert"></p>
      </form>
      <div class="login-foot"><span data-icon="shield-check"></span>流量保活 · 自动止损 · 账单通知</div>
    </div>
  </section>

  <div id="appView" class="shell" hidden>
    <aside class="sidenav">
      <div class="brand">
        <div class="brand-mark" data-icon="activity"></div>
        <div><div class="brand-name">Aliyun Guard</div><div class="brand-sub" id="appVersion">Web Console</div></div>
      </div>
      <nav class="nav-list" aria-label="控制台视图">
        <button class="nav-item active" data-tab="dashboard" type="button"><span data-icon="layout-dashboard"></span>实例总览</button>
        <button class="nav-item" data-tab="cdt" type="button"><span data-icon="gauge"></span>流量调度</button>
        <button class="nav-item" data-tab="telegram" type="button"><span data-icon="send"></span>Telegram</button>
        <button class="nav-item" data-tab="logs" type="button"><span data-icon="terminal"></span>运行日志</button>
        <button class="nav-item" data-tab="settings" type="button"><span data-icon="settings"></span>设置</button>
        <button class="nav-item" data-tab="system" type="button"><span data-icon="wrench"></span>系统</button>
      </nav>
      <div class="sidenav-foot">
        <div class="service-chip"><span id="serviceDot" class="dot"></span><span id="serviceText">读取中</span></div>
      </div>
    </aside>

    <header class="topbar">
      <div class="brand topbar-brand">
        <div class="brand-mark" data-icon="activity"></div>
        <div><div class="brand-name">Aliyun Guard</div><div class="brand-sub" id="appVersionTop">Web Console</div></div>
      </div>
      <div class="topbar-actions">
        <div class="theme-menu-wrap">
          <button id="paletteToggle" class="icon-button" type="button" title="主题与配色" aria-label="主题与配色" aria-expanded="false" data-icon="palette"></button>
          <div id="palettePanel" class="palette-panel" hidden>
            <div class="palette-section">
              <div class="palette-label">视觉风格</div>
              <div id="styleOptions" class="palette-options"></div>
            </div>
            <div class="palette-section">
              <div class="palette-label">明暗</div>
              <div id="themeOptions" class="palette-options"></div>
            </div>
            <div class="palette-section">
              <div class="palette-label">强调色</div>
              <div id="accentOptions" class="palette-swatches"></div>
            </div>
          </div>
        </div>
        <button id="themeToggle" class="icon-button" type="button" title="切换明暗主题" aria-label="切换明暗主题"></button>
        <a id="cdtPanelLink" class="icon-button" href="/cdt-panel" title="切换到 CDTPanel 界面" aria-label="切换到 CDTPanel 界面" data-icon="palette"></a>
        <button id="refreshButton" class="icon-button" type="button" title="刷新" aria-label="刷新" data-icon="refresh-cw"></button>
        <button id="logoutButton" class="icon-button" type="button" title="退出登录" aria-label="退出登录" data-icon="log-out"></button>
      </div>
    </header>

    <main class="main">
      <section id="dashboardTab" class="tab-panel">
        <div class="section-heading">
          <div><h1>实例总览</h1><p id="lastUpdated">尚未刷新</p></div>
          <div class="section-actions">
            <button id="dryRunButton" class="button secondary" type="button" aria-label="演练检测"><span data-icon="flask-conical"></span><span class="optional-label">演练检测</span></button>
            <button id="runButton" class="button primary" type="button"><span data-icon="play"></span>立即检测</button>
            <button id="refreshBillingButton" class="button secondary" type="button" aria-label="刷新账单"><span data-icon="refresh-cw"></span><span class="optional-label">刷新账单</span></button>
            <button id="addInstanceButton" class="button secondary" type="button" aria-label="添加实例"><span data-icon="plus"></span><span class="optional-label">添加实例</span></button>
            <button id="discoverInstanceButton" class="button secondary" type="button" aria-label="自动发现"><span data-icon="search"></span><span class="optional-label">自动发现</span></button>
          </div>
        </div>
        <div class="stat-band">
          <div class="stat"><div class="stat-icon tone-neutral" data-icon="server"></div><div><div class="stat-label">监控实例</div><div class="stat-value" id="summaryInstances">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-ok" data-icon="activity"></div><div><div class="stat-label">运行中</div><div class="stat-value" id="summaryRunning">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-warn" data-icon="triangle-alert"></div><div><div class="stat-label">异常</div><div class="stat-value" id="summaryErrors">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-neutral" data-icon="clock"></div><div><div class="stat-label">累计检测</div><div class="stat-value" id="summaryCycles">0</div></div></div>
        </div>
        <div id="notice" class="notice" hidden><span data-icon="triangle-alert"></span><span id="noticeText"></span></div>
        <div id="instances" class="instances"></div>
      </section>

      <section id="cdtTab" class="tab-panel" hidden>
        <div class="section-heading">
          <div><h1>流量调度</h1><p id="cdtSummary">多账号 CDT 流量池 · 分组切换 · Cloudflare DDNS</p></div>
          <div class="section-actions">
            <button id="cdtDryRunButton" class="button secondary" type="button"><span data-icon="flask-conical"></span><span class="optional-label">演练调度</span></button>
            <button id="cdtRunButton" class="button primary" type="button"><span data-icon="play"></span>立即调度</button>
            <button id="cdtRefreshButton" class="button secondary" type="button"><span data-icon="refresh-cw"></span><span class="optional-label">刷新数据</span></button>
            <button id="cdtSyncDnsButton" class="button secondary" type="button"><span data-icon="send"></span><span class="optional-label">同步 DNS</span></button>
            <button id="cdtReportButton" class="button secondary" type="button"><span data-icon="calendar-clock"></span><span class="optional-label">发送日报</span></button>
          </div>
        </div>
        <div class="stat-band">
          <div class="stat"><div class="stat-icon tone-neutral" data-icon="server"></div><div><div class="stat-label">账号</div><div class="stat-value" id="cdtSummaryAccounts">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-ok" data-icon="activity"></div><div><div class="stat-label">可分配</div><div class="stat-value" id="cdtSummaryPool">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-warn" data-icon="triangle-alert"></div><div><div class="stat-label">已踢出</div><div class="stat-value" id="cdtSummaryEvicted">0</div></div></div>
          <div class="stat"><div class="stat-icon tone-neutral" data-icon="server"></div><div><div class="stat-label">分组 / 域名</div><div class="stat-value" id="cdtSummaryGroups">0 / 0</div></div></div>
        </div>
        <div id="cdtNotice" class="notice" hidden><span data-icon="triangle-alert"></span><span id="cdtNoticeText"></span></div>

        <div class="panel-grid">
          <details class="panel" id="panelCdtSettings" open>
            <summary class="panel-head" title="展开或收起调度规则"><div><h2>调度规则</h2><p>组内字段留空时跟随全局</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="cdtSettingsForm">
            <div class="panel-body form-grid">
              <label class="check-row wide"><input id="cdtEnabled" type="checkbox">启用 CDT 流量调度</label>
              <div class="field"><label for="cdtSwitchMode">全局切换模式</label><select id="cdtSwitchMode"><option value="both">定时 + 负载均衡</option><option value="time">定时轮巡</option><option value="load_balance">负载均衡</option><option value="dynamic">动态切换</option></select></div>
              <div class="field"><label for="cdtQuotaGb">默认月度额度（GB）</label><input id="cdtQuotaGb" type="number" min="1" step="1" required></div>
              <div class="field"><label for="cdtProtection">保护阈值（%）</label><input id="cdtProtection" type="number" min="1" max="100" step="0.5" required></div>
              <div class="field"><label for="cdtDiffMode">差值判定</label><select id="cdtDiffMode"><option value="percent">按百分比</option><option value="gb">按 GB</option></select></div>
              <div class="field"><label for="cdtDiffPct">差值阈值（%）</label><input id="cdtDiffPct" type="number" min="0" step="0.5" required></div>
              <div class="field"><label for="cdtDiffGb">差值阈值（GB）</label><input id="cdtDiffGb" type="number" min="0" step="0.5" required></div>
              <div class="field"><label for="cdtExclusion">超阈值动作</label><select id="cdtExclusion"><option value="none">只踢出，不停机</option><option value="stop">停机</option><option value="stop_charging">节省停机</option></select></div>
              <div class="field"><label for="cdtIdle">闲时动作</label><select id="cdtIdle"><option value="none">不处理</option><option value="stop">停机</option><option value="stop_charging">节省停机</option></select></div>
              <div class="field"><label for="cdtIntervalHours">间隔切换（小时）</label><input id="cdtIntervalHours" type="number" min="0" max="24" required></div>
              <div class="field"><label for="cdtCustomMinutes">自定义间隔（分钟）</label><input id="cdtCustomMinutes" type="number" min="0" max="1440" required></div>
              <div class="field"><label for="cdtStartTime">间隔起点</label><input id="cdtStartTime" type="time" step="1"></div>
              <div class="field"><label for="cdtFixedTime">每天固定切换</label><input id="cdtFixedTime" type="time"></div>
              <div class="field"><label for="cdtTimeMode">按时间切换方式</label><select id="cdtTimeMode"><option value="">自动</option><option value="interval">间隔</option><option value="fixed_time">固定时刻</option><option value="off">关闭</option></select></div>
              <div class="field"><label for="cdtDynamicMinutes">动态模式间隔（分钟）</label><input id="cdtDynamicMinutes" type="number" min="30" max="1440" required></div>
              <div class="field"><label for="cdtFallback">备用地址</label><input id="cdtFallback" autocomplete="off" required></div>
              <div class="field"><label for="cdtRecovery">用量回落动作</label><select id="cdtRecovery"><option value="start">自动拉起</option><option value="keep_stopped">保持停机</option></select></div>
              <div class="field"><label for="cdtReportTime">每日报告时间</label><input id="cdtReportTime" type="time" required></div>
              <div class="field"><label for="cdtCheckMinutes">调度检查间隔（分钟）</label><input id="cdtCheckMinutes" type="number" min="1" max="1440" required></div>
            </div>
            <div class="panel-body form-grid">
              <div class="field wide"><label for="cdtCfToken">Cloudflare API Token</label><input id="cdtCfToken" type="password" autocomplete="off" placeholder="已保存，留空不修改"><div class="muted small">需要 Zone.DNS 编辑权限；Token 只保存在权限 600 的配置文件中</div></div>
              <div class="field"><label for="cdtCfZone">默认 Zone</label><input id="cdtCfZone" autocomplete="off" placeholder="example.com"></div>
              <div class="field"><label for="cdtCfEmail">账户邮箱</label><input id="cdtCfEmail" autocomplete="off" placeholder="可选"></div>
              <label class="check-row"><input id="cdtReportEnabled" type="checkbox">启用每日报告</label>
              <label class="check-row"><input id="cdtNotifyAlarm" type="checkbox">80% 阈值告警</label>
              <label class="check-row"><input id="cdtNotifyGroup" type="checkbox">分组切换通知</label>
              <label class="check-row"><input id="cdtNotifyEip" type="checkbox">更换 EIP 通知</label>
            </div>
            <div class="panel-actions"><button class="button primary" type="submit"><span data-icon="save"></span>保存调度规则</button></div>
            </form>
          </details>
        </div>

        <details class="panel full" id="panelCdtAccounts" open>
          <summary class="panel-head" title="展开或收起账号"><div><h2>账号实例</h2><p>同一 AccessKey 下多台实例共用 CDT 流量，可分别设阈值</p></div><div class="panel-head-meta"><strong id="cdtAccountCount">0 个账号</strong></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
          <div class="panel-actions" style="padding:0 18px 10px"><button id="cdtAddAccountButton" class="button primary" type="button"><span data-icon="plus"></span>添加账号</button></div>
          <div id="cdtAccounts" class="node-list"></div>
        </details>

        <div class="panel-grid">
          <details class="panel" id="panelCdtGroups" open>
            <summary class="panel-head" title="展开或收起分组"><div><h2>分组</h2><p>1 个分组 = 1 个 IP 池 + 最多 1 个域名</p></div><div class="panel-head-meta"><strong id="cdtGroupCount">0 个分组</strong></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <div class="panel-actions" style="padding:0 18px 10px"><button id="cdtAddGroupButton" class="button secondary" type="button"><span data-icon="plus"></span>新建分组</button></div>
            <div id="cdtGroups" class="node-list"></div>
          </details>
          <details class="panel" id="panelCdtDomains" open>
            <summary class="panel-head" title="展开或收起域名"><div><h2>域名与 DDNS</h2><p>Cloudflare Zone + 记录，IP 不变不发请求</p></div><div class="panel-head-meta"><strong id="cdtDomainCount">0 个域名</strong></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <div class="panel-actions" style="padding:0 18px 10px"><button id="cdtAddDomainButton" class="button secondary" type="button"><span data-icon="plus"></span>添加域名</button></div>
            <div id="cdtDomains" class="node-list"></div>
          </details>
        </div>
      </section>

      <section id="telegramTab" class="tab-panel" hidden>
        <div class="section-heading">
          <div><h1>Telegram</h1><p id="telegramCurrent">正在读取当前连接方式</p></div>
          <div class="section-actions"><button id="telegramTestButton" class="button primary" type="button"><span data-icon="send"></span>发送测试消息</button></div>
        </div>
        <div class="panel-grid">
          <details class="panel" id="panelTelegramIdentity">
            <summary class="panel-head" title="展开或收起机器人配置"><div><h2>机器人身份</h2><p>密钥留空时保留原配置</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="telegramIdentityForm">
            <div class="panel-body form-grid">
              <div class="field wide"><label for="tgToken">Bot Token</label><input id="tgToken" type="password" autocomplete="off" placeholder="已保存，留空不修改"></div>
              <div class="field"><label for="tgChatId">Chat ID</label><input id="tgChatId" autocomplete="off" required></div>
              <div class="field"><label for="tgTimeout">请求超时（秒）</label><input id="tgTimeout" type="number" min="3" max="60" required></div>
              <div class="field"><label for="tgRetries">重试次数</label><input id="tgRetries" type="number" min="1" max="5" required></div>
              <div class="field wide"><div class="toggle-row"><div><strong>Bot 控制</strong><div class="muted small">仅授权管理员私聊可用</div></div><label class="switch"><input id="tgControlEnabled" type="checkbox"><span></span></label></div></div>
              <div id="tgControlAdminsField" class="field wide"><label for="tgControlAdmins">管理员 Telegram 用户 ID</label><input id="tgControlAdmins" autocomplete="off" placeholder="留空使用正数私聊 Chat ID"><div id="tgControlHint" class="muted small"></div></div>
            </div>
            <div class="panel-actions"><button class="button primary" type="submit"><span data-icon="save"></span>保存机器人配置</button></div>
            </form>
          </details>

          <details class="panel" id="panelTelegramConnection">
            <summary class="panel-head" title="展开或收起 Telegram 连接设置"><div><h2>连接方式</h2><p id="connectionDescription">直连</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="connectionForm">
            <div class="panel-body">
              <div class="mode-grid" role="radiogroup" aria-label="Telegram 连接方式">
                <label class="mode-option"><input type="radio" name="connectionMode" value="direct"><span>直连</span></label>
                <label class="mode-option"><input type="radio" name="connectionMode" value="socks5"><span>SOCKS5</span></label>
                <label class="mode-option"><input type="radio" name="connectionMode" value="http"><span>HTTP/HTTPS</span></label>
                <label class="mode-option"><input type="radio" name="connectionMode" value="node"><span>节点链接</span></label>
                <label class="mode-option"><input type="radio" name="connectionMode" value="api_proxy"><span>API 反代</span></label>
              </div>
              <div class="connection-fields">
                <div id="proxyField" class="field" hidden><label for="proxyUrl">代理地址</label><input id="proxyUrl" type="password" autocomplete="off" placeholder="已保存，留空不修改"></div>
                <div id="nodeField" class="field" hidden><label for="nodeSelect">已保存节点</label><select id="nodeSelect"></select></div>
                <div id="apiProxyField" class="field" hidden><label for="apiBaseUrl">Telegram API 基础地址</label><input id="apiBaseUrl" autocomplete="off" placeholder="https://example.com"></div>
              </div>
              <div id="connectionResult" class="inline-result" hidden></div>
            </div>
            <div class="panel-actions">
              <button id="connectionTestButton" class="button secondary" type="button"><span data-icon="gauge"></span>单独检测</button>
              <button class="button primary" type="submit"><span data-icon="save"></span>测试并保存</button>
            </div>
            </form>
          </details>

          <details class="panel full" id="panelTelegramNodes">
            <summary class="panel-head" title="展开或收起节点管理"><div><h2>节点管理</h2><p>VLESS、VMess、Shadowsocks、Trojan、Hysteria2、TUIC、AnyTLS；订阅会自动选择可用节点</p></div><div class="panel-head-meta"><strong id="nodeCount">0 个节点</strong><span id="subscriptionStatus">未配置订阅</span></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="nodeAddForm" class="panel-body">
              <div class="field"><label for="nodeUrl">节点链接或订阅地址</label><textarea id="nodeUrl" autocomplete="off" placeholder="vless://、vmess://、ss://、trojan://、hy2://、tuic://、anytls:// 或 https://" required></textarea></div>
              <div style="display:flex;justify-content:flex-end;gap:8px;flex-wrap:wrap"><button id="nodeDeleteAllButton" class="button small danger" type="button"><span data-icon="trash-2"></span>一键删除全部节点</button><button class="button primary" type="submit"><span data-icon="plus"></span>导入订阅或测试保存节点</button></div>
              <div id="nodeResult" class="inline-result" hidden></div>
            </form>
            <div id="nodeList" class="node-list"></div>
          </details>
        </div>
      </section>

      <section id="logsTab" class="tab-panel" hidden>
        <div class="section-heading">
          <div><h1>运行日志</h1><p id="logsDescription">系统总日志 · 最近 200 行</p></div>
          <div class="section-actions log-actions">
            <select id="logSource" class="log-source" aria-label="日志来源"><option value="system">系统总日志</option></select>
            <button id="instanceLogToggle" class="button secondary" type="button" hidden><span data-icon="terminal"></span><span id="instanceLogToggleText">启用独立日志</span></button>
            <button id="logsRefresh" class="button secondary" type="button"><span data-icon="refresh-cw"></span>刷新</button>
          </div>
        </div>
        <pre id="logView" class="log-view">正在读取...</pre>
      </section>

      <section id="settingsTab" class="tab-panel" hidden>
        <div class="section-heading"><div><h1>设置</h1><p>后台检测与网页入口</p></div></div>
        <div class="panel-grid">
          <details class="panel" id="panelSettingsGlobal">
            <summary class="panel-head" title="展开或收起全局检测设置"><div><h2>全局检测设置</h2><p>下一轮自动读取新配置</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="settingsForm">
            <div class="panel-body form-grid">
              <div class="field"><label for="intervalSeconds">检测间隔（秒）</label><input id="intervalSeconds" type="number" min="60" max="86400" required></div>
              <div class="field"><label for="billingCacheSeconds">账单缓存（秒）</label><input id="billingCacheSeconds" type="number" min="300" max="86400" required></div>
              <div class="field"><label for="notificationMode">Telegram 通知模式</label><select id="notificationMode"><option value="always">每轮通知</option><option value="events">仅事件与变化</option><option value="errors">仅错误</option></select></div>
              <label class="check-row"><input id="forceIpv4" type="checkbox">网络请求优先使用 IPv4</label>
              <label class="check-row"><input id="notifyOnStart" type="checkbox">服务启动时发送通知</label>
              <div class="field"><label for="startWait">开机确认等待（秒）</label><input id="startWait" type="number" min="0" max="600" required></div>
              <div class="field"><label for="stopWait">关机确认等待（秒）</label><input id="stopWait" type="number" min="0" max="600" required></div>
              <div class="field"><label for="globalStopMode">默认停机模式</label><select id="globalStopMode"><option value="KeepCharging">普通停机（继续计费）</option><option value="StopCharging">节省停机（回收计算资源）</option></select></div>
              <div class="field"><label for="pollSeconds">状态轮询间隔（秒）</label><input id="pollSeconds" type="number" min="1" max="60" required></div>
              <label class="check-row wide"><input id="watchdogEnabled" type="checkbox">启用监控失联看门狗</label>
              <div class="field"><label for="watchdogTimeout">心跳超时（秒）</label><input id="watchdogTimeout" type="number" min="120" max="86400" required></div>
              <div class="field"><label for="watchdogFailures">连续失败次数</label><input id="watchdogFailures" type="number" min="1" max="10" required></div>
            </div>
            <div class="panel-actions"><button class="button primary" type="submit"><span data-icon="save"></span>保存全局设置</button></div>
            </form>
          </details>

          <details class="panel" id="panelSettingsWeb">
            <summary class="panel-head" title="展开或收起网页控制面板设置"><div><h2>网页控制面板</h2><p>支持 HTTP 与 HTTPS 反向代理访问</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="webSettingsForm">
            <div class="panel-body form-grid">
              <label class="check-row wide"><input id="webEnabled" type="checkbox">启用网页控制面板</label>
              <div class="field"><label for="webHost">监听方式</label><select id="webHost"><option value="127.0.0.1">仅本机 127.0.0.1</option><option value="0.0.0.0">所有 IPv4 网卡</option></select></div>
              <div class="field"><label for="webPort">端口</label><input id="webPort" type="number" min="1024" max="65535" required></div>
              <div class="field wide"><label for="webUsername">登录用户名</label><input id="webUsername" autocomplete="username" required></div>
              <div class="field"><label for="webPassword">新密码</label><input id="webPassword" type="password" autocomplete="new-password" placeholder="已保存，留空不修改"></div>
              <div class="field"><label for="webPasswordConfirm">确认新密码</label><input id="webPasswordConfirm" type="password" autocomplete="new-password" placeholder="再次输入新密码"></div>
              <p id="webWarning" class="wide muted small"></p>
            </div>
            <div class="panel-actions"><button class="button primary" type="submit"><span data-icon="save"></span>保存并应用</button></div>
            </form>
          </details>
        </div>
      </section>

      <section id="systemTab" class="tab-panel" hidden>
        <div class="section-heading"><div><h1>系统</h1><p>服务状态与 GitHub 版本</p></div></div>
        <div class="panel-grid">
          <details class="panel" id="panelSystemRuntime">
            <summary class="panel-head" title="展开或收起运行环境"><div><h2>运行环境</h2><p>当前安装实例</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <div class="panel-body system-list">
              <div class="system-row"><span>调度后端</span><strong id="systemBackend">--</strong></div>
              <div class="system-row"><span>访问 IPv4</span><strong id="systemLocalIp">--</strong></div>
              <div class="system-row"><span>浏览器地址</span><strong id="systemBrowserUrl">--</strong></div>
              <div class="system-row"><span>当前版本</span><strong id="systemCurrentVersion">--</strong></div>
            </div>
            <div class="panel-actions"><button id="restartServiceButton" class="button warning" type="button"><span data-icon="refresh-cw"></span>重启后台服务</button></div>
          </details>
          <details class="panel" id="panelSystemUpdate">
            <summary class="panel-head" title="展开或收起 GitHub 更新"><div><h2>GitHub 更新</h2><p>从正式发布版本更新</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <div class="panel-body system-list">
              <div class="system-row"><span>本机版本</span><strong id="updateCurrentVersion">--</strong></div>
              <div class="system-row"><span>GitHub 版本</span><strong id="updateLatestVersion">尚未检查</strong></div>
              <div id="updateResult" class="inline-result" hidden></div>
              <div id="updateProgress" class="update-progress" hidden>
                <div class="update-progress-head"><span id="updateProgressText">准备更新</span><strong id="updateProgressPercent">0%</strong></div>
                <progress id="updateProgressBar" max="100" value="0" aria-label="更新进度"></progress>
              </div>
            </div>
            <div class="panel-actions"><button id="checkUpdateButton" class="button secondary" type="button"><span data-icon="search"></span>检查更新</button><button id="installUpdateButton" class="button primary" type="button" disabled><span data-icon="download"></span>安装更新</button></div>
          </details>
          <details class="panel" id="panelSystemBackup">
            <summary class="panel-head" title="展开或收起加密备份"><div><h2>加密备份</h2><p>AES-256-GCM，本机和下载文件各保留一份</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="backupCreateForm">
            <div class="panel-body form-grid">
              <div class="field wide"><label for="backupPassword">备份密码</label><input id="backupPassword" type="password" minlength="8" autocomplete="new-password" required></div>
              <label class="check-row"><input id="backupState" type="checkbox" checked>包含状态</label>
              <label class="check-row"><input id="backupLogs" type="checkbox" checked>包含日志</label>
            </div>
            <div class="panel-actions"><button class="button primary" type="submit"><span data-icon="download"></span>创建并下载</button></div>
            </form>
          </details>
          <details class="panel" id="panelSystemRestore">
            <summary class="panel-head" title="展开或收起恢复备份"><div><h2>恢复备份</h2><p>必须先预览差异，再允许恢复</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="backupRestoreForm">
            <div class="panel-body form-grid">
              <div class="field wide"><label for="restoreFile">备份文件</label><input id="restoreFile" type="file" accept=".agbackup,application/json" required></div>
              <div class="field wide"><label for="restorePassword">备份密码</label><input id="restorePassword" type="password" minlength="8" autocomplete="current-password" required></div>
              <label class="check-row wide"><input id="restoreLogs" type="checkbox" checked>恢复备份中的日志</label>
              <div id="restorePreview" class="inline-result wide" hidden></div>
            </div>
            <div class="panel-actions"><button id="previewRestoreButton" class="button secondary" type="button"><span data-icon="search"></span>预览差异</button><button id="restoreBackupButton" class="button warning" type="submit" disabled><span data-icon="refresh-cw"></span>确认恢复</button></div>
            </form>
          </details>
          <details class="panel full" id="panelSystemS3">
            <summary class="panel-head" title="展开或收起 AWS S3 自动备份"><div><h2>AWS S3 自动备份</h2><p>AES-256-GCM 加密后上传，兼容 R2 与 MinIO</p></div><div class="panel-head-meta"><span id="s3BackupStatus">未配置</span></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <form id="s3BackupForm">
            <div class="panel-body form-grid">
              <label class="check-row wide"><input id="s3Enabled" type="checkbox">启用自动备份</label>
              <div class="field"><label for="s3Bucket">Bucket</label><input id="s3Bucket" autocomplete="off"></div>
              <div class="field"><label for="s3Region">Region</label><input id="s3Region" placeholder="us-east-1"></div>
              <div class="field wide"><label for="s3Endpoint">自定义 Endpoint</label><input id="s3Endpoint" type="url" placeholder="AWS S3 留空；R2/MinIO 填写 HTTPS 地址"></div>
              <div class="field"><label for="s3Prefix">对象目录前缀</label><input id="s3Prefix" placeholder="aliyun-guard"></div>
              <div class="field"><label for="s3AddressingStyle">寻址方式</label><select id="s3AddressingStyle"><option value="auto">自动</option><option value="path">路径寻址</option><option value="virtual">虚拟主机寻址</option></select></div>
              <label class="check-row wide"><input id="s3IamRole" type="checkbox">使用 EC2 IAM Role 或环境凭据</label>
              <div id="s3CredentialFields" class="wide form-grid">
                <div class="field"><label for="s3AccessKey">Access Key ID</label><input id="s3AccessKey" type="password" autocomplete="off"></div>
                <div class="field"><label for="s3SecretKey">Secret Access Key</label><input id="s3SecretKey" type="password" autocomplete="off"></div>
                <div class="field wide"><label for="s3SessionToken">Session Token</label><input id="s3SessionToken" type="password" autocomplete="off" placeholder="长期密钥留空"></div>
                <label class="check-row wide"><input id="s3ClearSessionToken" type="checkbox">清除已保存的 Session Token</label>
              </div>
              <div class="field wide"><label for="s3BackupPassword">加密备份密码</label><input id="s3BackupPassword" type="password" minlength="8" autocomplete="new-password"></div>
              <div class="field"><label for="s3Schedule">周期</label><select id="s3Schedule"><option value="hourly">每小时</option><option value="daily">每天</option><option value="weekly">每周</option></select></div>
              <div class="field"><label for="s3Time">执行时间</label><input id="s3Time" type="time"></div>
              <div id="s3WeekdayField" class="field"><label for="s3Weekday">星期</label><select id="s3Weekday"><option value="0">周一</option><option value="1">周二</option><option value="2">周三</option><option value="3">周四</option><option value="4">周五</option><option value="5">周六</option><option value="6">周日</option></select></div>
              <div class="field"><label for="s3Retention">保留份数</label><input id="s3Retention" type="number" min="1" max="365"></div>
              <label class="check-row"><input id="s3IncludeState" type="checkbox">包含运行状态</label>
              <label class="check-row"><input id="s3IncludeLogs" type="checkbox">包含日志</label>
              <div class="field"><label for="s3Notification">Telegram 通知</label><select id="s3Notification"><option value="errors">仅失败</option><option value="always">成功和失败</option><option value="none">不通知</option></select></div>
              <div class="field"><label for="s3Encryption">服务端加密</label><select id="s3Encryption"><option value="AES256">SSE-S3</option><option value="aws:kms">SSE-KMS</option><option value="">关闭</option></select></div>
              <div id="s3KmsField" class="field wide"><label for="s3KmsKey">KMS Key ID / ARN</label><input id="s3KmsKey" type="password" autocomplete="off"></div>
              <div id="s3Result" class="inline-result wide" hidden></div>
            </div>
            <div class="panel-actions"><button id="s3TestButton" class="button secondary" type="button"><span data-icon="gauge"></span>测试连接</button><button id="s3RunButton" class="button secondary" type="button"><span data-icon="upload"></span>立即备份</button><button id="s3ListButton" class="button secondary" type="button"><span data-icon="search"></span>云端备份</button><button class="button primary" type="submit"><span data-icon="save"></span>保存设置</button></div>
            <div id="s3BackupList" class="node-list"></div>
            </form>
          </details>
          <details class="panel full" id="panelSystemRollback">
            <summary class="panel-head" title="展开或收起程序版本回滚"><div><h2>程序版本回滚</h2><p>恢复更新前程序文件，不覆盖配置、状态和日志</p></div><span class="panel-chev" data-icon="chevron-down"></span></summary>
            <div class="panel-body form-grid"><div class="field wide"><label for="rollbackSnapshot">程序快照</label><select id="rollbackSnapshot"></select></div></div>
            <div class="panel-actions"><button id="rollbackButton" class="button warning" type="button" disabled><span data-icon="refresh-cw"></span>回滚并重启</button></div>
          </details>
        </div>
      </section>
    </main>
  </div>

  <dialog id="instanceDialog" class="wide-dialog">
    <form id="instanceForm">
      <div class="dialog-head"><h2 id="instanceDialogTitle">添加监控实例</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="form-grid">
          <div class="field"><label for="instanceName">备注名称</label><input id="instanceName" required></div>
          <div class="field"><label for="instanceRegion">Region ID</label><input id="instanceRegion" placeholder="cn-hongkong" required></div>
          <div class="field wide"><label for="instanceId">ECS 实例 ID</label><input id="instanceId" placeholder="i-xxxxxxxx" required></div>
          <div class="field"><label for="instanceAk">AccessKey ID</label><input id="instanceAk" type="password" autocomplete="off" placeholder="已保存，留空不修改"></div>
          <div class="field"><label for="instanceSk">AccessKey Secret</label><input id="instanceSk" type="password" autocomplete="off" placeholder="已保存，留空不修改"></div>
          <div class="field"><label for="trafficLimit">CDT 关机阈值（GB）</label><input id="trafficLimit" type="number" min="0.01" step="0.01" required></div>
          <div class="field"><label for="instanceStopMode">停机模式</label><select id="instanceStopMode"><option value="">跟随全局默认</option><option value="KeepCharging">普通停机（继续计费）</option><option value="StopCharging">节省停机（回收计算资源）</option></select></div>
          <label class="check-row"><input id="actionsEnabled" type="checkbox">允许自动开机与关机</label>
          <label class="check-row"><input id="instanceLogEnabled" type="checkbox">记录该实例独立日志</label>
          <label class="check-row"><input id="billingEnabled" type="checkbox">查询本月实例账单</label>
          <div id="billingSiteField" class="field"><label for="billingSite">账单站点</label><select id="billingSite"><option value="china">阿里云中国站</option><option value="international">阿里云国际站</option><option value="custom">自定义</option></select></div>
          <div id="billingCustomFields" class="wide form-grid" hidden>
            <div class="field"><label for="billingEndpoint">BSS Endpoint</label><input id="billingEndpoint"></div>
            <div class="field"><label for="billingRegion">BSS 签名 Region</label><input id="billingRegion"></div>
            <div class="field"><label for="billingCurrencyCode">币种代码</label><input id="billingCurrencyCode" maxlength="8"></div>
            <div class="field"><label for="billingCurrencySymbol">币种符号</label><input id="billingCurrencySymbol" maxlength="8"></div>
          </div>
          <label class="check-row wide"><input id="instanceScheduleEnabled" type="checkbox">启用每日定时开关机</label>
          <div class="field"><label for="instanceStartTime">每日开机时间</label><input id="instanceStartTime" type="time" required></div>
          <div class="field"><label for="instanceStopTime">每日关机时间</label><input id="instanceStopTime" type="time" required></div>
        </div>
        <div id="instanceValidation" class="inline-result" hidden></div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button class="button primary" type="submit"><span data-icon="save"></span>校验并保存</button></div>
    </form>
  </dialog>

  <dialog id="scheduleDialog">
    <form id="scheduleForm">
      <div class="dialog-head"><h2 id="scheduleTitle">定时开关机</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="toggle-row"><div><strong>每日计划</strong><div class="muted small">按服务器本地时间</div></div><label class="switch"><input id="scheduleEnabled" type="checkbox"><span></span></label></div>
        <div class="settings-grid">
          <div class="field"><label for="startTime">开机时间</label><input id="startTime" type="time" required></div>
          <div class="field"><label for="stopTime">关机时间</label><input id="stopTime" type="time" required></div>
        </div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button class="button primary" type="submit"><span data-icon="save"></span>保存计划</button></div>
    </form>
  </dialog>

  <dialog id="discoveryDialog" class="wide-dialog">
    <form id="discoveryForm">
      <div class="dialog-head"><h2>自动发现阿里云 ECS</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="form-grid">
          <div class="field"><label for="discoverAk">AccessKey ID</label><input id="discoverAk" type="password" autocomplete="off" required></div>
          <div class="field"><label for="discoverSk">AccessKey Secret</label><input id="discoverSk" type="password" autocomplete="off" required></div>
          <div class="field wide"><label for="discoverRegions">Region ID（逗号分隔）</label><input id="discoverRegions" placeholder="留空扫描内置 Region"></div>
          <div class="field"><label for="discoverTagKey">标签键</label><input id="discoverTagKey" placeholder="可留空"></div>
          <div class="field"><label for="discoverTagValue">标签值</label><input id="discoverTagValue" placeholder="可留空"></div>
          <div class="field"><label for="discoverLimit">统一关机阈值（GB）</label><input id="discoverLimit" type="number" min="0.01" step="0.01" value="180" required></div>
          <div class="field"><label for="discoverBillingSite">账单站点</label><select id="discoverBillingSite"><option value="china">阿里云中国站</option><option value="international">阿里云国际站</option></select></div>
          <label class="check-row wide"><input id="discoverActions" type="checkbox" checked>允许导入的实例自动开关机</label>
        </div>
        <div id="discoveryResult" class="inline-result" hidden></div>
        <div id="discoveryList" class="node-list"></div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button id="scanInstancesButton" class="button secondary" type="button"><span data-icon="search"></span>扫描实例</button><button id="importInstancesButton" class="button primary" type="submit" disabled><span data-icon="plus"></span>导入所选</button></div>
    </form>
  </dialog>

  <dialog id="cdtAccountDialog" class="wide-dialog">
    <form id="cdtAccountForm">
      <div class="dialog-head"><h2 id="cdtAccountDialogTitle">添加账号</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="form-grid">
          <div class="field"><label for="cdtAccName">名称</label><input id="cdtAccName" required></div>
          <div class="field"><label for="cdtAccRegion">Region</label><input id="cdtAccRegion" placeholder="cn-hongkong" required></div>
          <div class="field"><label for="cdtAccInstance">实例 ID</label><input id="cdtAccInstance" placeholder="i-xxxxxxxx" required></div>
          <div class="field"><label for="cdtAccSite">账单站点</label><select id="cdtAccSite"><option value="global">国际站</option><option value="cn">中国站</option></select></div>
          <div class="field wide"><label for="cdtAccAk">AccessKey ID</label><input id="cdtAccAk" autocomplete="off" required></div>
          <div class="field wide"><label for="cdtAccSk">AccessKey Secret</label><input id="cdtAccSk" type="password" autocomplete="off" placeholder="留空保留原值"><div class="muted small">用 RAM 子账号，只需 ECS/VPC/CDT 只读与开关机权限</div></div>
          <div class="field"><label for="cdtAccQuota">月度额度（GB）</label><input id="cdtAccQuota" type="number" min="1" step="1" required></div>
          <div class="field"><label for="cdtAccPriority">优先级</label><input id="cdtAccPriority" type="number" min="0" step="1"></div>
          <div class="field"><label for="cdtAccProtection">保护阈值（%）</label><input id="cdtAccProtection" type="number" min="1" max="100" step="0.5" placeholder="留空跟随全局"></div>
          <div class="field"><label for="cdtAccDiffPct">差值阈值（%）</label><input id="cdtAccDiffPct" type="number" min="0" step="0.5" placeholder="留空跟随全局"></div>
          <div class="field"><label for="cdtAccDiffGb">差值阈值（GB）</label><input id="cdtAccDiffGb" type="number" min="0" step="0.5" placeholder="留空跟随全局"></div>
          <div class="field"><label for="cdtAccExclusion">超阈值动作</label><select id="cdtAccExclusion"><option value="">跟随全局</option><option value="none">只踢出</option><option value="stop">停机</option><option value="stop_charging">节省停机</option></select></div>
          <div class="field"><label for="cdtAccRecovery">用量回落</label><select id="cdtAccRecovery"><option value="">跟随全局</option><option value="start">自动拉起</option><option value="keep_stopped">保持停机</option></select></div>
          <div class="field"><label for="cdtAccOn">每日开机</label><input id="cdtAccOn" type="time"></div>
          <div class="field"><label for="cdtAccOff">每日关机</label><input id="cdtAccOff" type="time"></div>
          <div class="field wide"><label>加入分组</label><div id="cdtAccGroups" class="check-grid"></div></div>
          <label class="check-row"><input id="cdtAccDdns" type="checkbox" checked>参与 DDNS 分配池</label>
          <label class="check-row"><input id="cdtAccDaily" type="checkbox">启用每日开关机窗口</label>
          <label class="check-row"><input id="cdtAccBilling" type="checkbox" checked>查询 BSS 账单</label>
        </div>
        <div id="cdtAccountResult" class="inline-result" hidden></div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button class="button primary" type="submit"><span data-icon="save"></span>保存账号</button></div>
    </form>
  </dialog>

  <dialog id="cdtGroupDialog">
    <form id="cdtGroupForm">
      <div class="dialog-head"><h2 id="cdtGroupDialogTitle">新建分组</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="form-grid">
          <div class="field wide"><label for="cdtGroupName">分组名称</label><input id="cdtGroupName" required></div>
          <div class="field"><label for="cdtGroupMode">切换模式</label><select id="cdtGroupMode"><option value="">跟随全局</option><option value="time">定时轮巡</option><option value="load_balance">负载均衡</option><option value="dynamic">动态切换</option></select></div>
          <div class="field"><label for="cdtGroupIntervalHours">间隔（小时）</label><input id="cdtGroupIntervalHours" type="number" min="0" max="24"></div>
          <div class="field"><label for="cdtGroupCustomMinutes">自定义间隔（分钟）</label><input id="cdtGroupCustomMinutes" type="number" min="0" max="1440"></div>
          <div class="field"><label for="cdtGroupStartTime">间隔起点</label><input id="cdtGroupStartTime" type="time" step="1"></div>
          <div class="field"><label for="cdtGroupFixedTime">每天固定切换</label><input id="cdtGroupFixedTime" type="time"></div>
          <div class="field"><label for="cdtGroupTimeMode">按时间切换方式</label><select id="cdtGroupTimeMode"><option value="">跟随</option><option value="interval">间隔</option><option value="fixed_time">固定时刻</option><option value="off">关闭</option></select></div>
          <div class="field"><label for="cdtGroupDynamic">动态间隔（分钟）</label><input id="cdtGroupDynamic" type="number" min="30" max="1440"></div>
          <div class="field"><label for="cdtGroupDiffMode">差值判定</label><select id="cdtGroupDiffMode"><option value="">跟随全局</option><option value="percent">按百分比</option><option value="gb">按 GB</option></select></div>
          <div class="field"><label for="cdtGroupDiffPct">差值（%）</label><input id="cdtGroupDiffPct" type="number" min="0" step="0.5"></div>
          <div class="field"><label for="cdtGroupDiffGb">差值（GB）</label><input id="cdtGroupDiffGb" type="number" min="0" step="0.5"></div>
          <div class="field"><label for="cdtGroupExclusion">超阈值动作</label><select id="cdtGroupExclusion"><option value="">跟随全局</option><option value="none">只踢出</option><option value="stop">停机</option><option value="stop_charging">节省停机</option></select></div>
          <div class="field"><label for="cdtGroupIdle">闲时动作</label><select id="cdtGroupIdle"><option value="">跟随全局</option><option value="none">不处理</option><option value="stop">停机</option><option value="stop_charging">节省停机</option></select></div>
          <label class="check-row wide"><input id="cdtGroupPaused" type="checkbox">暂停该分组（域名指向 0.0.0.0）</label>
        </div>
        <div id="cdtGroupResult" class="inline-result" hidden></div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button class="button primary" type="submit"><span data-icon="save"></span>保存分组</button></div>
    </form>
  </dialog>

  <dialog id="cdtDomainDialog">
    <form id="cdtDomainForm">
      <div class="dialog-head"><h2 id="cdtDomainDialogTitle">添加域名</h2><button class="icon-button" type="button" data-close-dialog title="关闭" aria-label="关闭" data-icon="x"></button></div>
      <div class="dialog-body">
        <div class="form-grid">
          <div class="field wide"><label for="cdtDomName">域名</label><input id="cdtDomName" placeholder="hk.example.com" required></div>
          <div class="field"><label for="cdtDomZone">Cloudflare Zone</label><input id="cdtDomZone" placeholder="留空自动推导"></div>
          <div class="field"><label for="cdtDomGroup">所属分组</label><select id="cdtDomGroup"><option value="">不分组</option></select></div>
          <div class="field"><label for="cdtDomType">记录类型</label><select id="cdtDomType"><option value="A">A</option><option value="AAAA">AAAA</option><option value="CNAME">CNAME</option></select></div>
          <div class="field"><label for="cdtDomTtl">TTL（1=自动）</label><input id="cdtDomTtl" type="number" min="1" max="86400" value="1"></div>
          <div class="field"><label for="cdtDomPriority">优先级</label><input id="cdtDomPriority" type="number" min="0" value="0"></div>
          <label class="check-row"><input id="cdtDomProxied" type="checkbox">启用 Cloudflare 代理</label>
          <label class="check-row"><input id="cdtDomEnabled" type="checkbox" checked>启用该域名</label>
        </div>
        <div id="cdtDomainResult" class="inline-result" hidden></div>
      </div>
      <div class="dialog-actions"><button class="button secondary" type="button" data-close-dialog>取消</button><button class="button primary" type="submit"><span data-icon="save"></span>保存域名</button></div>
    </form>
  </dialog>

  <dialog id="confirmDialog">
    <form id="confirmForm" method="dialog">
      <div class="dialog-head"><h2 id="confirmTitle">确认操作</h2><button class="icon-button" type="submit" value="cancel" title="取消" aria-label="取消" data-icon="x"></button></div>
      <div class="dialog-body"><p id="confirmMessage" class="confirm-message"></p></div>
      <div class="dialog-actions"><button id="confirmCancelButton" class="button secondary" type="submit" value="cancel">取消</button><button id="confirmOkButton" class="button danger" type="submit" value="ok">确认</button></div>
    </form>
  </dialog>

  <div id="toasts" class="toasts" aria-live="polite"></div>

  <noscript><p style="padding:20px;text-align:center">控制台需要启用 JavaScript。</p></noscript>

  <script>
    // Icon paths come from the Lucide icon set (ISC License).
    const ICONS = {
      "activity": '<path d="M22 12h-4l-3 9L9 3l-3 9H2"/>',
      "eye": '<path d="M2.06 12.35a1 1 0 0 1 0-.7C3.74 7.6 7.69 5 12 5c4.31 0 8.26 2.6 9.94 6.65a1 1 0 0 1 0 .7C20.26 16.4 16.31 19 12 19c-4.31 0-8.26-2.6-9.94-6.65"/><circle cx="12" cy="12" r="3"/>',
      "eye-off": '<path d="m2 2 20 20"/><path d="M6.71 6.71C4.93 7.9 3.52 9.6 2.66 11.6a1 1 0 0 0 0 .8C4.27 16.1 7.8 18.5 12 18.5c1.1 0 2.16-.17 3.15-.48"/><path d="M10.73 5.58A10.8 10.8 0 0 1 12 5.5c4.2 0 7.73 2.4 9.34 6.1a1 1 0 0 1 0 .8 10.5 10.5 0 0 1-1.38 2.22"/><path d="M14.12 14.12A3 3 0 0 1 9.88 9.88"/>',
      "log-in": '<path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4"/><polyline points="10 17 15 12 10 7"/><line x1="15" x2="3" y1="12" y2="12"/>',
      "log-out": '<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" x2="9" y1="12" y2="12"/>',
      "refresh-cw": '<path d="M21 12a9 9 0 0 0-15.22-6.22L3 8"/><path d="M3 3v5h5"/><path d="M3 12a9 9 0 0 0 15.22 6.22L21 16"/><path d="M16 16h5v5"/>',
      "layout-dashboard": '<rect width="7" height="9" x="3" y="3" rx="1"/><rect width="7" height="5" x="14" y="3" rx="1"/><rect width="7" height="9" x="14" y="12" rx="1"/><rect width="7" height="5" x="3" y="16" rx="1"/>',
      "terminal": '<polyline points="4 17 10 11 4 5"/><line x1="12" x2="20" y1="19" y2="19"/>',
      "settings": '<path d="M12.22 2h-.44a2 2 0 0 0-2 2v.18a2 2 0 0 1-1 1.73l-.43.25a2 2 0 0 1-2 0l-.15-.08a2 2 0 0 0-2.73.73l-.22.38a2 2 0 0 0 .73 2.73l.15.1a2 2 0 0 1 1 1.72v.51a2 2 0 0 1-1 1.74l-.15.09a2 2 0 0 0-.73 2.73l.22.38a2 2 0 0 0 2.73.73l.15-.08a2 2 0 0 1 2 0l.43.25a2 2 0 0 1 1 1.73V20a2 2 0 0 0 2 2h.44a2 2 0 0 0 2-2v-.18a2 2 0 0 1 1-1.73l.43-.25a2 2 0 0 1 2 0l.15.08a2 2 0 0 0 2.73-.73l.22-.38a2 2 0 0 0-.73-2.73l-.15-.09a2 2 0 0 1-1-1.74v-.51a2 2 0 0 1 1-1.74l.15-.09a2 2 0 0 0 .73-2.73l-.22-.38a2 2 0 0 0-.73-.73l-.15.08a2 2 0 0 1-2 0l-.43-.25a2 2 0 0 1-1-1.73V4a2 2 0 0 0-2-2z"/><circle cx="12" cy="12" r="3"/>',
      "play": '<polygon points="6 3 20 12 6 21 6 3"/>',
      "server": '<rect width="20" height="8" x="2" y="2" rx="2"/><rect width="20" height="8" x="2" y="14" rx="2"/><line x1="6" x2="6.01" y1="6" y2="6"/><line x1="6" x2="6.01" y1="18" y2="18"/>',
      "triangle-alert": '<path d="m21.73 18-8-14a2 2 0 0 0-3.46 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3"/><path d="M12 9v4"/><path d="M12 17h.01"/>',
      "clock": '<circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/>',
      "power": '<path d="M12 2v10"/><path d="M18.4 6.6a9 9 0 1 1-12.77.04"/>',
      "pause": '<rect width="4" height="16" x="6" y="4" rx="1"/><rect width="4" height="16" x="14" y="4" rx="1"/>',
      "calendar-clock": '<path d="M21 7.5V6a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h6.5"/><path d="M16 2v4"/><path d="M8 2v4"/><path d="M3 10h5"/><path d="M17.5 17.5 16 16.3V14"/><circle cx="16" cy="16" r="6"/>',
      "send": '<path d="m22 2-7 20-4-9-9-4Z"/><path d="M22 2 11 13"/>',
      "wrench": '<path d="M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.77-3.77a6 6 0 0 1-7.94 7.94l-6.91 6.91a2.12 2.12 0 0 1-3-3l6.91-6.91a6 6 0 0 1 7.94-7.94z"/>',
      "flask-conical": '<path d="M10 2v7.31"/><path d="M14 9.3V2"/><path d="M8.5 2h7"/><path d="M14 9.3 19.6 19a2 2 0 0 1-1.73 3H6.13a2 2 0 0 1-1.73-3L10 9.3"/><path d="M6.5 16h11"/>',
      "plus": '<path d="M5 12h14"/><path d="M12 5v14"/>',
      "gauge": '<path d="m12 14 4-4"/><path d="M3.34 19a10 10 0 1 1 17.32 0"/>',
      "search": '<circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/>',
      "download": '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" x2="12" y1="15" y2="3"/>',
      "upload": '<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" x2="12" y1="3" y2="15"/>',
      "pencil": '<path d="M12 20h9"/><path d="M16.5 3.5a2.12 2.12 0 0 1 3 3L7 19l-4 1 1-4Z"/>',
      "trash-2": '<path d="M3 6h18"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6"/><path d="M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/><line x1="10" x2="10" y1="11" y2="17"/><line x1="14" x2="14" y1="11" y2="17"/>',
      "shield-check": '<path d="M20 13c0 5-3.5 7.5-8 9-4.5-1.5-8-4-8-9V5l8-3 8 3z"/><path d="m9 12 2 2 4-4"/>',
      "save": '<path d="M15.2 3a2 2 0 0 1 1.4.6l3.8 3.8a2 2 0 0 1 .6 1.4V19a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z"/><path d="M17 21v-8H7v8"/><path d="M7 3v5h8"/>',
      "x": '<path d="M18 6 6 18"/><path d="m6 6 12 12"/>',
      "circle-check": '<circle cx="12" cy="12" r="10"/><path d="m9 12 2 2 4-4"/>',
      "chevron-down": '<path d="m6 9 6 6 6-6"/>',
      "more-horizontal": '<circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/><circle cx="5" cy="12" r="1"/>',
      "sun": '<circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/>',
      "moon": '<path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/>',
      "palette": '<circle cx="13.5" cy="6.5" r=".6" fill="currentColor"/><circle cx="17.5" cy="10.5" r=".6" fill="currentColor"/><circle cx="8.5" cy="7.5" r=".6" fill="currentColor"/><circle cx="6.5" cy="12.5" r=".6" fill="currentColor"/><path d="M12 2C6.5 2 2 6.5 2 12s4.5 10 10 10c.93 0 1.65-.75 1.65-1.69 0-.44-.18-.83-.44-1.12-.29-.29-.44-.65-.44-1.13a1.64 1.64 0 0 1 1.67-1.67h2c3.05 0 5.55-2.5 5.55-5.55C21.97 6.01 17.46 2 12 2z"/>'
    };
    const icon = (name, className = "") => `<svg class="icon ${className}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICONS[name] || ICONS.activity}</svg>`;
    document.querySelectorAll("[data-icon]").forEach(el => { el.innerHTML = icon(el.dataset.icon); });

    const state = { csrf: null, dashboard: null, management: null, logs: null, scheduleIndex: null, instanceIndex: null, timer: null, update: null, updatePolling: false, restoreBackupBase64: null, restorePreviewReady: false, s3RestoreKey: null, s3RestorePreviewReady: false, discoveredInstances: [], discoveryCredentials: null, confirmResolve: null };
    const $ = id => document.getElementById(id);
    const esc = value => String(value ?? "").replace(/[&<>'"]/g, char => ({"&":"&amp;","<":"&lt;",">":"&gt;","'":"&#39;",'"':"&quot;"}[char]));
    const fmtDate = value => value ? new Date(value).toLocaleString("zh-CN", { hour12: false }) : "尚未运行";
    const fmtNum = (value, digits = 2) => value === null || value === undefined ? "--" : Number(value).toFixed(digits);
    // 金额与币种只出现一次：识别得了币种就带符号，认不出才补币种代码。
    const fmtMoney = (amount, currency, symbol) => {
      if (amount === null || amount === undefined) return "--";
      const code = String(currency || "").trim().toUpperCase();
      const mark = String(symbol || "").trim() || (code === "CNY" ? "¥" : code === "USD" ? "$" : "");
      const value = fmtNum(amount);
      return mark ? `${mark}${value}` : (code ? `${value} ${code}` : value);
    };

    async function api(path, options = {}) {
      const headers = { "Accept": "application/json", ...(options.headers || {}) };
      if (options.body && typeof options.body !== "string") {
        headers["Content-Type"] = "application/json";
        options.body = JSON.stringify(options.body);
      }
      if (state.csrf && options.method && options.method !== "GET") headers["X-CSRF-Token"] = state.csrf;
      const response = await fetch(path, { ...options, headers, credentials: "same-origin" });
      let data;
      try { data = await response.json(); } catch (_) { data = { error: `HTTP ${response.status}` }; }
      if (response.status === 401 && path !== "/api/login") showLogin();
      if (!response.ok) {
        const error = new Error(data.error || `请求失败 (${response.status})`);
        error.status = response.status;
        error.details = data.details;
        throw error;
      }
      return data;
    }

    function toast(message, isError = false) {
      const item = document.createElement("div");
      item.className = `toast${isError ? " error" : ""}`;
      item.innerHTML = `${icon(isError ? "triangle-alert" : "circle-check")}<span style="min-width:0;overflow-wrap:anywhere"></span><button class="toast-close" type="button" aria-label="关闭提示">${icon("x")}</button>`;
      item.querySelector("span").textContent = message;
      const remove = () => item.remove();
      item.querySelector(".toast-close").addEventListener("click", remove);
      $("toasts").appendChild(item);
      while ($("toasts").children.length > 4) $("toasts").firstElementChild.remove();
      setTimeout(remove, 4200);
    }

    async function confirmAction({ title = "确认操作", message = "", confirmText = "确认", tone = "danger" } = {}) {
      return new Promise(resolve => {
        state.confirmResolve = resolve;
        $("confirmTitle").textContent = title;
        $("confirmMessage").textContent = message;
        const ok = $("confirmOkButton");
        ok.textContent = confirmText;
        ok.className = `button ${tone}`;
        $("confirmDialog").showModal();
      });
    }

    function closeConfirm(value) {
      if (!$("confirmDialog").open) return;
      const resolve = state.confirmResolve;
      state.confirmResolve = null;
      $("confirmDialog").close();
      if (resolve) resolve(value === "ok");
    }
    $("confirmForm").addEventListener("submit", event => { event.preventDefault(); closeConfirm(event.submitter ? event.submitter.value : "cancel"); });
    $("confirmDialog").addEventListener("cancel", event => { event.preventDefault(); closeConfirm("cancel"); });

    // ---------- Appearance: style × light/dark × accent ----------
    // Three independent axes, persisted separately. "style" picks the visual
    // language (teal console vs. the frosted-glass CDTPanel look), "accent"
    // only recolors emphasis, and the theme toggle still flips light/dark.
    const APPEARANCE = {
      styles: [
        { id: "console", label: "经典控制台" },
        { id: "glass", label: "磨砂面板" },
      ],
      themes: [
        { id: "dark", label: "暗色" },
        { id: "light", label: "亮色" },
      ],
      accents: [
        { id: "teal", label: "青碧", color: "#2dd4bf" },
        { id: "emerald", label: "森之韵", color: "#10b981" },
        { id: "deepblue", label: "深海谧", color: "#3b82f6" },
        { id: "warmsun", label: "暖阳橘", color: "#f97316" },
        { id: "nebula", label: "紫微星", color: "#8b5cf6" },
        { id: "crimson", label: "绯红月", color: "#ef4444" },
      ],
    };

    function readStored(key, allowed, fallback) {
      let value = null;
      try { value = localStorage.getItem(key); } catch (_) {}
      return allowed.includes(value) ? value : fallback;
    }

    function currentAppearance() {
      const root = document.documentElement;
      return {
        style: root.dataset.style || "console",
        theme: root.dataset.theme || "dark",
        accent: root.dataset.accent || "teal",
      };
    }

    function applyAppearance(next) {
      const root = document.documentElement;
      if (next.style) { root.dataset.style = next.style; try { localStorage.setItem("ag-style", next.style); } catch (_) {} }
      if (next.theme) { root.dataset.theme = next.theme; try { localStorage.setItem("ag-theme", next.theme); } catch (_) {} }
      if (next.accent) { root.dataset.accent = next.accent; try { localStorage.setItem("ag-accent", next.accent); } catch (_) {} }
      renderPalette();
    }

    function applyTheme(theme) { applyAppearance({ theme }); }

    function renderPalette() {
      const active = currentAppearance();
      $("themeToggle").innerHTML = icon(active.theme === "dark" ? "sun" : "moon");
      const styleBox = $("styleOptions");
      if (styleBox) {
        styleBox.innerHTML = APPEARANCE.styles.map(item =>
          `<button class="palette-option${active.style === item.id ? " active" : ""}" type="button" data-style-id="${item.id}">${esc(item.label)}</button>`
        ).join("");
      }
      const themeBox = $("themeOptions");
      if (themeBox) {
        themeBox.innerHTML = APPEARANCE.themes.map(item =>
          `<button class="palette-option${active.theme === item.id ? " active" : ""}" type="button" data-theme-id="${item.id}">${esc(item.label)}</button>`
        ).join("");
      }
      const accentBox = $("accentOptions");
      if (accentBox) {
        accentBox.innerHTML = APPEARANCE.accents.map(item =>
          `<button class="palette-swatch${active.accent === item.id ? " active" : ""}" type="button" title="${esc(item.label)}" aria-label="${esc(item.label)}" data-accent-id="${item.id}" style="background:${esc(item.color)}"></button>`
        ).join("");
      }
    }

    function closePalette() {
      const panel = $("palettePanel");
      if (panel) panel.hidden = true;
      const toggle = $("paletteToggle");
      if (toggle) toggle.setAttribute("aria-expanded", "false");
    }

    function initAppearance() {
      const root = document.documentElement;
      // Honour what applyAppearance would have stored; fall back to the
      // values the server-rendered markup already carries.
      root.dataset.style = readStored("ag-style", APPEARANCE.styles.map(s => s.id), root.dataset.style || "console");
      root.dataset.theme = readStored("ag-theme", APPEARANCE.themes.map(t => t.id), root.dataset.theme || "dark");
      root.dataset.accent = readStored("ag-accent", APPEARANCE.accents.map(a => a.id), root.dataset.accent || "teal");
      renderPalette();
    }

    // Record "console" only when this page actually stays on screen; a
    // redirect to the replica must not overwrite the remembered choice.
    if (!window.__agRedirecting) {
      try { localStorage.setItem("ag-ui", "console"); } catch (_) {}
    }

    $("themeToggle").addEventListener("click", () => {
      applyAppearance({ theme: currentAppearance().theme === "dark" ? "light" : "dark" });
    });

    $("paletteToggle").addEventListener("click", event => {
      event.stopPropagation();
      const panel = $("palettePanel");
      panel.hidden = !panel.hidden;
      $("paletteToggle").setAttribute("aria-expanded", panel.hidden ? "false" : "true");
    });

    $("palettePanel").addEventListener("click", event => {
      event.stopPropagation();
      const styleButton = event.target.closest("button[data-style-id]");
      if (styleButton) { applyAppearance({ style: styleButton.dataset.styleId }); return; }
      const themeButton = event.target.closest("button[data-theme-id]");
      if (themeButton) { applyAppearance({ theme: themeButton.dataset.themeId }); return; }
      const accentButton = event.target.closest("button[data-accent-id]");
      if (accentButton) { applyAppearance({ accent: accentButton.dataset.accentId }); }
    });

    document.addEventListener("click", closePalette);
    document.addEventListener("keydown", event => { if (event.key === "Escape") closePalette(); });

    function showLogin() {
      clearInterval(state.timer);
      state.timer = null;
      state.csrf = null;
      $("appView").hidden = true;
      $("loginView").hidden = false;
      setTimeout(() => $("username").focus(), 30);
    }

    function showApp() {
      $("loginView").hidden = true;
      $("appView").hidden = false;
      loadDashboard();
      loadManagement();
      resumeUpdateProgress().then(running => { if (!running) checkForUpdate(false); });
      clearInterval(state.timer);
      state.timer = setInterval(() => { if (!document.hidden) loadDashboard(false); }, 15000);
    }

    function statusInfo(status, paused) {
      if (paused) return { label: "已暂停", cls: "unknown" };
      if (status === "Running") return { label: "运行中", cls: "" };
      if (status === "Stopped") return { label: "已停止", cls: "stopped" };
      if (["Starting", "Stopping", "Pending"].includes(status)) return { label: status, cls: "transition" };
      return { label: status || "Unknown", cls: "unknown" };
    }

    function sparkline(points) {
      if (!points || !points.length) {
        return `<div class="sparkline"><svg viewBox="0 0 320 58" preserveAspectRatio="none" aria-hidden="true"><line class="chart-baseline" x1="4" y1="48" x2="316" y2="48"/></svg><div class="chart-empty">等待流量样本</div></div>`;
      }
      const values = points.map(p => Number(p.value));
      const min = Math.min(...values), max = Math.max(...values), span = Math.max(max - min, .01);
      const chartLeft = 4, chartRight = 316, chartTop = 10, chartBottom = 48;
      const coords = values.map((value, i) => {
        const x = values.length === 1 ? 160 : i / (values.length - 1) * (chartRight - chartLeft) + chartLeft;
        const y = chartBottom - ((value - min) / span) * (chartBottom - chartTop);
        return { x: Number(x.toFixed(1)), y: Number(y.toFixed(1)) };
      });
      const polyline = coords.map(point => `${point.x},${point.y}`).join(" ");
      const area = `M ${coords[0].x} ${chartBottom} L ${polyline.split(" ").map(p => p.replace(",", " ")).join(" L ")} L ${coords[coords.length - 1].x} ${chartBottom} Z`;
      // The SVG stretches horizontally (preserveAspectRatio="none"), so a circle
      // hit target would render as an ellipse and miss the visual point. Use a
      // full-height column per sample instead: hovering anywhere in the column
      // picks that sample, and the focus ring still sits on the value.
      const hitTop = 2, hitBottom = 56;
      const hits = coords.map((point, index) => {
        const prev = index === 0 ? chartLeft - (coords[1] ? coords[1].x - point.x : 8) : coords[index - 1].x;
        const next = index === coords.length - 1 ? chartRight + (point.x - (coords[index - 1] ? coords[index - 1].x : point.x - 8)) : coords[index + 1].x;
        const left = Math.max(0, (prev + point.x) / 2);
        const right = Math.min(320, (next + point.x) / 2);
        const width = Math.max(4, right - left);
        return `<rect class="chart-hit" x="${left.toFixed(1)}" y="${hitTop}" width="${width.toFixed(1)}" height="${hitBottom - hitTop}" tabindex="0" data-point="${index}" data-x="${point.x}" aria-label="查看第 ${index + 1} 个检测样本"></rect>`
          + `<path class="chart-focus" d="M ${point.x} ${point.y} h .01"></path>`;
      }).join("");
      const latest = coords[coords.length - 1];
      return `<div class="sparkline"><svg viewBox="0 0 320 58" preserveAspectRatio="none" aria-hidden="true"><line class="chart-baseline" x1="4" y1="48" x2="316" y2="48"/><path class="chart-area" d="${area}"/>${coords.length > 1 ? `<polyline class="chart-line" points="${polyline}"/>` : ""}<path class="chart-point" d="M ${latest.x} ${latest.y} h .01"></path>${hits}</svg></div>`;
    }

    function instanceCard(item) {
      const status = statusInfo(item.status, item.paused);
      const percent = item.traffic_percent === null ? 0 : Math.max(0, Math.min(100, item.traffic_percent));
      const barClass = percent >= 100 ? "danger" : percent >= 85 ? "warn" : "";
      const bill = !item.billing_enabled ? "已关闭" : item.bill_amount === null ? (item.bill_error ? "查询失败" : "--") : fmtMoney(item.bill_amount, item.bill_currency, item.bill_symbol);
      const billTitle = item.bill_checked_at ? ` title="账单数据时间：${esc(fmtDate(item.bill_checked_at))}${item.bill_from_cache ? "（缓存）" : ""}${item.bill_error ? `；${esc(item.bill_error)}` : ""}"` : "";
      const sched = item.schedule.enabled ? `${esc(item.schedule.start_time)} - ${esc(item.schedule.stop_time)}` : "已关闭";
      const next = item.schedule.next_at ? `${item.schedule.next_action === "start" ? "开机" : "关机"} ${fmtDate(item.schedule.next_at)}` : "无计划";
      const resetAt = state.dashboard?.cdt_reset?.next_at;
      const resetMs = resetAt ? new Date(resetAt).getTime() - Date.now() : NaN;
      const resetDays = Number.isFinite(resetMs) ? Math.max(0, Math.floor(resetMs / 86400000)) : null;
      const resetHours = Number.isFinite(resetMs) ? Math.max(0, Math.floor((resetMs % 86400000) / 3600000)) : null;
      const resetText = resetDays === null ? "--" : `${resetDays}天${String(resetHours).padStart(2, "0")}小时`;
      const resetTitle = resetAt ? ` title="北京时间 ${esc(fmtDate(resetAt))} 自动额外检测一次"` : "";
      const powerAction = item.status === "Running" ? "stop" : "start";
      const powerLabel = powerAction === "start" ? "开机" : "关机";
      const transitioning = ["Starting", "Stopping", "Pending"].includes(item.status);
      return `<article class="instance-card" data-index="${item.index}">
        <div class="card-head">
          <div style="min-width:0"><h2 class="instance-name">${esc(item.name)}</h2><div class="instance-meta">${esc(item.region)} · ${esc(item.instance_id)}</div></div>
          <div class="card-tools">
            <div class="status-badge ${status.cls}"><span class="dot ${status.cls === "stopped" || status.cls === "error" ? "bad" : ""}"></span>${esc(status.label)}</div>
            <button class="button small ${powerAction === "start" ? "primary" : "secondary"}" type="button" data-action="power" data-power="${powerAction}" ${transitioning ? "disabled" : ""}>${icon("power")}<span>${powerLabel}</span></button>
            <details class="menu">
              <summary class="icon-button" title="单机设置" aria-label="${esc(item.name)} 单机设置">${icon("more-horizontal")}</summary>
              <div class="menu-list" role="menu" aria-label="${esc(item.name)} 单机操作">
                <button class="menu-button" type="button" role="menuitem" data-action="schedule">${icon("calendar-clock")}<span>定时计划</span></button>
                <button class="menu-button ${item.paused ? "" : "warning"}" type="button" role="menuitem" data-action="pause">${icon(item.paused ? "play" : "pause")}<span>${item.paused ? "恢复监控" : "暂停监控"}</span></button>
                <button class="menu-button" type="button" role="menuitem" data-action="edit">${icon("pencil")}<span>编辑配置</span></button>
                <button class="menu-button" type="button" role="menuitem" data-action="validate">${icon("shield-check")}<span>只读校验</span></button>
                <button class="menu-button" type="button" role="menuitem" data-action="logs">${icon("terminal")}<span>查看独立日志${item.instance_log_enabled ? "（已启用）" : ""}</span></button>
                <button class="menu-button danger" type="button" role="menuitem" data-action="delete">${icon("trash-2")}<span>删除监控实例</span></button>
              </div>
            </details>
          </div>
        </div>
        <div class="card-body">
          <div class="metric-grid">
            <div class="metric"${resetTitle}><div class="metric-label">额度重置</div><div class="metric-value">${resetText}</div></div>
            <div class="metric"><div class="metric-label">CDT 流量</div><div class="metric-value">${fmtNum(item.traffic_gb)} GB</div></div>
            <div class="metric"><div class="metric-label">关机阈值</div><div class="metric-value">${fmtNum(item.traffic_limit_gb)} GB</div></div>
            <div class="metric"${billTitle}><div class="metric-label">本月账单</div><div class="metric-value">${bill}</div></div>
            <div class="metric" title="${item.stop_mode === "StopCharging" ? "节省停机：停止后回收计算资源，重启可能因库存失败，公网 IP 可能变化" : "普通停机：停止后继续计费，保留全部资源"}"><div class="metric-label">停机模式</div><div class="metric-value">${item.stop_mode === "StopCharging" ? "节省停机" : "普通停机"}</div></div>
            <div class="metric"><div class="metric-label">每日计划</div><div class="metric-value">${sched}</div></div>
          </div>
          <div class="traffic-row"><span>本月流量使用率</span><strong>${item.traffic_percent === null ? "--" : fmtNum(item.traffic_percent, 1) + "%"}</strong></div>
          <div class="progress"><span class="${barClass}" style="width:${percent}%"></span></div>
          ${sparkline(item.history)}
          <div class="next-line">${icon("calendar-clock")}<span>下一动作：${esc(next)}</span></div>
        </div>
        <div class="result-line">${esc(item.message)}</div>
      </article>`;
    }

    function renderDashboard(data) {
      state.dashboard = data;
      const versionText = `Web Console v${data.version}`;
      $("appVersion").textContent = versionText;
      $("appVersionTop").textContent = versionText;
      $("lastUpdated").textContent = `服务器时间 ${fmtDate(data.now)} · 最后检测 ${fmtDate(data.service.last_finished_at)}`;
      $("summaryInstances").textContent = data.users.length;
      $("summaryRunning").textContent = data.users.filter(x => x.status === "Running" && !x.paused).length;
      $("summaryErrors").textContent = data.users.filter(x => x.level === "error").length;
      $("summaryCycles").textContent = data.service.cycle_count;
      const bad = data.service.stale || data.service.last_error_count > 0;
      $("serviceDot").classList.toggle("bad", bad);
      $("serviceText").textContent = data.service.stale ? "检测超时" : data.service.last_ok ? "服务正常" : "存在异常";
      const notices = [];
      if (data.service.stale) notices.push("后台检测超过预期间隔，请检查服务状态");
      if (data.service.telegram_error) notices.push(`Telegram：${data.service.telegram_error}`);
      if (data.job && data.job.error) notices.push(`手动检测：${data.job.error}`);
      $("notice").hidden = !notices.length;
      $("noticeText").textContent = notices.join("；");
      $("runButton").disabled = Boolean(data.job && data.job.running);
      $("dryRunButton").disabled = Boolean(data.job && data.job.running);
      $("runButton").innerHTML = data.job && data.job.running ? `${icon("refresh-cw", "spin")}检测中` : `${icon("play")}立即检测`;
      $("instances").innerHTML = data.users.length ? data.users.map(instanceCard).join("") : `<div class="empty"><div>${icon("server")}<p>暂无监控实例</p></div></div>`;
    }

    function renderSkeletons() {
      $("instances").innerHTML = '<div class="sk-card"></div><div class="sk-card"></div>';
    }

    function setInlineResult(element, message, isError = false) {
      element.textContent = message;
      element.classList.toggle("error", isError);
      element.hidden = !message;
    }

    function renderManagement(data) {
      state.management = data;
      const selectedLogSource = $("logSource").value || "system";
      $("logSource").innerHTML = '<option value="system">系统总日志</option>' + data.instances.map(item => `<option value="${item.index}">${esc(item.name)} (${esc(item.instance_id)}) · ${item.instance_log_enabled ? "已启用" : "已关闭"}</option>`).join("");
      $("logSource").value = Array.from($("logSource").options).some(option => option.value === selectedLogSource) ? selectedLogSource : "system";
      const telegram = data.telegram;
      $("telegramCurrent").textContent = `当前：${telegram.connection_description} · Bot 控制${telegram.control_enabled ? "已开启" : "已关闭"}`;
      $("connectionDescription").textContent = telegram.connection_description;
      $("tgToken").value = "";
      $("tgToken").placeholder = telegram.bot_token_configured ? "已保存，留空不修改" : "尚未保存，请输入 Bot Token";
      $("tgChatId").value = telegram.chat_id;
      $("tgTimeout").value = telegram.timeout_seconds;
      $("tgRetries").value = telegram.retries;
      $("tgControlEnabled").checked = telegram.control_enabled;
      $("tgControlAdmins").value = telegram.control_admin_ids.join(",");
      $("tgControlHint").textContent = telegram.control_effective_admin_ids.length
        ? `当前授权：${telegram.control_effective_admin_ids.join(", ")}${telegram.control_uses_chat_id ? "（使用 Chat ID）" : ""}`
        : "当前没有有效管理员，Bot 不会接受控制命令";
      updateTelegramControlFields();
      const mode = document.querySelector(`input[name="connectionMode"][value="${telegram.connection_mode}"]`) || document.querySelector('input[name="connectionMode"][value="direct"]');
      mode.checked = true;
      $("proxyUrl").value = "";
      $("proxyUrl").placeholder = telegram.proxy_configured ? "已保存，留空不修改" : "请输入代理地址";
      $("apiBaseUrl").value = "";
      $("apiBaseUrl").placeholder = telegram.api_base_configured ? "已保存，留空不修改" : "https://example.com";
      $("nodeSelect").innerHTML = telegram.nodes.length ? telegram.nodes.map(node => `<option value="${node.index}" ${node.active ? "selected" : ""}>${esc(node.description)}${node.active ? "（当前）" : ""}</option>`).join("") : '<option value="">尚未保存节点</option>';
      $("nodeCount").textContent = `${telegram.nodes.length} 个节点`;
      $("subscriptionStatus").textContent = telegram.subscription_configured
        ? `订阅每 7 天自动更新 · 上次更新：${telegram.subscription_last_refresh_epoch ? fmtDate(telegram.subscription_last_refresh_epoch * 1000) : "等待首次更新"}`
        : "未配置订阅";
      $("nodeList").innerHTML = telegram.nodes.length ? telegram.nodes.map(node => `<div class="node-row" data-node-index="${node.index}"><div><div class="node-name">${esc(node.description)}</div><div class="muted small">节点 #${node.index + 1} ${node.active ? '<span class="active-mark">· 当前使用</span>' : ""}</div></div><div class="node-actions"><button class="button small secondary" type="button" data-node-action="test">${icon("gauge")}测试</button><button class="button small primary" type="button" data-node-action="select">${icon("shield-check")}选用</button><button class="button small danger" type="button" data-node-action="delete">${icon("trash-2")}删除</button></div></div>`).join("") : '<div class="node-row muted">尚未保存节点</div>';
      updateConnectionFields();

      const settings = data.settings;
      $("intervalSeconds").value = settings.interval_seconds;
      $("billingCacheSeconds").value = settings.billing_cache_seconds;
      $("notificationMode").value = settings.notification_mode;
      $("forceIpv4").checked = settings.force_ipv4;
      $("notifyOnStart").checked = settings.notify_on_daemon_start;
      $("startWait").value = settings.start_wait_seconds;
      $("stopWait").value = settings.stop_wait_seconds;
      $("globalStopMode").value = settings.stop_mode;
      $("pollSeconds").value = settings.start_poll_seconds;
      $("watchdogEnabled").checked = settings.watchdog.enabled;
      $("watchdogTimeout").value = settings.watchdog.timeout_seconds;
      $("watchdogFailures").value = settings.watchdog.failure_threshold;

      const web = data.web;
      $("webEnabled").checked = web.enabled;
      $("webHost").value = web.host;
      $("webPort").value = web.port;
      $("webUsername").value = web.username;
      $("webPassword").value = "";
      $("webPasswordConfirm").value = "";
      $("webPassword").placeholder = web.password_configured ? "已保存，留空不修改" : "至少 8 个字符";
      updateWebWarning();
      $("systemBackend").textContent = data.backend;
      $("systemLocalIp").textContent = web.local_ip || "未检测到";
      $("systemBrowserUrl").textContent = web.browser_url;
      $("systemCurrentVersion").textContent = `v${data.version}`;
      $("updateCurrentVersion").textContent = `v${data.version}`;
      $("rollbackSnapshot").innerHTML = data.rollback_snapshots.length ? data.rollback_snapshots.map(item => `<option value="${esc(item.name)}">${esc(item.name)} · ${Math.ceil(item.size / 1024)} KiB</option>`).join("") : '<option value="">没有可用快照</option>';
      $("rollbackButton").disabled = !data.rollback_snapshots.length;
      const s3 = data.s3_backup;
      $("s3Enabled").checked = s3.enabled;
      $("s3Bucket").value = s3.bucket;
      $("s3Region").value = s3.region;
      $("s3Endpoint").value = s3.endpoint_url;
      $("s3Prefix").value = s3.prefix;
      $("s3AddressingStyle").value = s3.addressing_style;
      $("s3IamRole").checked = s3.uses_iam_role;
      $("s3AccessKey").value = "";
      $("s3SecretKey").value = "";
      $("s3SessionToken").value = "";
      $("s3ClearSessionToken").checked = false;
      $("s3BackupPassword").value = "";
      $("s3KmsKey").value = "";
      $("s3AccessKey").placeholder = s3.access_key_configured ? "已保存，留空不修改" : "请输入 Access Key ID";
      $("s3SecretKey").placeholder = s3.access_key_configured ? "已保存，留空不修改" : "请输入 Secret Access Key";
      $("s3SessionToken").placeholder = s3.session_token_configured ? "已保存，留空不修改" : "长期密钥留空";
      $("s3BackupPassword").placeholder = s3.backup_password_configured ? "已保存，留空不修改" : "至少 8 个字符";
      $("s3Schedule").value = s3.schedule;
      $("s3Time").value = s3.time;
      $("s3Weekday").value = String(s3.weekday);
      $("s3Retention").value = s3.retention;
      $("s3IncludeState").checked = s3.include_state;
      $("s3IncludeLogs").checked = s3.include_logs;
      $("s3Notification").value = s3.notification_mode;
      $("s3Encryption").value = s3.server_side_encryption;
      $("s3KmsKey").placeholder = s3.kms_key_configured ? "已保存，留空不修改" : "请输入 KMS Key ID 或 ARN";
      $("s3BackupStatus").textContent = s3.enabled ? `已启用 · 最近成功 ${fmtDate(s3.status.last_success_at)}` : "已关闭";
      setInlineResult($("s3Result"), s3.status.last_error ? `最近失败：${s3.status.last_error}` : "", Boolean(s3.status.last_error));
      updateS3Fields();
    }

    function downloadBase64(filename, encoded) {
      const bytes = Uint8Array.from(atob(encoded), char => char.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes], { type: "application/json" }));
      const link = document.createElement("a");
      link.href = url;
      link.download = filename;
      document.body.appendChild(link);
      link.click();
      link.remove();
      URL.revokeObjectURL(url);
    }

    function fileAsBase64(file) {
      return new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onerror = () => reject(new Error("无法读取备份文件"));
        reader.onload = () => resolve(String(reader.result).split(",", 2)[1] || "");
        reader.readAsDataURL(file);
      });
    }

    function discoveryPayload() {
      return {
        ak: $("discoverAk").value.trim(),
        sk: $("discoverSk").value.trim(),
        regions: $("discoverRegions").value.trim(),
        tag_key: $("discoverTagKey").value.trim(),
        tag_value: $("discoverTagValue").value.trim(),
      };
    }

    function renderDiscoveredInstances(items) {
      $("discoveryList").innerHTML = items.length ? items.map((item, index) => `<label class="node-row"><input type="checkbox" data-discovery-index="${index}" ${item.already_configured ? "disabled" : "checked"}><div><div class="node-name">${esc(item.name)} · ${esc(item.status)}</div><div class="muted small">${esc(item.region)} · ${esc(item.instance_id)}${item.public_ip ? ` · ${esc(item.public_ip)}` : ""}${item.already_configured ? " · 已配置" : ""}</div></div></label>`).join("") : '<div class="node-row muted">没有发现符合条件的 ECS</div>';
      $("importInstancesButton").disabled = !items.some(item => !item.already_configured);
    }

    async function loadDashboard(showErrors = true) {
      try { renderDashboard(await api("/api/dashboard")); }
      catch (error) { if (showErrors) toast(error.message, true); }
    }

    async function loadManagement(showErrors = true) {
      try { renderManagement(await api("/api/management")); }
      catch (error) { if (showErrors) toast(error.message, true); }
    }

    async function loadLogs() {
      $("logView").textContent = "正在读取...";
      try {
        const selected = $("logSource").value || "system";
        const suffix = selected === "system" ? "" : `&instance=${encodeURIComponent(selected)}`;
        const data = await api(`/api/logs?limit=200${suffix}`);
        state.logs = data;
        $("logsDescription").textContent = `${data.name}${data.instance_id ? ` (${data.instance_id})` : ""} · 最近 200 行`;
        $("instanceLogToggle").hidden = !data.toggle_available;
        $("instanceLogToggle").classList.toggle("warning", data.enabled);
        $("instanceLogToggleText").textContent = data.enabled ? "停用独立日志" : "启用独立日志";
        const emptyText = data.source === "instance" && !data.enabled ? "独立日志已关闭，且尚无历史记录。" : "日志尚未生成。";
        $("logView").textContent = data.lines.length ? data.lines.join("\n") : emptyText;
        $("logView").scrollTop = $("logView").scrollHeight;
      }
      catch (error) { $("logView").textContent = error.message; }
    }

    function currentConnectionMode() {
      return document.querySelector('input[name="connectionMode"]:checked')?.value || "direct";
    }

    function updateConnectionFields() {
      const mode = currentConnectionMode();
      $("proxyField").hidden = !["socks5", "http"].includes(mode);
      $("nodeField").hidden = mode !== "node";
      $("apiProxyField").hidden = mode !== "api_proxy";
    }

    function updateTelegramControlFields() {
      $("tgControlAdminsField").hidden = !$("tgControlEnabled").checked;
    }

    function connectionPayload(save) {
      const mode = currentConnectionMode();
      const body = { connection_mode: mode, save };
      if (["socks5", "http"].includes(mode)) body.proxy_url = $("proxyUrl").value.trim();
      if (mode === "api_proxy") body.api_base_url = $("apiBaseUrl").value.trim();
      if (mode === "node") body.node_index = Number($("nodeSelect").value);
      return body;
    }

    function telegramTestText(result) {
      return `测试成功：@${result.username} · ${result.latency_ms} ms（${result.latency_attempts} 次平均）· ${result.connection}`;
    }

    function updateWebWarning() {
      const publicHttp = $("webHost").value === "0.0.0.0";
      $("webWarning").textContent = publicHttp ? "所有网卡监听允许直接 HTTP 访问，用户名和密码会以明文经过网络；建议配置防火墙或 HTTPS 反向代理。" : "仅本机监听适合 SSH 隧道或 HTTPS 反向代理。";
      $("webWarning").classList.toggle("warning-text", publicHttp);
    }

    function updateS3Fields() {
      $("s3CredentialFields").hidden = $("s3IamRole").checked;
      $("s3WeekdayField").hidden = $("s3Schedule").value !== "weekly";
      $("s3KmsField").hidden = $("s3Encryption").value !== "aws:kms";
    }

    function s3SettingsPayload() {
      return {
        enabled: $("s3Enabled").checked,
        bucket: $("s3Bucket").value.trim(),
        region: $("s3Region").value.trim(),
        endpoint_url: $("s3Endpoint").value.trim(),
        prefix: $("s3Prefix").value.trim(),
        addressing_style: $("s3AddressingStyle").value,
        use_iam_role: $("s3IamRole").checked,
        access_key_id: $("s3AccessKey").value.trim(),
        secret_access_key: $("s3SecretKey").value.trim(),
        session_token: $("s3SessionToken").value.trim(),
        clear_session_token: $("s3ClearSessionToken").checked,
        backup_password: $("s3BackupPassword").value,
        schedule: $("s3Schedule").value,
        time: $("s3Time").value,
        weekday: Number($("s3Weekday").value),
        retention: Number($("s3Retention").value),
        include_state: $("s3IncludeState").checked,
        include_logs: $("s3IncludeLogs").checked,
        notification_mode: $("s3Notification").value,
        server_side_encryption: $("s3Encryption").value,
        kms_key_id: $("s3KmsKey").value.trim(),
      };
    }

    async function loadS3Backups() {
      $("s3ListButton").disabled = true;
      setInlineResult($("s3Result"), "正在读取云端备份...");
      try {
        const data = await api("/api/s3-backup/list");
        $("s3BackupList").innerHTML = data.backups.length ? data.backups.map(item => `<div class="node-row" data-s3-key="${esc(item.key)}"><div><div class="node-name">${esc(item.name)}</div><div class="muted small">${(item.size / 1048576).toFixed(2)} MiB · ${esc(fmtDate(item.modified_at))}</div></div><div class="node-actions"><button class="button small secondary" type="button" data-s3-action="preview">${icon("search")}预览</button><button class="button small warning" type="button" data-s3-action="restore">${icon("refresh-cw")}恢复</button></div></div>`).join("") : '<div class="node-row muted">云端没有 Aliyun Guard 加密备份</div>';
        setInlineResult($("s3Result"), `已读取 ${data.backups.length} 份云端备份`);
      } catch (error) { setInlineResult($("s3Result"), error.message, true); }
      finally { $("s3ListButton").disabled = false; }
    }

    function billingFieldsVisibility() {
      const enabled = $("billingEnabled").checked;
      $("billingSiteField").hidden = !enabled;
      $("billingCustomFields").hidden = !enabled || $("billingSite").value !== "custom";
    }

    function openInstanceDialog(index = null) {
      state.instanceIndex = index;
      const existing = index === null ? null : state.management?.instances.find(item => item.index === index);
      $("instanceDialogTitle").textContent = existing ? `编辑 ${existing.name}` : "添加监控实例";
      $("instanceName").value = existing?.name || "";
      $("instanceRegion").value = existing?.region || "";
      $("instanceId").value = existing?.instance_id || "";
      $("instanceAk").value = "";
      $("instanceSk").value = "";
      $("instanceAk").placeholder = existing?.access_key_configured ? "已保存，留空不修改" : "请输入 AccessKey ID";
      $("instanceSk").placeholder = existing?.secret_key_configured ? "已保存，留空不修改" : "请输入 AccessKey Secret";
      $("trafficLimit").value = existing?.traffic_limit_gb ?? 180;
      $("instanceStopMode").value = existing?.stop_mode_inherited ? "" : (existing?.stop_mode || "");
      $("actionsEnabled").checked = existing?.actions_enabled ?? true;
      $("instanceLogEnabled").checked = existing?.instance_log_enabled ?? false;
      $("billingEnabled").checked = existing?.billing.enabled ?? true;
      $("billingSite").value = existing?.billing.site || "china";
      $("billingEndpoint").value = existing?.billing.endpoint || "";
      $("billingRegion").value = existing?.billing.region || "";
      $("billingCurrencyCode").value = existing?.billing.currency_code || "";
      $("billingCurrencySymbol").value = existing?.billing.currency_symbol || "";
      $("instanceScheduleEnabled").checked = existing?.schedule.enabled ?? false;
      $("instanceStartTime").value = existing?.schedule.start_time || "08:00";
      $("instanceStopTime").value = existing?.schedule.stop_time || "23:00";
      setInlineResult($("instanceValidation"), "");
      billingFieldsVisibility();
      $("instanceDialog").showModal();
    }

    function instancePayload(forceSave = false) {
      return {
        name: $("instanceName").value.trim(),
        ak: $("instanceAk").value.trim(),
        sk: $("instanceSk").value.trim(),
        region: $("instanceRegion").value.trim(),
        instance_id: $("instanceId").value.trim(),
        traffic_limit_gb: Number($("trafficLimit").value),
        stop_mode: $("instanceStopMode").value,
        actions_enabled: $("actionsEnabled").checked,
        instance_log_enabled: $("instanceLogEnabled").checked,
        billing: {
          enabled: $("billingEnabled").checked,
          site: $("billingSite").value,
          endpoint: $("billingEndpoint").value.trim(),
          region: $("billingRegion").value.trim(),
          currency_code: $("billingCurrencyCode").value.trim(),
          currency_symbol: $("billingCurrencySymbol").value.trim(),
        },
        schedule: {
          enabled: $("instanceScheduleEnabled").checked,
          start_time: $("instanceStartTime").value,
          stop_time: $("instanceStopTime").value,
        },
        force_save: forceSave,
      };
    }

    function validationText(result) {
      if (!result) return "未返回校验结果";
      const details = [];
      if (result.traffic_gb !== null && result.traffic_gb !== undefined) details.push(`CDT ${fmtNum(result.traffic_gb)} GB`);
      if (result.status) details.push(`ECS ${result.status}`);
      if (result.billing_enabled && result.bill_amount !== null && result.bill_amount !== undefined) details.push(`账单 ${fmtNum(result.bill_amount)} ${result.bill_currency || ""}`);
      if (result.errors?.length) details.push(result.errors.join("；"));
      return `${result.ok ? "校验成功" : "校验失败"}${details.length ? "：" + details.join(" · ") : ""}`;
    }

    function actionText(point) {
      const labels = {
        start: "保活开机",
        stop: "流量阈值关机",
        schedule_start: "定时开机",
        schedule_stop: "定时关机",
        manual_start: "网页手动开机",
        manual_stop: "网页手动关机",
      };
      if (!point.action || point.action === "none") return "仅检测，无动作";
      const label = labels[point.action] || point.action;
      return point.action_performed ? `${label}（已执行）` : `${label}（未执行）`;
    }

    function chartTooltipElement() {
      // One shared tooltip on <body>. Keeping per-chart copies meant the copy
      // disappeared from its .sparkline once moved, so hover stopped working
      // after the first use.
      let tooltip = document.getElementById("chartTooltip");
      if (!tooltip) {
        tooltip = document.createElement("div");
        tooltip.id = "chartTooltip";
        tooltip.className = "chart-tooltip";
        tooltip.setAttribute("role", "tooltip");
        tooltip.hidden = true;
        document.body.appendChild(tooltip);
      }
      return tooltip;
    }

    function showChartTooltip(target, pointerX = null) {
      const card = target.closest("[data-index]");
      const item = state.dashboard?.users.find(value => value.index === Number(card?.dataset.index));
      const point = item?.history?.[Number(target.dataset.point)];
      const container = target.closest(".sparkline");
      const tooltip = chartTooltipElement();
      if (!point || !container) return;
      const before = point.status_before;
      const after = point.status || "Unknown";
      const status = before && before !== after ? `${before} → ${after}` : after;
      tooltip.innerHTML = `<div class="tooltip-title">${esc(fmtDate(point.at))}</div><div class="tooltip-row"><span>当时流量</span><strong>${fmtNum(point.value)} GB</strong></div><div class="tooltip-row"><span>ECS 状态</span><strong>${esc(status)}</strong></div><div class="tooltip-row"><span>执行动作</span><strong>${esc(actionText(point))}</strong></div><div class="tooltip-row"><span>检测结果</span><strong>${esc(point.message || "历史样本无详细结果")}</strong></div>`;
      // The tooltip lives on <body>: any ancestor transform (the card lifts on
      // hover) would otherwise become its containing block and break fixed
      // positioning.
      tooltip.hidden = false;
      requestAnimationFrame(() => {
        // Fixed positioning, so work in viewport coordinates: the anchor is the
        // sample's column (or the real cursor when we have one).
        const rect = container.getBoundingClientRect();
        const vbWidth = 320;
        const svgX = Number(target.dataset.x || vbWidth / 2);
        let anchorX = rect.left + (svgX / vbWidth) * rect.width;
        if (pointerX !== null) anchorX = pointerX;
        const width = tooltip.offsetWidth;
        const clampedX = Math.max(width / 2 + 8, Math.min(window.innerWidth - width / 2 - 8, anchorX));
        tooltip.style.left = `${clampedX}px`;
        tooltip.style.top = `${rect.top}px`;
        // The arrow keeps pointing at the sample even after the panel is clamped.
        const arrow = Math.max(16, Math.min(width - 16, width / 2 + (anchorX - clampedX)));
        tooltip.style.setProperty("--tip-arrow", `${arrow}px`);
      });
    }

    function hideChartTooltip(_target) {
      const tooltip = document.getElementById("chartTooltip");
      if (tooltip) tooltip.hidden = true;
    }

    document.querySelectorAll(".nav-item").forEach(button => button.addEventListener("click", () => {
      document.querySelectorAll(".nav-item").forEach(x => x.classList.toggle("active", x === button));
      document.querySelectorAll(".tab-panel").forEach(x => x.hidden = x.id !== `${button.dataset.tab}Tab`);
      if (button.dataset.tab === "logs") loadLogs();
      if (button.dataset.tab === "cdt") loadCdt();
      if (["telegram", "settings", "system"].includes(button.dataset.tab)) loadManagement(false);
    }));

    $("loginForm").addEventListener("submit", async event => {
      event.preventDefault();
      $("loginError").textContent = "";
      const submit = event.currentTarget.querySelector("button[type=submit]");
      submit.disabled = true;
      try { const data = await api("/api/login", { method: "POST", body: { username: $("username").value, password: $("password").value } }); state.csrf = data.csrf; $("password").value = ""; showApp(); }
      catch (error) { $("loginError").textContent = error.message; }
      finally { submit.disabled = false; }
    });

    $("togglePassword").addEventListener("click", () => { const input = $("password"); input.type = input.type === "password" ? "text" : "password"; $("togglePassword").innerHTML = icon(input.type === "password" ? "eye" : "eye-off"); });
    $("refreshButton").addEventListener("click", async () => { $("refreshButton").querySelector("svg").classList.add("spin"); await Promise.all([loadDashboard(), loadManagement()]); $("refreshButton").querySelector("svg").classList.remove("spin"); });
    $("logsRefresh").addEventListener("click", loadLogs);
    $("logSource").addEventListener("change", loadLogs);
    $("instanceLogToggle").addEventListener("click", async () => {
      if (!state.logs?.toggle_available) return;
      const enabled = !state.logs.enabled;
      $("instanceLogToggle").disabled = true;
      try {
        await api(`/api/instances/${state.logs.index}/logging`, { method: "POST", body: { enabled } });
        toast(enabled ? "该实例独立日志已启用" : "该实例独立日志已停用，历史日志已保留");
        await Promise.all([loadDashboard(false), loadManagement(false)]);
        await loadLogs();
      } catch (error) { toast(error.message, true); }
      finally { $("instanceLogToggle").disabled = false; }
    });
    $("logoutButton").addEventListener("click", async () => { try { await api("/api/logout", { method: "POST", body: {} }); } catch (_) {} showLogin(); });
    $("runButton").addEventListener("click", async () => { try { await api("/api/run", { method: "POST", body: { dry_run: false } }); toast("检测任务已启动"); loadDashboard(false); } catch (error) { toast(error.message, true); } });
    $("dryRunButton").addEventListener("click", async () => { try { await api("/api/run", { method: "POST", body: { dry_run: true } }); toast("演练检测已启动，不会执行开关机"); loadDashboard(false); } catch (error) { toast(error.message, true); } });
    $("refreshBillingButton").addEventListener("click", async () => {
      const button = $("refreshBillingButton");
      button.disabled = true;
      try {
        await api("/api/billing/refresh", { method: "POST", body: {} });
        toast("账单刷新任务已启动");
        for (;;) {
          await new Promise(resolve => setTimeout(resolve, 600));
          const job = await api("/api/job");
          if (!job.running) {
            if (job.error) throw new Error(job.error);
            toast(`账单已刷新：${job.result?.refreshed || 0} 个实例`);
            break;
          }
        }
        await loadDashboard(false);
      } catch (error) {
        toast(error.message, true);
        await loadDashboard(false);
      } finally { button.disabled = false; }
    });
    $("addInstanceButton").addEventListener("click", async () => { if (!state.management) await loadManagement(); openInstanceDialog(); });

    $("instances").addEventListener("click", async event => {
      const button = event.target.closest("button[data-action]");
      if (!button) return;
      button.closest(".menu")?.removeAttribute("open");
      const card = button.closest("[data-index]");
      const index = Number(card.dataset.index);
      const item = state.dashboard.users.find(x => x.index === index);
      if (!item) return;
      if (button.dataset.action === "edit") {
        if (!state.management) await loadManagement();
        openInstanceDialog(index);
        return;
      }
      if (button.dataset.action === "logs") {
        if (!state.management) await loadManagement();
        $("logSource").value = String(index);
        document.querySelector('.nav-item[data-tab="logs"]').click();
        return;
      }
      if (button.dataset.action === "validate") {
        button.disabled = true;
        try {
          const data = await api(`/api/instances/${index}/validate`, { method: "POST", body: {} });
          toast(validationText(data.result), !data.result.ok);
        } catch (error) { toast(error.message, true); }
        finally { button.disabled = false; }
        return;
      }
      if (button.dataset.action === "delete") {
        const confirmed = await confirmAction({ title: "删除监控实例", message: `确认删除 ${item.name} (${item.instance_id})？此操作不会删除阿里云 ECS。`, confirmText: "删除" });
        if (!confirmed) return;
        button.disabled = true;
        try {
          await api(`/api/instances/${index}/delete`, { method: "POST", body: { instance_id: item.instance_id } });
          toast("监控实例已删除");
          await Promise.all([loadDashboard(), loadManagement()]);
        } catch (error) { toast(error.message, true); }
        finally { button.disabled = false; }
        return;
      }
      if (button.dataset.action === "schedule") {
        state.scheduleIndex = index;
        $("scheduleTitle").textContent = `${item.name} · 定时开关机`;
        $("scheduleEnabled").checked = item.schedule.enabled;
        $("startTime").value = item.schedule.start_time;
        $("stopTime").value = item.schedule.stop_time;
        $("scheduleDialog").showModal();
        return;
      }
      if (button.dataset.action === "pause") {
        const paused = !item.paused;
        const confirmed = await confirmAction({ title: paused ? "暂停监控" : "恢复监控", message: `确认${paused ? "暂停" : "恢复"} ${item.name}？`, confirmText: paused ? "暂停" : "恢复", tone: paused ? "warning" : "primary" });
        if (!confirmed) return;
        button.disabled = true;
        try { await api(`/api/instances/${index}/pause`, { method: "POST", body: { paused } }); toast(paused ? "实例监控已暂停" : "实例监控已恢复"); await loadDashboard(); } catch (error) { toast(error.message, true); } finally { button.disabled = false; }
        return;
      }
      if (button.dataset.action === "power") {
        const action = button.dataset.power;
        const confirmed = await confirmAction({ title: action === "start" ? "开机实例" : "关机实例", message: `确认${action === "start" ? "开机" : "关机"} ${item.name}？`, confirmText: action === "start" ? "开机" : "关机", tone: action === "start" ? "primary" : "warning" });
        if (!confirmed) return;
        button.disabled = true;
        try {
          try {
            const data = await api(`/api/instances/${index}/power`, { method: "POST", body: { action } });
            toast(data.result.notification_error ? `操作成功，Telegram 通知失败：${data.result.notification_error}` : "实例操作已完成", Boolean(data.result.notification_error));
            await loadDashboard();
          } catch (error) {
            if (action === "start" && error.details && error.details.reason === "threshold") {
              const force = await confirmAction({
                title: "流量已到关机阈值",
                message: `${error.details.name} 当前 CDT 流量 ${fmtNum(error.details.traffic_gb)} GB 已达到 ${fmtNum(error.details.limit_gb)} GB 阈值。\n确认强制开机？该实例监控将自动暂停，避免下一轮再次被自动关机。`,
                confirmText: "强制开机",
                tone: "warning",
              });
              if (!force) return;
              const data = await api(`/api/instances/${index}/power`, { method: "POST", body: { action, force: true } });
              toast(data.result.notification_error ? `强制开机成功，Telegram 通知失败：${data.result.notification_error}` : "已强制开机并暂停该实例监控", Boolean(data.result.notification_error));
              await loadDashboard();
            } else {
              toast(error.message, true);
            }
          }
        } catch (error) { toast(error.message, true); } finally { button.disabled = false; }
      }
    });

    $("instances").addEventListener("pointermove", event => {
      const sparkline = event.target.closest(".sparkline");
      if (!sparkline || event.target.closest(".chart-tooltip")) return;
      const svg = sparkline.querySelector("svg");
      const hits = [...sparkline.querySelectorAll(".chart-hit")];
      if (!svg || !hits.length) return;
      const rect = svg.getBoundingClientRect();
      const viewX = Math.max(4, Math.min(316, 4 + ((event.clientX - rect.left) / rect.width) * 312));
      const nearest = hits.reduce((best, hit) => Math.abs(Number(hit.dataset.x) - viewX) < Math.abs(Number(best.dataset.x) - viewX) ? hit : best, hits[0]);
      showChartTooltip(nearest, event.clientX);
    });
    $("instances").addEventListener("pointerout", event => {
      const sparkline = event.target.closest(".sparkline");
      if (!sparkline || sparkline.contains(event.relatedTarget)) return;
      hideChartTooltip(event.target);
    });
    // Leaving the window (or scrolling the chart away) must dismiss it too.
    document.addEventListener("pointerleave", () => hideChartTooltip(null));
    window.addEventListener("scroll", () => hideChartTooltip(null), { passive: true });
    $("instances").addEventListener("focusin", event => { const target = event.target.closest(".chart-hit"); if (target) showChartTooltip(target); });
    $("instances").addEventListener("focusout", event => { const target = event.target.closest(".chart-hit"); if (target) hideChartTooltip(target); });
    $("instances").addEventListener("pointerdown", event => { const target = event.target.closest(".chart-hit"); if (target) { event.stopPropagation(); showChartTooltip(target); } });
    document.addEventListener("pointerdown", event => {
      if (!event.target.closest(".sparkline")) document.querySelectorAll(".chart-tooltip").forEach(element => { element.hidden = true; });
      document.querySelectorAll(".menu[open]").forEach(element => { if (!element.contains(event.target)) element.removeAttribute("open"); });
    });

    document.querySelectorAll("[data-close-dialog]").forEach(button => button.addEventListener("click", () => button.closest("dialog").close()));
    $("scheduleForm").addEventListener("submit", async event => {
      event.preventDefault();
      const enabled = $("scheduleEnabled").checked, start_time = $("startTime").value, stop_time = $("stopTime").value;
      if (enabled && start_time === stop_time) { toast("开机时间和关机时间不能相同", true); return; }
      try { await api(`/api/instances/${state.scheduleIndex}/schedule`, { method: "POST", body: { enabled, start_time, stop_time } }); $("scheduleDialog").close(); toast("定时计划已保存"); await Promise.all([loadDashboard(), loadManagement()]); } catch (error) { toast(error.message, true); }
    });

    $("billingEnabled").addEventListener("change", billingFieldsVisibility);
    $("billingSite").addEventListener("change", billingFieldsVisibility);
    $("instanceForm").addEventListener("submit", async event => {
      event.preventDefault();
      const submit = event.currentTarget.querySelector('button[type="submit"]');
      const save = async forceSave => {
        const path = state.instanceIndex === null ? "/api/instances" : `/api/instances/${state.instanceIndex}`;
        const data = await api(path, { method: "POST", body: instancePayload(forceSave) });
        setInlineResult($("instanceValidation"), validationText(data.result.validation), !data.result.validation.ok);
        $("instanceDialog").close();
        toast("实例配置已保存");
        await Promise.all([loadDashboard(), loadManagement()]);
      };
      submit.disabled = true;
      try { await save(false); }
      catch (error) {
        setInlineResult($("instanceValidation"), error.details ? validationText(error.details) : error.message, true);
        if (error.status === 422 && error.details) {
          const force = await confirmAction({ title: "校验失败", message: "实例校验失败。仍然保存并让定时检测继续报告错误？", confirmText: "仍然保存", tone: "warning" });
          if (force) {
            try { await save(true); } catch (forceError) { setInlineResult($("instanceValidation"), forceError.message, true); }
          }
        }
      } finally { submit.disabled = false; }
    });

    $("settingsForm").addEventListener("submit", async event => {
      event.preventDefault();
      try {
        await api("/api/settings", { method: "POST", body: {
          interval_seconds: Number($("intervalSeconds").value),
          billing_cache_seconds: Number($("billingCacheSeconds").value),
          notification_mode: $("notificationMode").value,
          force_ipv4: $("forceIpv4").checked,
          notify_on_daemon_start: $("notifyOnStart").checked,
          start_wait_seconds: Number($("startWait").value),
          stop_wait_seconds: Number($("stopWait").value),
          start_poll_seconds: Number($("pollSeconds").value),
          stop_mode: $("globalStopMode").value,
          watchdog: { enabled: $("watchdogEnabled").checked, timeout_seconds: Number($("watchdogTimeout").value), failure_threshold: Number($("watchdogFailures").value) },
        } });
        toast("全局设置已保存");
        await Promise.all([loadDashboard(), loadManagement()]);
      } catch (error) { toast(error.message, true); }
    });

    $("backupCreateForm").addEventListener("submit", async event => {
      event.preventDefault();
      const button = event.currentTarget.querySelector('button[type="submit"]');
      button.disabled = true;
      try {
        const data = await api("/api/backup/create", { method: "POST", body: { password: $("backupPassword").value, include_state: $("backupState").checked, include_logs: $("backupLogs").checked } });
        downloadBase64(data.result.filename, data.result.backup_base64);
        $("backupPassword").value = "";
        toast(`加密备份已创建：${data.result.filename}`);
      } catch (error) { toast(error.message, true); }
      finally { button.disabled = false; }
    });

    $("restoreFile").addEventListener("change", () => { state.restorePreviewReady = false; state.restoreBackupBase64 = null; $("restoreBackupButton").disabled = true; setInlineResult($("restorePreview"), ""); });
    $("restorePassword").addEventListener("input", () => { state.restorePreviewReady = false; $("restoreBackupButton").disabled = true; });
    $("previewRestoreButton").addEventListener("click", async () => {
      const file = $("restoreFile").files[0];
      if (!file) { toast("请选择备份文件", true); return; }
      $("previewRestoreButton").disabled = true;
      try {
        state.restoreBackupBase64 = await fileAsBase64(file);
        const data = await api("/api/backup/preview", { method: "POST", body: { backup_base64: state.restoreBackupBase64, password: $("restorePassword").value } });
        const changed = data.result.files.filter(item => item.action !== "unchanged");
        setInlineResult($("restorePreview"), `备份包含 ${data.result.summary.instances || 0} 个实例、${data.result.summary.nodes || 0} 个节点；${changed.length} 个文件将新增或替换：${changed.map(item => item.path).join("、") || "无变化"}`);
        state.restorePreviewReady = true;
        $("restoreBackupButton").disabled = false;
      } catch (error) { state.restorePreviewReady = false; $("restoreBackupButton").disabled = true; setInlineResult($("restorePreview"), error.message, true); }
      finally { $("previewRestoreButton").disabled = false; }
    });
    $("backupRestoreForm").addEventListener("submit", async event => {
      event.preventDefault();
      if (!state.restorePreviewReady || !state.restoreBackupBase64) return;
      const confirmed = await confirmAction({ title: "恢复备份", message: "确认按预览结果恢复？当前配置会先自动创建安全备份。", confirmText: "确认恢复", tone: "warning" });
      if (!confirmed) return;
      try {
        await api("/api/backup/restore", { method: "POST", body: { backup_base64: state.restoreBackupBase64, password: $("restorePassword").value, include_logs: $("restoreLogs").checked } });
        toast("备份已恢复，后台服务即将重启");
        state.restorePreviewReady = false;
        $("restoreBackupButton").disabled = true;
      } catch (error) { toast(error.message, true); }
    });
    $("s3IamRole").addEventListener("change", updateS3Fields);
    $("s3Schedule").addEventListener("change", updateS3Fields);
    $("s3Encryption").addEventListener("change", updateS3Fields);
    $("s3BackupForm").addEventListener("submit", async event => {
      event.preventDefault();
      const button = event.currentTarget.querySelector('button[type="submit"]');
      button.disabled = true;
      try {
        await api("/api/s3-backup/settings", { method: "POST", body: s3SettingsPayload() });
        toast("S3 自动备份设置已保存");
        await loadManagement(false);
      } catch (error) { setInlineResult($("s3Result"), error.message, true); }
      finally { button.disabled = false; }
    });
    $("s3TestButton").addEventListener("click", async () => {
      $("s3TestButton").disabled = true;
      setInlineResult($("s3Result"), "正在测试 S3 连接...");
      try {
        const data = await api("/api/s3-backup/test", { method: "POST", body: s3SettingsPayload() });
        setInlineResult($("s3Result"), `连接成功：${data.result.bucket} · ${data.result.endpoint} · ${data.result.latency_ms} ms`);
      } catch (error) { setInlineResult($("s3Result"), error.message, true); }
      finally { $("s3TestButton").disabled = false; }
    });
    $("s3RunButton").addEventListener("click", async () => {
      const confirmed = await confirmAction({ title: "立即备份", message: "立即使用已保存的 S3 设置创建并上传一份加密备份？", confirmText: "立即备份", tone: "primary" });
      if (!confirmed) return;
      $("s3RunButton").disabled = true;
      setInlineResult($("s3Result"), "正在创建加密备份并上传...");
      try {
        const data = await api("/api/s3-backup/run", { method: "POST", body: {} });
        setInlineResult($("s3Result"), `上传成功：s3://${data.result.bucket}/${data.result.key}；清理 ${data.result.deleted.length} 份旧备份`);
        await loadS3Backups();
      } catch (error) { setInlineResult($("s3Result"), error.message, true); }
      finally { $("s3RunButton").disabled = false; }
    });
    $("s3ListButton").addEventListener("click", loadS3Backups);
    $("s3BackupList").addEventListener("click", async event => {
      const button = event.target.closest("[data-s3-action]");
      const row = button?.closest("[data-s3-key]");
      if (!button || !row) return;
      const key = row.dataset.s3Key;
      if (button.dataset.s3Action === "preview") {
        button.disabled = true;
        setInlineResult($("s3Result"), "正在下载并验证云端备份...");
        try {
          const data = await api("/api/s3-backup/preview", { method: "POST", body: { key } });
          const changed = data.result.files.filter(item => item.action !== "unchanged");
          state.s3RestoreKey = key;
          state.s3RestorePreviewReady = true;
          setInlineResult($("s3Result"), `已预览 ${row.querySelector(".node-name").textContent}：${data.result.summary.instances || 0} 个实例，${changed.length} 个文件将新增或替换：${changed.map(item => item.path).join("、") || "无变化"}`);
        } catch (error) { state.s3RestoreKey = null; state.s3RestorePreviewReady = false; setInlineResult($("s3Result"), error.message, true); }
        finally { button.disabled = false; }
        return;
      }
      if (!state.s3RestorePreviewReady || state.s3RestoreKey !== key) {
        setInlineResult($("s3Result"), "请先预览这份云端备份，再执行恢复。", true);
        return;
      }
      const confirmed = await confirmAction({ title: "恢复云端备份", message: "确认按刚才的差异预览恢复这份云端备份？当前配置会先自动创建安全备份。", confirmText: "确认恢复", tone: "warning" });
      if (!confirmed) return;
      button.disabled = true;
      try {
        await api("/api/s3-backup/restore", { method: "POST", body: { key, include_logs: true } });
        state.s3RestorePreviewReady = false;
        state.s3RestoreKey = null;
        toast("云端备份已恢复，后台服务即将重启");
      } catch (error) { setInlineResult($("s3Result"), error.message, true); button.disabled = false; }
    });
    $("rollbackButton").addEventListener("click", async () => {
      const snapshot = $("rollbackSnapshot").value;
      if (!snapshot) return;
      const confirmed = await confirmAction({ title: "程序版本回滚", message: `确认回滚到 ${snapshot}？配置、状态和日志不会改变。`, confirmText: "回滚并重启", tone: "warning" });
      if (!confirmed) return;
      $("rollbackButton").disabled = true;
      try { await api("/api/rollback", { method: "POST", body: { snapshot } }); toast("程序已回滚，后台服务即将重启"); }
      catch (error) { toast(error.message, true); $("rollbackButton").disabled = false; }
    });

    $("discoverInstanceButton").addEventListener("click", () => {
      state.discoveredInstances = [];
      state.discoveryCredentials = null;
      $("discoverAk").value = ""; $("discoverSk").value = "";
      renderDiscoveredInstances([]);
      setInlineResult($("discoveryResult"), "");
      $("discoveryDialog").showModal();
    });
    $("scanInstancesButton").addEventListener("click", async () => {
      const credentials = discoveryPayload();
      $("scanInstancesButton").disabled = true;
      setInlineResult($("discoveryResult"), "正在跨 Region 扫描 ECS...");
      try {
        const data = await api("/api/discovery/scan", { method: "POST", body: credentials });
        state.discoveredInstances = data.result.instances;
        state.discoveryCredentials = { ak: credentials.ak, sk: credentials.sk };
        renderDiscoveredInstances(state.discoveredInstances);
        setInlineResult($("discoveryResult"), `发现 ${data.result.instances.length} 台 ECS；${data.result.errors.length} 个 Region 扫描失败`, Boolean(data.result.errors.length));
      } catch (error) { setInlineResult($("discoveryResult"), error.message, true); }
      finally { $("scanInstancesButton").disabled = false; }
    });
    $("discoveryForm").addEventListener("submit", async event => {
      event.preventDefault();
      if (!state.discoveryCredentials) return;
      const selected = Array.from(document.querySelectorAll("[data-discovery-index]:checked")).map(input => state.discoveredInstances[Number(input.dataset.discoveryIndex)]);
      if (!selected.length) { toast("请选择至少一个实例", true); return; }
      $("importInstancesButton").disabled = true;
      try {
        const data = await api("/api/discovery/import", { method: "POST", body: { ...state.discoveryCredentials, instances: selected, traffic_limit_gb: Number($("discoverLimit").value), actions_enabled: $("discoverActions").checked, billing_site: $("discoverBillingSite").value } });
        $("discoveryDialog").close();
        toast(`已导入 ${data.result.count} 台 ECS`);
        await Promise.all([loadDashboard(), loadManagement()]);
      } catch (error) { toast(error.message, true); $("importInstancesButton").disabled = false; }
    });

    $("telegramIdentityForm").addEventListener("submit", async event => {
      event.preventDefault();
      try {
        await api("/api/telegram/identity", { method: "POST", body: { bot_token: $("tgToken").value.trim(), chat_id: $("tgChatId").value.trim(), timeout_seconds: Number($("tgTimeout").value), retries: Number($("tgRetries").value), control_enabled: $("tgControlEnabled").checked, control_admin_ids: $("tgControlAdmins").value.trim() } });
        $("tgToken").value = "";
        toast("Telegram 机器人配置已保存");
        await loadManagement();
      } catch (error) { toast(error.message, true); }
    });

    $("telegramTestButton").addEventListener("click", async () => {
      $("telegramTestButton").disabled = true;
      try { const data = await api("/api/telegram/test", { method: "POST", body: {} }); toast(telegramTestText(data.result)); }
      catch (error) { toast(error.message, true); }
      finally { $("telegramTestButton").disabled = false; }
    });

    document.querySelectorAll('input[name="connectionMode"]').forEach(input => input.addEventListener("change", updateConnectionFields));
    $("tgControlEnabled").addEventListener("change", updateTelegramControlFields);

    async function submitConnection(save) {
      const target = $("connectionResult");
      setInlineResult(target, "正在连接 Telegram Bot API...");
      try {
        const data = await api("/api/telegram/connection", { method: "POST", body: connectionPayload(save) });
        setInlineResult(target, `${telegramTestText(data.result)}${save ? " · 已保存" : " · 未修改当前配置"}`);
        $("proxyUrl").value = "";
        $("apiBaseUrl").value = "";
        if (save) await loadManagement();
      } catch (error) { setInlineResult(target, error.message, true); }
    }
    $("connectionTestButton").addEventListener("click", () => submitConnection(false));
    $("connectionForm").addEventListener("submit", event => { event.preventDefault(); submitConnection(true); });

    $("nodeAddForm").addEventListener("submit", async event => {
      event.preventDefault();
      const submit = event.currentTarget.querySelector('button[type="submit"]');
      submit.disabled = true;
      setInlineResult($("nodeResult"), "正在导入或测试节点到 Telegram Bot API 的连通性...");
      try {
        const data = await api("/api/telegram/nodes", { method: "POST", body: { node_url: $("nodeUrl").value.trim() } });
        $("nodeUrl").value = "";
        const result = data.result;
        const message = result.source === "subscription"
          ? `${telegramTestText(result)} · 已解析 ${result.subscription_count} 个节点，新增 ${result.imported_count} 个，已自动选用 ${result.description}`
          : `${telegramTestText(result)} · 节点已保存，当前连接方式未切换`;
        setInlineResult($("nodeResult"), message);
        await loadManagement();
      } catch (error) { setInlineResult($("nodeResult"), error.message, true); }
      finally { submit.disabled = false; }
    });

    $("nodeDeleteAllButton").addEventListener("click", async () => {
      const telegram = state.management?.telegram;
      const total = telegram ? telegram.nodes.length : 0;
      if (!total) { toast("当前没有已保存节点"); return; }
      const confirmed = await confirmAction({
        title: "删除全部节点",
        message: `确认删除全部 ${total} 个节点？订阅配置也会一并清除；若正在使用节点模式，会切回直连。`,
        confirmText: "全部删除",
      });
      if (!confirmed) return;
      const button = $("nodeDeleteAllButton");
      button.disabled = true;
      setInlineResult($("nodeResult"), "正在删除全部节点...");
      try {
        const data = await api("/api/telegram/nodes/delete-all", { method: "POST", body: {} });
        const result = data.result || {};
        setInlineResult($("nodeResult"), `已删除 ${result.deleted_nodes || 0} 个节点、${result.deleted_subscription_nodes || 0} 个订阅节点${result.was_node_mode ? "，已切回直连" : ""}`);
        await loadManagement();
      } catch (error) { setInlineResult($("nodeResult"), error.message, true); }
      finally { button.disabled = false; }
    });

    $("nodeList").addEventListener("click", async event => {
      const button = event.target.closest("button[data-node-action]");
      if (!button) return;
      const row = button.closest("[data-node-index]");
      const index = Number(row.dataset.nodeIndex), action = button.dataset.nodeAction;
      if (action === "delete") {
        const confirmed = await confirmAction({ title: "删除节点", message: `确认删除节点 #${index + 1}？`, confirmText: "删除" });
        if (!confirmed) return;
      }
      button.disabled = true;
      setInlineResult($("nodeResult"), action === "delete" ? "正在删除节点..." : "正在测试节点到 Telegram Bot API 的往返延迟...");
      try {
        const data = await api(`/api/telegram/nodes/${index}/${action}`, { method: "POST", body: {} });
        const message = action === "delete" ? "节点已删除" : `${telegramTestText(data.result)}${action === "select" ? " · 已切换并保存" : " · 仅测试，未切换"}`;
        setInlineResult($("nodeResult"), message);
        await loadManagement();
      } catch (error) { setInlineResult($("nodeResult"), error.message, true); }
      finally { button.disabled = false; }
    });

    $("webHost").addEventListener("change", updateWebWarning);
    $("webSettingsForm").addEventListener("submit", async event => {
      event.preventDefault();
      const publicHost = $("webHost").value === "0.0.0.0";
      const changedToPublic = publicHost && state.management?.web.host !== "0.0.0.0";
      let confirmed = true;
      if (changedToPublic) {
        confirmed = await confirmAction({ title: "切换为公网监听", message: "所有网卡监听下，直接 HTTP 访问会明文传输登录密码。确认继续？", confirmText: "继续保存", tone: "warning" });
      }
      if (!confirmed) return;
      try {
        const data = await api("/api/web-settings", { method: "POST", body: { enabled: $("webEnabled").checked, host: $("webHost").value, port: Number($("webPort").value), username: $("webUsername").value.trim(), password: $("webPassword").value, password_confirm: $("webPasswordConfirm").value, confirm_public: confirmed } });
        toast(data.web.restart_required ? "网页配置已保存，后台服务即将重启" : "网页配置已保存");
        $("webPassword").value = "";
        $("webPasswordConfirm").value = "";
      } catch (error) { toast(error.message, true); }
    });

    async function checkForUpdate(showErrors = true) {
      $("checkUpdateButton").disabled = true;
      try {
        const data = await api("/api/update");
        state.update = data;
        const docker = data.deployment === "docker";
        $("updateCurrentVersion").textContent = `v${data.current_version}`;
        $("updateLatestVersion").textContent = data.latest_version ? `v${data.latest_version}` : "暂时无法获取";
        $("installUpdateButton").disabled = !data.available || docker;
        setInlineResult($("updateResult"), data.available ? `发现新版本 v${data.latest_version}${docker ? "；Docker 请在宿主机拉取源码并重建镜像" : ""}` : data.latest_version ? `当前 v${data.current_version} 已经是最新版本` : "GitHub 版本检查暂时不可用", !data.latest_version);
      } catch (error) {
        setInlineResult($("updateResult"), error.message, true);
        if (showErrors) toast(error.message, true);
      } finally { $("checkUpdateButton").disabled = state.updatePolling; }
    }

    function renderUpdateProgress(progress, message, isError = false) {
      const value = Math.max(0, Math.min(100, Number(progress) || 0));
      $("updateProgress").hidden = false;
      $("updateProgress").classList.toggle("error", isError);
      $("updateProgressBar").value = value;
      $("updateProgressBar").setAttribute("aria-valuenow", String(value));
      $("updateProgressText").textContent = message || "正在更新";
      $("updateProgressPercent").textContent = `${Math.round(value)}%`;
    }

    async function readUpdateProgress() {
      const response = await fetch("/api/update/progress", { headers: { "Accept": "application/json" }, cache: "no-store" });
      if (!response.ok) throw new Error(`进度接口暂不可用 (${response.status})`);
      return response.json();
    }

    async function pollUpdateProgress() {
      if (state.updatePolling) return;
      state.updatePolling = true;
      $("checkUpdateButton").disabled = true;
      $("installUpdateButton").disabled = true;
      let lastProgress = Number($("updateProgressBar").value) || 3;
      while (state.updatePolling) {
        try {
          const data = await readUpdateProgress();
          lastProgress = Math.max(lastProgress, Number(data.progress) || 0);
          renderUpdateProgress(lastProgress, data.message, data.status === "error");
          if (data.status === "success") {
            state.updatePolling = false;
            setInlineResult($("updateResult"), `已更新到 v${data.target_version || state.update?.latest_version || "最新版本"}`);
            toast("更新完成，正在重新加载网页");
            setTimeout(() => window.location.reload(), 1600);
            return;
          }
          if (data.status === "error") {
            state.updatePolling = false;
            setInlineResult($("updateResult"), `${data.message}；请查看 /opt/aliyun-guard/logs/web-update.log`, true);
            toast("更新失败，已保留当前版本", true);
            $("checkUpdateButton").disabled = false;
            loadDashboard(false);
            state.timer = setInterval(() => { if (!document.hidden) loadDashboard(false); }, 15000);
            return;
          }
        } catch (_) {
          lastProgress = Math.max(lastProgress, 86);
          renderUpdateProgress(lastProgress, "后台服务重启中，正在重新连接...");
        }
        await new Promise(resolve => setTimeout(resolve, 1000));
      }
    }

    async function resumeUpdateProgress() {
      try {
        const data = await readUpdateProgress();
        if (data.status === "running") {
          renderUpdateProgress(data.progress, data.message);
          pollUpdateProgress();
          return true;
        }
      } catch (_) {}
      return false;
    }

    $("checkUpdateButton").addEventListener("click", () => checkForUpdate(true));
    $("installUpdateButton").addEventListener("click", async () => {
      if (!state.update?.available) return;
      const confirmed = await confirmAction({ title: "安装更新", message: `确认更新到 v${state.update.latest_version}？本机配置和节点会保留。`, confirmText: "开始更新", tone: "primary" });
      if (!confirmed) return;
      renderUpdateProgress(2, "正在提交更新任务");
      $("checkUpdateButton").disabled = true;
      $("installUpdateButton").disabled = true;
      clearInterval(state.timer);
      state.timer = null;
      try {
        await api("/api/update/install", { method: "POST", body: { target_version: state.update.latest_version } });
        toast("更新程序已启动");
        pollUpdateProgress();
      } catch (error) {
        renderUpdateProgress(0, error.message, true);
        setInlineResult($("updateResult"), error.message, true);
        $("checkUpdateButton").disabled = false;
        $("installUpdateButton").disabled = false;
        state.timer = setInterval(() => { if (!document.hidden) loadDashboard(false); }, 15000);
        toast(error.message, true);
      }
    });
    $("restartServiceButton").addEventListener("click", async () => {
      const confirmed = await confirmAction({ title: "重启后台服务", message: "确认重启后台服务？网页可能短暂断开。", confirmText: "重启", tone: "warning" });
      if (!confirmed) return;
      try { await api("/api/service/restart", { method: "POST", body: {} }); toast("后台服务重启已安排"); }
      catch (error) { toast(error.message, true); }
    });

    // ---------- CDT flow scheduling ----------
    const cdtState = { data: null, accountIndex: null, groupIndex: null, domainIndex: null };

    const CDT_MODES = { both: "定时 + 负载均衡", time: "定时轮巡", load_balance: "负载均衡", dynamic: "动态切换" };
    const BILLING_SITES = { global: "国际站", cn: "中国站" };

    function cdtActionLabel(value) {
      return { none: "只踢出", stop: "停机", stop_charging: "节省停机" }[value] || "只踢出";
    }

    function cdtStatusBadge(status) {
      const map = { Running: ["运行中", ""], Stopped: ["已停机", "stopped"], Starting: ["启动中", "transition"], Stopping: ["停止中", "transition"], Pending: ["创建中", "transition"] };
      const [label, cls] = map[status] || ["未知", "unknown"];
      return `<span class="status-badge ${cls}"><span class="dot ${cls === "stopped" ? "bad" : ""}"></span>${label}</span>`;
    }

    function cdtAccountRow(account) {
      const percent = account.traffic_percent === null ? 0 : Math.max(0, Math.min(100, account.traffic_percent));
      const barClass = percent >= 100 ? "danger" : percent >= 85 ? "warn" : "";
      const bill = !account.billing_enabled ? "已关闭" : account.billing_cost === null || account.billing_cost === undefined ? "--" : fmtMoney(account.billing_cost, account.billing_currency);
      const groups = (account.group_ids || []).join("、") || "未分组";
      const isEcs = String(account.instance_id || "").startsWith("i-");
      return `<div class="node-row" data-cdt-account="${account.id}">
        <div style="min-width:0;flex:1 1 auto">
          <div class="node-name">${esc(account.name)} ${cdtStatusBadge(account.status)}</div>
          <div class="muted small">${esc(account.region)} · ${esc(account.instance_id)} · ${esc(groups)} · ${esc(BILLING_SITES[account.site] || account.site)}</div>
          <div class="muted small">流量 ${fmtNum(account.traffic_gb)} / ${fmtNum(account.quota_gb, 0)} GB · 账单 ${bill} · IP ${esc(account.public_ip || "无")}${account.ddns_enabled ? "" : " · 不参与 DDNS"}</div>
          <div class="progress" style="margin-top:6px"><span class="${barClass}" style="width:${percent}%"></span></div>
        </div>
        <div class="node-actions" style="flex-direction:column;align-items:flex-end">
          <div style="display:flex;gap:6px;flex-wrap:wrap;justify-content:flex-end">
            <button class="button small secondary" type="button" data-cdt-account-action="probe">探测</button>
            <button class="button small secondary" type="button" data-cdt-account-action="edit">编辑</button>
            ${isEcs ? '<button class="button small warning" type="button" data-cdt-account-action="eip">换 EIP</button>' : ""}
            <button class="button small danger" type="button" data-cdt-account-action="delete">删除</button>
          </div>
          <div class="muted small">阈值 ${account.protection_threshold_pct ? esc(fmtNum(account.protection_threshold_pct, 0)) + "%" : "跟随"} · 动作 ${cdtActionLabel(account.exclusion_action || "none")}</div>
        </div>
      </div>`;
    }

    function cdtGroupRow(group) {
      const mode = group.switch_mode ? CDT_MODES[group.switch_mode] || group.switch_mode : "跟随全局";
      const interval = group.custom_interval_minutes ? `${group.custom_interval_minutes} 分钟` : group.interval_hours ? `${group.interval_hours} 小时` : "跟随";
      return `<div class="node-row" data-cdt-group="${group.index}">
        <div style="min-width:0;flex:1 1 auto">
          <div class="node-name">${esc(group.name)} ${group.paused ? '<span class="status-badge stopped">已暂停</span>' : ""}</div>
          <div class="muted small">${mode} · 间隔 ${interval} · 固定切换 ${esc(group.fixed_switch_time || "未设置")}</div>
        </div>
        <div class="node-actions">
          <button class="button small secondary" type="button" data-cdt-group-action="pause">${group.paused ? "恢复" : "暂停"}</button>
          <button class="button small secondary" type="button" data-cdt-group-action="edit">编辑</button>
          <button class="button small danger" type="button" data-cdt-group-action="delete">删除</button>
        </div>
      </div>`;
    }

    function cdtDomainRow(domain, accounts) {
      const account = accounts.find(item => item.id === domain.current_account_id);
      const badges = [];
      if (!domain.enabled) badges.push("已停用");
      if (domain.fallback_active) badges.push("备用地址");
      if (domain.proxied) badges.push("CF 代理");
      return `<div class="node-row" data-cdt-domain="${domain.index}">
        <div style="min-width:0;flex:1 1 auto">
          <div class="node-name">${esc(domain.name)} ${badges.map(b => `<span class="status-badge">${esc(b)}</span>`).join(" ")}</div>
          <div class="muted small">${esc(domain.record_type)} · 分组 ${esc(domain.group || "未分组")} · TTL ${domain.ttl} · 优先级 ${domain.priority}</div>
          <div class="muted small">当前指向：${esc(account ? account.name : "未分配")} · ${esc(domain.current_ip || "无 IP")}</div>
        </div>
        <div class="node-actions">
          <button class="button small secondary" type="button" data-cdt-domain-action="assign">指定实例</button>
          <button class="button small secondary" type="button" data-cdt-domain-action="edit">编辑</button>
          <button class="button small danger" type="button" data-cdt-domain-action="delete">删除</button>
        </div>
      </div>`;
    }

    function renderCdt(payload) {
      // GET /api/cdt returns {ok, cdt}; unwrap so state/settings/accounts are
      // read from the payload itself instead of the envelope.
      const data = payload && payload.cdt ? payload.cdt : (payload || {});
      const settings = data.settings || {};
      const state = data.state || {};
      cdtState.data = data;
      const accounts = data.accounts || [], groups = data.groups || [], domains = data.domains || [];
      const evicted = new Set(state.evicted_ids || []);
      $("cdtSummaryAccounts").textContent = accounts.length;
      $("cdtSummaryPool").textContent = accounts.filter(item => item.ddns_enabled && item.traffic_percent !== null && item.traffic_percent < (item.protection_threshold_pct || settings.protection_threshold_pct) && !evicted.has(item.id)).length;
      $("cdtSummaryEvicted").textContent = evicted.size;
      $("cdtSummaryGroups").textContent = `${groups.length} / ${domains.length}`;
      $("cdtSummary").textContent = state.last_planned_at ? `上次调度 ${fmtDate(state.last_planned_at)} · ${state.last_summary || ""}` : "尚未执行调度";
      const notices = [];
      notices.push(data.enabled ? "调度已启用" : "调度未启用（仅监控，不开关机、不切 DNS）");
      (state.refresh_errors || []).slice(0, 3).forEach(item => notices.push(item));
      $("cdtNotice").hidden = !notices.length;
      $("cdtNoticeText").textContent = notices.join("；");

      $("cdtEnabled").checked = Boolean(data.enabled);
      $("cdtSwitchMode").value = settings.switch_mode;
      $("cdtQuotaGb").value = settings.quota_gb;
      $("cdtProtection").value = settings.protection_threshold_pct;
      $("cdtDiffMode").value = settings.switch_diff_mode;
      $("cdtDiffPct").value = settings.switch_diff_pct;
      $("cdtDiffGb").value = settings.switch_diff_gb;
      $("cdtExclusion").value = settings.exclusion_action;
      $("cdtIdle").value = settings.idle_action;
      $("cdtIntervalHours").value = settings.interval_hours;
      $("cdtCustomMinutes").value = settings.custom_interval_minutes;
      $("cdtStartTime").value = (settings.interval_start_time || "00:00:00").slice(0, 8);
      $("cdtFixedTime").value = settings.fixed_switch_time || "";
      $("cdtTimeMode").value = settings.time_switch_mode || "";
      $("cdtDynamicMinutes").value = settings.dynamic_interval_minutes;
      $("cdtFallback").value = settings.fallback_address;
      $("cdtRecovery").value = settings.threshold_recovery_action;
      $("cdtReportTime").value = settings.daily_report_time || "00:00";
      $("cdtCheckMinutes").value = settings.check_interval_minutes;
      $("cdtCfToken").value = "";
      $("cdtCfToken").placeholder = settings.cloudflare_configured ? "已保存，留空不修改" : "尚未配置，请输入 API Token";
      $("cdtCfZone").value = settings.cloudflare_zone || "";
      $("cdtCfEmail").value = settings.cloudflare_email || "";
      $("cdtReportEnabled").checked = settings.daily_report_enabled;
      $("cdtNotifyAlarm").checked = settings.notify_threshold_alarm;
      $("cdtNotifyGroup").checked = settings.notify_group_change;
      $("cdtNotifyEip").checked = settings.notify_eip_replace;

      $("cdtAccountCount").textContent = `${accounts.length} 个账号`;
      $("cdtAccounts").innerHTML = accounts.length ? accounts.map(cdtAccountRow).join("") : '<div class="node-row muted">尚未添加账号</div>';
      $("cdtGroupCount").textContent = `${groups.length} 个分组`;
      $("cdtGroups").innerHTML = groups.length ? groups.map(cdtGroupRow).join("") : '<div class="node-row muted">尚未创建分组</div>';
      $("cdtDomainCount").textContent = `${domains.length} 个域名`;
      $("cdtDomains").innerHTML = domains.length ? domains.map(item => cdtDomainRow(item, accounts)).join("") : '<div class="node-row muted">尚未添加域名</div>';
    }

    async function loadCdt(showErrors = true) {
      try { renderCdt(await api("/api/cdt")); }
      catch (error) { if (showErrors) toast(error.message, true); }
    }

    function cdtSettingsPayload() {
      return {
        enabled: $("cdtEnabled").checked,
        switch_mode: $("cdtSwitchMode").value,
        quota_gb: Number($("cdtQuotaGb").value),
        protection_threshold_pct: Number($("cdtProtection").value),
        switch_diff_mode: $("cdtDiffMode").value,
        switch_diff_pct: Number($("cdtDiffPct").value),
        switch_diff_gb: Number($("cdtDiffGb").value),
        exclusion_action: $("cdtExclusion").value,
        idle_action: $("cdtIdle").value,
        interval_hours: Number($("cdtIntervalHours").value),
        custom_interval_minutes: Number($("cdtCustomMinutes").value),
        interval_start_time: $("cdtStartTime").value || "00:00:00",
        fixed_switch_time: $("cdtFixedTime").value || "",
        time_switch_mode: $("cdtTimeMode").value,
        dynamic_interval_minutes: Number($("cdtDynamicMinutes").value),
        fallback_address: $("cdtFallback").value.trim(),
        threshold_recovery_action: $("cdtRecovery").value,
        daily_report_time: $("cdtReportTime").value,
        check_interval_minutes: Number($("cdtCheckMinutes").value),
        cloudflare_token: $("cdtCfToken").value,
        cloudflare_zone: $("cdtCfZone").value.trim(),
        cloudflare_email: $("cdtCfEmail").value.trim(),
        daily_report_enabled: $("cdtReportEnabled").checked,
        notify_threshold_alarm: $("cdtNotifyAlarm").checked,
        notify_group_change: $("cdtNotifyGroup").checked,
        notify_eip_replace: $("cdtNotifyEip").checked,
      };
    }

    $("cdtSettingsForm").addEventListener("submit", async event => {
      event.preventDefault();
      const submit = event.currentTarget.querySelector('button[type="submit"]');
      submit.disabled = true;
      try { await api("/api/cdt/settings", { method: "POST", body: cdtSettingsPayload() }); toast("调度规则已保存"); $("cdtCfToken").value = ""; await loadCdt(); }
      catch (error) { toast(error.message, true); }
      finally { submit.disabled = false; }
    });

    async function runCdt(dryRun) {
      const button = dryRun ? $("cdtDryRunButton") : $("cdtRunButton");
      button.disabled = true;
      try {
        const data = await api("/api/cdt/run", { method: "POST", body: { dry_run: dryRun } });
        const result = data.result || {};
        const execution = result.execution || {};
        toast(`${dryRun ? "演练完成" : "调度完成"}：动作 ${(execution.executed || []).length} 条，失败 ${(execution.failed || []).length} 条`);
        await loadCdt(false);
      } catch (error) { toast(error.message, true); }
      finally { button.disabled = false; }
    }
    $("cdtRunButton").addEventListener("click", () => runCdt(false));
    $("cdtDryRunButton").addEventListener("click", () => runCdt(true));
    $("cdtRefreshButton").addEventListener("click", async () => {
      const button = $("cdtRefreshButton");
      button.disabled = true;
      try { const data = await api("/api/cdt/refresh", { method: "POST", body: {} }); toast(`刷新完成，错误 ${(data.result.errors || []).length} 条`); await loadCdt(false); }
      catch (error) { toast(error.message, true); }
      finally { button.disabled = false; }
    });
    $("cdtSyncDnsButton").addEventListener("click", async () => {
      const button = $("cdtSyncDnsButton");
      button.disabled = true;
      try { const data = await api("/api/cdt/dns/sync", { method: "POST", body: {} }); const items = data.result.results || []; toast(`DNS 同步完成：${items.length} 个域名`); await loadCdt(false); }
      catch (error) { toast(error.message, true); }
      finally { button.disabled = false; }
    });
    $("cdtReportButton").addEventListener("click", async () => {
      const button = $("cdtReportButton");
      button.disabled = true;
      try { const data = await api("/api/cdt/report/send", { method: "POST", body: {} }); toast(`日报已发送（${data.result.chunks} 条消息）`); }
      catch (error) { toast(error.message, true); }
      finally { button.disabled = false; }
    });

    function cdtGroupOptions(selected) {
      const groups = (cdtState.data?.groups || []);
      return groups.map(group => `<option value="${esc(group.name)}" ${group.name === selected ? "selected" : ""}>${esc(group.name)}</option>`).join("");
    }

    function openCdtAccountDialog(index) {
      const accounts = cdtState.data?.accounts || [];
      const account = index === null ? null : accounts[index];
      cdtState.accountIndex = index;
      $("cdtAccountDialogTitle").textContent = account ? "编辑账号" : "添加账号";
      $("cdtAccName").value = account?.name || "";
      $("cdtAccRegion").value = account?.region || "cn-hongkong";
      $("cdtAccInstance").value = account?.instance_id || "";
      $("cdtAccSite").value = account?.site || "global";
      $("cdtAccAk").value = "";
      $("cdtAccAk").placeholder = account?.access_key_configured ? "已保存，留空不修改" : "LTAI...";
      $("cdtAccSk").value = "";
      $("cdtAccQuota").value = account?.quota_gb || 200;
      $("cdtAccPriority").value = account?.priority ?? 0;
      $("cdtAccProtection").value = account?.protection_threshold_pct ?? "";
      $("cdtAccDiffPct").value = account?.switch_diff_pct ?? "";
      $("cdtAccDiffGb").value = account?.switch_diff_gb ?? "";
      $("cdtAccExclusion").value = account?.exclusion_action || "";
      $("cdtAccRecovery").value = account?.recovery_action || "";
      $("cdtAccOn").value = account?.daily_on_time || "08:00";
      $("cdtAccOff").value = account?.daily_off_time || "20:00";
      $("cdtAccDdns").checked = account?.ddns_enabled !== false;
      $("cdtAccDaily").checked = Boolean(account?.daily_schedule_enabled);
      $("cdtAccBilling").checked = account?.billing_enabled !== false;
      const groups = cdtState.data?.groups || [];
      const selected = new Set(account?.group_ids || []);
      $("cdtAccGroups").innerHTML = groups.length ? groups.map(group => `<label class="check-row"><input type="checkbox" value="${esc(group.name)}" ${selected.has(group.name) ? "checked" : ""}>${esc(group.name)}</label>`).join("") : '<div class="muted small">尚未创建分组</div>';
      setInlineResult($("cdtAccountResult"), "");
      $("cdtAccountDialog").showModal();
    }

    $("cdtAddAccountButton").addEventListener("click", () => openCdtAccountDialog(null));
    $("cdtAccountForm").addEventListener("submit", async event => {
      event.preventDefault();
      const body = {
        name: $("cdtAccName").value.trim(),
        region: $("cdtAccRegion").value.trim(),
        instance_id: $("cdtAccInstance").value.trim(),
        site: $("cdtAccSite").value,
        access_key_id: $("cdtAccAk").value.trim(),
        access_key_secret: $("cdtAccSk").value,
        quota_gb: Number($("cdtAccQuota").value),
        priority: Number($("cdtAccPriority").value || 0),
        protection_threshold_pct: $("cdtAccProtection").value === "" ? "" : Number($("cdtAccProtection").value),
        switch_diff_pct: $("cdtAccDiffPct").value === "" ? "" : Number($("cdtAccDiffPct").value),
        switch_diff_gb: $("cdtAccDiffGb").value === "" ? "" : Number($("cdtAccDiffGb").value),
        exclusion_action: $("cdtAccExclusion").value,
        recovery_action: $("cdtAccRecovery").value,
        daily_on_time: $("cdtAccOn").value || "08:00",
        daily_off_time: $("cdtAccOff").value || "20:00",
        ddns_enabled: $("cdtAccDdns").checked,
        daily_schedule_enabled: $("cdtAccDaily").checked,
        billing_enabled: $("cdtAccBilling").checked,
        group_ids: Array.from($("cdtAccGroups").querySelectorAll("input:checked")).map(input => input.value),
      };
      const index = cdtState.accountIndex;
      const path = index === null ? "/api/cdt/accounts" : `/api/cdt/accounts/${index}/save`;
      try {
        await api(path, { method: "POST", body });
        $("cdtAccountDialog").close();
        toast(index === null ? "账号已添加" : "账号已保存");
        await loadCdt(false);
      } catch (error) { setInlineResult($("cdtAccountResult"), error.message, true); }
    });

    $("cdtAccounts").addEventListener("click", async event => {
      const button = event.target.closest("button[data-cdt-account-action]");
      if (!button) return;
      const row = button.closest("[data-cdt-account]");
      const id = row.dataset.cdtAccount;
      const accounts = cdtState.data?.accounts || [];
      const index = accounts.findIndex(item => item.id === id);
      const account = accounts[index];
      if (!account) return;
      const action = button.dataset.cdtAccountAction;
      if (action === "edit") { openCdtAccountDialog(index); return; }
      if (action === "delete") {
        const confirmed = await confirmAction({ title: "删除账号", message: `确认删除 ${account.name}？该实例不再参与调度。`, confirmText: "删除" });
        if (!confirmed) return;
        try { await api(`/api/cdt/accounts/${index}/delete`, { method: "POST", body: {} }); toast("账号已删除"); await loadCdt(false); }
        catch (error) { toast(error.message, true); }
        return;
      }
      if (action === "probe") {
        button.disabled = true;
        try {
          const data = await api(`/api/cdt/accounts/${index}/probe`, { method: "POST", body: {} });
          const result = data.result;
          toast(`探测完成：${result.instance.status || "未知"} · 流量 ${fmtNum(result.traffic_gb)} GB${result.eip ? ` · EIP ${result.eip.ip}` : ""}`);
        } catch (error) { toast(error.message, true); }
        finally { button.disabled = false; }
        return;
      }
      if (action === "eip") {
        const confirmed = await confirmAction({ title: "更换 EIP", message: `为 ${account.name} 分配新 EIP 并释放旧 IP（${account.public_ip || "无"}）？期间实例公网会短暂中断。`, confirmText: "开始更换", tone: "warning" });
        if (!confirmed) return;
        button.disabled = true;
        toast("正在更换 EIP，可能需要 1-2 分钟");
        try {
          const data = await api(`/api/cdt/accounts/${index}/eip`, { method: "POST", body: { account_id: id } });
          const result = data.result || {};
          toast(`EIP 已更换：${result.old_ip} → ${result.new_ip}${result.warning ? "（有告警）" : ""}`);
          await loadCdt(false);
        } catch (error) { toast(error.message, true); }
        finally { button.disabled = false; }
      }
    });

    function openCdtGroupDialog(index) {
      const groups = cdtState.data?.groups || [];
      const group = index === null ? null : groups[index];
      cdtState.groupIndex = index;
      $("cdtGroupDialogTitle").textContent = group ? "编辑分组" : "新建分组";
      $("cdtGroupName").value = group?.name || "";
      $("cdtGroupMode").value = group?.switch_mode || "";
      $("cdtGroupIntervalHours").value = group?.interval_hours ?? "";
      $("cdtGroupCustomMinutes").value = group?.custom_interval_minutes ?? "";
      $("cdtGroupStartTime").value = (group?.interval_start_time || "").slice(0, 8);
      $("cdtGroupFixedTime").value = group?.fixed_switch_time || "";
      $("cdtGroupTimeMode").value = group?.time_switch_mode || "";
      $("cdtGroupDynamic").value = group?.dynamic_interval_minutes ?? "";
      $("cdtGroupDiffMode").value = group?.switch_diff_mode || "";
      $("cdtGroupDiffPct").value = group?.switch_diff_pct ?? "";
      $("cdtGroupDiffGb").value = group?.switch_diff_gb ?? "";
      $("cdtGroupExclusion").value = group?.exclusion_action || "";
      $("cdtGroupIdle").value = group?.idle_action || "";
      $("cdtGroupPaused").checked = Boolean(group?.paused);
      setInlineResult($("cdtGroupResult"), "");
      $("cdtGroupDialog").showModal();
    }

    $("cdtAddGroupButton").addEventListener("click", () => openCdtGroupDialog(null));
    $("cdtGroupForm").addEventListener("submit", async event => {
      event.preventDefault();
      const numberOrNull = id => $(id).value === "" ? null : Number($(id).value);
      const body = {
        name: $("cdtGroupName").value.trim(),
        switch_mode: $("cdtGroupMode").value,
        interval_hours: numberOrNull("cdtGroupIntervalHours"),
        custom_interval_minutes: numberOrNull("cdtGroupCustomMinutes"),
        interval_start_time: $("cdtGroupStartTime").value || "",
        fixed_switch_time: $("cdtGroupFixedTime").value || "",
        time_switch_mode: $("cdtGroupTimeMode").value,
        dynamic_interval_minutes: numberOrNull("cdtGroupDynamic"),
        switch_diff_mode: $("cdtGroupDiffMode").value,
        switch_diff_pct: numberOrNull("cdtGroupDiffPct"),
        switch_diff_gb: numberOrNull("cdtGroupDiffGb"),
        exclusion_action: $("cdtGroupExclusion").value,
        idle_action: $("cdtGroupIdle").value,
        paused: $("cdtGroupPaused").checked,
      };
      const index = cdtState.groupIndex;
      const path = index === null ? "/api/cdt/groups" : `/api/cdt/groups/${index}/save`;
      try {
        await api(path, { method: "POST", body });
        $("cdtGroupDialog").close();
        toast(index === null ? "分组已创建" : "分组已保存");
        await loadCdt(false);
      } catch (error) { setInlineResult($("cdtGroupResult"), error.message, true); }
    });

    $("cdtGroups").addEventListener("click", async event => {
      const button = event.target.closest("button[data-cdt-group-action]");
      if (!button) return;
      const index = Number(button.closest("[data-cdt-group]").dataset.cdtGroup);
      const action = button.dataset.cdtGroupAction;
      const group = (cdtState.data?.groups || [])[index];
      if (!group) return;
      if (action === "edit") { openCdtGroupDialog(index); return; }
      if (action === "pause") {
        try { await api(`/api/cdt/groups/${index}/pause`, { method: "POST", body: { paused: !group.paused } }); toast(group.paused ? "分组已恢复" : "分组已暂停，域名将指向 0.0.0.0"); await loadCdt(false); }
        catch (error) { toast(error.message, true); }
        return;
      }
      if (action === "delete") {
        const confirmed = await confirmAction({ title: "删除分组", message: `确认删除分组 ${group.name}？组内账号与域名会被移出分组，不会被删除。`, confirmText: "删除" });
        if (!confirmed) return;
        try { await api(`/api/cdt/groups/${index}/delete`, { method: "POST", body: {} }); toast("分组已删除"); await loadCdt(false); }
        catch (error) { toast(error.message, true); }
      }
    });

    function openCdtDomainDialog(index) {
      const domains = cdtState.data?.domains || [];
      const domain = index === null ? null : domains[index];
      cdtState.domainIndex = index;
      $("cdtDomainDialogTitle").textContent = domain ? "编辑域名" : "添加域名";
      $("cdtDomName").value = domain?.name || "";
      $("cdtDomZone").value = domain?.zone || "";
      $("cdtDomGroup").innerHTML = '<option value="">不分组</option>' + cdtGroupOptions(domain?.group || "");
      $("cdtDomType").value = domain?.record_type || "A";
      $("cdtDomTtl").value = domain?.ttl || 1;
      $("cdtDomPriority").value = domain?.priority ?? 0;
      $("cdtDomProxied").checked = Boolean(domain?.proxied);
      $("cdtDomEnabled").checked = domain ? domain.enabled !== false : true;
      setInlineResult($("cdtDomainResult"), "");
      $("cdtDomainDialog").showModal();
    }

    $("cdtAddDomainButton").addEventListener("click", () => openCdtDomainDialog(null));
    $("cdtDomainForm").addEventListener("submit", async event => {
      event.preventDefault();
      const body = {
        name: $("cdtDomName").value.trim(),
        zone: $("cdtDomZone").value.trim(),
        group: $("cdtDomGroup").value,
        record_type: $("cdtDomType").value,
        ttl: Number($("cdtDomTtl").value || 1),
        priority: Number($("cdtDomPriority").value || 0),
        proxied: $("cdtDomProxied").checked,
        enabled: $("cdtDomEnabled").checked,
      };
      const index = cdtState.domainIndex;
      const path = index === null ? "/api/cdt/domains" : `/api/cdt/domains/${index}/save`;
      try {
        await api(path, { method: "POST", body });
        $("cdtDomainDialog").close();
        toast(index === null ? "域名已添加" : "域名已保存");
        await loadCdt(false);
      } catch (error) { setInlineResult($("cdtDomainResult"), error.message, true); }
    });

    $("cdtDomains").addEventListener("click", async event => {
      const button = event.target.closest("button[data-cdt-domain-action]");
      if (!button) return;
      const index = Number(button.closest("[data-cdt-domain]").dataset.cdtDomain);
      const domain = (cdtState.data?.domains || [])[index];
      if (!domain) return;
      const action = button.dataset.cdtDomainAction;
      if (action === "edit") { openCdtDomainDialog(index); return; }
      if (action === "delete") {
        const confirmed = await confirmAction({ title: "删除域名", message: `确认删除 ${domain.name}？不会删除 Cloudflare 上的记录。`, confirmText: "删除" });
        if (!confirmed) return;
        try { await api(`/api/cdt/domains/${index}/delete`, { method: "POST", body: {} }); toast("域名已删除"); await loadCdt(false); }
        catch (error) { toast(error.message, true); }
        return;
      }
      if (action === "assign") {
        const accounts = cdtState.data?.accounts || [];
        const choice = window.prompt(`指定实例（留空 = 释放为备用地址）\n可用：\n${accounts.map((item, i) => `${i + 1}. ${item.name}`).join("\n")}`);
        if (choice === null) return;
        let accountId = "";
        const matched = accounts[Number(choice) - 1];
        if (choice.trim() === "") accountId = "";
        else if (matched) accountId = matched.id;
        else accountId = choice.trim();
        try {
          await api(`/api/cdt/domains/${index}/assign`, { method: "POST", body: { account_id: accountId } });
          toast("已更新域名指向");
          await loadCdt(false);
        } catch (error) { toast(error.message, true); }
      }
    });

    initAppearance();

    (async function init() {
      renderSkeletons();
      try { const data = await api("/api/session"); $("loginVersion").textContent = `受保护的运维入口 · v${data.version}`; if (data.authenticated) { state.csrf = data.csrf; showApp(); } else showLogin(); }
      catch (error) { $("loginError").textContent = error.message; showLogin(); }
    })();
  </script>
</body>
</html>
__AG_WEB_HTML_EOF__
    cat > "$APP_DIR/web_panel_cdt.html" <<'__AG_WEB_CDT_HTML_EOF__'
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
  <meta name="color-scheme" content="dark light">
  <title>Aliyun Guard · CDT 调度面板</title>
  <link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%232563eb' stroke-width='2.2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M22 12h-4l-3 9L9 3l-3 9H2'/%3E%3C/svg%3E">
  <script>
    (function () {
      var theme = null, accent = null, view = null;
      try {
        theme = localStorage.getItem("ag-theme");
        accent = localStorage.getItem("ag-accent");
      } catch (_) {}
      if (theme !== "light" && theme !== "dark") {
        theme = window.matchMedia && matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark";
      }
      if (!accent) accent = "deepblue";
      document.documentElement.dataset.theme = theme;
      document.documentElement.dataset.accent = accent;
    })();
  </script>
  <link rel="stylesheet" href="/web_panel_cdt.css">
</head>
<body>

  <!-- 登录 -->
  <section id="authView" class="auth-wrap" hidden>
    <div class="card auth-card">
      <div class="row" style="gap:12px;margin-bottom:14px">
        <div class="brand-mark" id="authMark"></div>
        <div><div style="font-weight:700;font-size:17px">Aliyun Guard</div><div class="muted" style="font-size:12px">CDT 调度面板</div></div>
        <div class="spacer"></div>
        <div class="theme-menu" id="authThemeMenu"></div>
      </div>
      <h2 class="auth-title">登录控制台</h2>
      <p class="auth-sub">受保护的运维入口</p>
      <form id="authForm">
        <label class="req" for="authUser">用户名 *</label>
        <input id="authUser" autocomplete="username" required>
        <label class="req" for="authPass">密码 *</label>
        <input id="authPass" type="password" autocomplete="current-password" required>
        <div id="authError" class="auth-error"></div>
        <div class="row" style="justify-content:flex-end;margin-top:14px">
          <button class="btn" type="submit" id="authSubmit">登录</button>
        </div>
      </form>
    </div>
  </section>

  <!-- 主体 -->
  <div id="appView" class="app" hidden>
    <header>
      <div class="head-row">
        <div class="brand-mark" id="brandMark"></div>
        <div class="head-main">
          <h1 id="siteName">Aliyun Guard</h1>
          <p id="siteIntro">掌握账户流量、VPS 状态和域名分配。</p>
        </div>
        <div class="head-actions">
          <div class="theme-menu" id="themeMenu"></div>
          <div class="theme-menu" id="accentMenu"></div>
          <button class="btn ghost lang-btn" type="button" id="updateCheckBtn" title="检查更新" aria-label="检查更新">⟳</button>
          <a class="btn ghost lang-btn" href="/?ui=console" id="backToConsoleBtn" title="返回经典控制台" aria-label="返回经典控制台">⌂</a>
          <button class="btn ghost lang-btn" type="button" id="logoutBtn" title="退出登录">⏻</button>
        </div>
      </div>
      <nav id="mainNav"></nav>
    </header>

    <div id="subTabs" class="subtabs" hidden></div>
    <div id="noticeBox" class="notice" hidden></div>
    <div id="tabBody"></div>

    <footer>
      <span id="footerText">Aliyun Guard</span>
    </footer>
  </div>

  <div id="toasts"></div>

  <!-- 通用对话框 -->
  <div id="modalOverlay" class="modal-overlay" hidden>
    <div class="modal" id="modalBox"></div>
  </div>

  <script src="/web_panel_cdt.js"></script>
</body>
</html>
__AG_WEB_CDT_HTML_EOF__
    cat > "$APP_DIR/web_panel_cdt.css" <<'__AG_WEB_CDT_CSS_EOF__'
/* Alicloud ECS CDT Panel — replica theme.
 *
 * Ported from the reference project's styles.css so the layout, spacing and
 * component shapes match: frosted cards on a flat canvas, accent used only
 * for borders and emphasis, three-column stat grids, card/list dual views.
 *
 * Themes: html[data-theme="dark|light"], accents: html[data-accent="..."],
 * both set by the shared appearance switcher in the page script.
 */

:root {
  --accent: #2563eb;
  --accent-2: #3b82f6;
  --green: #34a853;
  --red: #ea4335;
  --dot-blue: #4285f4;
  --dot-green: #34a853;
  --dot-yellow: #fbbc04;
  --dot-red: #ea4335;
  --dot-gray: #9aa0a6;
  --radius: 12px;
  --radius-s: 8px;
  --font: system-ui, -apple-system, "Segoe UI", Roboto, "Noto Sans SC",
    "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
  --mono: "Cascadia Mono", "JetBrains Mono", Consolas, "Courier New", monospace;
}

html[data-accent="teal"] { --accent: #0d9488; --accent-2: #14b8a6; }
html[data-accent="emerald"] { --accent: #10b981; --accent-2: #34d399; }
html[data-accent="deepblue"] { --accent: #3b82f6; --accent-2: #60a5fa; }
html[data-accent="warmsun"] { --accent: #f97316; --accent-2: #fbbf24; }
html[data-accent="nebula"] { --accent: #8b5cf6; --accent-2: #a78bfa; }
html[data-accent="crimson"] { --accent: #ef4444; --accent-2: #f87171; }

html[data-theme="dark"] {
  color-scheme: dark;
  --bg: #0b1220;
  --card: rgba(71, 85, 105, .5);
  --card2: rgba(71, 85, 105, .34);
  --card-solid: rgb(71, 85, 105);
  --border: rgba(148, 163, 184, .35);
  --text: #e6edf7;
  --muted: #8ea0bf;
  --input: rgba(11, 21, 38, .55);
  --seg-off: #9aa0a6;
  --blur: blur(14px) saturate(1.2);
}
html[data-theme="light"] {
  color-scheme: light;
  --bg: #ffffff;
  --card: rgba(255, 255, 255, .3);
  --card2: rgba(255, 255, 255, .55);
  --card-solid: #ffffff;
  --border: rgba(37, 99, 235, .25);
  --text: #0f172a;
  --muted: #64748b;
  --input: rgba(255, 255, 255, .75);
  --seg-off: #9aa0a6;
  --blur: blur(14px) saturate(1.2);
}

* { box-sizing: border-box; }
/* 显式处理 hidden：.modal-overlay 等设置了 display:flex，会盖掉浏览器默认的
   [hidden]{display:none}，导致未打开的对话框整层罩住页面。 */
[hidden] { display: none !important; }
html { min-width: 320px; background: var(--bg); }
body {
  margin: 0;
  min-height: 100vh;
  color: var(--text);
  background: var(--bg);
  font-family: var(--font);
  font-size: 14px;
  line-height: 1.5;
  -webkit-font-smoothing: antialiased;
}
a { color: #7aa5ff; }
html[data-theme="light"] a { color: #1d4ed8; }

/* ---------- shell ---------- */
.app { max-width: 1200px; margin: 0 auto; padding: 0 20px 60px; }
header {
  position: sticky;
  top: 0;
  z-index: 55;
  background: var(--bg);
  padding-top: 16px;
  padding-bottom: 12px;
}
@supports (position: -webkit-sticky) {
  header { position: -webkit-sticky; }
}
.head-row { display: flex; align-items: flex-start; gap: 12px; flex-wrap: wrap; }
.head-main { min-width: 0; flex: 1 1 auto; }
header h1 { font-size: 32px; margin: 0 0 4px; line-height: 1.15; }
header p { color: var(--muted); margin: 0 0 12px; }
.head-actions { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.brand-mark {
  width: 48px; height: 48px; flex: none;
  display: grid; place-items: center;
  border-radius: 12px;
  color: #fff;
  background: linear-gradient(135deg, var(--accent), var(--accent-2));
}

/* ---------- nav ---------- */
nav { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 20px; }
header nav { margin-bottom: 0; }
nav button {
  background: var(--card);
  color: var(--text);
  border: 1px solid var(--border);
  border-radius: var(--radius-s);
  padding: 8px 14px;
  cursor: pointer;
  font: inherit;
  backdrop-filter: var(--blur);
  -webkit-backdrop-filter: var(--blur);
}
nav button:hover { font-weight: 600; border-color: var(--accent); }
nav button.active { border: 2px solid var(--accent); font-weight: 600; padding: 7px 13px; }

.subtabs { display: flex; gap: 4px; border-bottom: 1px solid var(--border); margin-bottom: 16px; flex-wrap: wrap; }
.subtabs button {
  background: transparent;
  color: var(--muted);
  border: 1px solid transparent;
  border-radius: var(--radius-s);
  padding: 10px 20px;
  cursor: pointer;
  font: inherit;
  font-size: 14px;
}
.subtabs button:hover { color: var(--text); font-weight: 600; border-color: var(--accent); }
.subtabs button.active { border: 2px solid var(--accent); padding: 9px 19px; font-weight: 600; color: var(--text); }

/* ---------- cards ---------- */
.card {
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px 20px;
  margin-bottom: 16px;
  backdrop-filter: var(--blur);
  -webkit-backdrop-filter: var(--blur);
}
.card h2 { margin: 0 0 4px; font-size: 18px; }
.card h3 { margin: 0 0 8px; font-size: 16px; }
.muted { color: var(--muted); font-size: 13px; }

.dash-overview { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 16px; margin-bottom: 16px; }
.dash-overview .card { margin-bottom: 0; min-width: 0; }
.dash-overview .card h3 { font-weight: 400; }
.dash-overview .dash-blue:hover, .dash-overview .dash-blue.selected { border-color: var(--dot-blue); }
.dash-overview .dash-green:hover, .dash-overview .dash-green.selected { border-color: var(--dot-green); }
.dash-overview .dash-yellow:hover, .dash-overview .dash-yellow.selected { border-color: var(--dot-yellow); }
.dash-overview .dash-red:hover, .dash-overview .dash-red.selected { border-color: var(--dot-red); }

.grid2 { display: grid; grid-template-columns: 1fr; gap: 16px; }
@media (min-width: 801px) { .grid2 { grid-template-columns: repeat(2, minmax(0, 1fr)); } }

.big { font-size: 14px; font-weight: 700; }
.big .plain { font-weight: 400; }
.big small { font-size: 14px; color: var(--muted); font-weight: 400; }

/* ---------- status dots ---------- */
.dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; background: var(--dot-green); margin-right: 6px; vertical-align: middle; }
.dot.green { background: var(--dot-green); }
.dot.yellow { background: var(--dot-yellow); }
.dot.gray { background: var(--dot-gray); }
.dot.red { background: var(--dot-red); }
.dot-pulse { animation: dotPulse 1.2s ease-in-out infinite; }
.dot-pulse-red { animation: dotPulseRed 1.2s ease-in-out infinite; }
@keyframes dotPulse {
  0%, 100% { opacity: 1; box-shadow: 0 0 0 0 rgba(52, 168, 83, .7); }
  50% { opacity: .55; box-shadow: 0 0 0 3px rgba(52, 168, 83, 0); }
}
@keyframes dotPulseRed {
  0%, 100% { opacity: 1; box-shadow: 0 0 0 0 rgba(234, 67, 53, .7); }
  50% { opacity: .55; box-shadow: 0 0 0 3px rgba(234, 67, 53, 0); }
}

/* ---------- pills ---------- */
.pill { display: inline-block; padding: 2px 10px; border-radius: 999px; font-size: 12px; background: #123524; color: #34a853; }
html[data-theme="light"] .pill { background: #dcfce7; color: #15803d; }
.pill.gray { background: #1e293b; color: #9aa0a6; }
html[data-theme="light"] .pill.gray { background: #e2e8f0; color: #64748b; }
.pill.blue { background: #172554; color: #93c5fd; }
html[data-theme="light"] .pill.blue { background: #dbeafe; color: #1d4ed8; }
.pill.red { background: #3f1d1d; color: #fca5a5; }
html[data-theme="light"] .pill.red { background: #fee2e2; color: #b91c1c; }
.pill.st-green { color: #34a853; background: rgba(52, 168, 83, .14); }
.pill.st-yellow { color: #fbbc04; background: rgba(251, 188, 4, .14); }
.pill.st-red { color: #ea4335; background: rgba(234, 67, 53, .14); }
.pill.st-gray { color: #9aa0a6; background: rgba(154, 160, 166, .14); }
html[data-theme="light"] .pill.st-green { color: #34a853; background: rgba(52, 168, 83, .14); }
html[data-theme="light"] .pill.st-yellow { color: #fbbc04; background: rgba(251, 188, 4, .14); }
html[data-theme="light"] .pill.st-red { color: #ea4335; background: rgba(234, 67, 53, .14); }
html[data-theme="light"] .pill.st-gray { color: #9aa0a6; background: rgba(154, 160, 166, .14); }

/* ---------- tables ---------- */
.table-wrap { overflow-x: auto; }
table { width: 100%; border-collapse: separate; border-spacing: 0; font-size: 14px; }
th, td { text-align: left; padding: 10px 8px; border-bottom: 1px solid var(--border); vertical-align: top; }
th { color: var(--muted); font-weight: 500; font-size: 13px; }
.overview-table th, .overview-table td { padding: 14px 12px; }
.domains-table th, .domains-table td { padding: 14px 12px; }
.overview-table, .accounts-table { border-spacing: 0 8px; }
.overview-table tbody td, .accounts-table tbody td {
  border-top: 1px solid var(--border);
  border-bottom: 1px solid var(--border);
  background: var(--card);
}
.overview-table tbody td:first-child, .accounts-table tbody td:first-child {
  border-left: 1px solid var(--border);
  border-radius: 10px 0 0 10px;
}
.overview-table tbody td:last-child, .accounts-table tbody td:last-child {
  border-right: 1px solid var(--border);
  border-radius: 0 10px 10px 0;
}
.overview-table td, .accounts-table td { font-weight: 700; }
.accounts-table td:first-child, .accounts-table td:last-child, table td[colspan] { font-weight: 400; }
.overview-table td:nth-child(2), .overview-table td:nth-child(4),
.overview-table td:nth-child(5), .overview-table td:nth-child(7),
.accounts-table td:nth-child(4), .accounts-table td:nth-child(6),
.accounts-table td:nth-child(7), .accounts-table td:nth-child(9) { font-weight: 400; }
.overview-table tbody tr, .accounts-table tbody tr { transition: transform .15s ease; cursor: pointer; }
.overview-table tbody tr:hover, .overview-table tbody tr.selected,
.accounts-table tbody tr:hover, .accounts-table tbody tr.selected { transform: scale(1.02); }
.overview-table tbody tr:hover td, .overview-table tbody tr.selected td,
.accounts-table tbody tr:hover td, .accounts-table tbody tr.selected td { border-color: var(--accent); }

/* ---------- server card ---------- */
.server-card {
  transition: transform .15s ease, border-color .15s ease, box-shadow .15s ease;
  cursor: pointer;
}
.server-card:hover, .server-card.selected {
  transform: scale(1.03);
  border-color: var(--accent);
  box-shadow: 0 8px 24px rgba(0, 0, 0, .18);
  position: relative;
  z-index: 1;
}
.row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
.server-card-head { justify-content: space-between; align-items: flex-start; flex-wrap: nowrap; }
.server-card-body { margin-top: 10px; }
.stats { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px 16px; margin-top: 12px; }
.stat { font-size: 14px; min-width: 0; }
.stat > span { display: block; font-size: 12px; color: var(--muted); white-space: nowrap; }
.stat b { font-size: 14px; font-weight: 700; overflow-wrap: anywhere; white-space: nowrap; }
.spacer { flex: 1; }
.card-actions { margin-left: auto; flex: none; }
.list-actions { flex-wrap: nowrap; white-space: nowrap; }
.list-actions > * { flex: none; }

/* ---------- buttons ---------- */
.btn {
  background: transparent;
  color: var(--text);
  border: 2px solid var(--border);
  border-radius: var(--radius-s);
  padding: 7px 14px;
  cursor: pointer;
  font: inherit;
  font-size: 14px;
}
.btn:hover { font-weight: 600; border-color: var(--accent); }
.btn.ghost { background: transparent; border: 1px solid var(--border); }
.btn.ghost:hover { font-weight: 600; border-color: var(--accent); }
.btn:disabled { opacity: .5; cursor: default; }
.btn-sm { padding: 5px 10px; font-size: 13px; }
a.btn { text-decoration: none; }
.btn.theme-btn, .btn.lang-btn {
  width: 30px; height: 30px; min-height: 30px; padding: 0;
  display: inline-flex; align-items: center; justify-content: center;
  border-radius: 10px;
}
.icon-btn {
  display: inline-flex; align-items: center; justify-content: center;
  width: 30px; height: 30px; padding: 0;
  background: transparent;
  border: 1px solid var(--seg-off);
  border-radius: var(--radius-s);
  color: var(--text);
  cursor: pointer;
}
.icon-btn:hover { border-color: var(--accent); color: var(--accent); }
.icon-btn:disabled { opacity: .45; cursor: default; }
.icon-btn.danger { color: #ea4335; }
.icon-btn.danger:hover { border-color: #ea4335; color: #ea4335; background: rgba(234, 67, 53, .08); }
.icon-btn.blue { color: #2563eb; }
.icon-btn.blue:hover { border-color: #2563eb; color: #2563eb; background: rgba(37, 99, 235, .08); }
.btn, .seg button, .icon-btn, nav button, .subtabs button, .theme-card { transition: transform .15s ease; }
.btn:hover:not(:disabled), .seg button:hover:not(:disabled), .icon-btn:hover:not(:disabled),
nav button:hover:not(:disabled), .subtabs button:hover:not(:disabled),
.theme-card:hover:not(:disabled) { transform: scale(1.08); }

/* ---------- forms ---------- */
input, select, textarea {
  background: var(--input);
  color: var(--text);
  border: 1px solid var(--border);
  border-radius: var(--radius-s);
  padding: 9px 12px;
  font: inherit;
  font-size: 14px;
  width: 100%;
}
label { display: block; font-size: 14px; color: var(--muted); margin: 12px 0 4px; }
label.req { font-weight: 700; color: var(--text); }
label.lbl { font-weight: 700; color: var(--text); }
.form2 { display: grid; grid-template-columns: 1fr 1fr; gap: 0 24px; }
@media (max-width: 800px) { .form2 { grid-template-columns: 1fr; } }
.check { display: flex; gap: 8px; align-items: center; margin: 8px 0; }
.check input { width: auto; }

/* ---------- segmented control ---------- */
.seg { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 6px; }
.seg button {
  background: transparent;
  border: 1px solid var(--seg-off);
  color: var(--muted);
  border-radius: 10px;
  padding: 8px 16px;
  cursor: pointer;
  font: inherit;
  font-size: 14px;
}
.seg button.seg-on { border: 2px solid var(--accent); padding: 7px 15px; font-weight: 600; color: var(--text); }
.seg button:hover { font-weight: 600; border-color: var(--accent); }
.seg-sub { display: block; font-size: 12px; color: var(--muted); font-weight: 400; }

/* ---------- view toggle ---------- */
.view-toggle {
  background: transparent;
  border: 1px solid var(--seg-off);
  color: var(--muted);
  border-radius: 10px;
  padding: 8px 10px;
  cursor: pointer;
  font: inherit;
  font-size: 14px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  transition: transform .15s ease;
}
.view-toggle:hover { transform: scale(1.08); font-weight: 600; border-color: var(--accent); }
.view-toggle-list { border: 2px solid var(--accent); padding: 7px 9px; font-weight: 600; color: var(--accent); }

.switch { width: 44px; height: 24px; border-radius: 999px; border: none; background: #cbd5e1; position: relative; cursor: pointer; padding: 0; flex: none; transition: background .2s; }
.switch.on { background: var(--accent); }
.switch-knob { position: absolute; top: 2px; left: 2px; width: 20px; height: 20px; border-radius: 50%; background: #fff; box-shadow: 0 1px 3px rgba(0, 0, 0, .3); transition: left .2s; }
.switch.on .switch-knob { left: 22px; }
html[data-theme="dark"] .switch { background: #475569; }
html[data-theme="dark"] .switch.on { background: var(--accent); }

/* ---------- notice / report ---------- */
.notice {
  background: rgba(23, 37, 84, .5);
  border: 1px solid #1e3a8a;
  border-radius: 10px;
  padding: 12px 16px;
  color: #bfdbfe;
  font-size: 14px;
  margin-bottom: 16px;
  backdrop-filter: blur(14px);
  -webkit-backdrop-filter: blur(14px);
}
html[data-theme="light"] .notice { background: rgba(219, 234, 254, .7); border-color: rgba(37, 99, 235, .3); color: #1e40af; }
.report-card { background: var(--card2); border: 1px solid var(--border); border-radius: 10px; padding: 14px 16px; max-width: 100%; overflow-wrap: break-word; }
.report-title { font-size: 16px; font-weight: 700; line-height: 1.5; }
.report-date { font-size: 12px; color: var(--muted); line-height: 1.5; }
.report-body { font-size: 14px; line-height: 1.6; white-space: pre-line; }
pre {
  background: var(--card2);
  border: 1px solid var(--border);
  border-radius: var(--radius-s);
  padding: 12px;
  overflow: auto;
  font-size: 12px;
  max-height: 380px;
  font-family: var(--mono);
  white-space: pre-wrap;
  overflow-wrap: anywhere;
}

/* ---------- modal ---------- */
.modal-overlay {
  position: fixed;
  inset: 0;
  background: rgba(15, 23, 42, .45);
  display: flex;
  align-items: center;
  justify-content: center;
  z-index: 200;
  padding: 20px;
}
.modal {
  background: rgba(255, 255, 255, .62);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 20px;
  width: min(600px, 100%);
  max-height: calc(100dvh - 40px);
  overflow: auto;
  backdrop-filter: blur(18px) saturate(1.4);
  -webkit-backdrop-filter: blur(18px) saturate(1.4);
}
html[data-theme="dark"] .modal { background: rgba(51, 65, 85, .92); }
.modal h3 { margin: 0 0 12px; font-size: 17px; }
.modal .form2 { margin-top: 4px; }

/* ---------- menus ---------- */
.menu-backdrop { position: fixed; inset: 0; z-index: 40; }
.menu {
  position: absolute;
  right: 0;
  top: calc(100% + 6px);
  z-index: 41;
  min-width: 190px;
  background: var(--bg);
  backdrop-filter: blur(14px) saturate(1.2);
  -webkit-backdrop-filter: blur(14px) saturate(1.2);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: 0 8px 24px rgba(0, 0, 0, .18);
  padding: 6px;
}
.menu button {
  display: flex; align-items: center; gap: 10px; width: 100%;
  padding: 8px 10px;
  background: none; border: none; border-radius: var(--radius-s);
  color: var(--text); font: inherit; font-size: 14px; cursor: pointer; text-align: left;
}
.menu button:hover { background: var(--card2); }
.menu button.sel { border: 2px solid var(--accent); font-weight: 600; padding: 6px 8px; }
.menu-swatch { width: 16px; height: 16px; border-radius: 50%; flex: none; }
.menu-check { margin-left: auto; font-weight: 700; }
.menu-ico { display: flex; color: inherit; }
.theme-menu { position: relative; }

/* ---------- theme cards ---------- */
.theme-grid { display: flex; gap: 12px; flex-wrap: wrap; }
.theme-card {
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 10px;
  cursor: pointer;
  text-align: left;
  min-width: 110px;
  font: inherit;
  color: var(--text);
  backdrop-filter: blur(14px);
  -webkit-backdrop-filter: blur(14px);
}
.theme-card.sel { border: 2px solid var(--accent); padding: 9px; }
.theme-card:hover { border-color: var(--accent); }
.theme-swatch { display: block; height: 44px; border-radius: var(--radius-s); position: relative; margin-bottom: 8px; }
.theme-check { position: absolute; top: 4px; right: 4px; width: 18px; height: 18px; border-radius: 50%; background: #fff; color: #111; font-size: 12px; font-weight: 700; display: flex; align-items: center; justify-content: center; }
.theme-name { display: block; font-weight: 600; }
.theme-en { display: block; color: var(--muted); font-size: 12px; }

/* ---------- toast ---------- */
.toast {
  position: fixed; right: 20px; bottom: 20px; z-index: 300;
  display: flex; align-items: center; gap: 12px;
  background: var(--bg);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 10px 16px;
  color: var(--accent);
  font-size: 14px;
  backdrop-filter: blur(14px) saturate(1.2);
  -webkit-backdrop-filter: blur(14px) saturate(1.2);
  box-shadow: 0 8px 24px rgba(0, 0, 0, .18);
  max-width: min(420px, calc(100vw - 40px));
}
.toast.error { color: #ea4335; }

/* ---------- footer ---------- */
footer {
  position: fixed; left: 0; right: 0; bottom: 0; z-index: 50;
  background: var(--bg);
  border-top: 1px solid var(--border);
  padding: 12px 0;
  text-align: center;
  color: var(--muted);
  font-size: 13px;
}
body { padding-bottom: 56px; }

/* ---------- login ---------- */
.auth-wrap { min-height: 100vh; display: grid; place-items: center; padding: 40px 20px; }
.auth-card { width: min(420px, 100%); }
.auth-title { font-size: 26px; font-weight: 700; margin: 0 0 4px; }
.auth-sub { color: var(--muted); margin: 0 0 18px; }
.auth-error { color: #ea4335; font-size: 13px; min-height: 18px; margin-top: 8px; }

/* ---------- responsive ---------- */
@media (max-width: 1080px) {
  .dash-overview { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
@media (max-width: 980px) {
  .stats { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  header h1 { font-size: 26px; }
}
@media (max-width: 640px) {
  .app { padding: 0 14px 60px; }
  .dash-overview { grid-template-columns: 1fr; }
  .stats { grid-template-columns: 1fr 1fr; }
  .form2 { grid-template-columns: 1fr; }
  .modal { width: 100%; }
}
__AG_WEB_CDT_CSS_EOF__
    cat > "$APP_DIR/web_panel_cdt.js" <<'__AG_WEB_CDT_JS_EOF__'
/* Alicloud ECS CDT Panel — replica UI logic.
 *
 * Five tabs mirroring the reference project: 运行概览 / 实例管理 / 分组管理 /
 * 域名管理 / 设置（含 5 个子标签）. Card and list views, status dots,
 * accent/theme menus, auto-save settings, inline editing.
 */
(function () {
  "use strict";

  var TABS = [
    ["dash", "运行概览"],
    ["accounts", "实例管理"],
    ["groups", "分组管理"],
    ["domains", "域名管理"],
    ["logs", "运行日志"],
    ["config", "设置"],
  ];
  var SUB_TABS = [
    ["settings", "全局设置"],
    ["account", "账号设置"],
    ["other", "站点设置"],
    ["notify", "通知设置"],
    ["logs", "日志统计"],
  ];
  var ACCENTS = [
    { id: "teal", zh: "青碧", en: "Teal", color: "#0d9488" },
    { id: "emerald", zh: "森之韵", en: "Emerald", color: "#10b981" },
    { id: "deepblue", zh: "深海谧", en: "Deep Blue", color: "#3b82f6" },
    { id: "warmsun", zh: "暖阳橘", en: "Warm Sun", color: "#f97316" },
    { id: "nebula", zh: "紫微星", en: "Nebula", color: "#8b5cf6" },
    { id: "crimson", zh: "绯红月", en: "Crimson", color: "#ef4444" },
  ];
  var SECRET_MASK = "********";

  var state = {
    csrf: null,
    tab: "dash",
    subTab: "settings",
    dashSort: null,
    viewMode: "card",
    acctViewMode: "card",
    selected: null,
    data: null,
    sites: null,
    dashboard: null,
    timer: null,
    editingDomain: null,
    editingAccount: null,
    modal: null,
  };

  var $ = function (id) { return document.getElementById(id); };
  function esc(v) {
    return String(v == null ? "" : v).replace(/[&<>'"]/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&#39;", '"': "&quot;" }[c];
    });
  }
  function fmtGb(v) {
    if (v == null || isNaN(v)) return "—";
    var n = Number(v);
    return n.toFixed(2).replace(/\.00$/, "");
  }
  function fmtNum(v) {
    return Number.isInteger(Number(v)) ? String(v) : Number(v).toFixed(2);
  }
  function fmtCost(v, cur) {
    if (v == null || v === "") return "—";
    var n = Number(v);
    if (isNaN(n)) return "—";
    var code = String(cur || "").trim().toUpperCase();
    var symbol = code === "CNY" ? "¥" : code === "USD" ? "$" : "";
    // 币种只出现一次：识别得了就带符号，识别不了就带代码。调用方不再追加。
    return symbol ? symbol + n.toFixed(2) : n.toFixed(2) + (code ? " " + code : "");
  }
  function siteKey(value) {
    var v = String(value || "").trim().toLowerCase();
    if (v === "cn" || v === "china" || v === "zh") return "cn";
    if (v === "global" || v === "international" || v === "intl") return "global";
    return "";
  }
  function siteLabel(value) {
    var key = siteKey(value);
    if (key === "cn") return "中国站";
    if (key === "global") return "国际站";
    return "—";
  }
  function maskIp(ip) {
    var s = String(ip || "").trim();
    if (!s) return "—";
    var parts = s.split(".");
    return parts.length === 4 ? parts[0] + "." + parts[1] + ".*.*" : s;
  }
  function dotEl(dot, title) {
    if (!dot) return "";
    var cls = "dot";
    if (dot === "green_pulse") cls += " green dot-pulse";
    else if (dot === "red_pulse") cls += " red dot-pulse-red";
    else cls += " " + dot;
    return '<span class="' + cls + '"' + (title ? ' title="' + esc(title) + '"' : "") + '></span>';
  }
  function pillClass(dot) {
    var map = { green: "st-green", green_pulse: "st-green", yellow: "st-yellow", red: "st-red", red_pulse: "st-red", gray: "st-gray" };
    return "pill " + (map[dot] || "st-gray");
  }

  function toast(msg, isError) {
    var box = $("toasts");
    var el = document.createElement("div");
    el.className = "toast" + (isError ? " error" : "");
    el.textContent = msg;
    box.appendChild(el);
    setTimeout(function () { el.remove(); }, 4200);
    while (box.children.length > 4) box.firstElementChild.remove();
  }

  function api(path, options) {
    options = options || {};
    var headers = Object.assign({ Accept: "application/json" }, options.headers || {});
    var body = options.body;
    if (body && typeof body !== "string") {
      headers["Content-Type"] = "application/json";
      body = JSON.stringify(body);
    }
    if (state.csrf && (options.method || "GET") !== "GET") headers["X-CSRF-Token"] = state.csrf;
    return fetch(path, {
      method: options.method || (body ? "POST" : "GET"),
      headers: headers,
      body: body,
      credentials: "same-origin",
    }).then(function (res) {
      return res.json().catch(function () { return { error: "HTTP " + res.status }; })
        .then(function (data) {
          if (res.status === 401 && path !== "/api/login") { showAuth(); }
          if (!res.ok) {
            var err = new Error(data.error || ("请求失败 (" + res.status + ")"));
            throw err;
          }
          return data;
        });
    });
  }

  /* ---------- appearance ---------- */
  function currentTheme() { return document.documentElement.dataset.theme || "dark"; }
  function currentAccent() { return document.documentElement.dataset.accent || "deepblue"; }

  function setTheme(v) {
    document.documentElement.dataset.theme = v;
    try { localStorage.setItem("ag-theme", v); } catch (_) {}
    renderMenus();
  }
  function setAccent(v) {
    document.documentElement.dataset.accent = v;
    try { localStorage.setItem("ag-accent", v); } catch (_) {}
    renderMenus();
  }

  var menuOpen = { theme: false, accent: false, authTheme: false };

  function themeMenuHtml(key) {
    var items = [
      ["light", "亮色", "☀"],
      ["dark", "暗色", "☾"],
    ];
    var html = '<button class="btn ghost theme-btn" type="button" data-menu="' + key + '" title="主题">'
      + (currentTheme() === "dark" ? "☾" : "☀") + "</button>";
    if (menuOpen[key]) {
      html += '<div class="menu-backdrop" data-close-menu="' + key + '"></div><div class="menu">';
      items.forEach(function (it) {
        var sel = currentTheme() === it[0] ? " sel" : "";
        html += '<button type="button" class="' + sel.trim() + '" data-set-theme="' + it[0] + '">'
          + '<span class="menu-ico">' + it[2] + "</span><span>" + it[1] + "</span>"
          + '<span class="menu-check">' + (currentTheme() === it[0] ? "✓" : "") + "</span></button>";
      });
      html += "</div>";
    }
    return html;
  }

  function accentMenuHtml(key) {
    var html = '<button class="btn ghost theme-btn" type="button" data-menu="' + key + '" title="主题风格">'
      + '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'
      + '<path d="M12 22C6.49 22 2 17.51 2 12S6.49 2 12 2s10 4.04 10 9c0 3-2.5 5-5 5h-5c-1.66 0-3 1.34-3 3 0 1.66 1.34 3 3 3z"/>'
      + '<circle cx="6.5" cy="11.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="9.5" cy="7.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="14.5" cy="7.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="17.5" cy="11.5" r="1.2" fill="currentColor" stroke="none"/>'
      + "</svg></button>";
    if (menuOpen[key]) {
      html += '<div class="menu-backdrop" data-close-menu="' + key + '"></div><div class="menu">';
      ACCENTS.forEach(function (a) {
        var sel = currentAccent() === a.id;
        html += '<button type="button" class="' + (sel ? "sel" : "") + '" data-set-accent="' + a.id + '">'
          + '<span class="menu-swatch" style="background:' + a.color + '"></span>'
          + "<span>" + a.zh + "</span>"
          + '<span class="menu-check">' + (sel ? "✓" : "") + "</span></button>";
      });
      html += "</div>";
    }
    return html;
  }

  function renderMenus() {
    if ($("themeMenu")) $("themeMenu").innerHTML = themeMenuHtml("theme");
    if ($("accentMenu")) $("accentMenu").innerHTML = accentMenuHtml("accent");
    if ($("authThemeMenu")) $("authThemeMenu").innerHTML = themeMenuHtml("authTheme");
  }

  document.addEventListener("click", function (event) {
    var openBtn = event.target.closest("[data-menu]");
    if (openBtn) {
      var key = openBtn.dataset.menu;
      Object.keys(menuOpen).forEach(function (k) { menuOpen[k] = (k === key) ? !menuOpen[k] : false; });
      renderMenus();
      event.stopPropagation();
      return;
    }
    var closeBtn = event.target.closest("[data-close-menu]");
    if (closeBtn) {
      menuOpen[closeBtn.dataset.closeMenu] = false;
      renderMenus();
      return;
    }
    var themeBtn = event.target.closest("[data-set-theme]");
    if (themeBtn) { setTheme(themeBtn.dataset.setTheme); menuOpen.theme = false; menuOpen.authTheme = false; renderMenus(); return; }
    var accentBtn = event.target.closest("[data-set-accent]");
    if (accentBtn) { setAccent(accentBtn.dataset.setAccent); menuOpen.accent = false; renderMenus(); return; }
    Object.keys(menuOpen).forEach(function (k) { menuOpen[k] = false; });
    renderMenus();
  });

  /* ---------- nav ---------- */
  function renderNav() {
    var nav = $("mainNav");
    nav.innerHTML = TABS.map(function (t) {
      return '<button type="button" class="' + (state.tab === t[0] ? "active" : "") + '" data-tab="' + t[0] + '">' + t[1] + "</button>";
    }).join("");
    nav.querySelectorAll("[data-tab]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        state.tab = btn.dataset.tab;
        if (state.tab === "config") state.subTab = state.subTab || "settings";
        render();
        loadAll();
      });
    });
    var subs = $("subTabs");
    if (state.tab === "config") {
      subs.hidden = false;
      subs.innerHTML = SUB_TABS.map(function (s) {
        return '<button type="button" class="' + (state.subTab === s[0] ? "active" : "") + '" data-sub="' + s[0] + '">' + s[1] + "</button>";
      }).join("");
      subs.querySelectorAll("[data-sub]").forEach(function (btn) {
        btn.addEventListener("click", function () { state.subTab = btn.dataset.sub; render(); });
      });
    } else {
      subs.hidden = true;
      subs.innerHTML = "";
    }
  }

  /* ---------- data ---------- */
  function loadAll() {
    return Promise.all([
      api("/api/cdt").catch(function () { return null; }),
      api("/api/dashboard").catch(function () { return null; }),
      api("/api/management").catch(function () { return null; }),
    ]).then(function (res) {
      state.data = res[0] && res[0].cdt ? res[0].cdt : (res[0] || null);
      state.dashboard = res[1] || null;
      state.sites = res[2] || null;
      render();
    });
  }

  function accounts() { return (state.data && state.data.accounts) || []; }
  function groups() { return (state.data && state.data.groups) || []; }
  function domains() { return (state.data && state.data.domains) || []; }
  function settings() { return (state.data && state.data.settings) || {}; }
  function summary() { return (state.data && state.data.summary) || {}; }

  function accountById(id) {
    var found = null;
    accounts().forEach(function (a) { if (String(a.id) === String(id)) found = a; });
    return found;
  }
  function groupName(name) { return name || "未分组"; }
  function groupMode(name) {
    var found = null;
    groups().forEach(function (g) { if (g.name === name) found = g; });
    if (!found || !found.switch_mode) return settings().switch_mode || "both";
    return found.switch_mode;
  }
  function modeLabel(mode) {
    return { time: "定时轮巡", load_balance: "负载均衡", dynamic: "动态切换", both: "定时 + 负载均衡" }[mode] || "未设置";
  }
  function accountModes(a) {
    var out = [];
    var gs = a.group_ids || [];
    if (!gs.length) { out.push("未分组"); return out; }
    gs.forEach(function (g) { out.push(modeLabel(groupMode(g))); });
    return out;
  }
  function trafficCell(a) {
    if (a.traffic_gb == null) return '<b class="muted">—</b>';
    var pct = a.traffic_percent != null ? " (" + Number(a.traffic_percent).toFixed(2) + "%)" : "";
    return "<b>" + fmtGb(a.traffic_gb) + '</b> <span class="plain">/ ' + fmtGb(a.quota_gb) + " G" + pct + "</span>";
  }
  function regionWithZone(a) {
    return (a.region || "") + (a.zone_id ? " / " + a.zone_id.slice(-1).toUpperCase() : "");
  }

  /* ---------- dashboard ---------- */
  function overviewCards() {
    var s = summary();
    var cost = s.total_cost || {};
    var costText = Object.keys(cost).length
      ? Object.keys(cost).map(function (c) { return fmtCost(cost[c], c); }).join(" / ")
      : "—";
    var totalPct = s.total_quota_gb ? (s.total_used_gb / s.total_quota_gb * 100) : null;
    var sel = function (k) { return state.dashSort === k ? " selected" : ""; };
    return '<div class="dash-overview">'
      + '<div class="card dash-blue' + sel("total") + '" data-dash="total" style="display:flex;flex-direction:column">'
      + "<h3>服务器总数</h3>"
      + '<div style="font-size:14px;font-weight:700;line-height:1.2">' + (s.accounts || 0) + "</div>"
      + '<div style="margin-top:auto;padding-top:8px"><span style="color:var(--accent)">API频率：'
      + (settings().check_interval_minutes || 5) + " 分钟</span></div></div>"
      + '<div class="card dash-green' + sel("status") + '" data-dash="status" style="display:flex;flex-direction:column">'
      + "<h3>服务器状态</h3>"
      + '<div style="display:grid;grid-template-columns:1fr 1fr;gap:6px 8px;margin-top:8px">'
      + '<div style="white-space:nowrap">' + dotEl("green") + "在线 <b>" + (s.online || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("yellow") + "排队 <b>" + (s.queued || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("gray") + "离队 <b>" + (s.evicted || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("red") + "停机 <b>" + (s.stopped || 0) + "</b></div>"
      + (s.idle ? '<div style="white-space:nowrap">' + dotEl("gray") + "未参与 <b>" + s.idle + "</b></div>" : "")
      + (s.starting ? '<div style="white-space:nowrap">' + dotEl("green_pulse") + "启动中 <b>" + s.starting + "</b></div>" : "")
      + "</div></div>"
      + '<div class="card dash-yellow' + sel("traffic") + '" data-dash="traffic" style="display:flex;flex-direction:column;justify-content:center">'
      + "<h3>本月流量</h3>"
      + '<div class="big"><b>' + fmtGb(s.total_used_gb) + '</b> <span class="plain">/ ' + fmtGb(s.total_quota_gb) + " G"
      + (totalPct != null ? " (" + totalPct.toFixed(2) + "%)" : "") + "</span></div></div>"
      + '<div class="card dash-red' + sel("cost") + '" data-dash="cost" style="display:flex;flex-direction:column">'
      + '<div style="flex:1;display:flex;flex-direction:column;justify-content:center">'
      + "<h3>当前费用</h3><div class=\"big\">" + esc(costText) + "</div></div></div>"
      + "</div>";
  }

  function serverCard(a) {
    var selected = state.selected === a.id ? " selected" : "";
    var pills = accountModes(a).map(function (m) {
      return '<span class="pill blue" style="margin-left:4px">' + esc(m) + "</span>";
    }).join("");
    var evicted = "";  // 已跳出已由状态标签表达，不再重复徽章
    var fallback = a.fallback_active ? '<span class="pill gray" style="margin-left:6px">备用地址</span>' : "";
    var warn = "";
    if (a.evicted && a.status === "Running") {
      warn = '<div style="margin-top:10px;padding:8px 10px;border-radius:8px;background:rgba(217,119,6,.12);'
        + 'border:1px solid rgba(217,119,6,.35);font-size:13px">已超保护阈值，下一轮调度将按策略处理</div>';
    }
    return '<div class="card server-card' + selected + '" data-account="' + esc(a.id) + '" style="margin-bottom:0;display:flex;flex-direction:column">'
      + '<div class="row server-card-head">'
      + '<div style="min-width:0">' + dotEl(a.status_dot, a.status_label)
      + '<b style="font-size:16px;white-space:nowrap">' + esc(a.name) + "</b> "
      + '<span class="' + pillClass(a.status_dot) + '">' + esc(a.status_label || "未知") + "</span>"
      + pills + evicted + fallback + "</div></div>"
      + warn
      + '<div class="server-card-body"><div class="stats">'
      + '<div class="stat"><span>实例</span><b>' + esc(a.instance_id) + "</b></div>"
      + '<div class="stat"><span>区域</span><b>' + esc(regionWithZone(a)) + "</b></div>"
      + '<div class="stat"><span>IP</span><b>' + esc(a.public_ip || "—") + "</b></div>"
      + '<div class="stat"><span>站点</span><b>' + esc(siteLabel(a.site)) + "</b></div>"
      + '<div class="stat"><span>流量</span>' + trafficCell(a) + "</div>"
      + '<div class="stat"><span>费用</span><b>' + fmtCost(a.billing_cost, a.billing_currency) + "</b></div>"
      + "</div></div></div>";
  }

  function sortedAccounts() {
    var list = accounts().slice();
    var order = { gray: 0, red: 1, red_pulse: 1, yellow: 2, green_pulse: 3, green: 3 };
    if (state.dashSort) {
      list.sort(function (x, y) { return (order[x.status_dot] || 9) - (order[y.status_dot] || 9); });
    }
    return list;
  }

  function dashBody() {
    var list = sortedAccounts();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div class="row" style="gap:8px">'
      + '<button class="btn btn-sm' + (state.dashSort === "status" ? " lang-on" : "") + '" type="button" data-sort="status">按状态排序</button>'
      + "</div>"
      + '<button class="view-toggle' + (state.viewMode === "list" ? " view-toggle-list" : "") + '" type="button" data-view="dash">'
      + (state.viewMode === "card" ? "卡片" : "列表") + "</button></div>";

    if (!list.length) {
      return overviewCards() + head
        + '<div class="card"><div class="muted">尚未添加实例。前往「实例管理」添加账号。</div></div>';
    }
    if (state.viewMode === "card") {
      return overviewCards() + head + '<div class="grid2">' + list.map(serverCard).join("") + "</div>";
    }
    var rows = list.map(function (a) {
      return '<tr data-account="' + esc(a.id) + '" class="' + (state.selected === a.id ? "selected" : "") + '">'
        + "<td>" + dotEl(a.status_dot, a.status_label) + "<b>" + esc(a.name) + "</b></td>"
        + "<td>" + esc(regionWithZone(a)) + "</td>"
        + "<td>" + esc(a.public_ip || "—") + "</td>"
        + "<td>" + esc(siteLabel(a.site)) + "</td>"
        + '<td style="white-space:nowrap">' + trafficCell(a) + "</td>"
        + "<td>" + fmtCost(a.billing_cost, a.billing_currency) + "</td>"
        + "<td>" + (a.protection_threshold_pct || settings().protection_threshold_pct || 95) + "%</td></tr>";
    }).join("");
    return overviewCards() + head
      + '<div class="card"><div class="table-wrap"><table class="overview-table"><thead><tr>'
      + "<th>服务器</th><th>区域</th><th>IP</th><th>站点</th><th>流量</th><th>实时费用</th><th>阈值</th>"
      + "</tr></thead><tbody>" + rows + "</tbody></table></div></div>";
  }

  /* ---------- accounts ---------- */
  function accountsBody() {
    var list = accounts();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div><b style="font-size:16px">实例列表</b>'
      + '<div class="muted">同一 AccessKey 下多台实例共用 CDT 流量</div></div>'
      + '<div class="row" style="gap:8px">'
      + '<button class="view-toggle' + (state.acctViewMode === "list" ? " view-toggle-list" : "") + '" type="button" data-view="acct">'
      + (state.acctViewMode === "card" ? "卡片" : "列表") + "</button>"
      + '<button class="btn" type="button" data-action="add-account">+ 添加实例</button>'
      + "</div></div>";

    if (!list.length) return head + '<div class="card"><div class="muted">尚未添加实例。</div></div>';

    if (state.acctViewMode === "card") {
      return head + '<div class="grid2">' + list.map(serverCard).join("") + "</div>";
    }
    var rows = list.map(function (a, i) {
      return '<tr data-account="' + esc(a.id) + '">'
        + "<td>" + (i + 1) + "</td>"
        + "<td><b>" + esc(a.name) + "</b></td>"
        + "<td>" + esc(a.instance_id) + "</td>"
        + "<td>" + esc(a.region) + "</td>"
        + "<td>" + esc(a.public_ip || "—") + "</td>"
        + "<td>" + esc((a.group_ids || []).join("、") || "未分组") + "</td>"
        + "<td>" + trafficCell(a) + "</td>"
        + "<td>" + dotEl(a.status_dot, a.status_label) + esc(a.status_label) + "</td>"
        + '<td><div class="row list-actions" style="gap:6px">'
        + '<button class="icon-btn blue" type="button" data-act="edit-account" data-id="' + esc(a.id) + '" title="编辑">✎</button>'
        + '<button class="icon-btn" type="button" data-act="probe" data-id="' + esc(a.id) + '" title="测试连接">◎</button>'
        + (String(a.instance_id).indexOf("i-") === 0
          ? '<button class="icon-btn blue" type="button" data-act="eip" data-id="' + esc(a.id) + '" title="更换 EIP">⇄</button>' : "")
        + '<button class="icon-btn danger" type="button" data-act="del-account" data-id="' + esc(a.id) + '" title="删除">✕</button>'
        + "</div></td></tr>";
    }).join("");
    return head
      + '<div class="card"><div class="table-wrap"><table class="accounts-table"><thead><tr>'
      + "<th>#</th><th>名称</th><th>实例 ID</th><th>区域</th><th>IP</th><th>分组</th><th>流量</th><th>状态</th><th>操作</th>"
      + "</tr></thead><tbody>" + rows + "</tbody></table></div></div>";
  }

  /* ---------- groups ---------- */
  function groupsBody() {
    var gs = groups();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div><b style="font-size:16px">分组列表</b>'
      + '<div class="muted">1 个分组 = 1 个 IP 池 + 最多 1 个域名</div></div>'
      + '<button class="btn" type="button" data-action="add-group">+ 新建分组</button></div>';
    if (!gs.length) {
      return head + '<div class="card"><div class="muted">尚未创建分组，全部实例按全局模式调度。</div></div>';
    }
    var cards = gs.map(function (g) {
      var members = (summary().members || {})[g.name] || [];
      var doms = domains().filter(function (d) { return d.group === g.name; });
      var memberRows = members.length
        ? members.map(function (id) {
            var a = accountById(id) || {};
            return '<div style="white-space:nowrap;margin:2px 0">' + dotEl(a.status_dot, a.status_label)
              + esc(a.name || id) + ' <span class="muted">' + esc(a.public_ip || "") + "</span></div>";
          }).join("")
        : '<div class="muted">组内暂无实例</div>';
      var domRow = doms.length
        ? doms.map(function (d) {
            return '<div class="row" style="justify-content:space-between;gap:8px">'
              + "<span>" + esc(d.name) + "</span>"
              + '<span class="muted">' + esc(d.current_ip || "—") + "</span></div>";
          }).join("")
        : '<div class="muted">未绑定域名</div>';
      return '<div class="card server-card" data-group="' + esc(g.name) + '" style="margin-bottom:0;display:flex;flex-direction:column">'
        + '<div class="row" style="justify-content:space-between;align-items:flex-start">'
        + "<div><b style=\"font-size:16px\">" + esc(g.name) + "</b>"
        + '<span class="pill blue" style="margin-left:6px">' + esc(modeLabel(g.switch_mode || settings().switch_mode)) + "</span>"
        + (g.paused ? '<span class="pill gray" style="margin-left:6px">已暂停</span>' : "")
        + "</div>"
        + '<button class="switch' + (g.paused ? "" : " on") + '" type="button" data-toggle-group="' + esc(g.name) + '" title="启用 / 暂停分组"></button>'
        + "</div>"
        + '<div class="stats">'
        + '<div class="stat"><span>实例</span><b>' + members.length + "</b></div>"
        + '<div class="stat"><span>域名</span><b>' + doms.length + "</b></div>"
        + '<div class="stat"><span>间隔</span><b>' + (g.dynamic_interval_minutes || g.custom_interval_minutes || (g.interval_hours ? g.interval_hours * 60 : 30)) + " 分</b></div>"
        + "</div>"
        + '<div style="margin-top:12px;padding-top:10px;border-top:1px dashed var(--border)">' + memberRows + "</div>"
        + '<div style="margin-top:8px;padding-top:8px;border-top:1px dashed var(--border)">' + domRow + "</div>"
        + '<div class="row" style="justify-content:flex-end;margin-top:12px;gap:6px">'
        + '<button class="btn btn-sm" type="button" data-act="edit-group" data-name="' + esc(g.name) + '">编辑</button>'
        + '<button class="btn btn-sm" type="button" data-act="del-group" data-name="' + esc(g.name) + '">删除</button>'
        + "</div></div>";
    }).join("");
    return head + '<div class="grid2">' + cards + "</div>";
  }

  /* ---------- domains ---------- */
  function domainsBody() {
    var list = domains();
    var s = settings();
    var rows = list.map(function (d, i) {
      var cur = accountById(d.current_account_id);
      var editing = state.editingDomain === d.index;
      var nameCell = editing
        ? '<input data-dom-name="' + d.index + '" value="' + esc(d.name) + '" style="width:100%">'
        : "<b>" + esc(d.name) + "</b>";
      var groupCell = editing
        ? '<select data-dom-group="' + d.index + '"><option value="">未分组</option>'
          + groups().map(function (g) {
              var bound = domains().some(function (x) { return x.index !== d.index && x.group === g.name; });
              return '<option value="' + esc(g.name) + '"' + (d.group === g.name ? " selected" : "") + (bound ? " disabled" : "") + ">"
                + esc(g.name) + (bound ? "（已绑定）" : "") + "</option>";
            }).join("") + "</select>"
        : groupName(d.group) + (d.group ? '<br><span class="pill">' + esc(modeLabel(groupMode(d.group))) + "</span>" : "");
      var actions = editing
        ? '<div class="row list-actions" style="gap:6px">'
          + '<button class="icon-btn" type="button" data-act="cancel-domain" title="取消">✕</button>'
          + '<button class="icon-btn danger" type="button" data-act="del-domain" data-index="' + d.index + '" title="删除">🗑</button></div>'
        : '<div class="row list-actions" style="gap:6px">'
          + '<button class="icon-btn" type="button" data-act="edit-domain" data-index="' + d.index + '" title="编辑">✎</button></div>';
      return "<tr>"
        + '<td title="优先顺序">' + (i + 1) + "</td>"
        + "<td>" + nameCell + "</td>"
        + "<td>" + groupCell + "</td>"
        + "<td>" + esc(d.zone || "自动发现") + "</td>"
        + "<td>" + dotEl(cur && cur.status_dot, cur && cur.status_label) + "A " + esc(d.current_ip || "—")
        + '<br><span class="muted">' + (d.fallback_active ? "备用地址生效中" : (cur ? esc(cur.name) : "")) + "</span></td>"
        + '<td><span class="pill blue">' + esc(d.record_type) + '</span><br><span class="muted">TTL ' + d.ttl + "</span></td>"
        + "<td>" + actions + "</td></tr>";
    }).join("");

    return '<div class="card">'
      + '<div style="margin-bottom:12px"><b style="font-size:16px">域名列表</b></div>'
      + (list.length
        ? '<div class="table-wrap"><table class="domains-table"><thead><tr>'
          + "<th>优先顺序</th><th>域名</th><th>分组</th><th>Zone</th><th>当前记录快照</th><th>记录设置</th><th>操作</th>"
          + "</tr></thead><tbody>" + rows + "</tbody></table></div>"
        : '<div class="muted">尚未添加域名。</div>')
      + '<div class="row" style="justify-content:flex-end;margin-top:12px">'
      + '<button class="btn" type="button" data-action="add-domain">+ 添加域名</button></div>'
      + "</div>"
      + '<div class="card"><h2>DDNS 设置</h2>'
      + '<div class="form2">'
      + '<div><label class="req">默认 Zone</label>'
      + '<input data-setting="cloudflare_zone" value="' + esc(s.cloudflare_zone || "") + '" placeholder="Zone 名，如 domainname.com"></div>'
      + '<div><label class="lbl">账户邮箱</label>'
      + '<input data-setting="cloudflare_email" value="' + esc(s.cloudflare_email || "") + '" placeholder="Cloudflare 账户邮箱"></div>'
      + '<div><label class="req">Cloudflare API Token</label>'
      + '<input type="password" data-setting="cloudflare_token" value="" placeholder="'
      + (s.cloudflare_configured ? "已配置，留空保持不变" : "未配置，填写 Cloudflare API Token") + '">'
      + '<p class="muted">' + (s.cloudflare_configured ? "已配置。留空保存时保持不变，填了新值才更新。" : "未配置。填写后才能执行 DDNS 更新。") + "</p></div>"
      + '<div><label class="req">备用地址</label>'
      + '<input data-setting="fallback_address" value="' + esc(s.fallback_address || "") + '">'
      + '<p class="muted">池内无可分配实例时指向这里</p></div>'
      + "</div></div>";
  }

  /* ---------- config ---------- */
  function settingsSubBody() {
    var s = settings();
    var cdt = state.data || {};
    function seg(name, opts, current) {
      return '<div class="seg">' + opts.map(function (o) {
        var on = String(current) === String(o[0]) ? " seg-on" : "";
        return '<button type="button" class="' + on.trim() + '" data-seg="' + name + '" data-val="' + o[0] + '">' + o[1] + "</button>";
      }).join("") + "</div>";
    }
    return '<div class="card"><h2>调度规则</h2>'
      + '<p class="muted">组内字段留空时跟随这里。</p>'
      + '<div class="form2">'
      + '<div><label class="lbl">启用 CDT 调度</label>'
      + '<label class="check"><input type="checkbox" data-setting="enabled" ' + (cdt.enabled ? "checked" : "") + ">启用后才会开关机、切 DNS</label></div>"
      + '<div><label class="lbl">全局切换模式</label>'
      + seg("switch_mode", [["both", "定时+负载"], ["time", "定时轮巡"], ["load_balance", "负载均衡"], ["dynamic", "动态切换"]], s.switch_mode) + "</div>"
      + '<div><label class="req">默认月度额度（GB）</label>'
      + '<input type="number" min="1" data-setting="quota_gb" value="' + esc(s.quota_gb) + '"></div>'
      + '<div><label class="req">保护阈值（%）</label>'
      + '<input type="number" min="1" max="100" data-setting="protection_threshold_pct" value="' + esc(s.protection_threshold_pct) + '"></div>'
      + '<div><label class="lbl">差值判定</label>'
      + seg("switch_diff_mode", [["percent", "按百分比"], ["gb", "按 GB"]], s.switch_diff_mode) + "</div>"
      + '<div><label class="req">差值阈值（%）</label>'
      + '<input type="number" min="0" data-setting="switch_diff_pct" value="' + esc(s.switch_diff_pct) + '"></div>'
      + '<div><label class="req">差值阈值（GB）</label>'
      + '<input type="number" min="0" data-setting="switch_diff_gb" value="' + esc(s.switch_diff_gb) + '"></div>'
      + '<div><label class="req">动态模式间隔（分钟）</label>'
      + '<input type="number" min="30" data-setting="dynamic_interval_minutes" value="' + esc(s.dynamic_interval_minutes) + '"></div>'
      + '<div><label class="lbl">超阈值动作</label>'
      + seg("exclusion_action", [["none", "只踢出"], ["stop", "停机"], ["stop_charging", "节省停机"]], s.exclusion_action) + "</div>"
      + '<div><label class="lbl">闲时动作</label>'
      + seg("idle_action", [["none", "不处理"], ["stop", "停机"], ["stop_charging", "节省停机"]], s.idle_action) + "</div>"
      + '<div><label class="req">间隔切换（小时）</label>'
      + '<input type="number" min="0" max="24" data-setting="interval_hours" value="' + esc(s.interval_hours) + '"></div>'
      + '<div><label class="req">自定义间隔（分钟）</label>'
      + '<input type="number" min="0" max="1440" data-setting="custom_interval_minutes" value="' + esc(s.custom_interval_minutes) + '"></div>'
      + '<div><label class="req">间隔起点</label>'
      + '<input data-setting="interval_start_time" value="' + esc(s.interval_start_time) + '"></div>'
      + '<div><label class="lbl">每天固定切换</label>'
      + '<input data-setting="fixed_switch_time" value="' + esc(s.fixed_switch_time) + '" placeholder="HH:MM，留空不启用"></div>'
      + '<div><label class="lbl">按时间切换方式</label>'
      + seg("time_switch_mode", [["", "自动"], ["interval", "间隔"], ["fixed_time", "固定时刻"], ["off", "关闭"]], s.time_switch_mode) + "</div>"
      + '<div><label class="req">用量回落动作</label>'
      + seg("threshold_recovery_action", [["start", "自动拉起"], ["keep_stopped", "保持停机"]], s.threshold_recovery_action) + "</div>"
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px;gap:8px">'
      + '<button class="btn ghost" type="button" data-action="run-dry">演练调度</button>'
      + '<button class="btn ghost" type="button" data-action="run-now">立即调度</button>'
      + '<button class="btn" type="button" data-action="save-settings">保存调度规则</button>'
      + "</div></div>";
  }

  function accountSubBody() {
    var web = (state.sites && state.sites.web) || {};
    return '<div class="card"><h2>网页登录</h2>'
      + '<div class="form2">'
      + '<div><label class="req">用户名</label>'
      + '<input data-web="username" value="' + esc(web.username || "admin") + '"></div>'
      + '<div><label class="req">新密码</label>'
      + '<input type="password" data-web="password" placeholder="已保存，留空不修改"></div>'
      + '<div><label class="req">确认新密码</label>'
      + '<input type="password" data-web="password_confirm" placeholder="再次输入"></div>'
      + '<div><label class="lbl">监听方式</label>'
      + '<select data-web="host"><option value="127.0.0.1"' + (web.host === "127.0.0.1" ? " selected" : "") + ">仅本机</option>"
      + '<option value="0.0.0.0"' + (web.host === "0.0.0.0" ? " selected" : "") + ">所有网卡</option></select></div>"
      + '<div><label class="req">端口</label>'
      + '<input type="number" min="1024" max="65535" data-web="port" value="' + esc(web.port) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-web">保存并应用</button></div>'
      + '<p class="muted" style="margin-top:10px">修改监听地址或端口后需要重启后台服务。</p>'
      + "</div>"
      + '<div class="card"><h2>界面风格</h2>'
      + '<p class="muted">只改强调色与明暗，不改布局。</p>'
      + '<div class="theme-grid" style="margin-top:10px">'
      + ACCENTS.map(function (a) {
          var sel = currentAccent() === a.id;
          return '<button type="button" class="theme-card' + (sel ? " sel" : "") + '" data-set-accent="' + a.id + '">'
            + '<span class="theme-swatch" style="background:linear-gradient(135deg,#fff3,' + a.color + ')">'
            + (sel ? '<span class="theme-check">✓</span>' : "") + "</span>"
            + '<span class="theme-name">' + a.zh + "</span>"
            + '<span class="theme-en">' + a.en + "</span></button>";
        }).join("")
      + "</div></div>";
  }

  function otherSubBody() {
    var s = settings();
    var m = (state.sites && state.sites.settings) || {};
    return '<div class="card"><h2>站点信息</h2>'
      + '<div class="form2">'
      + '<div><label class="lbl">站点名称</label>'
      + '<input data-setting="site_name" value="' + esc(s.site_name || "") + '" placeholder="留空显示 Aliyun Guard"></div>'
      + '<div><label class="lbl">站点介绍</label>'
      + '<input data-setting="site_intro" value="' + esc(s.site_intro || "") + '" placeholder="显示在标题下方"></div>'
      + '<div><label class="lbl">每日报告时间</label>'
      + '<input data-setting="daily_report_time" value="' + esc(s.daily_report_time || "00:00") + '"></div>'
      + '<div><label class="lbl">调度检查间隔（分钟）</label>'
      + '<input type="number" min="1" max="1440" data-setting="check_interval_minutes" value="' + esc(s.check_interval_minutes) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-settings">保存站点信息</button></div>'
      + "</div>"
      + '<div class="card"><h2>实例保活（按实例 CDT 阈值）</h2>'
      + '<p class="muted">这一层独立于流量调度，用于单实例的流量止损。</p>'
      + '<div class="form2">'
      + '<div><label class="req">检测间隔（秒）</label>'
      + '<input type="number" min="60" max="86400" data-mgmt="interval_seconds" value="' + esc(m.interval_seconds) + '"></div>'
      + '<div><label class="req">账单缓存（秒）</label>'
      + '<input type="number" min="300" max="86400" data-mgmt="billing_cache_seconds" value="' + esc(m.billing_cache_seconds) + '"></div>'
      + '<div><label class="req">开机确认等待（秒）</label>'
      + '<input type="number" min="0" max="600" data-mgmt="start_wait_seconds" value="' + esc(m.start_wait_seconds) + '"></div>'
      + '<div><label class="req">关机确认等待（秒）</label>'
      + '<input type="number" min="0" max="600" data-mgmt="stop_wait_seconds" value="' + esc(m.stop_wait_seconds) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-mgmt">保存保活设置</button></div>'
      + "</div>";
  }

  function notifySubBody() {
    var s = settings();
    var tg = (state.sites && state.sites.telegram) || {};
    return '<div class="card"><h2>Telegram 通知</h2>'
      + '<div class="form2">'
      + '<div><label class="req">Bot Token</label>'
      + '<input type="password" data-tg="bot_token" placeholder="' + (tg.bot_token_configured ? "已保存，留空不修改" : "尚未配置") + '"></div>'
      + '<div><label class="req">Chat ID</label>'
      + '<input data-tg="chat_id" value="' + esc(tg.chat_id || "") + '"></div>'
      + "</div>"
      + '<div style="margin-top:12px">'
      + '<label class="check"><input type="checkbox" data-setting="notify_threshold_alarm" ' + (s.notify_threshold_alarm ? "checked" : "") + ">80% 阈值告警</label>"
      + '<label class="check"><input type="checkbox" data-setting="notify_group_change" ' + (s.notify_group_change ? "checked" : "") + ">分组切换通知</label>"
      + '<label class="check"><input type="checkbox" data-setting="notify_eip_replace" ' + (s.notify_eip_replace ? "checked" : "") + ">更换 EIP 通知</label>"
      + '<label class="check"><input type="checkbox" data-setting="daily_report_enabled" ' + (s.daily_report_enabled ? "checked" : "") + ">启用每日报告</label>"
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px;gap:8px">'
      + '<button class="btn ghost" type="button" data-action="test-tg">发送测试消息</button>'
      + '<button class="btn ghost" type="button" data-action="send-report">发送日报</button>'
      + '<button class="btn" type="button" data-action="save-tg">保存通知设置</button>'
      + "</div></div>"
      + '<div class="card"><h2>每日报告预览</h2>'
      + '<div id="reportPreview" class="report-card muted">点击右上「发送日报」前可先加载预览。</div>'
      + '<div class="row" style="justify-content:flex-end;margin-top:12px">'
      + '<button class="btn ghost" type="button" data-action="preview-report">加载预览</button></div>'
      + "</div>";
  }

  function logsSubBody() {
    var data = state.data || {};
    var st = data.state || {};
    var files = (state.sites && state.sites.rollback_snapshots) || [];
    return '<div class="card"><h2>调度统计</h2>'
      + '<div class="stats">'
      + '<div class="stat"><span>账号</span><b>' + (summary().accounts || 0) + "</b></div>"
      + '<div class="stat"><span>分组</span><b>' + (summary().groups || 0) + "</b></div>"
      + '<div class="stat"><span>域名</span><b>' + (summary().domains || 0) + "</b></div>"
      + '<div class="stat"><span>已踢出</span><b>' + (summary().evicted || 0) + "</b></div>"
      + '<div class="stat"><span>上次调度</span><b>' + esc(st.last_planned_at || "尚未执行") + "</b></div>"
      + "</div>"
      + (st.last_summary ? '<p class="muted" style="margin-top:12px">' + esc(st.last_summary) + "</p>" : "")
      + "</div>"
      + '<div class="card"><h2>最近日志</h2>'
      + '<pre id="logView">正在读取…</pre>'
      + '<div class="row" style="justify-content:flex-end;margin-top:10px">'
      + '<button class="btn ghost" type="button" data-action="load-logs">刷新日志</button></div>'
      + "</div>"
      + (st.refresh_errors && st.refresh_errors.length
        ? '<div class="card"><h2>刷新错误</h2><pre>' + esc(st.refresh_errors.join("\n")) + "</pre></div>"
        : "");
  }

  function configBody() {
    var map = {
      settings: settingsSubBody,
      account: accountSubBody,
      other: otherSubBody,
      notify: notifySubBody,
      logs: logsSubBody,
    };
    return (map[state.subTab] || settingsSubBody)();
  }

  /* ---------- render ---------- */
  function render() {
    renderNav();
    var body = $("tabBody");
    var header = $("siteName");
    var intro = $("siteIntro");
    var s = settings();
    if (header) header.textContent = s.site_name || "Aliyun Guard";
    if (intro) intro.textContent = s.site_intro || "掌握账户流量、VPS 状态和域名分配。";
    if ($("footerText")) {
      $("footerText").textContent = "Aliyun Guard · CDT 调度面板"
        + (state.data && state.data.enabled ? "" : " · 调度未启用");
    }
    var notice = $("noticeBox");
    var msgs = [];
    if (state.data && !state.data.enabled) msgs.push("CDT 调度未启用：当前只监控，不开关机、不切 DNS。");
    var errs = (state.data && state.data.state && state.data.state.refresh_errors) || [];
    errs.slice(0, 3).forEach(function (e) { msgs.push(e); });
    if (msgs.length) { notice.hidden = false; notice.textContent = msgs.join("；"); }
    else { notice.hidden = true; notice.textContent = ""; }

    if (!state.data) { body.innerHTML = '<div class="card"><div class="muted">正在加载…</div></div>'; return; }
    if (state.tab === "dash") body.innerHTML = dashBody();
    else if (state.tab === "accounts") body.innerHTML = accountsBody();
    else if (state.tab === "groups") body.innerHTML = groupsBody();
    else if (state.tab === "domains") body.innerHTML = domainsBody();
    else if (state.tab === "logs") {
      body.innerHTML = logsSubBody();
      loadLogs();
    }
    else body.innerHTML = configBody();
    bindBody();
  }

  function bindBody() {
    document.querySelectorAll("[data-dash]").forEach(function (el) {
      el.addEventListener("click", function () {
        state.dashSort = state.dashSort === el.dataset.dash ? null : el.dataset.dash;
        render();
      });
    });
    document.querySelectorAll("[data-view]").forEach(function (el) {
      el.addEventListener("click", function () {
        if (el.dataset.view === "dash") state.viewMode = state.viewMode === "card" ? "list" : "card";
        else state.acctViewMode = state.acctViewMode === "card" ? "list" : "card";
        render();
      });
    });
    document.querySelectorAll("[data-sort]").forEach(function (el) {
      el.addEventListener("click", function () {
        state.dashSort = state.dashSort === el.dataset.sort ? null : el.dataset.sort;
        render();
      });
    });
    document.querySelectorAll("[data-account]").forEach(function (el) {
      el.addEventListener("click", function (ev) {
        if (ev.target.closest("[data-act]")) return;
        state.selected = state.selected === el.dataset.account ? null : el.dataset.account;
        render();
      });
    });
    document.querySelectorAll("[data-act]").forEach(function (el) {
      el.addEventListener("click", function (ev) { ev.stopPropagation(); handleAction(el.dataset.act, el.dataset); });
    });
    document.querySelectorAll("[data-action]").forEach(function (el) {
      el.addEventListener("click", function () { handleAction(el.dataset.action, el.dataset); });
    });
    document.querySelectorAll("[data-seg]").forEach(function (el) {
      el.addEventListener("click", function () { saveSetting(el.dataset.seg, el.dataset.val); });
    });
    document.querySelectorAll("[data-toggle-group]").forEach(function (el) {
      el.addEventListener("click", function () {
        var g = null;
        groups().forEach(function (x) { if (x.name === el.dataset.toggleGroup) g = x; });
        if (!g) return;
        api("/api/cdt/groups/" + g.index + "/pause", { method: "POST", body: { paused: !g.paused } })
          .then(function () { toast("已更新分组状态"); loadAll(); })
          .catch(function (e) { toast(e.message, true); });
      });
    });
    document.querySelectorAll("[data-dom-name],[data-dom-group]").forEach(function (el) {
      el.addEventListener("change", function () { saveDomainInline(Number(el.dataset.domName || el.dataset.domGroup)); });
    });
  }

  function saveSetting(field, value) {
    var body = {};
    body[field] = value;
    api("/api/cdt/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveDomainInline(index) {
    var nameEl = document.querySelector('[data-dom-name="' + index + '"]');
    var groupEl = document.querySelector('[data-dom-group="' + index + '"]');
    var d = null;
    domains().forEach(function (x) { if (x.index === index) d = x; });
    if (!d) return;
    var name = nameEl ? nameEl.value.trim() : d.name;
    var group = groupEl ? groupEl.value : d.group;
    if (!name) { toast("请填写域名", true); return; }
    if (name === d.name && group === d.group) return;
    api("/api/cdt/domains/" + index + "/save", {
      method: "POST",
      body: { name: name, group: group, zone: d.zone, record_type: d.record_type, ttl: d.ttl, priority: d.priority },
    }).then(function () { toast("已保存"); state.editingDomain = null; loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- modal ---------- */
  function openModal(html) {
    $("modalBox").innerHTML = html;
    $("modalOverlay").hidden = false;
  }
  function closeModal() { $("modalOverlay").hidden = true; $("modalBox").innerHTML = ""; }
  $("modalOverlay").addEventListener("click", function (ev) {
    if (ev.target === $("modalOverlay")) closeModal();
  });

  // Forms are built as arrays and joined: long string concatenations kept
  // slipping a quote and silently truncating the markup.
  function accountForm(a) {
    a = a || {};
    var parts = [
      "<h3>" + (a.id ? "编辑实例" : "添加实例") + "</h3>",
      '<div class="form2">',
      '<div><label class="req">名称 *</label><input data-f="name" value="' + esc(a.name || "") + '"></div>',
      '<div><label class="req">区域 *</label><input data-f="region" value="' + esc(a.region || "cn-hongkong") + '"></div>',
      '<div><label class="req">实例 ID *</label><input data-f="instance_id" value="' + esc(a.instance_id || "") + '"></div>',
      '<div><label class="lbl">账单站点</label><select data-f="site">',
      '<option value="global"' + (siteKey(a.site) !== "cn" ? " selected" : "") + '>国际站</option>',
      '<option value="cn"' + (siteKey(a.site) === "cn" ? " selected" : "") + '>中国站</option></select></div>',
      '<div><label class="req">AccessKey ID *</label><input data-f="access_key_id" value="" placeholder="'
        + (a.access_key_configured ? "已保存，留空不修改" : "LTAI…") + '"></div>',
      '<div><label class="req">AccessKey Secret</label><input type="password" data-f="access_key_secret" value="" placeholder="留空保留原值"></div>',
      '<div><label class="req">月度额度（GB）</label><input type="number" min="1" data-f="quota_gb" value="' + esc(a.quota_gb || 200) + '"></div>',
      '<div><label class="lbl">保护阈值（%）</label><input type="number" min="1" max="100" data-f="protection_threshold_pct" value="'
        + esc(a.protection_threshold_pct || "") + '" placeholder="留空跟随全局"></div>',
      '<div><label class="lbl">每日开机</label><input data-f="daily_on_time" value="' + esc(a.daily_on_time || "08:00") + '"></div>',
      '<div><label class="lbl">每日关机</label><input data-f="daily_off_time" value="' + esc(a.daily_off_time || "20:00") + '"></div>',
      "</div>",
    ];
    var picker = groups().map(function (g) {
      var on = (a.group_ids || []).indexOf(g.name) >= 0;
      return '<button type="button" class="' + (on ? "seg-on" : "") + '" data-pick-group="' + esc(g.name) + '">'
        + esc(g.name) + "</button>";
    }).join("");
    parts.push(
      '<div style="margin-top:10px"><label class="lbl">加入分组</label><div class="seg">'
        + (picker || '<span class="muted">尚未创建分组</span>') + "</div></div>"
    );
    parts.push('<div style="margin-top:12px">');
    parts.push('<label class="check"><input type="checkbox" data-f="ddns_enabled" '
      + (a.ddns_enabled !== false ? " checked" : "") + ">参与 DDNS 分配池</label>");
    parts.push('<label class="check"><input type="checkbox" data-f="daily_schedule_enabled" '
      + (a.daily_schedule_enabled ? " checked" : "") + ">启用每日开关机窗口</label>");
    parts.push('<label class="check"><input type="checkbox" data-f="billing_enabled" '
      + (a.billing_enabled !== false ? " checked" : "") + ">查询 BSS 账单</label>");
    parts.push("</div>");
    parts.push('<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">');
    parts.push('<button class="btn ghost" type="button" data-close-modal>取消</button>');
    parts.push('<button class="btn" type="button" data-save-account="' + esc(a.id || "") + '">保存</button></div>');
    return parts.join("");
  }

  function groupForm(g) {
    g = g || {};
    var parts = [
      "<h3>" + (g.name ? "编辑分组" : "新建分组") + "</h3>",
      '<div class="form2">',
      '<div><label class="req">分组名称 *</label><input data-gf="name" value="' + esc(g.name || "") + '"></div>',
      '<div><label class="lbl">切换模式</label><select data-gf="switch_mode">',
      '<option value=""' + (!g.switch_mode ? " selected" : "") + ">跟随全局</option>",
      '<option value="time"' + (g.switch_mode === "time" ? " selected" : "") + ">定时轮巡</option>",
      '<option value="load_balance"' + (g.switch_mode === "load_balance" ? " selected" : "") + ">负载均衡</option>",
      '<option value="dynamic"' + (g.switch_mode === "dynamic" ? " selected" : "") + ">动态切换</option></select></div>",
      '<div><label class="lbl">间隔（小时）</label><input type="number" min="0" max="24" data-gf="interval_hours" value="' + esc(g.interval_hours || "") + '"></div>',
      '<div><label class="lbl">动态间隔（分钟）</label><input type="number" min="30" max="1440" data-gf="dynamic_interval_minutes" value="' + esc(g.dynamic_interval_minutes || "") + '"></div>',
      '<div><label class="lbl">每天固定切换</label><input data-gf="fixed_switch_time" value="' + esc(g.fixed_switch_time || "") + '" placeholder="HH:MM"></div>',
      '<div><label class="lbl">差值（%）</label><input type="number" min="0" data-gf="switch_diff_pct" value="' + esc(g.switch_diff_pct || "") + '"></div>',
      "</div>",
      '<div style="margin-top:12px"><label class="check"><input type="checkbox" data-gf="paused" '
        + (g.paused ? " checked" : "") + ">暂停该分组（域名指向 0.0.0.0）</label></div>",
      '<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">',
      '<button class="btn ghost" type="button" data-close-modal>取消</button>',
      '<button class="btn" type="button" data-save-group="' + esc(g.index == null ? "" : g.index) + '">保存</button></div>',
    ];
    return parts.join("");
  }

  function domainForm(d) {
    d = d || {};
    var groupOptions = groups().map(function (g) {
      return '<option value="' + esc(g.name) + '">' + esc(g.name) + "</option>";
    }).join("");
    return [
      "<h3>添加域名</h3>",
      '<div style="margin-top:4px"><label class="req">域名 *</label>',
      '<input data-df="name" placeholder="域名，如 www.example.xyz" value="' + esc(d.name || "") + '"></div>',
      '<div class="form2">',
      '<div><label class="lbl">Zone</label><input data-df="zone" placeholder="留空自动推导" value="' + esc(d.zone || "") + '"></div>',
      '<div><label class="lbl">分组</label><select data-df="group"><option value="">未分组</option>',
      groupOptions + "</select></div>",
      '<div><label class="lbl">记录类型</label><select data-df="record_type">',
      ["A", "AAAA", "CNAME"].map(function (t) { return '<option value="' + t + '">' + t + "</option>"; }).join(""),
      "</select></div>",
      '<div><label class="lbl">TTL</label><input type="number" min="1" data-df="ttl" value="1"></div>',
      "</div>",
      '<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">',
      '<button class="btn ghost" type="button" data-close-modal>取消</button>',
      '<button class="btn" type="button" data-save-domain>添加</button></div>',
    ].join("");
  }

  document.addEventListener("click", function (ev) {
    if (ev.target.closest("[data-close-modal]")) { closeModal(); return; }
    var pick = ev.target.closest("[data-pick-group]");
    if (pick) { pick.classList.toggle("seg-on"); return; }
    var saveAcct = ev.target.closest("[data-save-account]");
    if (saveAcct) { submitAccount(saveAcct.dataset.saveAccount); return; }
    var saveGroup = ev.target.closest("[data-save-group]");
    if (saveGroup) { submitGroup(saveGroup.dataset.saveGroup); return; }
    var saveDom = ev.target.closest("[data-save-domain]");
    if (saveDom) { submitDomain(); return; }
  });

  function fieldVal(name) {
    var el = document.querySelector('[data-f="' + name + '"]');
    return el ? el.value : "";
  }
  function fieldChecked(name) {
    var el = document.querySelector('[data-f="' + name + '"]');
    return el ? el.checked : false;
  }

  function submitAccount(id) {
    var picked = [];
    document.querySelectorAll("[data-pick-group].seg-on").forEach(function (b) { picked.push(b.dataset.pickGroup); });
    var body = {
      name: fieldVal("name").trim(),
      region: fieldVal("region").trim(),
      instance_id: fieldVal("instance_id").trim(),
      site: fieldVal("site"),
      quota_gb: Number(fieldVal("quota_gb") || 200),
      priority: 0,
      protection_threshold_pct: fieldVal("protection_threshold_pct") === "" ? "" : Number(fieldVal("protection_threshold_pct")),
      daily_on_time: fieldVal("daily_on_time") || "08:00",
      daily_off_time: fieldVal("daily_off_time") || "20:00",
      ddns_enabled: fieldChecked("ddns_enabled"),
      daily_schedule_enabled: fieldChecked("daily_schedule_enabled"),
      billing_enabled: fieldChecked("billing_enabled"),
      group_ids: picked,
    };
    var ak = fieldVal("access_key_id").trim();
    var sk = fieldVal("access_key_secret").trim();
    if (ak) body.access_key_id = ak;
    if (sk) body.access_key_secret = sk;
    if (!body.name || !body.instance_id) { toast("名称和实例 ID 必填", true); return; }
    var url = id ? "/api/cdt/accounts/" + id + "/save" : "/api/cdt/accounts";
    api(url, { method: "POST", body: body })
      .then(function () { closeModal(); toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function submitGroup(index) {
    function v(name) {
      var el = document.querySelector('[data-gf="' + name + '"]');
      return el ? el.value : "";
    }
    function c(name) {
      var el = document.querySelector('[data-gf="' + name + '"]');
      return el ? el.checked : false;
    }
    var body = {
      name: v("name").trim(),
      switch_mode: v("switch_mode"),
      interval_hours: v("interval_hours") === "" ? null : Number(v("interval_hours")),
      dynamic_interval_minutes: v("dynamic_interval_minutes") === "" ? null : Number(v("dynamic_interval_minutes")),
      fixed_switch_time: v("fixed_switch_time"),
      switch_diff_pct: v("switch_diff_pct") === "" ? null : Number(v("switch_diff_pct")),
      paused: c("paused"),
    };
    if (!body.name) { toast("分组名称必填", true); return; }
    var url = index !== "" ? "/api/cdt/groups/" + index + "/save" : "/api/cdt/groups";
    api(url, { method: "POST", body: body })
      .then(function () { closeModal(); toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function submitDomain() {
    function v(name) {
      var el = document.querySelector('[data-df="' + name + '"]');
      return el ? el.value : "";
    }
    var body = {
      name: v("name").trim(),
      zone: v("zone").trim(),
      group: v("group"),
      record_type: v("record_type") || "A",
      ttl: Number(v("ttl") || 1),
      priority: 0,
      enabled: true,
    };
    if (!body.name) { toast("域名必填", true); return; }
    api("/api/cdt/domains", { method: "POST", body: body })
      .then(function () { closeModal(); toast("已添加"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- actions ---------- */
  function handleAction(action, data) {
    var id = data.id;
    var index = Number(data.index);
    if (action === "add-account") { state.editingAccount = null; openModal(accountForm(null)); return; }
    if (action === "edit-account") { openModal(accountForm(accountById(id))); return; }
    if (action === "del-account") {
      if (!confirm("确认删除该实例？")) return;
      var a = accountById(id);
      var idx = accounts().indexOf(a);
      api("/api/cdt/accounts/" + idx + "/delete", { method: "POST", body: {} })
        .then(function () { toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "probe") {
      var ai = accounts().indexOf(accountById(id));
      api("/api/cdt/accounts/" + ai + "/probe", { method: "POST", body: {} })
        .then(function (r) {
          var res = r.result || {};
          toast("连接正常：" + ((res.instance && res.instance.status) || "未知") + " · 流量 " + fmtGb(res.traffic_gb) + " GB");
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "eip") {
      if (!confirm("更换该实例的 EIP？期间公网会短暂中断。")) return;
      var ei = accounts().indexOf(accountById(id));
      toast("正在更换 EIP…");
      api("/api/cdt/accounts/" + ei + "/eip", { method: "POST", body: { account_id: id } })
        .then(function (r) {
          var res = r.result || {};
          toast("EIP 已更换：" + res.old_ip + " → " + res.new_ip + (res.warning ? "（有告警）" : ""));
          loadAll();
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "add-group") { openModal(groupForm(null)); return; }
    if (action === "edit-group") {
      var g = null;
      groups().forEach(function (x) { if (x.name === data.name) g = x; });
      openModal(groupForm(g));
      return;
    }
    if (action === "del-group") {
      if (!confirm("确认删除分组 " + data.name + "？")) return;
      var gi = groups().indexOf(groups().filter(function (x) { return x.name === data.name; })[0]);
      api("/api/cdt/groups/" + gi + "/delete", { method: "POST", body: {} })
        .then(function () { toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "add-domain") { openModal(domainForm(null)); return; }
    if (action === "edit-domain") { state.editingDomain = index; render(); return; }
    if (action === "cancel-domain") { state.editingDomain = null; render(); return; }
    if (action === "del-domain") {
      if (!confirm("确认删除该域名？不会删除 Cloudflare 记录。")) return;
      api("/api/cdt/domains/" + index + "/delete", { method: "POST", body: {} })
        .then(function () { state.editingDomain = null; toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "run-now" || action === "run-dry") {
      var dry = action === "run-dry";
      api("/api/cdt/run", { method: "POST", body: { dry_run: dry } })
        .then(function (r) {
          var res = r.result || {};
          var ex = res.execution || {};
          toast((dry ? "演练完成：" : "调度完成：") + (res.summary || "")
            + "（动作 " + (ex.executed || []).length + "，失败 " + (ex.failed || []).length + "）");
          loadAll();
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "save-settings") { saveAllSettings(); return; }
    if (action === "save-web") { saveWeb(); return; }
    if (action === "save-mgmt") { saveMgmt(); return; }
    if (action === "save-tg") { saveTelegram(); return; }
    if (action === "test-tg") {
      api("/api/telegram/test", { method: "POST", body: {} })
        .then(function () { toast("测试消息已发送"); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "send-report") {
      api("/api/cdt/report/send", { method: "POST", body: {} })
        .then(function (r) { toast("日报已发送（" + ((r.result || {}).chunks || 1) + " 条）"); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "preview-report") {
      api("/api/cdt/report/preview")
        .then(function (r) {
          var chunks = r.chunks || [];
          var box = $("reportPreview");
          if (box && chunks.length) {
            box.classList.remove("muted");
            box.innerHTML = chunks.map(function (c) {
              return '<div style="margin-bottom:10px"><div class="report-title">预览</div>'
                + '<div class="report-body">' + esc(c.text) + "</div></div>";
            }).join("");
          }
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "load-logs") {
      api("/api/logs?limit=200")
        .then(function (r) {
          var box = $("logView");
          if (box) box.textContent = (r.lines || []).join("\n") || "没有日志";
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
  }

  function loadLogs() {
    var box = $("logView");
    if (!box) return;
    api("/api/logs?limit=300")
      .then(function (r) {
        var lines = r.lines || [];
        box.textContent = lines.length ? lines.join(String.fromCharCode(10)) : "暂无日志";
      })
      .catch(function (e) {
        box.textContent = "读取日志失败：" + e.message;
      });
  }

  function collectSettings() {
    var body = {};
    document.querySelectorAll("[data-setting]").forEach(function (el) {
      var key = el.dataset.setting;
      var type = el.type;
      if (type === "checkbox") body[key] = el.checked;
      else if (el.value !== "") body[key] = el.value;
    });
    return body;
  }

  function saveAllSettings() {
    var body = collectSettings();
    api("/api/cdt/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveWeb() {
    var body = { enabled: true, confirm_public: true };
    document.querySelectorAll("[data-web]").forEach(function (el) {
      body[el.dataset.web] = el.value;
    });
    body.port = Number(body.port);
    api("/api/web-settings", { method: "POST", body: body })
      .then(function () { toast("已保存，如改动监听需重启服务"); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveMgmt() {
    var body = {};
    document.querySelectorAll("[data-mgmt]").forEach(function (el) {
      body[el.dataset.mgmt] = Number(el.value);
    });
    api("/api/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveTelegram() {
    var body = { chat_id: "", timeout_seconds: 12, retries: 3, control_enabled: true };
    document.querySelectorAll("[data-tg]").forEach(function (el) {
      if (el.value !== "") body[el.dataset.tg] = el.value;
    });
    var settingsBody = collectSettings();
    api("/api/telegram/identity", { method: "POST", body: body })
      .then(function () {
        if (Object.keys(settingsBody).length) {
          return api("/api/cdt/settings", { method: "POST", body: settingsBody });
        }
      })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- auth ---------- */
  function showAuth() {
    clearInterval(state.timer);
    state.timer = null;
    state.csrf = null;
    $("appView").hidden = true;
    $("authView").hidden = false;
    renderMenus();
    setTimeout(function () { var u = $("authUser"); if (u) u.focus(); }, 30);
  }

  function showApp() {
    $("authView").hidden = true;
    $("appView").hidden = false;
    renderMenus();
    loadAll();
    clearInterval(state.timer);
    state.timer = setInterval(function () { if (!document.hidden) loadAll(); }, 15000);
  }

  $("authForm").addEventListener("submit", function (ev) {
    ev.preventDefault();
    $("authError").textContent = "";
    var btn = $("authSubmit");
    btn.disabled = true;
    api("/api/login", { method: "POST", body: { username: $("authUser").value, password: $("authPass").value } })
      .then(function (data) {
        state.csrf = data.csrf;
        $("authPass").value = "";
        showApp();
      })
      .catch(function (e) { $("authError").textContent = e.message; })
      .then(function () { btn.disabled = false; });
  });

  $("logoutBtn").addEventListener("click", function () {
    api("/api/logout", { method: "POST", body: {} }).catch(function () {}).then(showAuth);
  });

  // Switching back must clear the remembered choice first, otherwise the
  // classic console's boot redirect sends us straight back here.
  // #backToConsoleBtn is an <a href="/?ui=console">: the query flag both
  // clears the stored choice and stops the console's boot redirect, so it works
  // even if this page's JS was served from cache.

  $("updateCheckBtn").addEventListener("click", function () {
    var button = $("updateCheckBtn");
    button.disabled = true;
    api("/api/update")
      .then(function (data) {
        var current = data.current_version || "";
        if (!data.available) {
          toast("当前已是 v" + current + "，没有新版本");
          return;
        }
        var latest = data.latest_version || "未知";
        api("/api/update/install", { method: "POST", body: { target_version: latest } })
          .then(function () { toast("已开始更新到 v" + latest + "，服务会自动重启"); })
          .catch(function (err) { toast("更新失败：" + err.message, true); });
      })
      .catch(function (err) { toast("检查更新失败：" + err.message, true); })
      .then(function () { button.disabled = false; });
  });

  /* ---------- boot ---------- */
  $("brandMark").innerHTML = '<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M22 12h-4l-3 9L9 3l-3 9H2"/></svg>';
  $("authMark").innerHTML = $("brandMark").innerHTML;
  renderMenus();

  // ?ui=console forces the classic console and clears the stored choice, so a
  // stale "cdt" can always be escaped even if this page got cached.
  try {
    var uiMatch = /[?&]ui=(console|cdt)(?:$|[&#])/.exec(window.location.search);
    if (uiMatch && uiMatch[1] === "console") {
      localStorage.setItem("ag-ui", "console");
      window.location.replace("/");
    } else {
      localStorage.setItem("ag-ui", "cdt");
    }
  } catch (_) {}

  api("/api/session").then(function (data) {
    if (data.authenticated) { state.csrf = data.csrf; showApp(); }
    else showAuth();
  }).catch(function () { showAuth(); });
})();
__AG_WEB_CDT_JS_EOF__
    cat > "$APP_DIR/aliyun_guard.py" <<'__AG_APP_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Aliyun ECS keepalive and CDT traffic guard."""

import argparse
import contextlib
import datetime as dt
import hashlib
import json
import logging
from logging.handlers import TimedRotatingFileHandler
import os
from pathlib import Path
import re
import signal
import socket
import sys
import tempfile
import threading
import time
import urllib.parse

try:
    import requests
    REQUESTS_IMPORT_ERROR = None
except ImportError as exc:
    requests = None
    REQUESTS_IMPORT_ERROR = exc

import telegram_proxy
import s3_backup
import aliyun_rpc
import cdt_engine
import cdt_panel
import notify_templates

try:
    import fcntl
except ImportError:  # pragma: no cover - the deployed target is Linux
    fcntl = None

try:
    from aliyunsdkcore.client import AcsClient
    from aliyunsdkcore.request import CommonRequest
    from aliyunsdkecs.request.v20140526.DescribeInstancesRequest import DescribeInstancesRequest
    from aliyunsdkecs.request.v20140526.StartInstanceRequest import StartInstanceRequest
    from aliyunsdkecs.request.v20140526.StopInstanceRequest import StopInstanceRequest
    SDK_IMPORT_ERROR = None
except ImportError as exc:  # Allows the manager to show a useful installation error.
    AcsClient = None
    CommonRequest = None
    DescribeInstancesRequest = None
    StartInstanceRequest = None
    StopInstanceRequest = None
    SDK_IMPORT_ERROR = exc


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
CONFIG_FILE = Path(os.environ.get("ALIYUN_GUARD_CONFIG", APP_DIR / "config.json"))
STATE_FILE = Path(os.environ.get("ALIYUN_GUARD_STATE", APP_DIR / "state.json"))
LOCK_FILE = Path(os.environ.get("ALIYUN_GUARD_LOCK", APP_DIR / "cycle.lock"))
HEARTBEAT_FILE = Path(
    os.environ.get("ALIYUN_GUARD_HEARTBEAT", APP_DIR / "heartbeat.json")
)
LOG_DIR = Path(os.environ.get("ALIYUN_GUARD_LOG_DIR", APP_DIR / "logs"))
LOG_FILE = LOG_DIR / "guard.log"
SUBSCRIPTION_REFRESH_SECONDS = 7 * 24 * 60 * 60
SUBSCRIPTION_RETRY_SECONDS = 60 * 60
SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT = 20
CDT_TIMEZONE = dt.timezone(dt.timedelta(hours=8))

DEFAULT_CONFIG = {
    "version": 2,
    "interval_seconds": 300,
    "billing_cache_seconds": 3600,
    "notification_mode": "always",
    "notify_on_daemon_start": False,
    "force_ipv4": True,
    "web_panel": {
        "enabled": False,
        "host": "127.0.0.1",
        "port": 8765,
        "username": "admin",
        "password_hash": "",
        "cookie_secure": False,
    },
    "telegram": {
        "bot_token": "",
        "chat_id": "",
        "timeout_seconds": 12,
        "retries": 3,
        "connection_mode": "direct",
        "proxy_url": "",
        "node_url": "",
        "node_urls": [],
        "subscription_url": "",
        "subscription_node_urls": [],
        "subscription_last_refresh_epoch": 0,
        "subscription_last_attempt_epoch": 0,
        "api_base_url": "https://api.telegram.org",
        "control_enabled": True,
        "control_admin_ids": [],
    },
    "start_wait_seconds": 90,
    "stop_wait_seconds": 45,
    "start_poll_seconds": 5,
    "stop_mode": "KeepCharging",
    "watchdog": {
        "enabled": True,
        "timeout_seconds": 600,
        "failure_threshold": 2,
    },
    "s3_backup": dict(s3_backup.DEFAULT_CONFIG),
    "users": [],
    "accounts": [],
    "groups": [],
    "domains": [],
    "cdt": dict(cdt_engine.DEFAULT_CDT_CONFIG),
    "cdt_last_planned_at": "",
}

DEFAULT_BILLING = {
    "enabled": True,
    "site": "china",
    "endpoint": "business.aliyuncs.com",
    "region": "cn-hangzhou",
    "currency_code": "CNY",
    "currency_symbol": "¥",
}

# 站点在本程序里有两种叫法：调度面板用 cn/global，经典控制台的账单预设用
# china/international。它们描述的是同一件事，混着存会让「站点」显示与账单币种
# 对不上（国际站 + ¥，或中国站 + $）。规范定义放在 aliyun_rpc，这里是转发，
# 保证 cdt_panel（只 import aliyun_rpc）与面板层用同一份判定。
SITE_KEYS = aliyun_rpc.SITE_KEYS
SITE_ALIASES = aliyun_rpc.SITE_ALIASES
SITE_BILLING_PRESETS = aliyun_rpc.SITE_BILLING_PRESETS
site_key = aliyun_rpc.site_key
normalize_site = aliyun_rpc.normalize_site
site_from_billing = aliyun_rpc.site_from_billing
site_for_region = aliyun_rpc.site_for_region
billing_for_site = aliyun_rpc.billing_for_site


DEFAULT_SCHEDULE = {
    "enabled": False,
    "start_time": "08:00",
    "stop_time": "23:00",
}

LOGGER = logging.getLogger("aliyun_guard")
LOGGER.addHandler(logging.NullHandler())
_IPV4_PATCHED = False
_STOP_EVENT = threading.Event()
_CYCLE_THREAD_LOCK = threading.Lock()
_CONFIG_THREAD_LOCK = threading.RLock()
_JSON_WRITE_LOCK = threading.RLock()
_INSTANCE_LOG_LOCK = threading.Lock()
MAX_ECS_STATUS_BATCH_CALLS = 32
_TELEGRAM_LOCAL = threading.local()

# 阿里云 ECS StopInstance 的 StoppedMode 参数：KeepCharging=普通停机模式，StopCharging=节省停机模式。
STOP_MODES = ("KeepCharging", "StopCharging")
DEFAULT_STOP_MODE = "KeepCharging"

# 阿里云 SDK 对可重试的 HTTP 错误可能进行额外重试。检测服务是周期任务，
# 请求失败时应尽快结束本轮并保留下一轮重试机会，不能让一次网络故障阻塞数十分钟。
ALIYUN_API_CONNECT_TIMEOUT_SECONDS = 5
ALIYUN_API_READ_TIMEOUT_SECONDS = 15
CDT_REQUEST_ATTEMPTS = 3
CDT_RETRY_BACKOFF_SECONDS = (1, 2)


class GuardError(RuntimeError):
    pass


def configure_logging(console=True):
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(str(LOG_FILE.parent), 0o700)
    LOGGER.handlers = []
    LOGGER.setLevel(logging.INFO)
    formatter = logging.Formatter("%(asctime)s - %(levelname)s - %(message)s")
    file_handler = TimedRotatingFileHandler(
        str(LOG_FILE), when="midnight", interval=1, backupCount=14, encoding="utf-8"
    )
    file_handler.setFormatter(formatter)
    LOGGER.addHandler(file_handler)
    os.chmod(str(LOG_FILE), 0o600)
    if console:
        console_handler = logging.StreamHandler(sys.stdout)
        console_handler.setFormatter(formatter)
        LOGGER.addHandler(console_handler)


def deep_merge(defaults, current):
    result = dict(defaults)
    for key, value in current.items():
        if isinstance(value, dict) and isinstance(result.get(key), dict):
            result[key] = deep_merge(result[key], value)
        else:
            result[key] = value
    return result


def telegram_node_urls(telegram):
    """Return saved node links, including a legacy active node_url."""
    nodes = []
    seen_nodes = set()
    raw_nodes = telegram.get("node_urls", []) if isinstance(telegram, dict) else []
    if isinstance(raw_nodes, list):
        for value in raw_nodes:
            node_url = str(value or "").strip()
            if node_url and node_url not in seen_nodes:
                seen_nodes.add(node_url)
                nodes.append(node_url)
    active_node = (
        str(telegram.get("node_url", "") or "").strip()
        if isinstance(telegram, dict)
        else ""
    )
    if active_node and active_node not in seen_nodes:
        nodes.append(active_node)
    return nodes


def telegram_subscription_node_urls(telegram):
    """Return tracked subscription nodes without exposing the subscription URL."""
    nodes = []
    seen_nodes = set()
    raw_nodes = (
        telegram.get("subscription_node_urls", [])
        if isinstance(telegram, dict)
        else []
    )
    if isinstance(raw_nodes, list):
        for value in raw_nodes:
            node_url = str(value or "").strip()
            if node_url and node_url not in seen_nodes:
                seen_nodes.add(node_url)
                nodes.append(node_url)
    return nodes


def set_telegram_subscription_nodes(telegram, subscription_url, subscription_nodes):
    """Replace nodes from one subscription while preserving manually added nodes."""
    subscription_url = str(subscription_url or "").strip()
    new_subscription_nodes = []
    seen_nodes = set()
    for value in subscription_nodes:
        node_url = str(value or "").strip()
        if node_url and node_url not in seen_nodes:
            seen_nodes.add(node_url)
            new_subscription_nodes.append(node_url)
    previous_subscription_nodes = set(telegram_subscription_node_urls(telegram))
    manual_nodes = [
        node_url
        for node_url in telegram_node_urls(telegram)
        if node_url not in previous_subscription_nodes
    ]
    all_nodes = list(manual_nodes)
    seen_nodes = set(all_nodes)
    for node_url in new_subscription_nodes:
        if node_url not in seen_nodes:
            seen_nodes.add(node_url)
            all_nodes.append(node_url)
    telegram["node_urls"] = all_nodes
    telegram["subscription_url"] = subscription_url
    telegram["subscription_node_urls"] = new_subscription_nodes
    active_node = str(telegram.get("node_url", "") or "").strip()
    if active_node and active_node not in seen_nodes:
        telegram["node_url"] = ""
        if telegram.get("connection_mode") == "node":
            telegram["connection_mode"] = "direct"
    return all_nodes


def normalize_telegram_control_admin_ids(value):
    if value in (None, ""):
        return []
    if isinstance(value, str):
        values = [item for item in re.split(r"[\s,;]+", value.strip()) if item]
    elif isinstance(value, (list, tuple)):
        values = list(value)
    else:
        raise GuardError("Telegram Bot 管理员用户 ID 必须是数组或分隔文本")
    if len(values) > 20:
        raise GuardError("Telegram Bot 管理员用户 ID 最多配置 20 个")
    result = []
    for raw in values:
        if isinstance(raw, bool):
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        try:
            user_id = int(str(raw).strip())
        except (TypeError, ValueError):
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        if user_id <= 0:
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        if user_id not in result:
            result.append(user_id)
    return result


def telegram_control_admin_ids(telegram):
    configured = normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", []) if isinstance(telegram, dict) else []
    )
    if configured:
        return configured
    try:
        chat_id = int(str(telegram.get("chat_id", "") or "").strip())
    except (TypeError, ValueError):
        return []
    return [chat_id] if chat_id > 0 else []


def load_json(path, default):
    if not path.exists():
        return json.loads(json.dumps(default))
    try:
        with path.open("r", encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError) as exc:
        raise GuardError("无法读取 {}: {}".format(path, exc))
    if not isinstance(value, dict):
        raise GuardError("{} 的顶层必须是 JSON 对象".format(path))
    return value


def load_config():
    config = deep_merge(DEFAULT_CONFIG, load_json(CONFIG_FILE, DEFAULT_CONFIG))
    sync_account_views(config)
    validate_config(config)
    config["telegram"]["node_urls"] = telegram_node_urls(config["telegram"])
    return config


def sync_account_views(config, source=None, override_custom=None):
    """Keep ``accounts`` and ``users`` describing the same instances.

    The scheduling panel edits ``accounts``; the classic console, the daemon
    cycle, the bot and the backup format all read ``users``. Two separate
    stores drift apart, so every save path calls this to write both sides.

    ``source`` names the side that was just edited and therefore wins when the
    two disagree (``"users"`` from the classic console, ``"accounts"`` from the
    scheduling panel). ``None`` means load time: no side is authoritative, so
    each field is taken from whichever side actually holds a value and stored
    values are never replaced by stale defaults.

    ``override_custom`` decides whether a 账单站点 saved as "custom" may be
    replaced by the cn/global preset. It defaults to True when the scheduling
    panel saves (that panel only offers the two presets) and False otherwise,
    so the site-calibration path never clobbers a hand-configured endpoint.

    Shared fields map 1:1: name/ak/sk/region/instance_id and
    ``quota_gb`` <-> ``traffic_limit_gb``. Fields that only the classic console
    has (actions_enabled, instance_log_enabled, paused, billing, schedule,
    stop_mode, site) stay on ``users`` and are carried over untouched.

    Idempotent, and only mutates the dict it is given; nothing is written to
    disk here.
    """
    users = config.get("users")
    if not isinstance(users, list):
        users = []
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        accounts = []

    # Classic-only install: no accounts yet. Import every classic instance so
    # the scheduling panel can see them, and leave the users list untouched —
    # rebuilding it from an empty accounts list would wipe the configuration.
    if not accounts:
        for user in users:
            if not isinstance(user, dict):
                continue
            instance_id = str(user.get("instance_id") or "").strip()
            if not instance_id:
                continue
            try:
                quota = float(user.get("traffic_limit_gb") or 200)
            except (TypeError, ValueError):
                quota = 200.0
            accounts.append(
                {
                    "id": instance_id,
                    "name": str(user.get("name") or instance_id),
                    "access_key_id": str(user.get("ak") or ""),
                    "access_key_secret": str(user.get("sk") or ""),
                    "region": str(user.get("region") or ""),
                    "instance_id": instance_id,
                    "quota_gb": quota,
                    "site": normalize_site(
                        user.get("site") or site_from_billing(user.get("billing"))
                    ),
                    "ddns_enabled": bool(user.get("ddns_enabled", True)),
                    "billing_enabled": bool(user.get("billing_enabled", True)),
                    "group_ids": list(user.get("group_ids") or []),
                }
            )
        config["accounts"] = accounts
        return config

    by_instance = {}
    for user in users:
        if not isinstance(user, dict):
            continue
        key = str(user.get("instance_id") or "").strip()
        if key:
            by_instance[key] = user

    def pick(account, user, user_key, account_key):
        acc_val = account.get(account_key)
        user_val = user.get(user_key)
        if source == "accounts":
            return acc_val if acc_val not in (None, "") else user_val
        if source == "users":
            return user_val if user_val not in (None, "") else acc_val
        # Load time: a present user value wins, so a value saved by the
        # classic console is never reverted to a stale account copy.
        if user_val not in (None, ""):
            return user_val
        return acc_val

    def as_float(value):
        if value in (None, ""):
            return None
        try:
            return float(value)
        except (TypeError, ValueError):
            return None

    def resolve_site(account, user):
        """站点只有一个真源，谁刚被编辑就以谁为准。

        经典控制台写的是 ``billing.site``（china/international），调度面板写的是
        ``site``（cn/global）。两者都要读，否则改动一侧另一侧永远显示旧值。

        加载时（source=None）以 ``users.billing.site`` 为准：经典控制台每次保存
        都会把整套账单预设（site/endpoint/region/currency_code）写全，那是有据可查
        的用户选择；``accounts.site`` 只是由它派生出来的镜像，旧版本还曾在这里
        写死默认值，不能反压回去。地域只做最后兜底，因为 cn-hongkong 在中国站与
        国际站都能买到，它不构成站点证据。
        """
        account_site = site_key(account.get("site")) if isinstance(account, dict) else None
        user_site = site_key(user.get("site"))
        user_billing_site = site_from_billing(user.get("billing"))
        region_site = site_for_region(
            (user.get("region") if isinstance(user, dict) else None)
            or (account.get("region") if isinstance(account, dict) else None)
        )
        if source == "accounts":
            return account_site or user_site or user_billing_site or region_site or "global"
        if source == "users":
            return user_billing_site or user_site or account_site or region_site or "global"
        return (
            user_billing_site
            or user_site
            or account_site
            or region_site
            or "global"
        )

    def apply_billing_site(row, site, override_custom=False):
        """把规范站点同步进账单预设，让币种与站点一致。

        自定义账单（site=custom、手工 endpoint）默认保留；调度面板只提供
        cn/global 两个选项，用户在那一侧选了站点就是要放弃自定义预设。
        """
        billing = row.get("billing")
        if not isinstance(billing, dict):
            billing = dict(DEFAULT_BILLING)
            row["billing"] = billing
        if site_key(billing.get("site")) is None and not override_custom:
            return
        preset = SITE_BILLING_PRESETS[site]
        for key in ("site", "endpoint", "region", "currency_code", "currency_symbol"):
            billing[key] = preset[key]
        billing.setdefault("enabled", True)

    rebuilt = []
    seen = set()
    for account in accounts:
        if not isinstance(account, dict):
            continue
        instance_id = str(account.get("instance_id") or "").strip()
        if not instance_id or instance_id in seen:
            continue
        seen.add(instance_id)
        user = by_instance.get(instance_id, {})

        acc_quota = as_float(account.get("quota_gb"))
        user_quota = as_float(user.get("traffic_limit_gb"))
        if source == "users" and user_quota is not None:
            quota_value = user_quota
        elif acc_quota is not None:
            quota_value = acc_quota
        elif user_quota is not None:
            quota_value = user_quota
        else:
            quota_value = 200.0

        site = resolve_site(account, user)

        row = {
            "name": pick(account, user, "name", "name") or instance_id,
            "ak": pick(account, user, "ak", "access_key_id") or "",
            "sk": pick(account, user, "sk", "access_key_secret") or "",
            "region": pick(account, user, "region", "region") or "",
            "instance_id": instance_id,
            "traffic_limit_gb": quota_value,
            "actions_enabled": bool(user.get("actions_enabled", True)),
            "paused": bool(user.get("paused", False)),
            "instance_log_enabled": bool(user.get("instance_log_enabled", False)),
            "site": site,
        }
        for key in ("stop_mode", "billing", "schedule"):
            if user.get(key) is not None:
                row[key] = user[key]
        if override_custom is None:
            allow_custom_override = source == "accounts"
        else:
            allow_custom_override = bool(override_custom)
        apply_billing_site(row, site, override_custom=allow_custom_override)
        rebuilt.append(row)

        # Mirror the merged result back so both stores agree after this call.
        account["name"] = row["name"]
        account["access_key_id"] = row["ak"]
        account["access_key_secret"] = row["sk"]
        account["region"] = row["region"]
        account["instance_id"] = instance_id
        account["quota_gb"] = quota_value
        account["site"] = site
        account.setdefault("id", instance_id)
        account.setdefault("ddns_enabled", True)
        account.setdefault("billing_enabled", True)
        account.setdefault("group_ids", [])

    # A users row with no accounts twin becomes an account, so a classic-only
    # install (or an instance added in the classic console) is visible in the
    # scheduling panel.
    for instance_id, user in by_instance.items():
        if instance_id in seen:
            continue
        quota = as_float(user.get("traffic_limit_gb"))
        accounts.append(
            {
                "id": instance_id,
                "name": str(user.get("name") or instance_id),
                "access_key_id": str(user.get("ak") or ""),
                "access_key_secret": str(user.get("sk") or ""),
                "region": str(user.get("region") or ""),
                "instance_id": instance_id,
                "quota_gb": quota if quota is not None else 200.0,
                "site": normalize_site(
                    user.get("site") or site_from_billing(user.get("billing"))
                ),
                "ddns_enabled": bool(user.get("ddns_enabled", True)),
                "billing_enabled": bool(user.get("billing_enabled", True)),
                "group_ids": list(user.get("group_ids") or []),
            }
        )

    config["users"] = rebuilt
    config["accounts"] = accounts
    return config


def load_state():
    try:
        return load_json(STATE_FILE, {})
    except GuardError as exc:
        LOGGER.warning("状态文件损坏，将重新创建: %s", exc)
        return {}


def fsync_directory(path):
    """Make a replaced directory entry durable across a host reboot."""
    if os.name == "nt":  # pragma: no cover - deployed targets are Linux
        return
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    descriptor = os.open(str(Path(path)), flags)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def atomic_write_json(path, value, mode=0o600, durable=True):
    path = Path(path)
    with _JSON_WRITE_LOCK:
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=".{}-".format(path.name), suffix=".tmp", dir=str(path.parent)
        )
        temporary = Path(temporary_name)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=False)
                handle.write("\n")
                if durable:
                    handle.flush()
                    os.fsync(handle.fileno())
            os.chmod(str(temporary), mode)
            os.replace(str(temporary), str(path))
            if durable:
                fsync_directory(path.parent)
        finally:
            temporary.unlink(missing_ok=True)


@contextlib.contextmanager
def config_lock():
    """Serialize config read-modify-write transactions across threads/processes."""
    with _CONFIG_THREAD_LOCK:
        lock_path = CONFIG_FILE.with_name(CONFIG_FILE.name + ".lock")
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        handle = lock_path.open("a+")
        try:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
            yield
        finally:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
            handle.close()


def save_state(state):
    atomic_write_json(STATE_FILE, state)


def write_heartbeat(status="running", detail=None, now=None):
    now = now or dt.datetime.now().astimezone()
    value = {
        "at": now.isoformat(timespec="seconds"),
        "epoch": now.timestamp(),
        "status": str(status or "running"),
        "pid": os.getpid(),
    }
    if detail:
        value["detail"] = str(detail)[:500]
    atomic_write_json(HEARTBEAT_FILE, value, durable=False)
    return value


def validate_config(config):
    try:
        interval = int(config.get("interval_seconds", 0))
    except (TypeError, ValueError):
        raise GuardError("interval_seconds 必须是整数")
    if interval < 60:
        raise GuardError("interval_seconds 不能小于 60 秒")
    try:
        billing_cache_seconds = int(
            config.get("billing_cache_seconds", DEFAULT_CONFIG["billing_cache_seconds"])
        )
    except (TypeError, ValueError):
        raise GuardError("billing_cache_seconds 必须是整数")
    if not 300 <= billing_cache_seconds <= 86400:
        raise GuardError("billing_cache_seconds 必须在 300 到 86400 秒之间")
    for field, minimum in (("start_wait_seconds", 0), ("stop_wait_seconds", 0), ("start_poll_seconds", 1)):
        try:
            value = int(config.get(field, DEFAULT_CONFIG[field]))
        except (TypeError, ValueError):
            raise GuardError("{} 必须是整数".format(field))
        if value < minimum:
            raise GuardError("{} 不能小于 {}".format(field, minimum))
    mode = config.get("notification_mode")
    if mode not in ("always", "events", "errors"):
        raise GuardError("notification_mode 必须是 always、events 或 errors")
    if "stop_mode" in config:
        try:
            normalize_stop_mode(config["stop_mode"])
        except GuardError as exc:
            raise GuardError("全局停机模式无效: {}".format(exc))
    watchdog = config.get("watchdog", {})
    if not isinstance(watchdog, dict):
        raise GuardError("watchdog 必须是对象")
    if "enabled" in watchdog and not isinstance(watchdog.get("enabled"), bool):
        raise GuardError("watchdog.enabled 必须是布尔值")
    try:
        watchdog_timeout = int(watchdog.get("timeout_seconds", 600))
        watchdog_failures = int(watchdog.get("failure_threshold", 2))
    except (TypeError, ValueError):
        raise GuardError("看门狗超时和连续失败次数必须是整数")
    if watchdog_timeout < 120 or watchdog_timeout > 86400:
        raise GuardError("看门狗超时必须在 120 到 86400 秒之间")
    if watchdog_failures < 1 or watchdog_failures > 10:
        raise GuardError("看门狗连续失败次数必须在 1 到 10 之间")
    try:
        config["s3_backup"] = s3_backup.validate_config(
            config.get("s3_backup", {}), require_ready=None
        )
    except s3_backup.S3BackupError as exc:
        raise GuardError(str(exc))
    try:
        import web_panel
    except ImportError as exc:
        raise GuardError("网页面板模块缺失: {}".format(exc))
    try:
        web_panel.validate_web_config(config)
    except web_panel.WebPanelError as exc:
        raise GuardError(str(exc))
    validate_telegram_config(config.get("telegram", {}))
    users = config.get("users")
    if not isinstance(users, list):
        raise GuardError("users 必须是数组")
    seen = set()
    for index, user in enumerate(users, 1):
        if not isinstance(user, dict):
            raise GuardError("第 {} 个实例配置不是对象".format(index))
        if "instance_log_enabled" in user and not isinstance(
            user["instance_log_enabled"], bool
        ):
            raise GuardError("第 {} 个实例的独立日志开关必须是布尔值".format(index))
        for field in ("name", "ak", "sk", "region", "instance_id"):
            if not str(user.get(field, "")).strip():
                raise GuardError("第 {} 个实例缺少 {}".format(index, field))
        identity = (str(user["ak"]).strip(), str(user["region"]).strip(), str(user["instance_id"]).strip())
        if identity in seen:
            raise GuardError("第 {} 个实例重复配置".format(index))
        seen.add(identity)
        try:
            limit = float(user.get("traffic_limit_gb", 0))
        except (TypeError, ValueError):
            raise GuardError("第 {} 个实例的流量阈值无效".format(index))
        if limit <= 0:
            raise GuardError("第 {} 个实例的流量阈值必须大于 0".format(index))
        configured_schedule = user.get("schedule")
        if configured_schedule is not None and not isinstance(configured_schedule, dict):
            raise GuardError("第 {} 个实例的定时开关机配置必须是对象".format(index))
        if isinstance(configured_schedule, dict) and "enabled" in configured_schedule:
            if not isinstance(configured_schedule["enabled"], bool):
                raise GuardError("第 {} 个实例的定时开关机 enabled 必须是布尔值".format(index))
        schedule = get_schedule_config(user)
        if schedule["enabled"]:
            start_time = normalize_schedule_time(schedule["start_time"], "开机时间")
            stop_time = normalize_schedule_time(schedule["stop_time"], "关机时间")
            if start_time == stop_time:
                raise GuardError("第 {} 个实例的开机时间和关机时间不能相同".format(index))
        billing = get_billing_config(user)
        if billing.get("enabled", True):
            for field in ("endpoint", "region", "currency_code", "currency_symbol"):
                if not str(billing.get(field, "")).strip():
                    raise GuardError("第 {} 个实例的账单配置缺少 {}".format(index, field))
        if "stop_mode" in user:
            try:
                normalize_stop_mode(user["stop_mode"])
            except GuardError as exc:
                raise GuardError("第 {} 个实例的停机模式无效: {}".format(index, exc))
    validate_cdt_config(config)


def validate_cdt_config(config):
    """Validate the account/group/domain blocks used by CDT scheduling."""
    for field, label in (
        ("accounts", "账号"),
        ("groups", "分组"),
        ("domains", "域名"),
    ):
        value = config.get(field, [])
        if value is None:
            config[field] = []
            continue
        if not isinstance(value, list):
            raise GuardError("{} 必须是数组".format(field))
    accounts = config.get("accounts") or []
    seen = set()
    for index, account in enumerate(accounts, 1):
        if not isinstance(account, dict):
            raise GuardError("第 {} 个账号不是对象".format(index))
        for field in ("name", "access_key_id", "access_key_secret", "region", "instance_id"):
            if not str(account.get(field, "")).strip():
                raise GuardError("第 {} 个账号缺少 {}".format(index, field))
        identity = (
            str(account["access_key_id"]).strip(),
            str(account["region"]).strip(),
            str(account["instance_id"]).strip(),
        )
        if identity in seen:
            raise GuardError("第 {} 个账号重复配置".format(index))
        seen.add(identity)
        try:
            quota = float(account.get("quota_gb", 200) or 200)
        except (TypeError, ValueError):
            raise GuardError("第 {} 个账号的 quota_gb 无效".format(index))
        if quota <= 0:
            raise GuardError("第 {} 个账号的 quota_gb 必须大于 0".format(index))
        if "ddns_enabled" in account and not isinstance(account["ddns_enabled"], bool):
            raise GuardError("第 {} 个账号的 ddns_enabled 必须是布尔值".format(index))
        groups = account.get("group_ids") or []
        if not isinstance(groups, list):
            raise GuardError("第 {} 个账号的 group_ids 必须是数组".format(index))
        on_time = str(account.get("daily_on_time") or "")
        off_time = str(account.get("daily_off_time") or "")
        for value, label in ((on_time, "开机时间"), (off_time, "关机时间")):
            if value:
                try:
                    normalize_schedule_time(value, label)
                except GuardError as exc:
                    raise GuardError("第 {} 个账号的{}".format(index, exc))
    try:
        cdt_engine.validate_cdt_config(config)
    except cdt_engine.CdtEngineError as exc:
        raise GuardError(str(exc))


def validate_telegram_config(telegram):
    if not isinstance(telegram, dict):
        raise GuardError("telegram 必须是对象")
    try:
        timeout = int(telegram.get("timeout_seconds", 12))
        retries = int(telegram.get("retries", 3))
    except (TypeError, ValueError):
        raise GuardError("Telegram 超时和重试次数必须是整数")
    if timeout < 3 or timeout > 60:
        raise GuardError("Telegram 请求超时必须在 3 到 60 秒之间")
    if retries < 1 or retries > 5:
        raise GuardError("Telegram 重试次数必须在 1 到 5 之间")
    if "control_enabled" in telegram and not isinstance(
        telegram.get("control_enabled"), bool
    ):
        raise GuardError("Telegram Bot 控制开关必须是布尔值")
    normalize_telegram_control_admin_ids(telegram.get("control_admin_ids", []))
    mode = str(telegram.get("connection_mode", "direct") or "direct").strip().lower()
    if mode not in ("direct", "socks5", "http", "node", "api_proxy"):
        raise GuardError("Telegram 连接方式无效")
    saved_nodes = telegram.get("node_urls", [])
    if not isinstance(saved_nodes, list):
        raise GuardError("Telegram 已保存节点必须是数组")
    saved_node_values = set()
    for index, node_url in enumerate(saved_nodes, 1):
        if not isinstance(node_url, str) or not node_url.strip():
            raise GuardError("Telegram 第 {} 个已保存节点无效".format(index))
        saved_node_values.add(node_url.strip())
    subscription_url = str(telegram.get("subscription_url", "") or "").strip()
    if len(subscription_url) > 4096:
        raise GuardError("Telegram 订阅地址过长")
    if subscription_url:
        try:
            parsed_subscription = urllib.parse.urlsplit(subscription_url)
            parsed_subscription.port
        except ValueError:
            raise GuardError("Telegram 订阅地址格式无效")
        if (
            parsed_subscription.scheme.lower() not in ("http", "https")
            or not parsed_subscription.hostname
        ):
            raise GuardError("Telegram 订阅地址必须是 HTTP 或 HTTPS 地址")
    subscription_nodes = telegram.get("subscription_node_urls", [])
    if not isinstance(subscription_nodes, list):
        raise GuardError("Telegram 订阅节点必须是数组")
    for index, node_url in enumerate(subscription_nodes, 1):
        if not isinstance(node_url, str) or not node_url.strip():
            raise GuardError("Telegram 第 {} 个订阅节点无效".format(index))
        if node_url.strip() not in saved_node_values:
            raise GuardError("Telegram 订阅节点必须同时保存在节点列表中")
    for field in ("subscription_last_refresh_epoch", "subscription_last_attempt_epoch"):
        try:
            timestamp = float(telegram.get(field, 0) or 0)
        except (TypeError, ValueError):
            raise GuardError("Telegram 订阅刷新时间无效")
        if timestamp < 0:
            raise GuardError("Telegram 订阅刷新时间无效")
    if mode in ("socks5", "http"):
        proxy_url = str(telegram.get("proxy_url", "")).strip()
        parsed = urllib.parse.urlsplit(proxy_url)
        allowed = ("socks5", "socks5h") if mode == "socks5" else ("http", "https")
        try:
            port = parsed.port
        except ValueError:
            port = None
        if parsed.scheme.lower() not in allowed or not parsed.hostname or not port:
            raise GuardError("Telegram {} 代理地址无效".format("SOCKS5" if mode == "socks5" else "HTTP"))
    if mode == "node":
        try:
            telegram_proxy.parse_node_link(telegram.get("node_url", ""))
        except telegram_proxy.ProxyError as exc:
            raise GuardError("Telegram 节点链接无效: {}".format(exc))
    if mode == "api_proxy":
        base_url = str(telegram.get("api_base_url", "")).strip().rstrip("/")
        parsed = urllib.parse.urlsplit(base_url)
        try:
            parsed.port
        except ValueError:
            raise GuardError("Telegram API 反向代理端口无效")
        if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
            raise GuardError("Telegram API 反向代理地址无效")
        if parsed.scheme.lower() != "https" and parsed.hostname not in ("127.0.0.1", "localhost", "::1"):
            raise GuardError("远程 Telegram API 反向代理必须使用 HTTPS")
        if parsed.query or parsed.fragment:
            raise GuardError("Telegram API 反向代理基础地址不能包含查询参数或片段")
        if "/bot" in parsed.path.lower():
            raise GuardError("Telegram API 反向代理只填写基础地址，不要包含 /botTOKEN")


def enable_ipv4_only():
    global _IPV4_PATCHED
    if _IPV4_PATCHED:
        return
    original = socket.getaddrinfo

    def ipv4_getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
        results = original(host, port, family, type, proto, flags)
        ipv4_results = [item for item in results if item[0] == socket.AF_INET]
        return ipv4_results or results

    socket.getaddrinfo = ipv4_getaddrinfo
    _IPV4_PATCHED = True
    try:
        from aliyunsdkcore.vendored.requests.packages.urllib3.util import ssl_
        ssl_.HAS_SNI = True
    except Exception:
        pass


def _redact_request_details(text):
    """Remove signed API request details from errors shown in logs/notifications."""
    def redact_url(match):
        value = match.group(0)
        try:
            parsed = urllib.parse.urlsplit(value)
            path = parsed.path or "/"
            suffix = "?[请求参数已隐藏]" if parsed.query else ""
            return urllib.parse.urlunsplit(
                (parsed.scheme, parsed.netloc, path, "", "")
            ) + suffix
        except ValueError:
            return "[请求地址已隐藏]"

    text = re.sub(r"https?://[^\s<>\"']+", redact_url, text, flags=re.IGNORECASE)

    # urllib3 会把签名后的 query string 放在 `with url:` 后面，而不是完整 URL。
    text = re.sub(
        r"(with url:\s+)(/[^\s)]*)",
        lambda match: match.group(1)
        + ("/[请求参数已隐藏]" if "?" in match.group(2) else match.group(2)),
        text,
        flags=re.IGNORECASE,
    )

    # SSLEOFError 的原始 repr 很长，且通常伴随已签名 URL；保留服务端点和可操作结论即可。
    if "SSLEOFError" in text or "UNEXPECTED_EOF_WHILE_READING" in text:
        endpoint = re.search(
            r"(?:host=|HTTPSConnectionPool\(host=)[\'\"]?([^,\'\")]+)[\'\"]?,\s*port=(\d+)",
            text,
            flags=re.IGNORECASE,
        )
        target = "{}:{}".format(endpoint.group(1), endpoint.group(2)) if endpoint else "阿里云 API"
        return "{}：TLS/SSL 连接被对端提前关闭（可能与出口网络、代理或 IPv4/IPv6 路径有关）".format(target)

    # 其他连接池错误也不需要把完整签名请求复制到 Telegram。
    if "Max retries exceeded" in text and "ConnectionPool" in text:
        endpoint = re.search(
            r"(?:host=|ConnectionPool\(host=)[\'\"]?([^,\'\")]+)[\'\"]?,\s*port=(\d+)",
            text,
            flags=re.IGNORECASE,
        )
        target = "{}:{}".format(endpoint.group(1), endpoint.group(2)) if endpoint else "远程 API"
        return "{}：网络请求重试次数已耗尽".format(target)
    return text


def compact_error(exc, limit=500, secrets=None):
    text = " ".join(str(exc).replace("\r", " ").replace("\n", " ").split())
    for secret in secrets or []:
        secret = str(secret or "")
        if secret:
            text = text.replace(secret, "***")
    text = _redact_request_details(text)
    return text[:limit] if text else exc.__class__.__name__


def instance_log_enabled(user):
    return bool(user.get("instance_log_enabled", False))


def instance_log_path(user):
    """Return a deterministic path below the private instance log directory."""
    instance_id = str(user.get("instance_id", "") or "").strip()
    region = str(user.get("region", "") or "").strip()
    safe_id = re.sub(r"[^A-Za-z0-9._-]+", "-", instance_id)
    safe_id = safe_id.strip(".-_")[:64] or "instance"
    digest = hashlib.sha256(
        "{}\0{}".format(region, instance_id).encode("utf-8")
    ).hexdigest()[:10]
    return LOG_FILE.parent / "instances" / "{}-{}.log".format(safe_id, digest)


def _instance_log_value(value, user, limit=500):
    text = " ".join(str(value or "").replace("\r", " ").replace("\n", " ").split())
    for secret in (user.get("ak"), user.get("sk")):
        secret = str(secret or "")
        if secret:
            text = text.replace(secret, "***")
    text = re.sub(
        r"(?i)\b(?:https?|socks5h?|vless|vmess|ss|trojan|hysteria2|hy2|tuic|anytls)://[^\s；，,]+",
        "[链接已隐藏]",
        text,
    )
    text = re.sub(
        r"(?<![A-Za-z0-9_])\d{6,12}:[A-Za-z0-9_-]{20,}",
        "[Bot Token 已隐藏]",
        text,
    )
    return text[:limit] or "-"


def _instance_log_message(user, result, dry_run=False, event="周期检测"):
    traffic = result.get("traffic_gb")
    limit = result.get("limit_gb")
    if traffic is None:
        traffic_text = "无数据"
    elif limit is None:
        traffic_text = "{:.2f} GB".format(float(traffic))
    else:
        traffic_text = "{:.2f}/{:.2f} GB".format(float(traffic), float(limit))

    before = result.get("status_before") or "Unknown"
    after = result.get("status_after") or before
    status_text = str(before) if before == after else "{}->{}".format(before, after)

    if result.get("billing_checked", True) is False:
        bill_text = "未查询"
    elif not result.get("billing_enabled", False):
        bill_text = "已关闭"
    elif result.get("bill_error"):
        bill_text = "失败: {}".format(
            _instance_log_value(result.get("bill_error"), user)
        )
    elif result.get("bill_amount") is not None:
        bill_text = "{}{:.2f} {}".format(
            result.get("bill_symbol", ""),
            float(result["bill_amount"]),
            result.get("bill_currency") or "",
        ).strip()
    else:
        bill_text = "无数据"

    errors = result.get("errors", [])
    if not isinstance(errors, list):
        errors = [errors]
    errors_text = "；".join(
        _instance_log_value(value, user) for value in errors if value
    ) or "无"
    return " | ".join(
        (
            "事件={}".format(_instance_log_value(event, user, 80)),
            "实例={} ({})".format(
                _instance_log_value(result.get("name") or user.get("name"), user, 120),
                _instance_log_value(result.get("instance_id") or user.get("instance_id"), user, 120),
            ),
            "结果={}".format(_instance_log_value(result.get("level", "unknown"), user, 40)),
            "流量={}".format(traffic_text),
            "ECS={}".format(_instance_log_value(status_text, user, 120)),
            "账单={}".format(_instance_log_value(bill_text, user, 500)),
            "动作={}".format(_instance_log_value(result.get("action", "none"), user, 80)),
            "已执行={}".format("是" if result.get("action_performed") else "否"),
            "演练={}".format("是" if dry_run else "否"),
            "说明={}".format(_instance_log_value(result.get("message"), user, 500)),
            "错误={}".format(errors_text),
        )
    )


def write_instance_log(user, result, dry_run=False, event="周期检测"):
    """Write one redacted result line when per-instance logging is enabled."""
    if not instance_log_enabled(user):
        return False
    path = instance_log_path(user)
    try:
        with _INSTANCE_LOG_LOCK:
            path.parent.mkdir(parents=True, exist_ok=True)
            os.chmod(str(path.parent), 0o700)
            handler = TimedRotatingFileHandler(
                str(path),
                when="midnight",
                interval=1,
                backupCount=14,
                encoding="utf-8",
                delay=True,
            )
            try:
                handler.setFormatter(
                    logging.Formatter("%(asctime)s - %(levelname)s - %(message)s")
                )
                level = {
                    "error": logging.ERROR,
                    "warning": logging.WARNING,
                    "action": logging.INFO,
                    "paused": logging.INFO,
                }.get(result.get("level"), logging.INFO)
                record = logging.LogRecord(
                    "aliyun_guard.instance",
                    level,
                    __file__,
                    0,
                    _instance_log_message(user, result, dry_run=dry_run, event=event),
                    (),
                    None,
                )
                handler.handle(record)
            finally:
                handler.close()
            os.chmod(str(path), 0o600)
        return True
    except Exception as exc:
        LOGGER.error(
            "[%s] 独立日志写入失败: %s",
            user.get("name") or user.get("instance_id") or "未命名",
            compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
        )
        return False


def require_sdk():
    if SDK_IMPORT_ERROR is not None:
        raise GuardError("阿里云 SDK 未安装: {}".format(SDK_IMPORT_ERROR))


def configure_aliyun_request(
    request,
    connect_timeout_seconds=ALIYUN_API_CONNECT_TIMEOUT_SECONDS,
    read_timeout_seconds=ALIYUN_API_READ_TIMEOUT_SECONDS,
):
    """Apply bounded network settings to an individual API request."""
    request.set_connect_timeout(int(connect_timeout_seconds))
    request.set_read_timeout(int(read_timeout_seconds))
    return request


def format_duration(seconds):
    """Render long cycle durations in a form that is easy to scan."""
    try:
        seconds = max(0.0, float(seconds))
    except (TypeError, ValueError):
        return "未知"
    if seconds < 60:
        return "{:.1f} 秒".format(seconds)
    minutes, remainder = divmod(seconds, 60)
    if minutes < 60:
        return "{} 分 {:.1f} 秒".format(int(minutes), remainder)
    hours, minutes = divmod(int(minutes), 60)
    return "{} 小时 {} 分 {:.1f} 秒".format(hours, minutes, remainder)


def make_client(user, region=None):
    require_sdk()
    return AcsClient(
        str(user["ak"]).strip(),
        str(user["sk"]).strip(),
        region or str(user["region"]).strip(),
        # CommonRequest 转换后不会把其超时字段完整传递到底层请求；
        # 在客户端层同时设置超时，并关闭 SDK 的隐式重试，确保单轮有界。
        auto_retry=False,
        connect_timeout=ALIYUN_API_CONNECT_TIMEOUT_SECONDS,
        timeout=ALIYUN_API_READ_TIMEOUT_SECONDS,
    )


def is_retryable_aliyun_network_error(exc):
    """Identify transport failures that are likely to succeed on a fresh request."""
    pending = [exc]
    seen = set()
    markers = (
        "connection aborted",
        "connection reset",
        "connection reset by peer",
        "connection refused",
        "connection broken",
        "remote end closed connection",
        "unexpected_eof_while_reading",
        "ssleoferror",
        "read timed out",
        "connect timeout",
        "connection timed out",
        "timed out",
    )
    while pending:
        current = pending.pop(0)
        if not isinstance(current, BaseException) or id(current) in seen:
            continue
        seen.add(id(current))
        if isinstance(current, (ConnectionError, TimeoutError, socket.timeout)):
            return True
        text = str(current).lower()
        if any(marker in text for marker in markers):
            return True
        pending.extend(
            nested
            for nested in (
                getattr(current, "__cause__", None),
                getattr(current, "__context__", None),
            )
            if isinstance(nested, BaseException)
        )
        pending.extend(
            nested
            for nested in getattr(current, "args", ())
            if isinstance(nested, BaseException)
        )
    return False


def get_billing_config(user):
    configured = user.get("billing")
    if isinstance(configured, dict):
        return deep_merge(DEFAULT_BILLING, configured)
    # Compatible with the field names used by the referenced project.
    endpoint = str(user.get("bill_endpoint", DEFAULT_BILLING["endpoint"]) or DEFAULT_BILLING["endpoint"])
    international = endpoint != "business.aliyuncs.com"
    legacy = {
        "enabled": bool(user.get("billing_enabled", True)),
        "site": "international" if international else "china",
        "endpoint": endpoint,
        "region": "ap-southeast-1" if international else "cn-hangzhou",
        "currency_code": "USD" if international else "CNY",
        "currency_symbol": str(user.get("currency", "$" if international else "¥")),
    }
    return deep_merge(DEFAULT_BILLING, legacy)


def normalize_schedule_time(value, field_name="时间"):
    text = str(value or "").strip()
    if len(text) != 5 or text[2] != ":" or not (text[:2] + text[3:]).isdigit():
        raise GuardError("{}必须使用 HH:MM 格式，例如 08:30".format(field_name))
    hour = int(text[:2])
    minute = int(text[3:])
    if hour > 23 or minute > 59:
        raise GuardError("{}超出有效范围".format(field_name))
    return "{:02d}:{:02d}".format(hour, minute)


def normalize_stop_mode(value):
    """Normalize and validate one stop mode value."""
    mode = str(value or "").strip()
    if mode and mode not in STOP_MODES:
        raise GuardError(
            "停机模式必须为 KeepCharging（普通停机）或 StopCharging（节省停机）"
        )
    return mode or DEFAULT_STOP_MODE


def get_stop_mode(user, config=None):
    """Return the effective stop mode for a user: instance override, then global default."""
    if isinstance(user, dict) and str(user.get("stop_mode", "") or "").strip():
        return normalize_stop_mode(user.get("stop_mode"))
    if isinstance(config, dict) and str(config.get("stop_mode", "") or "").strip():
        return normalize_stop_mode(config.get("stop_mode"))
    return DEFAULT_STOP_MODE


def get_schedule_config(user):
    configured = user.get("schedule")
    if not isinstance(configured, dict):
        configured = {}
    schedule = deep_merge(DEFAULT_SCHEDULE, configured)
    schedule["enabled"] = bool(schedule.get("enabled", False))
    if schedule["enabled"]:
        schedule["start_time"] = normalize_schedule_time(
            schedule.get("start_time"), "开机时间"
        )
        schedule["stop_time"] = normalize_schedule_time(
            schedule.get("stop_time"), "关机时间"
        )
    return schedule


def schedule_target(user, now=None):
    """Return the desired ECS state for the current daily schedule."""
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return None
    now = now or dt.datetime.now().astimezone()
    current = now.hour * 60 + now.minute
    start = int(schedule["start_time"][:2]) * 60 + int(schedule["start_time"][3:])
    stop = int(schedule["stop_time"][:2]) * 60 + int(schedule["stop_time"][3:])
    if start < stop:
        running = start <= current < stop
    else:
        running = current >= start or current < stop
    return "running" if running else "stopped"


def schedule_signature(user):
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return "disabled"
    return "{}|{}".format(schedule["start_time"], schedule["stop_time"])


def schedule_transition(user, previous_instance, now=None):
    if user.get("paused") or not get_schedule_config(user)["enabled"]:
        return None
    if not isinstance(previous_instance, dict):
        previous_instance = {}
    target = schedule_target(user, now)
    if (
        previous_instance.get("schedule_signature") != schedule_signature(user)
        or previous_instance.get("schedule_target") != target
    ):
        return "start" if target == "running" else "stop"
    return None


def has_due_schedule(config, state, now=None):
    now = now or dt.datetime.now().astimezone()
    previous = state.get("instances", {})
    if not isinstance(previous, dict):
        previous = {}
    for user in config.get("users", []):
        instance_id = str(user.get("instance_id", ""))
        if schedule_transition(user, previous.get(instance_id, {}), now):
            return True
    return False


def next_schedule_event(user, now=None):
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return None
    now = now or dt.datetime.now().astimezone()
    events = []
    for action, value in (("start", schedule["start_time"]), ("stop", schedule["stop_time"])):
        candidate = now.replace(
            hour=int(value[:2]), minute=int(value[3:]), second=0, microsecond=0
        )
        if candidate <= now:
            candidate += dt.timedelta(days=1)
        events.append((candidate, action))
    return min(events, key=lambda item: item[0])


def normalize_bill_items(data):
    items = data.get("Data", {}).get("Items", []) if isinstance(data, dict) else []
    if isinstance(items, dict):
        items = items.get("Item", [])
    if isinstance(items, dict):
        items = [items]
    if not isinstance(items, list):
        raise GuardError("BSS 返回的 Data.Items 格式无法识别")
    return [item for item in items if isinstance(item, dict)]


def query_instance_bill(user):
    require_sdk()
    billing = get_billing_config(user)
    if not billing.get("enabled", True):
        return None, None
    response = None
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        request = CommonRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_method("POST")
        request.set_domain(str(billing["endpoint"]).strip())
        request.set_version("2017-12-14")
        request.set_action_name("DescribeInstanceBill")
        configure_aliyun_request(request)
        request.add_query_param("BillingCycle", dt.datetime.now().strftime("%Y-%m"))
        request.add_query_param("InstanceID", str(user["instance_id"]).strip())
        request.add_query_param("ProductCode", "ecs")
        request.add_query_param("PageNum", "1")
        request.add_query_param("PageSize", "300")
        try:
            response = make_client(
                user, str(billing["region"]).strip()
            ).do_action_with_exception(request)
            break
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[BSS] 账单查询网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)
    data = json.loads(response.decode("utf-8"))
    if data.get("Success") is False:
        raise GuardError(
            "{}: {}".format(data.get("Code", "BSSRequestFailed"), data.get("Message", "请求失败"))
        )
    if "Data" not in data:
        raise GuardError("BSS 返回缺少 Data 字段")
    items = normalize_bill_items(data)
    amount = sum(float(item.get("PretaxAmount", 0) or 0) for item in items)
    currency = str(data.get("Data", {}).get("Currency", "") or "")
    if not currency:
        for item in items:
            if item.get("Currency"):
                currency = str(item["Currency"])
                break
    return amount, currency or str(billing.get("currency_code", ""))


def billing_cache_key(user, now=None):
    billing = get_billing_config(user)
    now = now or dt.datetime.now().astimezone()
    material = "\0".join(
        (
            str(user.get("ak", "") or "").strip(),
            str(user.get("sk", "") or "").strip(),
            str(user.get("instance_id", "") or "").strip(),
            str(billing.get("endpoint", "") or "").strip(),
            str(billing.get("region", "") or "").strip(),
            now.strftime("%Y-%m"),
        )
    )
    return hashlib.sha256(material.encode("utf-8")).hexdigest()


def billing_cache_entries(state):
    if not isinstance(state, dict):
        return {}
    cache = state.get("billing_cache")
    if not isinstance(cache, dict):
        cache = {}
        state["billing_cache"] = cache
    return cache


def query_instance_bill_cached(
    user,
    state,
    cache_seconds=3600,
    now=None,
    force_refresh=False,
):
    now = now or dt.datetime.now().astimezone()
    cache = billing_cache_entries(state)
    key = billing_cache_key(user, now)
    cached = cache.get(key)
    if isinstance(cached, dict) and not force_refresh and int(cache_seconds) > 0:
        try:
            next_refresh_at = dt.datetime.fromisoformat(
                str(cached.get("next_refresh_at") or cached["checked_at"])
            )
        except (KeyError, TypeError, ValueError):
            next_refresh_at = None
        if next_refresh_at is not None and now < next_refresh_at:
            return (
                cached.get("amount"),
                str(cached.get("currency", "") or ""),
                str(cached.get("checked_at", "") or ""),
                True,
                None,
            )
    try:
        amount, currency = query_instance_bill(user)
    except Exception as exc:
        if isinstance(cached, dict) and cached.get("checked_at"):
            cached["next_refresh_at"] = (
                now + dt.timedelta(seconds=min(int(cache_seconds), 900))
            ).isoformat(timespec="seconds")
            return (
                cached.get("amount"),
                str(cached.get("currency", "") or ""),
                str(cached.get("checked_at", "") or ""),
                True,
                exc,
            )
        raise
    checked_at = now.isoformat(timespec="seconds")
    cache[key] = {
        "amount": amount,
        "currency": currency,
        "checked_at": checked_at,
        "next_refresh_at": (
            now + dt.timedelta(seconds=int(cache_seconds))
        ).isoformat(timespec="seconds"),
        "instance_id": str(user.get("instance_id", "") or ""),
        "billing_cycle": now.strftime("%Y-%m"),
    }
    for old_key, old_value in list(cache.items()):
        if old_key != key and (
            not isinstance(old_value, dict)
            or old_value.get("billing_cycle") not in (None, now.strftime("%Y-%m"))
        ):
            cache.pop(old_key, None)
    if len(cache) > 1024:
        retained = sorted(
            cache.items(),
            key=lambda item: str(item[1].get("checked_at", ""))
            if isinstance(item[1], dict)
            else "",
            reverse=True,
        )[:512]
        cache.clear()
        cache.update(retained)
    return amount, currency, checked_at, False, None


def query_cdt_traffic_gb(user):
    require_sdk()
    response = None
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        request = CommonRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_method("POST")
        request.set_domain("cdt.aliyuncs.com")
        request.set_version("2021-08-13")
        request.set_action_name("ListCdtInternetTraffic")
        configure_aliyun_request(request)
        try:
            response = make_client(
                user, "cn-hangzhou"
            ).do_action_with_exception(request)
            break
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[CDT] 流量查询网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)
    data = json.loads(response.decode("utf-8"))
    details = data.get("TrafficDetails", [])
    total_bytes = sum(float(item.get("Traffic", 0) or 0) for item in details)
    return total_bytes / (1024.0 ** 3)


def cdt_account_cache_key(user):
    """Return an in-memory fingerprint for one configured credential pair."""
    credentials = "{}\0{}".format(
        str(user.get("ak", "") or "").strip(),
        str(user.get("sk", "") or "").strip(),
    )
    return hashlib.sha256(credentials.encode("utf-8")).digest()


def query_cdt_traffic_gb_for_cycle(user, cycle_cache=None):
    """Reuse one account-level CDT result within a single monitoring cycle."""
    if cycle_cache is None:
        return query_cdt_traffic_gb(user)

    cache_key = cdt_account_cache_key(user)
    if cache_key not in cycle_cache:
        try:
            cycle_cache[cache_key] = (query_cdt_traffic_gb(user), None)
        except Exception as exc:
            cycle_cache[cache_key] = (None, exc)

    traffic_gb, error = cycle_cache[cache_key]
    if error is not None:
        raise error
    return traffic_gb


def retry_aliyun_call(user, label, func):
    """Run one Aliyun API call, retrying transient transport failures."""
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        try:
            return func()
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[%s] 网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                label,
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)


def query_instance_status(user):
    require_sdk()

    def _request():
        request = DescribeInstancesRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_InstanceIds(json.dumps([str(user["instance_id"]).strip()]))
        configure_aliyun_request(request)
        return make_client(user).do_action_with_exception(request)

    response = retry_aliyun_call(user, "ECS", _request)
    data = json.loads(response.decode("utf-8"))
    instances = data.get("Instances", {}).get("Instance", [])
    if not instances:
        raise GuardError("区域 {} 中未找到实例 {}".format(user["region"], user["instance_id"]))
    return str(instances[0].get("Status", "Unknown"))


def ecs_status_group_key(user):
    credentials = "{}\0{}".format(
        str(user.get("ak", "") or "").strip(),
        str(user.get("sk", "") or "").strip(),
    )
    return (
        hashlib.sha256(credentials.encode("utf-8")).digest(),
        str(user.get("region", "") or "").strip(),
    )


def ecs_status_cache_key(user):
    group_key = ecs_status_group_key(user)
    return group_key + (str(user.get("instance_id", "") or "").strip(),)


def query_instance_statuses(users):
    users = list(users or [])
    if not users:
        return {}
    require_sdk()

    def _request():
        request = DescribeInstancesRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_InstanceIds(
            json.dumps([str(user.get("instance_id", "") or "").strip() for user in users])
        )
        request.set_PageSize(min(100, len(users)))
        configure_aliyun_request(request)
        return make_client(users[0]).do_action_with_exception(request)

    response = retry_aliyun_call(users[0], "ECS", _request)
    data = json.loads(response.decode("utf-8"))
    instances = data.get("Instances", {}).get("Instance", [])
    if not isinstance(instances, list):
        raise GuardError("ECS 返回实例列表格式无法识别")
    return {
        str(item.get("InstanceId", "")): str(item.get("Status", "Unknown"))
        for item in instances
        if isinstance(item, dict) and item.get("InstanceId")
    }


def _prefetch_instance_status_batch(batch, results, budget=None):
    if budget is None:
        budget = {"remaining": MAX_ECS_STATUS_BATCH_CALLS, "last_error": None}
    if budget["remaining"] <= 0:
        error = budget.get("last_error") or GuardError(
            "ECS 批量查询失败次数过多，本轮停止继续拆分"
        )
        for user in batch:
            results[ecs_status_cache_key(user)] = (None, error)
        return
    budget["remaining"] -= 1
    try:
        statuses = query_instance_statuses(batch)
    except Exception as exc:
        budget["last_error"] = exc
        if len(batch) == 1:
            results[ecs_status_cache_key(batch[0])] = (None, exc)
            return
        midpoint = len(batch) // 2
        _prefetch_instance_status_batch(batch[:midpoint], results, budget)
        _prefetch_instance_status_batch(batch[midpoint:], results, budget)
        return

    for user in batch:
        instance_id = str(user.get("instance_id", "") or "").strip()
        if instance_id in statuses:
            results[ecs_status_cache_key(user)] = (statuses[instance_id], None)
            continue
        try:
            results[ecs_status_cache_key(user)] = (query_instance_status(user), None)
        except Exception as exc:
            results[ecs_status_cache_key(user)] = (None, exc)


def prefetch_instance_statuses(users):
    groups = {}
    for user in users or []:
        if user.get("paused"):
            continue
        groups.setdefault(ecs_status_group_key(user), []).append(user)
    results = {}
    if SDK_IMPORT_ERROR is not None:
        for user in users or []:
            if user.get("paused"):
                continue
            try:
                results[ecs_status_cache_key(user)] = (
                    query_instance_status(user),
                    None,
                )
            except Exception as exc:
                results[ecs_status_cache_key(user)] = (None, exc)
        return results
    for group in groups.values():
        for offset in range(0, len(group), 100):
            batch = group[offset : offset + 100]
            _prefetch_instance_status_batch(batch, results)
    return results


def _instance_tags(instance):
    raw = instance.get("Tags", {}).get("Tag", []) if isinstance(instance, dict) else []
    if isinstance(raw, dict):
        raw = [raw]
    if not isinstance(raw, list):
        raw = []
    return {
        str(item.get("TagKey", "")): str(item.get("TagValue", ""))
        for item in raw
        if isinstance(item, dict) and str(item.get("TagKey", ""))
    }


def discover_ecs_regions(ak, sk):
    require_sdk()
    access_key = str(ak or "").strip()
    secret_key = str(sk or "").strip()
    if not access_key or not secret_key:
        raise GuardError("AccessKey ID 和 AccessKey Secret 不能为空")
    request = CommonRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_method("POST")
    request.set_domain("ecs.aliyuncs.com")
    request.set_version("2014-05-26")
    request.set_action_name("DescribeRegions")
    configure_aliyun_request(request)
    credentials = {"ak": access_key, "sk": secret_key}
    response = make_client(credentials, "cn-hangzhou").do_action_with_exception(request)
    data = json.loads(response.decode("utf-8"))
    regions = data.get("Regions", {}).get("Region", [])
    if isinstance(regions, dict):
        regions = [regions]
    if not isinstance(regions, list):
        raise GuardError("ECS 返回 Region 列表格式无法识别")
    result = []
    for item in regions:
        region = str(item.get("RegionId", "") if isinstance(item, dict) else "").strip()
        if region and region not in result:
            result.append(region)
    return result


def discover_ecs_instances(ak, sk, regions, tag_key="", tag_value=""):
    require_sdk()
    access_key = str(ak or "").strip()
    secret_key = str(sk or "").strip()
    if not access_key or not secret_key:
        raise GuardError("AccessKey ID 和 AccessKey Secret 不能为空")
    region_values = []
    for value in regions if isinstance(regions, (list, tuple)) else [regions]:
        region = str(value or "").strip()
        if region and region not in region_values:
            region_values.append(region)
    if not region_values:
        raise GuardError("至少需要一个 Region ID")
    if len(region_values) > 50:
        raise GuardError("一次最多扫描 50 个 Region")
    tag_key = str(tag_key or "").strip()
    tag_value = str(tag_value or "").strip()
    results = []
    errors = []
    credentials = {"ak": access_key, "sk": secret_key}
    for region in region_values:
        try:
            page = 1
            while page <= 100:
                request = DescribeInstancesRequest()
                request.set_protocol_type("https")
                request.set_accept_format("json")
                request.set_PageNumber(page)
                request.set_PageSize(100)
                configure_aliyun_request(request, read_timeout_seconds=20)
                response = make_client(credentials, region).do_action_with_exception(request)
                data = json.loads(response.decode("utf-8"))
                instances = data.get("Instances", {}).get("Instance", [])
                if isinstance(instances, dict):
                    instances = [instances]
                if not isinstance(instances, list):
                    raise GuardError("ECS 返回实例列表格式无法识别")
                for instance in instances:
                    if not isinstance(instance, dict):
                        continue
                    tags = _instance_tags(instance)
                    if tag_key and tag_key not in tags:
                        continue
                    if tag_key and tag_value and tags.get(tag_key) != tag_value:
                        continue
                    instance_id = str(instance.get("InstanceId", "")).strip()
                    if not instance_id:
                        continue
                    results.append(
                        {
                            "region": region,
                            "instance_id": instance_id,
                            "name": str(instance.get("InstanceName", "") or instance_id),
                            "status": str(instance.get("Status", "Unknown")),
                            "zone_id": str(instance.get("ZoneId", "")),
                            "instance_type": str(instance.get("InstanceType", "")),
                            "public_ip": str(
                                (instance.get("PublicIpAddress", {}).get("IpAddress", []) or [""])[0]
                            ),
                            "tags": tags,
                        }
                    )
                total = int(data.get("TotalCount", len(instances)) or 0)
                if page * 100 >= total or not instances:
                    break
                page += 1
        except Exception as exc:
            errors.append(
                {
                    "region": region,
                    "error": compact_error(exc, secrets=(access_key, secret_key)),
                }
            )
    return {"instances": results, "errors": errors, "regions": region_values}


def start_instance(user):
    require_sdk()
    request = StartInstanceRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_InstanceId(str(user["instance_id"]).strip())
    configure_aliyun_request(request)
    make_client(user).do_action_with_exception(request)


def stop_instance(user, stop_mode=None):
    require_sdk()
    request = StopInstanceRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_InstanceId(str(user["instance_id"]).strip())
    effective_mode = normalize_stop_mode(stop_mode)
    if effective_mode != DEFAULT_STOP_MODE:
        request.set_StoppedMode(effective_mode)
    configure_aliyun_request(request)
    make_client(user).do_action_with_exception(request)


def validate_user_connection(user, force_ipv4=True):
    if force_ipv4:
        enable_ipv4_only()
    result = {
        "ok": False,
        "traffic_gb": None,
        "status": None,
        "bill_amount": None,
        "bill_currency": None,
        "billing_enabled": bool(get_billing_config(user).get("enabled", True)),
        "errors": [],
    }
    try:
        result["traffic_gb"] = query_cdt_traffic_gb(user)
    except Exception as exc:
        result["errors"].append(
            "CDT 流量查询失败: {}".format(compact_error(exc, secrets=(user.get("ak"), user.get("sk"))))
        )
    try:
        result["status"] = query_instance_status(user)
    except Exception as exc:
        result["errors"].append(
            "ECS 实例查询失败: {}".format(compact_error(exc, secrets=(user.get("ak"), user.get("sk"))))
        )
    if result["billing_enabled"]:
        try:
            result["bill_amount"], result["bill_currency"] = query_instance_bill(user)
        except Exception as exc:
            result["errors"].append(
                "BSS 账单查询失败: {}".format(
                    compact_error(exc, secrets=(user.get("ak"), user.get("sk")))
                )
            )
    result["ok"] = not result["errors"]
    return result


def telegram_secrets(config):
    secrets = []
    for field in ("bot_token", "proxy_url", "api_base_url", "subscription_url"):
        value = str(config.get(field, "") or "").strip()
        if value:
            secrets.append(value)
    proxy_url = str(config.get("proxy_url", "") or "").strip()
    if proxy_url:
        try:
            parsed = urllib.parse.urlsplit(proxy_url)
            secrets.extend(
                value for value in (parsed.username, parsed.password) if value
            )
        except ValueError:
            pass
    for node_url in telegram_node_urls(config):
        secrets.append(node_url)
        try:
            outbound = telegram_proxy.parse_node_link(node_url)
            secrets.extend(
                str(outbound[field]) for field in ("uuid", "password")
                if outbound.get(field)
            )
        except telegram_proxy.ProxyError:
            pass
    return tuple(dict.fromkeys(secrets))


def telegram_connection(config):
    validate_telegram_config(config)
    mode = str(config.get("connection_mode", "direct") or "direct").strip().lower()
    if mode != "node":
        telegram_proxy.stop_node_proxy()
    base_url = "https://api.telegram.org"
    proxies = None
    if mode in ("socks5", "http"):
        proxy_url = str(config.get("proxy_url", "")).strip()
        proxies = {"http": proxy_url, "https": proxy_url}
    elif mode == "node":
        try:
            proxy_url = telegram_proxy.ensure_node_proxy(config.get("node_url", ""))
        except telegram_proxy.ProxyError as exc:
            detail = compact_error(exc, secrets=telegram_secrets(config))
            raise GuardError("Telegram 节点代理失败: {}".format(detail)) from exc
        proxies = {"http": proxy_url, "https": proxy_url}
    elif mode == "api_proxy":
        base_url = str(config.get("api_base_url", "")).strip().rstrip("/")
    return base_url, proxies


def _safe_connection_endpoint(value):
    try:
        parsed = urllib.parse.urlsplit(str(value or ""))
        host = parsed.hostname or ""
        if ":" in host:
            host = "[{}]".format(host)
        if parsed.port:
            return "{}:{}".format(host, parsed.port)
        return host
    except ValueError:
        return "地址无效"


def telegram_connection_description(config):
    mode = str(config.get("connection_mode", "direct") or "direct").strip().lower()
    if mode == "socks5":
        return "SOCKS5 代理（{}）".format(
            _safe_connection_endpoint(config.get("proxy_url"))
        )
    if mode == "http":
        return "HTTP/HTTPS 代理（{}）".format(
            _safe_connection_endpoint(config.get("proxy_url"))
        )
    if mode == "node":
        try:
            return telegram_proxy.describe_node_link(config.get("node_url", ""))
        except telegram_proxy.ProxyError:
            return "节点代理（配置无效）"
    if mode == "api_proxy":
        return "Telegram API 反向代理（{}）".format(
            _safe_connection_endpoint(config.get("api_base_url"))
        )
    return "直连"


def append_telegram_connection_notice(telegram, text):
    mode = str(telegram.get("connection_mode", "direct") or "direct").strip().lower()
    text = str(text or "").rstrip()
    if mode == "direct":
        return text
    return "{}\n\nTelegram 连接：{}".format(
        text,
        telegram_connection_description(telegram),
    )


def _telegram_post(url, data, timeout, proxies):
    if REQUESTS_IMPORT_ERROR is not None:
        raise GuardError("Telegram HTTP 依赖未安装: {}".format(REQUESTS_IMPORT_ERROR))
    connection_key = (
        urllib.parse.urlsplit(url).scheme,
        urllib.parse.urlsplit(url).netloc,
        repr(proxies),
    )
    session = getattr(_TELEGRAM_LOCAL, "session", None)
    if getattr(_TELEGRAM_LOCAL, "connection_key", None) != connection_key:
        close_telegram_session()
        session = None
    if session is None:
        session = requests.Session()
        session.trust_env = False
        _TELEGRAM_LOCAL.session = session
        _TELEGRAM_LOCAL.connection_key = connection_key
    return session.post(url, data=data, timeout=timeout, proxies=proxies)


def close_telegram_session():
    session = getattr(_TELEGRAM_LOCAL, "session", None)
    if session is not None:
        try:
            session.close()
        finally:
            delattr(_TELEGRAM_LOCAL, "session")
    if hasattr(_TELEGRAM_LOCAL, "connection_key"):
        delattr(_TELEGRAM_LOCAL, "connection_key")


def telegram_api(config, method, data=None, request_timeout=None):
    token = str(config.get("bot_token", "")).strip()
    if not token:
        raise GuardError("Telegram Bot Token 未配置")
    timeout = max(
        3,
        int(
            request_timeout
            if request_timeout is not None
            else config.get("timeout_seconds", 12)
        ),
    )
    retries = max(1, min(5, int(config.get("retries", 3))))
    base_url, proxies = telegram_connection(config)
    url = "{}/bot{}/{}".format(base_url, token, method)
    secrets = telegram_secrets(config)
    body = ""
    for attempt in range(1, retries + 1):
        try:
            response = _telegram_post(url, data or {}, timeout, proxies)
            body = response.text
            if response.status_code >= 400:
                if response.status_code not in (429, 500, 502, 503, 504) or attempt >= retries:
                    raise GuardError(
                        "Telegram HTTP {}: {}".format(response.status_code, body[:300])
                    )
                delay = min(2 ** attempt, 8)
                if response.status_code == 429:
                    retry_after = None
                    try:
                        retry_after = response.headers.get("Retry-After")
                    except Exception:
                        pass
                    if not retry_after:
                        try:
                            retry_after = (
                                json.loads(body).get("parameters", {}).get(
                                    "retry_after"
                                )
                            )
                        except (AttributeError, TypeError, ValueError):
                            retry_after = None
                    try:
                        delay = max(1, min(60, int(float(retry_after))))
                    except (TypeError, ValueError):
                        pass
                time.sleep(delay)
                continue
            break
        except GuardError:
            raise
        except Exception as exc:
            if attempt >= retries:
                raise GuardError(
                    "Telegram 网络请求失败（已重试 {} 次）: {}".format(
                        retries, compact_error(exc, secrets=secrets)
                    )
                )
            time.sleep(min(2 ** attempt, 8))
    try:
        result = json.loads(body)
    except ValueError:
        raise GuardError("Telegram 返回了无效 JSON")
    if not result.get("ok"):
        raise GuardError("Telegram API 拒绝请求: {}".format(result.get("description", body[:300])))
    return result.get("result")


def split_message(text, limit=3900):
    chunks = []
    current = []
    current_size = 0
    for line in text.splitlines(True):
        if len(line) > limit:
            if current:
                chunks.append("".join(current).rstrip())
                current = []
                current_size = 0
            for offset in range(0, len(line), limit):
                chunks.append(line[offset:offset + limit].rstrip())
            continue
        if current and current_size + len(line) > limit:
            chunks.append("".join(current).rstrip())
            current = []
            current_size = 0
        current.append(line)
        current_size += len(line)
    if current:
        chunks.append("".join(current).rstrip())
    return chunks or [""]


def send_telegram_message(telegram, text):
    chat_id = str(telegram.get("chat_id", "")).strip()
    if not chat_id:
        raise GuardError("Telegram Chat ID 未配置")
    text = append_telegram_connection_notice(telegram, text)
    results = []
    for chunk in split_message(text):
        results.append(telegram_api(telegram, "sendMessage", {"chat_id": chat_id, "text": chunk}))
    return results


def _subscription_timestamp(telegram, field):
    try:
        return max(0.0, float(telegram.get(field, 0) or 0))
    except (TypeError, ValueError):
        return 0.0


def telegram_subscription_refresh_due(telegram, now=None):
    now = time.time() if now is None else float(now)
    if not str(telegram.get("subscription_url", "") or "").strip():
        return False
    last_refresh = _subscription_timestamp(telegram, "subscription_last_refresh_epoch")
    last_attempt = _subscription_timestamp(telegram, "subscription_last_attempt_epoch")
    return (
        now - last_refresh >= SUBSCRIPTION_REFRESH_SECONDS
        and now - last_attempt >= SUBSCRIPTION_RETRY_SECONDS
    )


def _subscription_node_reachable(
    telegram, node_url, force_ipv4=True, log_failure=True
):
    candidate = json.loads(json.dumps(telegram, ensure_ascii=False))
    candidate["node_url"] = node_url
    candidate["connection_mode"] = "node"
    candidate["timeout_seconds"] = min(
        8, max(3, int(candidate.get("timeout_seconds", 12)))
    )
    candidate["retries"] = 1
    try:
        validate_telegram_config(candidate)
        if force_ipv4:
            enable_ipv4_only()
        telegram_api(
            candidate,
            "getMe",
            request_timeout=int(candidate["timeout_seconds"]),
        )
        return True
    except Exception as exc:
        if log_failure:
            LOGGER.info(
                "Telegram subscription node check failed: %s",
                compact_error(exc, secrets=telegram_secrets(candidate)),
            )
        telegram_proxy.stop_node_proxy()
        return False


def refresh_telegram_subscription_if_due(now=None):
    """Refresh a saved subscription at most once per seven days.

    Network and node checks run outside the config lock. The subscription URL is
    checked again before saving so a concurrent settings update is never replaced.
    """
    now = time.time() if now is None else float(now)
    with config_lock():
        config = load_config()
        telegram = config.get("telegram", {})
        if not telegram_subscription_refresh_due(telegram, now):
            return {"attempted": False, "updated": False}
        subscription_url = str(telegram.get("subscription_url", "") or "").strip()
        telegram["subscription_last_attempt_epoch"] = now
        validate_config(config)
        atomic_write_json(CONFIG_FILE, config, mode=0o600)
        snapshot = json.loads(json.dumps(telegram, ensure_ascii=False))
        force_ipv4 = bool(config.get("force_ipv4", True))

    try:
        subscription_nodes = telegram_proxy.fetch_subscription_nodes(subscription_url)
    except Exception as exc:
        LOGGER.warning(
            "Telegram subscription refresh download failed: %s",
            compact_error(exc, secrets=telegram_secrets(snapshot)),
        )
        return {"attempted": True, "updated": False, "downloaded": False}

    selected_node = None
    failed_checks = 0
    for node_url in subscription_nodes:
        if _subscription_node_reachable(
            snapshot,
            node_url,
            force_ipv4,
            log_failure=failed_checks < SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT,
        ):
            selected_node = node_url
            break
        failed_checks += 1
    omitted_failures = max(
        0, failed_checks - SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT
    )
    if omitted_failures:
        LOGGER.info(
            "Telegram subscription node check failed for %d additional nodes; "
            "individual errors omitted",
            omitted_failures,
        )

    with config_lock():
        current_config = load_config()
        current = current_config.get("telegram", {})
        if str(current.get("subscription_url", "") or "").strip() != subscription_url:
            return {"attempted": True, "updated": False, "source_changed": True}
        set_telegram_subscription_nodes(current, subscription_url, subscription_nodes)
        current["subscription_last_attempt_epoch"] = now
        current["subscription_last_refresh_epoch"] = now
        if selected_node:
            current["node_url"] = selected_node
            current["connection_mode"] = "node"
        else:
            current["connection_mode"] = "direct"
            telegram_proxy.stop_node_proxy()
        current_config["telegram"] = current
        validate_config(current_config)
        atomic_write_json(CONFIG_FILE, current_config, mode=0o600)
        saved_telegram = json.loads(json.dumps(current, ensure_ascii=False))

    if selected_node:
        LOGGER.info(
            "Telegram subscription refreshed: %d nodes, selected one available node",
            len(subscription_nodes),
        )
        return {
            "attempted": True,
            "updated": True,
            "subscription_nodes": len(subscription_nodes),
            "selected": True,
        }

    notification_sent = False
    try:
        send_telegram_message(
            saved_telegram,
            "Telegram 节点订阅降级通知\n"
            "订阅刷新解析到 {} 个节点，但全部检测均无法连接 Telegram。\n"
            "已自动切换为直连；已保存节点未删除。".format(
                len(subscription_nodes)
            ),
        )
        notification_sent = True
    except Exception as exc:
        LOGGER.warning(
            "Telegram subscription fallback notification failed: %s",
            compact_error(exc, secrets=telegram_secrets(saved_telegram)),
        )
    return {
        "attempted": True,
        "updated": True,
        "subscription_nodes": len(subscription_nodes),
        "selected": False,
        "fallback_notification_sent": notification_sent,
    }


def test_telegram(telegram, latency_attempts=3, result_details=None):
    latency_attempts = max(1, min(5, int(latency_attempts)))
    bot = telegram_api(telegram, "getMe")
    latencies = []
    for _index in range(latency_attempts):
        started = time.perf_counter()
        bot = telegram_api(telegram, "getMe")
        latencies.append((time.perf_counter() - started) * 1000.0)
    latency_ms = sum(latencies) / len(latencies)
    username = bot.get("username", "unknown") if isinstance(bot, dict) else "unknown"
    now = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    message = "阿里云保活通知测试成功\n时间: {}\nBot: @{}".format(now, username)
    message += "\nTelegram 往返延迟: {:.0f} ms（{} 次平均）".format(
        latency_ms,
        latency_attempts,
    )
    send_telegram_message(telegram, message)
    if result_details is not None:
        result_details["latency_ms"] = latency_ms
        result_details["latency_attempts"] = latency_attempts
    return username


def wait_for_status(user, expected, timeout, poll_seconds):
    deadline = time.monotonic() + max(0, timeout)
    latest = None
    latest_error = None
    while time.monotonic() < deadline and not _STOP_EVENT.is_set():
        _STOP_EVENT.wait(max(1, poll_seconds))
        if _STOP_EVENT.is_set():
            break
        try:
            latest = query_instance_status(user)
            latest_error = None
            if latest == expected:
                return latest, None
        except Exception as exc:
            latest_error = compact_error(exc, secrets=(user.get("ak"), user.get("sk")))
    return latest, latest_error


def check_one(
    user,
    config,
    dry_run=False,
    now=None,
    scheduled_action=None,
    cdt_cycle_cache=None,
    ecs_cycle_cache=None,
    billing_state=None,
    billing_force_refresh=False,
):
    name = str(user.get("name") or user.get("instance_id") or "未命名")
    billing = get_billing_config(user)
    schedule = get_schedule_config(user)
    target = schedule_target(user, now) if schedule["enabled"] else None
    result = {
        "name": name,
        "instance_id": str(user.get("instance_id", "")),
        "traffic_gb": None,
        "limit_gb": float(user.get("traffic_limit_gb", 0) or 0),
        "status_before": None,
        "status_after": None,
        "billing_enabled": bool(billing.get("enabled", True)),
        "bill_amount": None,
        "bill_currency": None,
        "bill_symbol": str(billing.get("currency_symbol", "")),
        "bill_error": None,
        "bill_checked_at": None,
        "bill_from_cache": False,
        "action": "none",
        "action_performed": False,
        "level": "ok",
        "message": "",
        "errors": [],
        "paused": bool(user.get("paused", False)),
        "schedule_enabled": schedule["enabled"],
        "schedule_start_time": schedule["start_time"],
        "schedule_stop_time": schedule["stop_time"],
        "schedule_target": target,
        "schedule_event": scheduled_action,
    }
    if result["paused"]:
        result["level"] = "paused"
        result["message"] = "监控已暂停"
        LOGGER.info("[%s] 监控已暂停", name)
        return result

    user_secrets = (user.get("ak"), user.get("sk"))

    try:
        result["traffic_gb"] = query_cdt_traffic_gb_for_cycle(user, cdt_cycle_cache)
    except Exception as exc:
        message = "CDT 流量查询失败: {}".format(compact_error(exc, secrets=user_secrets))
        result["errors"].append(message)
        LOGGER.error("[%s] %s", name, message)

    try:
        if ecs_cycle_cache is None:
            status = query_instance_status(user)
        else:
            status, status_error = ecs_cycle_cache.get(
                ecs_status_cache_key(user),
                (None, GuardError("ECS 批量查询缺少实例结果")),
            )
            if status_error is not None:
                raise status_error
        result["status_before"] = status
        result["status_after"] = status
    except Exception as exc:
        message = "ECS 实例查询失败: {}".format(compact_error(exc, secrets=user_secrets))
        result["errors"].append(message)
        LOGGER.error("[%s] %s", name, message)

    core_error_count = len(result["errors"])
    if result["billing_enabled"]:
        try:
            cached_bill_error = None
            if billing_state is None:
                result["bill_amount"], result["bill_currency"] = query_instance_bill(user)
                result["bill_checked_at"] = (now or dt.datetime.now().astimezone()).isoformat(
                    timespec="seconds"
                )
            else:
                (
                    result["bill_amount"],
                    result["bill_currency"],
                    result["bill_checked_at"],
                    result["bill_from_cache"],
                    cached_bill_error,
                ) = query_instance_bill_cached(
                    user,
                    billing_state,
                    cache_seconds=int(
                        config.get(
                            "billing_cache_seconds",
                            DEFAULT_CONFIG["billing_cache_seconds"],
                        )
                    ),
                    now=now,
                    force_refresh=billing_force_refresh,
                )
            LOGGER.info(
                "[%s] 本月实例账单 %s%.2f (%s)%s",
                name,
                result["bill_symbol"],
                result["bill_amount"],
                result["bill_currency"],
                "（缓存）" if result["bill_from_cache"] else "",
            )
            if cached_bill_error is not None:
                result["bill_error"] = "BSS 账单刷新失败，继续使用缓存: {}".format(
                    compact_error(cached_bill_error, secrets=user_secrets)
                )
                if result["level"] == "ok":
                    result["level"] = "warning"
                LOGGER.warning("[%s] %s", name, result["bill_error"])
        except Exception as exc:
            result["bill_error"] = "BSS 账单查询失败: {}".format(
                compact_error(exc, secrets=user_secrets)
            )
            result["errors"].append(result["bill_error"])
            LOGGER.error("[%s] %s", name, result["bill_error"])

    status = result["status_before"]
    actions_enabled = bool(user.get("actions_enabled", True))
    wait_seconds = max(0, int(config.get("start_wait_seconds", 90)))
    stop_wait_seconds = max(0, int(config.get("stop_wait_seconds", 45)))
    poll_seconds = max(1, int(config.get("start_poll_seconds", 5)))

    # A planned shutdown only depends on a readable ECS state. CDT or BSS
    # failures remain visible, but they must not leave an instance running.
    if target == "stopped" and status is not None:
        if status == "Running":
            result["action"] = "schedule_stop"
            if dry_run:
                result["level"] = "action"
                result["message"] = "演练：当前处于计划关机时段，应停止实例"
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = "当前处于计划关机时段，但自动操作未启用"
            else:
                try:
                    stop_instance(user, get_stop_mode(user, config))
                    result["action_performed"] = True
                    LOGGER.info("[%s] 已提交定时关机请求", name)
                    latest, poll_error = wait_for_status(
                        user, "Stopped", stop_wait_seconds, poll_seconds
                    )
                    if latest:
                        result["status_after"] = latest
                    if latest == "Stopped":
                        result["level"] = "action"
                        result["message"] = "定时关机已执行并确认实例停止"
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交定时关机，状态复查失败: {}".format(
                            poll_error
                        )
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交定时关机，等待 {} 秒后状态为 {}".format(
                            stop_wait_seconds, latest or "Unknown"
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "定时关机失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        elif status == "Stopped":
            result["message"] = "当前处于计划关机时段，实例保持关机"
        else:
            result["level"] = "warning"
            result["message"] = "当前处于计划关机时段，实例状态为 {}，本轮不重复操作".format(
                status
            )
        if result["errors"]:
            result["level"] = "error"
        LOGGER.info("[%s] 计划关机时段，状态 %s，结果: %s", name, status, result["message"])
        return result

    if core_error_count:
        result["level"] = "error"
        result["message"] = "CDT 或 ECS 核心查询失败，本轮未执行开关机"
        return result

    traffic = result["traffic_gb"]
    limit = result["limit_gb"]

    if traffic < limit:
        if status == "Running":
            if scheduled_action == "start":
                result["message"] = "已进入计划运行时段，实例正在运行"
            else:
                result["message"] = "流量安全，实例运行正常"
        elif status == "Stopped":
            result["action"] = "schedule_start" if scheduled_action == "start" else "start"
            if dry_run:
                result["level"] = "action"
                result["message"] = (
                    "演练：当前处于计划运行时段，应启动实例"
                    if schedule["enabled"]
                    else "演练：应启动实例"
                )
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = (
                    "当前处于计划运行时段，但自动操作未启用"
                    if schedule["enabled"]
                    else "流量安全但实例已停止，自动操作未启用"
                )
            else:
                try:
                    start_instance(user)
                    result["action_performed"] = True
                    LOGGER.info(
                        "[%s] 已提交%s启动请求",
                        name,
                        "定时" if scheduled_action == "start" else "保活",
                    )
                    latest, poll_error = wait_for_status(user, "Running", wait_seconds, poll_seconds)
                    if latest:
                        result["status_after"] = latest
                    if latest == "Running":
                        result["level"] = "action"
                        result["message"] = (
                            "定时开机已执行并确认实例运行"
                            if scheduled_action == "start"
                            else "已启动并确认实例运行"
                        )
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交{}启动请求，状态复查失败: {}".format(
                            "定时" if scheduled_action == "start" else "保活",
                            poll_error,
                        )
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交{}启动请求，等待 {} 秒后状态为 {}".format(
                            "定时" if scheduled_action == "start" else "保活",
                            wait_seconds,
                            latest or "Unknown",
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "启动实例失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        else:
            result["level"] = "warning"
            result["message"] = "流量安全，实例处于过渡状态 {}，本轮不操作".format(status)
    else:
        if status == "Running":
            result["action"] = "stop"
            if dry_run:
                result["level"] = "action"
                result["message"] = "演练：流量达到阈值，应停止实例"
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = "流量达到阈值，但自动操作未启用"
            else:
                try:
                    stop_instance(user, get_stop_mode(user, config))
                    result["action_performed"] = True
                    LOGGER.warning("[%s] 流量达到阈值，已提交停止请求", name)
                    latest, poll_error = wait_for_status(user, "Stopped", stop_wait_seconds, poll_seconds)
                    if latest:
                        result["status_after"] = latest
                    if latest == "Stopped":
                        result["level"] = "action"
                        result["message"] = "流量达到阈值，已停止并确认实例关机"
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交停止请求，状态复查失败: {}".format(poll_error)
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交停止请求，等待 {} 秒后状态为 {}".format(
                            stop_wait_seconds, latest or "Unknown"
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "停止实例失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        elif status == "Stopped":
            result["level"] = "warning"
            result["message"] = "流量达到阈值，实例保持关机"
        else:
            result["level"] = "warning"
            result["message"] = "流量达到阈值，实例状态为 {}，本轮不重复操作".format(status)

    if result["errors"]:
        result["level"] = "error"

    LOGGER.info(
        "[%s] 流量 %.2f/%.2f GB，状态 %s，结果: %s",
        name,
        traffic,
        limit,
        status,
        result["message"],
    )
    return result


def level_icon(level):
    return {
        "ok": "[OK]",
        "action": "[ACTION]",
        "warning": "[WARN]",
        "error": "[ERROR]",
        "paused": "[PAUSED]",
    }.get(level, "[INFO]")


def build_summary(results, started_at, duration, dry_run=False):
    error_count = sum(1 for item in results if item["level"] == "error")
    action_count = sum(1 for item in results if item.get("action_performed", False))
    warning_count = sum(1 for item in results if item["level"] == "warning")
    title = "阿里云保活检测完成"
    if dry_run:
        title += "（演练）"
    lines = [
        title,
        "时间: {}".format(started_at.strftime("%Y-%m-%d %H:%M:%S")),
        "汇总: {} 个实例，{} 个动作，{} 个警告，{} 个错误".format(
            len(results), action_count, warning_count, error_count
        ),
        "",
    ]
    for item in results:
        lines.append("{} {} ({})".format(level_icon(item["level"]), item["name"], item["instance_id"]))
        if item["paused"]:
            lines.append("  结果: {}".format(item["message"]))
            continue
        if item.get("schedule_enabled"):
            target_label = "运行" if item.get("schedule_target") == "running" else "关机"
            lines.append(
                "  计划: {} 开机 / {} 关机（当前{}时段）".format(
                    item.get("schedule_start_time"),
                    item.get("schedule_stop_time"),
                    target_label,
                )
            )
        if item["traffic_gb"] is None:
            lines.append("  流量: 查询失败（阈值 {:.2f} GB）".format(item["limit_gb"]))
        else:
            lines.append("  流量: {:.2f} / {:.2f} GB".format(item["traffic_gb"], item["limit_gb"]))
        status = item["status_before"] or "查询失败"
        if item["status_after"] and item["status_after"] != item["status_before"]:
            status = "{} -> {}".format(status, item["status_after"])
        lines.append("  ECS: {}".format(status))
        if item.get("billing_enabled", True):
            if item.get("bill_error") and item.get("bill_amount") is not None:
                currency = str(item.get("bill_currency") or "")
                symbol = item.get("bill_symbol") or {"CNY": "¥", "USD": "$"}.get(
                    currency, ""
                )
                lines.append(
                    "  账单: {}{:.2f} ({}, 缓存；刷新失败)".format(
                        symbol, item["bill_amount"], currency or "未知币种"
                    )
                )
            elif item.get("bill_error"):
                lines.append("  账单: 查询失败")
            elif item.get("bill_amount") is not None:
                currency = str(item.get("bill_currency") or "")
                symbol = item.get("bill_symbol") or {"CNY": "¥", "USD": "$"}.get(currency, "")
                if currency == "CNY":
                    symbol = "¥"
                elif currency == "USD":
                    symbol = "$"
                lines.append("  账单: {}{:.2f} ({})".format(symbol, item["bill_amount"], currency or "未知币种"))
            else:
                lines.append("  账单: 无数据")
        else:
            lines.append("  账单: 已关闭")
        lines.append("  结果: {}".format(item["message"]))
        for error in item.get("errors", []):
            if error != item["message"]:
                lines.append("  错误: {}".format(error))
    lines.extend(["", "耗时: {}".format(format_duration(duration))])
    if float(duration or 0) >= 600:
        lines.append("提示: 本轮耗时较长，请检查阿里云 API 出口网络、代理和 SDK 重试配置")
    return "\n".join(lines), error_count, action_count, warning_count


def should_notify(config, results, previous_state):
    mode = config.get("notification_mode", "always")
    if mode == "always":
        return True
    if any(item["level"] == "error" for item in results):
        return True
    if mode == "errors":
        return False
    if any(
        item["action"] != "none"
        or item["level"] == "warning"
        or item.get("schedule_event")
        for item in results
    ):
        return True
    previous = previous_state.get("instances", {})
    if not isinstance(previous, dict):
        previous = {}
    for item in results:
        old = previous.get(item["instance_id"], {})
        if old.get("status_after") and old.get("status_after") != item.get("status_after"):
            return True
    return False


def update_state(
    state,
    results,
    started_at,
    duration,
    summary,
    error_count,
    notify_error=None,
    dry_run=False,
):
    state["last_cycle_started_at"] = started_at.isoformat(timespec="seconds")
    state["last_cycle_finished_at"] = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    state["last_cycle_duration_seconds"] = round(duration, 3)
    state["last_cycle_error_count"] = error_count
    state["last_cycle_ok"] = error_count == 0
    state["last_summary"] = summary
    state["cycle_count"] = int(state.get("cycle_count", 0)) + 1
    state["telegram_error"] = notify_error
    if not dry_run:
        state["last_cycle_epoch"] = started_at.timestamp()
        state["cdt_month_checked"] = cdt_month_key(started_at)
    if not isinstance(state.get("instances"), dict):
        state["instances"] = {}
    for item in results:
        previous_instance = state["instances"].get(item["instance_id"], {})
        instance_state = {
            "name": item["name"],
            "traffic_gb": item["traffic_gb"],
            "limit_gb": item["limit_gb"],
            "status_after": item["status_after"],
            "bill_amount": item.get("bill_amount"),
            "bill_currency": item.get("bill_currency"),
            "bill_error": item.get("bill_error"),
            "bill_checked_at": item.get("bill_checked_at"),
            "bill_from_cache": bool(item.get("bill_from_cache", False)),
            "level": item["level"],
            "message": item["message"],
            "checked_at": started_at.isoformat(timespec="seconds"),
        }
        if not dry_run and not item.get("paused"):
            instance_state["schedule_signature"] = (
                "{}|{}".format(
                    item.get("schedule_start_time"), item.get("schedule_stop_time")
                )
                if item.get("schedule_enabled")
                else "disabled"
            )
            instance_state["schedule_target"] = item.get("schedule_target")
        else:
            for field in ("schedule_signature", "schedule_target"):
                if field in previous_instance:
                    instance_state[field] = previous_instance[field]
        state["instances"][item["instance_id"]] = instance_state
    if not dry_run:
        history = state.get("history")
        if not isinstance(history, list):
            history = []
        history.append(
            {
                "at": started_at.isoformat(timespec="seconds"),
                "instances": {
                    item["instance_id"]: {
                        "traffic_gb": item.get("traffic_gb"),
                        "status": item.get("status_after"),
                        "status_before": item.get("status_before"),
                        "status_after": item.get("status_after"),
                        "bill_amount": item.get("bill_amount"),
                        "action": item.get("action", "none"),
                        "action_performed": bool(item.get("action_performed", False)),
                        "message": item.get("message", ""),
                        "level": item.get("level", "unknown"),
                    }
                    for item in results
                },
            }
        )
        state["history"] = history[-576:]


@contextlib.contextmanager
def cycle_lock():
    thread_locked = _CYCLE_THREAD_LOCK.acquire(False)
    if not thread_locked:
        yield False
        return
    handle = None
    locked = True
    try:
        LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
        handle = LOCK_FILE.open("a+")
        if fcntl is not None:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                locked = False
        yield locked
    finally:
        if handle is not None and locked and fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        if handle is not None:
            handle.close()
        _CYCLE_THREAD_LOCK.release()


def run_cycle(dry_run=False, no_notify=False, started_at=None):
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    started_at = started_at or dt.datetime.now().astimezone()
    monotonic_start = time.monotonic()
    previous_state = load_state()
    previous_instances = previous_state.get("instances", {})
    if not isinstance(previous_instances, dict):
        previous_instances = {}
    results = []
    cdt_cycle_cache = {}
    ecs_cycle_cache = prefetch_instance_statuses(config.get("users", []))
    billing_state = previous_state
    for user in config.get("users", []):
        if _STOP_EVENT.is_set():
            break
        instance_id = str(user.get("instance_id", ""))
        transition = schedule_transition(
            user, previous_instances.get(instance_id, {}), started_at
        )
        result = check_one(
            user,
            config,
            dry_run=dry_run,
            now=started_at,
            scheduled_action=transition,
            cdt_cycle_cache=cdt_cycle_cache,
            ecs_cycle_cache=ecs_cycle_cache,
            billing_state=billing_state,
            billing_force_refresh=False,
        )
        results.append(result)
        write_instance_log(user, result, dry_run=dry_run)
    duration = time.monotonic() - monotonic_start
    summary, error_count, action_count, warning_count = build_summary(
        results, started_at, duration, dry_run=dry_run
    )
    print(summary)
    notify_error = None
    if not no_notify and should_notify(config, results, previous_state):
        telegram = config.get("telegram", {})
        try:
            send_telegram_message(telegram, summary)
            LOGGER.info("Telegram 本轮汇总通知发送成功")
        except Exception as exc:
            notify_error = compact_error(exc, secrets=telegram_secrets(telegram))
            LOGGER.error("Telegram 本轮汇总通知发送失败: %s", notify_error)
    update_state(
        previous_state,
        results,
        started_at,
        duration,
        summary,
        error_count,
        notify_error,
        dry_run=dry_run,
    )
    save_state(previous_state)
    if not dry_run:
        write_heartbeat(
            "cycle_error" if error_count else "cycle_ok",
            "{} 个错误".format(error_count) if error_count else "检测完成",
        )
    # ``no_notify`` only suppresses outbound messages; the scheduling round
    # must still run, otherwise a Bot ``/check`` or ``run --no-notify`` would
    # silently skip every DNS/switch decision. The cycle lock is already held
    # here, so call the panel layer directly instead of re-entering the lock.
    try:
        run_cdt_round_locked(
            config,
            started_at=started_at,
            dry_run=dry_run,
            notify_events=not no_notify,
            force=True,
        )
    except Exception as exc:
        LOGGER.error(
            "CDT 流量调度本轮失败: %s",
            compact_error(exc, secrets=telegram_secrets(config.get("telegram", {}))),
        )
    return 1 if error_count else 0


def cdt_configured(config):
    try:
        return bool(cdt_engine.cdt_config(config).get("enabled"))
    except Exception:
        return False


def reconcile_account_sites(config, state):
    """用阿里云自报的站点纠正配置，返回是否有改动。

    账号属于中国站还是国际站，阿里云自己最清楚：QueryAccountBalance 只在该
    账号所属站点的域名下成功，跨站返回 AuthSiteFail。旧版本给实例写死过默认
    站点，于是出现「国际站 / $1.11 USD」配一个中国站 CNY 账户的显示。

    每轮刷新都会把实测结果记进 state["cdt"]["native_site"]，这里把它落回配置，
    让下一轮 load_config 的合并不会再被旧值覆盖。
    """
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        return False
    cdt_state = state.get("cdt") if isinstance(state, dict) else None
    native = cdt_state.get("native_site") if isinstance(cdt_state, dict) else None
    if not isinstance(native, dict) or not native:
        return False
    by_instance = {}
    for user in config.get("users") or []:
        if isinstance(user, dict):
            key = str(user.get("instance_id") or "").strip()
            if key:
                by_instance[key] = user
    changed = False
    for account in accounts:
        if not isinstance(account, dict):
            continue
        instance_id = str(account.get("instance_id") or "").strip()
        key = cdt_panel._credential_key(account)
        entry = native.get(key)
        if not instance_id or not isinstance(entry, dict):
            continue
        site = site_key(entry.get("site"))
        if not site:
            continue
        if site_key(account.get("site")) != site:
            account["site"] = site
            changed = True
        user = by_instance.get(instance_id)
        if not isinstance(user, dict):
            continue
        # users 侧的顶层 site 也必须跟上：刷新阶段只改了 accounts，若这里不补，
        # 下一次 load_config 的合并会拿旧的 users.site 把 accounts 改回去。
        if site_key(user.get("site")) != site:
            user["site"] = site
            changed = True
        billing = user.get("billing")
        if not isinstance(billing, dict):
            billing = dict(DEFAULT_BILLING)
            user["billing"] = billing
        # 只改预设账单；自定义端点（site=custom）保留，避免覆盖手工配置。
        if site_key(billing.get("site")) is None:
            continue
        preset = SITE_BILLING_PRESETS[site]
        for field in ("site", "endpoint", "region", "currency_code", "currency_symbol"):
            if billing.get(field) != preset[field]:
                billing[field] = preset[field]
                changed = True
    return changed


def cdt_event_notifier(config):
    """Build the ``notify(event, title, body)`` callback used by the engine."""
    telegram = config.get("telegram", {})
    cdt = cdt_engine.cdt_config(config)
    enabled_events = {
        "threshold_alarm": bool(cdt.get("notify_threshold_alarm", True)),
        "group_change": bool(cdt.get("notify_group_change", True)),
        "eip_replace": bool(cdt.get("notify_eip_replace", True)),
    }

    def notify(event, title, body):
        if not enabled_events.get(event, True):
            return
        text = notify_templates.event_message(event, title, body)
        try:
            send_telegram_message(telegram, text)
        except Exception as exc:
            LOGGER.warning(
                "CDT 事件通知发送失败（%s）: %s",
                event,
                compact_error(exc, secrets=telegram_secrets(telegram)),
            )

    return notify


def cdt_interval_due(config, state, now=None, force=False):
    """Respect ``check_interval_minutes`` for the scheduling round.

    The scheduler ticks on the instance interval (often 60s), while the flow
    layer may only want to re-read accounts every N minutes. Manual runs pass
    ``force=True``.
    """
    if force:
        return True
    cdt = cdt_engine.cdt_config(config)
    minutes = max(1, int(cdt.get("check_interval_minutes") or 5))
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    last = str(cdt_state.get("last_refresh_at") or "")
    if not last:
        return True
    try:
        previous = dt.datetime.fromisoformat(last)
    except (TypeError, ValueError):
        return True
    now = now or dt.datetime.now().astimezone()
    if previous.tzinfo is None:
        previous = previous.replace(tzinfo=now.tzinfo)
    return (now - previous).total_seconds() >= minutes * 60


def run_cdt_round(config=None, started_at=None, dry_run=False, notify_events=True, force=False):
    """Refresh accounts, reconcile groups, execute actions, sync DDNS.

    This is the single place that takes the cycle lock for flow scheduling, so
    callers (web, bot, CLI) must not wrap it again.

    Refreshing is *not* gated on ``cdt.enabled``: reading traffic, status and
    the public IP is what the panel displays, and a user who has not opted
    into automatic switching still needs to see it. Only the switch/DNS work
    is skipped when scheduling is off.
    """
    config = config or load_config()
    with cycle_lock() as locked:
        if not locked:
            LOGGER.info("已有检测正在运行，本轮 CDT 调度跳过")
            return None
        return run_cdt_round_locked(
            config,
            started_at=started_at,
            dry_run=dry_run,
            notify_events=notify_events,
            force=force,
        )


def run_cdt_round_locked(config=None, started_at=None, dry_run=False, notify_events=True, force=False):
    """Scheduling body; the caller must already hold the cycle lock."""
    config = config or load_config()
    state = load_state()
    now = started_at or dt.datetime.now().astimezone()
    if not cdt_interval_due(config, state, now, force=force):
        return None
    notify = cdt_event_notifier(config) if notify_events else None
    result = cdt_panel.run_round(config, state, now=now, notify=notify, dry_run=dry_run)
    if not dry_run:
        with config_lock():
            current = load_config()
            current["accounts"] = config.get("accounts", current.get("accounts", []))
            current["groups"] = config.get("groups", current.get("groups", []))
            current["domains"] = config.get("domains", current.get("domains", []))
            # 刷新实测出的真实站点要落回配置，否则下一轮合并又读回旧值。
            # 纠正后以 accounts 为准重同步：刚写入的 site 才是实测事实，不能让
            # billing 里的旧预设反过来把它改回去。
            if reconcile_account_sites(current, state):
                sync_account_views(current, source="accounts", override_custom=False)
            # Only a real scheduling pass stamps the plan time; a refresh-only
            # round (scheduling disabled) must not look like it planned.
            if result and result.get("enabled"):
                current["cdt_last_planned_at"] = now.isoformat(timespec="seconds")
            atomic_write_json(CONFIG_FILE, current, mode=0o600)
        save_state(state)
    if result and result.get("summary"):
        LOGGER.info("CDT 调度%s: %s", "演练" if dry_run else "", result["summary"])
    if result and result.get("execution") and (dry_run or notify_events):
        if dry_run:
            planned = (result.get("plan") or {}).get("actions") or []
            if planned:
                LOGGER.info("CDT 演练计划 %s 条动作", len(planned))
        failed = result["execution"].get("failed") or []
        if failed:
            LOGGER.warning("CDT 调度有 %s 个动作失败", len(failed))
    if not dry_run:
        send_daily_report_if_due(config, now)
    return result


def send_daily_report_if_due(config=None, now=None):
    config = config or load_config()
    cdt = cdt_engine.cdt_config(config)
    if not cdt.get("daily_report_enabled", True):
        return None
    telegram = config.get("telegram", {})
    # Without a token/chat id every round would log the same failure; let the
    # operator see it once per day instead of once per cycle.
    if not str(telegram.get("bot_token") or "").strip() or not str(
        telegram.get("chat_id") or ""
    ).strip():
        return None
    now = now or dt.datetime.now().astimezone()
    today = now.strftime("%Y-%m-%d")
    state = load_state()
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    if cdt_state.get("daily_report_date") == today:
        return None
    hour, minute = cdt_engine.parse_hhmm(cdt.get("daily_report_time") or "00:00")
    if now.hour * 60 + now.minute < hour * 60 + minute:
        return None
    try:
        chunks = cdt_panel.daily_report_chunks(config, now=now, state=state)
    except Exception as exc:
        LOGGER.error("CDT 日报生成失败: %s", compact_error(exc))
        return None
    if not chunks:
        return None
    for chunk in chunks:
        try:
            send_telegram_message(telegram, chunk["text"])
        except Exception as exc:
            LOGGER.warning("CDT 日报发送失败: %s", compact_error(exc))
            return None
    cdt_state["daily_report_date"] = today
    state["cdt"] = cdt_state
    save_state(state)
    return len(chunks)


def replace_instance_eip(config, account_id, dry_run=False):
    """Swap one instance EIP and persist the new IP. Used by web/Bot/CLI."""
    config = config or load_config()
    accounts = cdt_panel.configured_accounts(config)
    target = None
    for account in accounts:
        if str(account.get("id")) == str(account_id) or str(
            account.get("instance_id")
        ) == str(account_id):
            target = account
            break
    if target is None:
        raise cdt_panel.CdtPanelError("实例不存在: {}".format(account_id))
    if dry_run:
        current = cdt_panel.client_for(target).describe_eip_for_instance(
            str(target.get("instance_id") or "")
        )
        return {"dry_run": True, "instance": target.get("name"), "current_eip": current}
    result = cdt_panel.replace_eip(target, config, notify=cdt_event_notifier(config))
    with config_lock():
        current = load_config()
        for entry in current.get("accounts") or []:
            if str(entry.get("id")) == str(target.get("id")):
                entry["public_ip"] = result["new_ip"]
        current["domains"] = config.get("domains", current.get("domains", []))
        atomic_write_json(CONFIG_FILE, current, mode=0o600)
    return result


def refresh_billing_cache(started_at=None):
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    started_at = started_at or dt.datetime.now().astimezone()
    state = load_state()
    results = []
    for user in config.get("users", []):
        billing = get_billing_config(user)
        item = {
            "name": str(user.get("name") or user.get("instance_id") or "未命名"),
            "instance_id": str(user.get("instance_id", "") or ""),
            "enabled": bool(billing.get("enabled", True)),
            "ok": True,
            "amount": None,
            "currency": None,
            "checked_at": None,
            "from_cache": False,
            "error": None,
            "skipped": False,
        }
        if not item["enabled"] or user.get("paused"):
            item["skipped"] = True
            results.append(item)
            continue
        try:
            (
                item["amount"],
                item["currency"],
                item["checked_at"],
                item["from_cache"],
                refresh_error,
            ) = query_instance_bill_cached(
                user,
                state,
                cache_seconds=int(
                    config.get(
                        "billing_cache_seconds", DEFAULT_CONFIG["billing_cache_seconds"]
                    )
                ),
                now=started_at,
                force_refresh=True,
            )
            if refresh_error is not None:
                raise refresh_error
        except Exception as exc:
            item["ok"] = False
            item["error"] = compact_error(
                exc, secrets=(user.get("ak"), user.get("sk"))
            )
        if not isinstance(state.get("instances"), dict):
            state["instances"] = {}
        current = state["instances"].get(item["instance_id"], {})
        if not isinstance(current, dict):
            current = {}
        current.update(
            {
                "name": item["name"],
                "bill_amount": item["amount"],
                "bill_currency": item["currency"],
                "bill_checked_at": item["checked_at"],
                "bill_from_cache": item["from_cache"],
                "bill_error": (
                    "BSS 账单刷新失败，继续使用缓存: {}".format(item["error"])
                    if item["error"] and item["amount"] is not None
                    else (
                        "BSS 账单查询失败: {}".format(item["error"])
                        if item["error"]
                        else None
                    )
                ),
            }
        )
        state["instances"][item["instance_id"]] = current
        results.append(item)
    save_state(state)
    return {
        "ok": all(item["ok"] for item in results),
        "at": started_at.isoformat(timespec="seconds"),
        "refreshed": sum(
            1 for item in results if not item["skipped"] and item["ok"]
        ),
        "failed": sum(1 for item in results if not item["ok"]),
        "items": results,
    }


def is_due(config, state, now=None):
    now = now or time.time()
    last = state.get("last_cycle_epoch")
    if last is None:
        finished = state.get("last_cycle_finished_at")
        if finished:
            try:
                last = dt.datetime.fromisoformat(finished).timestamp()
            except (TypeError, ValueError):
                last = None
    if last is None:
        return True
    return now - float(last) >= int(config["interval_seconds"])


def cdt_month_key(now=None):
    now = now or dt.datetime.now().astimezone()
    if now.tzinfo is None:
        now = now.replace(tzinfo=CDT_TIMEZONE)
    return now.astimezone(CDT_TIMEZONE).strftime("%Y-%m")


def next_cdt_reset_at(now=None):
    now = now or dt.datetime.now().astimezone()
    if now.tzinfo is None:
        now = now.replace(tzinfo=CDT_TIMEZONE)
    now = now.astimezone(CDT_TIMEZONE)
    if now.month == 12:
        return dt.datetime(now.year + 1, 1, 1, tzinfo=CDT_TIMEZONE)
    return dt.datetime(now.year, now.month + 1, 1, tzinfo=CDT_TIMEZONE)


def cdt_monthly_reset_due(state, now=None):
    now = now or dt.datetime.now().astimezone()
    current_month = cdt_month_key(now)
    checked_month = str(state.get("cdt_month_checked", "") or "")
    if checked_month:
        return checked_month != current_month

    previous = state.get("last_cycle_started_at") or state.get(
        "last_cycle_finished_at"
    )
    if previous:
        try:
            return cdt_month_key(dt.datetime.fromisoformat(str(previous))) != current_month
        except (TypeError, ValueError):
            pass

    last_epoch = state.get("last_cycle_epoch")
    if last_epoch is not None:
        try:
            previous = dt.datetime.fromtimestamp(float(last_epoch), tz=dt.timezone.utc)
            return cdt_month_key(previous) != current_month
        except (TypeError, ValueError, OverflowError):
            pass
    return False


def run_scheduled():
    if (APP_DIR / "disabled").exists():
        return 0
    config = load_config()
    now = dt.datetime.now().astimezone()
    result = 0
    with cycle_lock() as locked:
        if not locked:
            LOGGER.info("已有检测正在运行，本次计划任务跳过")
        else:
            write_heartbeat("scheduled", "计划任务已唤醒")
            try:
                if telegram_subscription_refresh_due(
                    config.get("telegram", {}), now.timestamp()
                ):
                    refresh_telegram_subscription_if_due(now.timestamp())
                    config = load_config()
            except Exception as exc:
                LOGGER.error(
                    "Telegram 订阅自动刷新失败: %s",
                    compact_error(
                        exc, secrets=telegram_secrets(config.get("telegram", {}))
                    ),
                )
            state = load_state()
            if (
                is_due(config, state, now.timestamp())
                or has_due_schedule(config, state, now)
                or cdt_monthly_reset_due(state, now)
            ):
                result = run_cycle(started_at=now)
    run_s3_backup_if_due(config, now)
    return result


def scheduler_wait_seconds(config, state, now=None):
    now = time.time() if now is None else float(now)
    last = state.get("last_cycle_epoch")
    if last is None:
        regular_wait = 60.0
    else:
        regular_wait = max(1.0, int(config["interval_seconds"]) - (now - float(last)))
    minute_wait = 60.05 - (now % 60.0)
    return max(1.0, min(regular_wait, minute_wait))


def s3_backup_secrets(config):
    backup = config.get("s3_backup", {}) if isinstance(config, dict) else {}
    return tuple(
        str(backup.get(field, "") or "")
        for field in (
            "access_key_id",
            "secret_access_key",
            "session_token",
            "backup_password",
        )
        if str(backup.get(field, "") or "")
    )


def run_s3_backup_if_due(config, now=None):
    backup = config.get("s3_backup", {})
    if not isinstance(backup, dict) or not backup.get("enabled", False):
        return None
    now = now or dt.datetime.now().astimezone()
    secrets = s3_backup_secrets(config)
    heartbeat_stop = threading.Event()

    def refresh_backup_heartbeat():
        while not heartbeat_stop.wait(30):
            try:
                write_heartbeat("s3_backup", "S3 加密备份正在上传")
            except Exception:
                pass

    write_heartbeat("s3_backup", "检查 S3 自动备份计划")
    heartbeat_thread = threading.Thread(
        target=refresh_backup_heartbeat,
        name="aliyun-guard-s3-heartbeat",
        daemon=True,
    )
    heartbeat_thread.start()
    try:
        try:
            result = s3_backup.run_if_due(backup, CONFIG_FILE.parent, now=now)
        except Exception as exc:
            result = {"ok": False, "error": compact_error(exc, secrets=secrets)}
    finally:
        heartbeat_stop.set()
        heartbeat_thread.join(timeout=2)
        write_heartbeat("daemon_running", "S3 自动备份检查完成")
    if result is None or result.get("skipped"):
        return result
    mode = str(backup.get("notification_mode", "errors"))
    if result.get("ok"):
        LOGGER.info(
            "S3 自动备份成功: %s，清理 %s 份旧备份",
            result.get("key"),
            len(result.get("deleted", [])),
        )
        should_send = mode == "always"
        text = (
            "Aliyun Guard S3 自动备份成功\n"
            "时间: {}\n"
            "Bucket: {}\n"
            "对象: {}\n"
            "大小: {:.2f} MiB\n"
            "清理旧备份: {} 份"
        ).format(
            now.strftime("%Y-%m-%d %H:%M:%S"),
            result.get("bucket", ""),
            result.get("key", ""),
            float(result.get("size", 0)) / 1048576,
            len(result.get("deleted", [])),
        )
    else:
        LOGGER.error("S3 自动备份失败: %s", result.get("error", "未知错误"))
        should_send = mode in ("always", "errors")
        text = (
            "Aliyun Guard S3 自动备份失败\n"
            "时间: {}\n"
            "错误: {}"
        ).format(
            now.strftime("%Y-%m-%d %H:%M:%S"),
            compact_error(result.get("error", "未知错误"), secrets=secrets),
        )
    if should_send:
        try:
            send_telegram_message(config.get("telegram", {}), text)
        except Exception as exc:
            LOGGER.error(
                "S3 备份结果 Telegram 通知失败: %s",
                compact_error(
                    exc,
                    secrets=telegram_secrets(config.get("telegram", {})) + secrets,
                ),
            )
    return result


def handle_stop(signum, frame):
    del signum, frame
    _STOP_EVENT.set()


def run_daemon():
    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    if config.get("notify_on_daemon_start", False):
        telegram = config.get("telegram", {})
        try:
            send_telegram_message(
                telegram,
                "阿里云保活服务已启动\n时间: {}".format(dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
            )
        except Exception as exc:
            LOGGER.error(
                "启动通知发送失败: %s",
                compact_error(exc, secrets=telegram_secrets(telegram)),
            )
    web_server = None
    try:
        import web_panel

        web_server = web_panel.start_background(sys.modules[__name__], config)
    except Exception as exc:
        LOGGER.error("网页控制面板启动失败，保活服务继续运行: %s", compact_error(exc))
    telegram_control_service = None
    try:
        import telegram_control

        telegram_control_service = telegram_control.start_background(sys.modules[__name__])
    except Exception as exc:
        LOGGER.error("Telegram Bot 控制启动失败，保活服务继续运行: %s", compact_error(exc))
    LOGGER.info("保活服务已启动")
    write_heartbeat("daemon_started", "后台服务已启动")
    first_cycle = True
    while not _STOP_EVENT.is_set():
        write_heartbeat("daemon_running", "调度循环正常")
        now = dt.datetime.now().astimezone()
        with cycle_lock() as locked:
            if locked:
                try:
                    config = load_config()
                    state = load_state()
                    now = dt.datetime.now().astimezone()
                    if telegram_subscription_refresh_due(
                        config.get("telegram", {}), now.timestamp()
                    ):
                        refresh_telegram_subscription_if_due(now.timestamp())
                        config = load_config()
                    if (
                        first_cycle
                        or is_due(config, state, now.timestamp())
                        or has_due_schedule(config, state, now)
                        or cdt_monthly_reset_due(state, now)
                    ):
                        run_cycle(started_at=now)
                except Exception as exc:
                    LOGGER.exception(
                        "本轮检测发生未处理错误: %s",
                        compact_error(
                            exc,
                            secrets=telegram_secrets(config.get("telegram", {})),
                        ),
                    )
            else:
                LOGGER.warning("已有检测正在运行，本轮跳过")
        try:
            run_s3_backup_if_due(config, now)
        except Exception as exc:
            LOGGER.error("S3 自动备份调度失败: %s", compact_error(exc))
        first_cycle = False
        try:
            config = load_config()
            state = load_state()
            remaining = scheduler_wait_seconds(config, state)
        except Exception:
            remaining = 60
        _STOP_EVENT.wait(remaining)
    if web_server is not None:
        web_server.shutdown()
        web_server.server_close()
    if telegram_control_service is not None:
        telegram_control_service.shutdown()
    LOGGER.info("保活服务已停止")
    return 0


def show_status():
    try:
        config = load_config()
    except Exception as exc:
        print("配置状态: 错误 - {}".format(exc))
        return 1
    state = load_state()
    print("配置状态: 正常")
    print("实例数量: {}".format(len(config.get("users", []))))
    telegram = config.get("telegram", {})
    control_enabled = bool(telegram.get("control_enabled", True))
    control_admins = telegram_control_admin_ids(telegram) if control_enabled else []
    print(
        "Bot 控制: {}{}".format(
            "已启用" if control_enabled else "已关闭",
            "（{} 个管理员）".format(len(control_admins)) if control_enabled else "",
        )
    )
    scheduled_users = [
        user
        for user in config.get("users", [])
        if get_schedule_config(user)["enabled"] and not user.get("paused")
    ]
    print("定时计划: {} 个已启用".format(len(scheduled_users)))
    upcoming = []
    now = dt.datetime.now().astimezone()
    for user in scheduled_users:
        event = next_schedule_event(user, now)
        if event:
            upcoming.append((event[0], event[1], str(user.get("name") or user.get("instance_id"))))
    if upcoming:
        event_at, action, name = min(upcoming, key=lambda item: item[0])
        print(
            "下一计划: {} {} {}".format(
                event_at.strftime("%Y-%m-%d %H:%M"),
                name,
                "开机" if action == "start" else "关机",
            )
        )
    print("检测间隔: {} 秒".format(config["interval_seconds"]))
    print("通知模式: {}".format(config["notification_mode"]))
    try:
        import web_panel

        web = web_panel.get_web_config(config)
        print(
            "网页面板: {} (http://{}:{})".format(
                "已启用" if web["enabled"] else "已关闭", web["host"], web["port"]
            )
        )
    except Exception:
        print("网页面板: 配置异常")
    print("累计检测: {} 次".format(state.get("cycle_count", 0)))
    print("最后完成: {}".format(state.get("last_cycle_finished_at", "尚未运行")))
    print("最后结果: {}".format("正常" if state.get("last_cycle_ok") else "有错误或尚未运行"))
    if state.get("telegram_error"):
        print("通知错误: {}".format(state["telegram_error"]))
    return 0


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description="阿里云 ECS 保活与 CDT 流量止损")
    subparsers = parser.add_subparsers(dest="command")
    once = subparsers.add_parser("once", help="立即执行一轮检测")
    once.add_argument("--dry-run", action="store_true", help="仅演练，不执行开关机")
    once.add_argument("--no-notify", action="store_true", help="本轮不发送 Telegram")
    subparsers.add_parser("scheduled", help="由 cron 调用，仅在到期时执行")
    subparsers.add_parser("daemon", help="以前台守护进程运行")
    subparsers.add_parser("status", help="显示最近运行状态")
    subparsers.add_parser("test-telegram", help="测试 Telegram 配置")
    subparsers.add_parser("refresh-billing", help="强制刷新账单缓存")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    configure_logging(console=True)
    command = args.command or "once"
    try:
        if command == "daemon":
            return run_daemon()
        if command == "scheduled":
            return run_scheduled()
        if command == "status":
            return show_status()
        if command == "test-telegram":
            config = load_config()
            if config.get("force_ipv4", True):
                enable_ipv4_only()
            details = {}
            username = test_telegram(
                config.get("telegram", {}),
                latency_attempts=3,
                result_details=details,
            )
            print("Telegram 测试成功: @{}".format(username))
            print(
                "Telegram 往返延迟: {:.0f} ms（{} 次平均）".format(
                    details["latency_ms"],
                    details["latency_attempts"],
                )
            )
            return 0
        if command == "refresh-billing":
            with cycle_lock() as locked:
                if not locked:
                    print("已有检测正在运行，请稍后再试", file=sys.stderr)
                    return 3
                result = refresh_billing_cache()
            print(
                "账单刷新完成：{} 个成功，{} 个失败".format(
                    result["refreshed"], result["failed"]
                )
            )
            for item in result["items"]:
                if item["error"]:
                    print("[ERROR] {}: {}".format(item["name"], item["error"]))
            return 0 if result["ok"] else 1
        with cycle_lock() as locked:
            if not locked:
                print("已有检测正在运行，请稍后再试", file=sys.stderr)
                return 3
            return run_cycle(dry_run=args.dry_run, no_notify=args.no_notify)
    except GuardError as exc:
        LOGGER.error("%s", exc)
        return 2
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        LOGGER.exception("未处理错误: %s", compact_error(exc))
        return 2


if __name__ == "__main__":
    sys.exit(main())
__AG_APP_PY_EOF__
    cat > "$APP_DIR/manager.py" <<'__AG_MANAGER_PY_EOF__'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Interactive configuration manager for Aliyun Guard."""

import argparse
import datetime as dt
import getpass
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request

import aliyun_guard as guard
import backup_manager
import s3_backup
import telegram_proxy
import web_panel
import cdt_menu


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
CONFIG_FILE = Path(os.environ.get("ALIYUN_GUARD_CONFIG", APP_DIR / "config.json"))
CONTROL_FILE = APP_DIR / "control.sh"
UPDATE_REPOSITORY = "Felix666-ship-It/aliyun-guard"
UPDATE_CUSTOM_BASE_URL = os.environ.get("ALIYUN_GUARD_UPDATE_BASE", "").rstrip("/")
UPDATE_RELEASES_URL = "https://github.com/{}/releases".format(UPDATE_REPOSITORY)
UPDATE_BASE_URL = UPDATE_CUSTOM_BASE_URL or UPDATE_RELEASES_URL + "/latest/download"
APP_VERSION = "1.8.6"
LOCAL_RELEASE_ID = "6f9b18e0d563669fea47b78c84836c25de92a3ecc6d63228e778c832168b011b"
UPDATE_MANIFEST_NAME = "version.json"
UPDATE_CHECK_TIMEOUT_SECONDS = 5
ANSI_YELLOW = "\033[33m"
ANSI_RESET = "\033[0m"


def update_asset_base_url(version=None):
    if UPDATE_CUSTOM_BASE_URL:
        return UPDATE_CUSTOM_BASE_URL
    if version:
        normalized = str(version).strip().lstrip("v")
        return UPDATE_RELEASES_URL + "/download/v" + normalized
    return UPDATE_BASE_URL

REGIONS = [
    ("cn-hongkong", "中国香港"),
    ("ap-southeast-1", "新加坡"),
    ("ap-southeast-3", "马来西亚（吉隆坡）"),
    ("ap-southeast-5", "印度尼西亚（雅加达）"),
    ("ap-northeast-1", "日本（东京）"),
    ("us-west-1", "美国（硅谷）"),
    ("us-east-1", "美国（弗吉尼亚）"),
    ("eu-central-1", "德国（法兰克福）"),
    ("eu-west-1", "英国（伦敦）"),
    ("me-east-1", "阿联酋（迪拜）"),
    ("cn-shanghai", "中国内地（上海）"),
    ("cn-beijing", "中国内地（北京）"),
    ("cn-shenzhen", "中国内地（深圳）"),
]


def line(char="=", width=62):
    print(char * width)


def title(text):
    print()
    line()
    print(text)
    line()


def yellow_text(text):
    if os.environ.get("NO_COLOR") is not None or os.environ.get("TERM") == "dumb":
        return text
    try:
        if not sys.stdout.isatty():
            return text
    except (AttributeError, OSError):
        return text
    return "{}{}{}".format(ANSI_YELLOW, text, ANSI_RESET)


def prompt(text, default=None, required=False):
    suffix = ""
    if default not in (None, ""):
        suffix = " [{}]".format(default)
    while True:
        try:
            value = input("{}{}: ".format(text, suffix)).strip()
        except EOFError:
            print("\n未检测到交互终端。请直接运行 aliyun-guard。", file=sys.stderr)
            raise SystemExit(2)
        if value:
            return value
        if default is not None:
            return str(default)
        if not required:
            return ""
        print("此项不能为空。")


def prompt_secret(text, keep_existing=False):
    suffix = "（回车保留当前值）" if keep_existing else ""
    while True:
        try:
            value = getpass.getpass("{}{}: ".format(text, suffix)).strip()
        except (EOFError, KeyboardInterrupt):
            print()
            raise
        if value or keep_existing:
            return value
        print("此项不能为空。")


def yes_no(text, default=True):
    hint = "Y/n" if default else "y/N"
    while True:
        value = prompt("{} ({})".format(text, hint)).lower()
        if not value:
            return default
        if value in ("y", "yes", "1", "是"):
            return True
        if value in ("n", "no", "0", "否"):
            return False
        print("请输入 y 或 n。")


def prompt_int(text, default, minimum=None, maximum=None):
    while True:
        value = prompt(text, default)
        try:
            number = int(value)
        except ValueError:
            print("请输入整数。")
            continue
        if minimum is not None and number < minimum:
            print("不能小于 {}。".format(minimum))
            continue
        if maximum is not None and number > maximum:
            print("不能大于 {}。".format(maximum))
            continue
        return number


def prompt_float(text, default, minimum=None):
    while True:
        value = prompt(text, default)
        try:
            number = float(value)
        except ValueError:
            print("请输入数字。")
            continue
        if minimum is not None and number < minimum:
            print("不能小于 {}。".format(minimum))
            continue
        return number


def prompt_schedule_time(text, default):
    while True:
        value = prompt(text, default, required=True)
        try:
            return guard.normalize_schedule_time(value, text)
        except guard.GuardError as exc:
            print(exc)


def default_config():
    return json.loads(json.dumps(guard.DEFAULT_CONFIG, ensure_ascii=False))


def load_config(allow_missing=False):
    if not CONFIG_FILE.exists():
        if allow_missing:
            return default_config()
        raise guard.GuardError("配置文件不存在: {}".format(CONFIG_FILE))
    return guard.load_config()


def save_config(config):
    with guard.config_lock():
        telegram = config.get("telegram", {})
        if isinstance(telegram, dict):
            telegram["node_urls"] = guard.telegram_node_urls(telegram)
        guard.validate_config(config)
        guard.atomic_write_json(CONFIG_FILE, config, mode=0o600)


def mask_key(value):
    value = str(value or "")
    if len(value) <= 8:
        return "*" * len(value)
    return "{}...{}".format(value[:4], value[-4:])


def choose_region(current=None):
    print("\n请选择 ECS 区域：")
    for index, (code, label) in enumerate(REGIONS, 1):
        marker = "（当前）" if current == code else ""
        print(" {:>2}) {:<22} {} {}".format(index, code, label, marker))
    print(" {:>2}) 手动输入其他 Region ID".format(len(REGIONS) + 1))
    default_index = None
    for index, (code, _label) in enumerate(REGIONS, 1):
        if code == current:
            default_index = index
            break
    selection = prompt_int("区域序号", default_index or 1, 1, len(REGIONS) + 1)
    if selection <= len(REGIONS):
        return REGIONS[selection - 1][0]
    return prompt("Region ID（例如 cn-hongkong）", current, required=True)


def choose_stop_mode(existing=None, config=None, allow_inherit=True):
    existing = existing or {}
    current = str(existing.get("stop_mode", "") or "").strip()
    global_mode = guard.get_stop_mode({}, config) if config else guard.DEFAULT_STOP_MODE
    global_label = (
        "普通停机，继续计费" if global_mode == "KeepCharging" else "节省停机，回收计算资源"
    )
    options = []
    if allow_inherit:
        options.append(("", "跟随全局默认（{}）".format(global_label)))
    options.append(("KeepCharging", "普通停机（停止后继续计费，保留全部资源）"))
    options.append(("StopCharging", "节省停机（停止后回收计算资源，重启可能因库存失败）"))
    print("\n实例停机模式：")
    default_index = 1
    found = False
    for index, (value, label) in enumerate(options, 1):
        marker = "（当前）" if value == current else ""
        print(" {}) {}{}".format(index, label, marker))
        if value == current:
            default_index = index
            found = True
    if not found:
        default_index = 1
    return options[prompt_int("模式序号", default_index, 1, len(options)) - 1][0]


def configure_billing(existing_user=None):
    existing_user = existing_user or {}
    current = guard.get_billing_config(existing_user)
    title("BSS 实例账单配置")
    print(" 1) 阿里云中国站（business.aliyuncs.com / CNY）")
    print(" 2) 阿里云国际站（business.ap-southeast-1.aliyuncs.com / USD）")
    print(" 3) 自定义 BSS Endpoint")
    print(" 4) 关闭该实例的账单查询")
    default_choice = {"china": 1, "international": 2, "custom": 3}.get(current.get("site"), 1)
    if not current.get("enabled", True):
        default_choice = 4
    choice = prompt_int("账号站点序号", default_choice, 1, 4)
    if choice == 1:
        return {
            "enabled": True,
            "site": "china",
            "endpoint": "business.aliyuncs.com",
            "region": "cn-hangzhou",
            "currency_code": "CNY",
            "currency_symbol": "¥",
        }
    if choice == 2:
        return {
            "enabled": True,
            "site": "international",
            "endpoint": "business.ap-southeast-1.aliyuncs.com",
            "region": "ap-southeast-1",
            "currency_code": "USD",
            "currency_symbol": "$",
        }
    if choice == 4:
        current["enabled"] = False
        return current
    return {
        "enabled": True,
        "site": "custom",
        "endpoint": prompt("BSS Endpoint", current.get("endpoint"), required=True),
        "region": prompt("BSS 签名 Region", current.get("region"), required=True),
        "currency_code": prompt("币种代码", current.get("currency_code", "CNY"), required=True).upper(),
        "currency_symbol": prompt("币种符号", current.get("currency_symbol", "¥"), required=True),
    }


TELEGRAM_CONNECTION_LABELS = {
    "direct": "直连",
    "socks5": "SOCKS5 代理",
    "http": "HTTP/HTTPS 代理",
    "node": "节点链接（VLESS / VMess / Shadowsocks / Trojan / Hysteria2 / TUIC / AnyTLS）",
    "api_proxy": "Telegram API 反向代理",
}


def _safe_proxy_url(value):
    try:
        parsed = urllib.parse.urlsplit(str(value or ""))
        host = parsed.hostname or ""
        if ":" in host:
            host = "[{}]".format(host)
        address = host
        if parsed.port:
            address = "{}:{}".format(address, parsed.port)
        if parsed.username:
            address = "{}:***@{}".format(parsed.username, address)
        return "{}://{}".format(parsed.scheme, address)
    except ValueError:
        return "地址无效"


def _safe_api_base_url(value):
    try:
        parsed = urllib.parse.urlsplit(str(value or ""))
        host = parsed.hostname or ""
        if ":" in host:
            host = "[{}]".format(host)
        address = host
        if parsed.port:
            address = "{}:{}".format(address, parsed.port)
        if parsed.username:
            credentials = parsed.username
            if parsed.password is not None:
                credentials += ":***"
            address = "{}@{}".format(credentials, address)
        return urllib.parse.urlunsplit(
            (parsed.scheme, address, parsed.path.rstrip("/"), "", "")
        )
    except ValueError:
        return "地址无效"


def describe_telegram_connection(telegram):
    mode = str(telegram.get("connection_mode", "direct") or "direct")
    label = TELEGRAM_CONNECTION_LABELS.get(mode, "未知")
    if mode in ("socks5", "http"):
        return "{}: {}".format(label, _safe_proxy_url(telegram.get("proxy_url")))
    if mode == "node":
        try:
            detail = telegram_proxy.describe_node_link(telegram.get("node_url", ""))
        except telegram_proxy.ProxyError:
            detail = "节点链接无效"
        return "{}: {}".format(label, detail)
    if mode == "api_proxy":
        return "{}: {}".format(label, _safe_api_base_url(telegram.get("api_base_url", "")))
    return label


def telegram_connection_status_lines(telegram, prefix="当前"):
    mode = str(telegram.get("connection_mode", "direct") or "direct")
    label = TELEGRAM_CONNECTION_LABELS.get(mode, "未知")
    lines = ["{}方式: {}".format(prefix, label)]
    if mode in ("socks5", "http"):
        lines.append("{}代理: {}".format(prefix, _safe_proxy_url(telegram.get("proxy_url"))))
    elif mode == "node":
        try:
            node = telegram_proxy.describe_node_link(telegram.get("node_url", ""))
        except telegram_proxy.ProxyError:
            node = "节点链接无效"
        lines.append("{}节点: {}".format(prefix, node))
    elif mode == "api_proxy":
        lines.append(
            "{}反代: {}".format(prefix, _safe_api_base_url(telegram.get("api_base_url", "")))
        )
    return lines


def _saved_node_description(node_url):
    try:
        return telegram_proxy.describe_node_link(node_url)
    except telegram_proxy.ProxyError:
        return "无效节点链接"


def _sync_saved_nodes(telegram):
    nodes = guard.telegram_node_urls(telegram)
    telegram["node_urls"] = nodes
    return nodes


def add_telegram_subscription(telegram, subscription_url, force_ipv4=True):
    try:
        subscription_nodes = telegram_proxy.fetch_subscription_nodes(subscription_url)
    except telegram_proxy.ProxyError as exc:
        print("订阅导入失败: {}".format(exc))
        return "cancelled"

    existing_nodes = guard.telegram_node_urls(telegram)
    merged_nodes = guard.set_telegram_subscription_nodes(
        telegram, subscription_url, subscription_nodes
    )
    refreshed_at = time.time()
    telegram["subscription_last_attempt_epoch"] = refreshed_at
    telegram["subscription_last_refresh_epoch"] = refreshed_at

    print(
        "订阅解析到 {} 个节点，正在依次检测并自动选择首个可用节点...".format(
            len(subscription_nodes)
        )
    )
    for index, node_url in enumerate(subscription_nodes, 1):
        candidate = json.loads(json.dumps(telegram, ensure_ascii=False))
        candidate["node_urls"] = merged_nodes
        candidate["node_url"] = node_url
        candidate["connection_mode"] = "node"
        candidate["timeout_seconds"] = min(
            8, max(3, int(candidate.get("timeout_seconds", 12)))
        )
        candidate["retries"] = 1
        print(
            "检测节点 {}/{}: {}".format(
                index, len(subscription_nodes), _saved_node_description(node_url)
            )
        )
        if test_telegram_connection(
            candidate, force_ipv4=force_ipv4, latency_attempts=1
        ):
            telegram["node_urls"] = merged_nodes
            telegram["node_url"] = node_url
            telegram["connection_mode"] = "node"
            added = len(merged_nodes) - len(existing_nodes)
            print(
                "订阅已导入 {} 个新节点，已自动选择: {}".format(
                    added, _saved_node_description(node_url)
                )
            )
            return "subscription"
        telegram_proxy.stop_node_proxy()

    telegram_proxy.stop_node_proxy()
    telegram["connection_mode"] = "direct"
    notification_text = (
        "Telegram 节点订阅降级通知\n"
        "订阅解析到 {} 个节点，但全部检测均无法连接 Telegram。\n"
        "已自动切换为直连；已保存节点未删除。"
    ).format(len(subscription_nodes))
    try:
        guard.send_telegram_message(telegram, notification_text)
        print("订阅节点均无法连接 Telegram，已自动切换为直连并发送 Bot 通知。")
    except Exception as exc:
        print(
            "订阅节点均无法连接 Telegram，已自动切换为直连；Bot 通知发送失败: {}".format(
                guard.compact_error(exc, secrets=guard.telegram_secrets(telegram))
            )
        )
    return "fallback_direct"


def add_telegram_node(telegram, force_ipv4=True):
    while True:
        node_url = prompt_secret(
            "节点链接或订阅地址（vless://、vmess://、ss://、trojan://、hy2://、tuic://、anytls:// 或 https://）"
        )
        scheme = urllib.parse.urlsplit(node_url).scheme.lower()
        if scheme in ("http", "https"):
            return add_telegram_subscription(
                telegram, node_url, force_ipv4=force_ipv4
            )
        try:
            description = telegram_proxy.describe_node_link(node_url)
        except telegram_proxy.ProxyError as exc:
            print("节点链接无效: {}".format(exc))
            if yes_no("重新输入节点链接", default=True):
                continue
            return "cancelled"
        nodes = _sync_saved_nodes(telegram)
        is_new = node_url not in nodes
        if is_new:
            nodes.append(node_url)
        telegram["node_urls"] = nodes
        telegram["node_url"] = node_url
        telegram["connection_mode"] = "node"
        if is_new:
            print("已添加待检测节点: {}".format(description))
            return "added"
        else:
            print("节点已存在，已切换到: {}".format(description))
            return "selected"


def delete_telegram_node(telegram, nodes):
    title("删除 Telegram 节点")
    for index, node_url in enumerate(nodes, 1):
        print(" {:>2}) {}".format(index, _saved_node_description(node_url)))
    selection = prompt_int("要删除的节点序号", 1, 1, len(nodes))
    node_url = nodes[selection - 1]
    description = _saved_node_description(node_url)
    if not yes_no("确认删除 {}".format(description), default=False):
        print("已取消删除。")
        return False
    remaining = [value for value in nodes if value != node_url]
    telegram["node_urls"] = remaining
    subscription_nodes = [
        value
        for value in guard.telegram_subscription_node_urls(telegram)
        if value != node_url
    ]
    telegram["subscription_node_urls"] = subscription_nodes
    if not subscription_nodes:
        telegram["subscription_url"] = ""
        telegram["subscription_last_refresh_epoch"] = 0
        telegram["subscription_last_attempt_epoch"] = 0
    if str(telegram.get("node_url", "") or "").strip() == node_url:
        telegram["node_url"] = remaining[0] if remaining else ""
        if not remaining and telegram.get("connection_mode") == "node":
            telegram["connection_mode"] = "direct"
    print("已删除节点: {}".format(description))
    if not remaining:
        print("已保存节点为 0 个，连接方式已切换为直连。")
    return True


def configure_telegram_nodes(telegram, force_ipv4=True):
    nodes = _sync_saved_nodes(telegram)
    if not nodes:
        title("Telegram 节点")
        print("尚未保存节点，将添加第一个节点。")
        return add_telegram_node(telegram, force_ipv4=force_ipv4)
    while True:
        nodes = _sync_saved_nodes(telegram)
        title("Telegram 节点（已保存 {} 个）".format(len(nodes)))
        active_node = str(telegram.get("node_url", "") or "").strip()
        for index, node_url in enumerate(nodes, 1):
            marker = ""
            if node_url == active_node:
                marker = (
                    "（当前使用）"
                    if telegram.get("connection_mode") == "node"
                    else "（上次使用）"
                )
            print(" {:>2}) {} {}".format(index, _saved_node_description(node_url), marker))
        add_choice = len(nodes) + 1
        delete_choice = len(nodes) + 2
        back_choice = len(nodes) + 3
        print(" {:>2}) 添加新节点".format(add_choice))
        print(" {:>2}) 删除已保存节点".format(delete_choice))
        print(" {:>2}) 返回连接方式菜单".format(back_choice))
        default_choice = nodes.index(active_node) + 1 if active_node in nodes else 1
        choice = prompt_int("请选择节点或操作", default_choice, 1, back_choice)
        if choice <= len(nodes):
            telegram["node_url"] = nodes[choice - 1]
            telegram["connection_mode"] = "node"
            print("已选择: {}".format(_saved_node_description(telegram["node_url"])))
            return "selected"
        if choice == add_choice:
            return add_telegram_node(telegram, force_ipv4=force_ipv4)
        if choice == delete_choice:
            delete_telegram_node(telegram, nodes)
            if not _sync_saved_nodes(telegram):
                return "changed"
            continue
        return "cancelled"


def _telegram_connection_signature(telegram):
    connection = tuple(
        str(telegram.get(field, "") or "").strip()
        for field in ("connection_mode", "proxy_url", "node_url", "api_base_url")
    )
    return connection + (tuple(guard.telegram_node_urls(telegram)),)


def run_telegram_connection_test(telegram, latency_attempts=3):
    latency_attempts = max(1, min(5, int(latency_attempts)))
    print("本次测试方式: {}".format(describe_telegram_connection(telegram)))
    print(
        "正在测试当前连接到 Telegram Bot API 的往返延迟（{} 次）并发送消息...".format(
            latency_attempts
        )
    )
    details = {}
    username = guard.test_telegram(
        telegram,
        latency_attempts=latency_attempts,
        result_details=details,
    )
    print(
        "Telegram 往返延迟: {:.0f} ms（{} 次平均）".format(
            details["latency_ms"],
            details["latency_attempts"],
        )
    )
    return username


def test_telegram_connection(telegram, force_ipv4=True, latency_attempts=3):
    try:
        guard.validate_telegram_config(telegram)
    except Exception as exc:
        print("连接配置无效: {}".format(guard.compact_error(exc)))
        return False
    if telegram.get("connection_mode") == "node" and not telegram_proxy.find_sing_box():
        if not yes_no(
            "未检测到 sing-box，是否从官方 GitHub 下载并校验安装",
            default=True,
        ):
            print("节点模式需要 sing-box，检测已取消。")
            return False
        try:
            path = telegram_proxy.install_sing_box(progress=print)
            print("sing-box 已安装: {}".format(path))
        except Exception as exc:
            print("sing-box 安装失败: {}".format(guard.compact_error(exc)))
            return False
    if force_ipv4:
        guard.enable_ipv4_only()
    try:
        username = run_telegram_connection_test(
            telegram, latency_attempts=latency_attempts
        )
        print("Telegram 检测成功，Bot: @{}".format(username))
        return True
    except Exception as exc:
        print(
            "Telegram 检测失败: {}".format(
                guard.compact_error(exc, secrets=guard.telegram_secrets(telegram))
            )
        )
        return False


def confirm_connection_change(candidate, active):
    if active is None or _telegram_connection_signature(candidate) == _telegram_connection_signature(active):
        return True
    current_mode = str(active.get("connection_mode", "direct") or "direct")
    pending_mode = str(candidate.get("connection_mode", "direct") or "direct")
    current_label = TELEGRAM_CONNECTION_LABELS.get(current_mode, "未知")
    pending_label = TELEGRAM_CONNECTION_LABELS.get(pending_mode, "未知")
    if current_mode == pending_mode:
        question = "将更新“{}”连接配置，并使用待保存方式连接 Telegram Bot API 进行测试".format(
            pending_label
        )
    else:
        question = "将从“{}”切换为“{}”，并使用待保存方式连接 Telegram Bot API 进行测试".format(
            current_label,
            pending_label,
        )
    if current_mode == "node" and pending_mode != "node":
        question += "（原节点链接仍会保留）"
    return yes_no(question + "，确认继续", default=False)


def _set_telegram_identity(candidate):
    token = prompt_secret(
        "Telegram Bot Token", keep_existing=bool(candidate.get("bot_token"))
    )
    if token:
        candidate["bot_token"] = token
    candidate["chat_id"] = prompt(
        "Telegram Chat ID", candidate.get("chat_id"), required=True
    )


def telegram_control_status(telegram):
    if not telegram.get("control_enabled", True):
        return "已关闭"
    admins = guard.telegram_control_admin_ids(telegram)
    explicit = guard.normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", [])
    )
    if not admins:
        return "已启用，但未配置有效管理员"
    source = "独立名单" if explicit else "使用私聊 Chat ID"
    return "已启用，{} 个管理员（{}）".format(len(admins), source)


def configure_telegram_control(telegram):
    title("Telegram Bot 控制")
    print("当前状态: {}".format(telegram_control_status(telegram)))
    enabled = yes_no(
        "启用 Telegram Bot 控制", bool(telegram.get("control_enabled", True))
    )
    telegram["control_enabled"] = enabled
    if not enabled:
        print("Bot 控制已关闭，Telegram 通知不受影响。")
        return telegram
    explicit = guard.normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", [])
    )
    default = ",".join(str(value) for value in explicit) if explicit else "auto"
    raw = prompt(
        "管理员 Telegram 用户 ID（逗号分隔；auto 使用私聊 Chat ID）",
        default,
        required=True,
    )
    if raw.strip().lower() == "auto":
        telegram["control_admin_ids"] = []
    else:
        telegram["control_admin_ids"] = guard.normalize_telegram_control_admin_ids(raw)
    admins = guard.telegram_control_admin_ids(telegram)
    if admins:
        print("Bot 控制管理员: {}".format(", ".join(str(value) for value in admins)))
    else:
        print("警告: 当前没有有效管理员，Bot 控制不会接受任何命令。")
    return telegram


def configure_telegram_connection(candidate, force_ipv4=True, initial=False, active=None):
    while True:
        title("Telegram 连接与 Bot 控制")
        status_source = active if active is not None else candidate
        for line in telegram_connection_status_lines(status_source):
            print(line)
        if active is not None and _telegram_connection_signature(candidate) != _telegram_connection_signature(active):
            for line in telegram_connection_status_lines(candidate, prefix="待保存"):
                print(line)
        print("Bot 控制: {}".format(telegram_control_status(candidate)))
        print("")
        print(" 1) 直连")
        print(" 2) SOCKS5 代理")
        print(" 3) HTTP/HTTPS 代理")
        print(
            " 4) 节点链接（VLESS / VMess / SS / Trojan / Hysteria2 / TUIC / AnyTLS）  [已保存 {} 个]".format(
                len(guard.telegram_node_urls(candidate))
            )
        )
        print(" 5) Telegram API 反向代理")
        print(" 6) 查看当前选择")
        print(" 7) 取消并返回")
        print(" 8) 单独检测当前选择（不保存）")
        print(" 9) 测试并保存")
        print("10) Bot 控制设置")
        choice = prompt_int("请选择", 10, 1, 10)
        if choice == 1:
            previous = json.loads(json.dumps(candidate, ensure_ascii=False))
            candidate["connection_mode"] = "direct"
            print("正在检测 Telegram 直连，检测通过后将直接切换并保存...")
            if test_telegram_connection(candidate, force_ipv4=force_ipv4):
                candidate["node_urls"] = guard.telegram_node_urls(candidate)
                print("Telegram 直连检测通过，已直接切换并保存。")
                return candidate, True
            candidate.clear()
            candidate.update(previous)
            print("Telegram 直连检测失败，未切换，原连接配置保持不变。")
        elif choice == 2:
            candidate["connection_mode"] = "socks5"
            candidate["proxy_url"] = prompt(
                "SOCKS5 地址（推荐 socks5h://）",
                candidate.get("proxy_url") or "socks5h://127.0.0.1:1080",
                required=True,
            )
        elif choice == 3:
            candidate["connection_mode"] = "http"
            candidate["proxy_url"] = prompt(
                "HTTP/HTTPS 代理地址",
                candidate.get("proxy_url") or "http://127.0.0.1:8080",
                required=True,
            )
        elif choice == 4:
            previous = json.loads(json.dumps(candidate, ensure_ascii=False))
            node_action = configure_telegram_nodes(
                candidate, force_ipv4=force_ipv4
            )
            if node_action in ("subscription", "fallback_direct"):
                return candidate, True
            if node_action == "added":
                print("正在检测新节点，检测通过后将自动保存...")
                if test_telegram_connection(candidate, force_ipv4=force_ipv4):
                    saved_nodes = guard.telegram_node_urls(candidate)
                    candidate.clear()
                    candidate.update(previous)
                    candidate["node_urls"] = saved_nodes
                    print("新节点延迟检测通过，已保存到节点列表，当前连接方式保持不变。")
                    return candidate, True
                candidate.clear()
                candidate.update(previous)
                telegram_proxy.stop_node_proxy()
                print("新节点检测失败，未保存，原连接配置保持不变。")
        elif choice == 5:
            candidate["connection_mode"] = "api_proxy"
            candidate["api_base_url"] = prompt(
                "Telegram API 反向代理基础地址",
                candidate.get("api_base_url") or "https://api.telegram.org",
                required=True,
            ).rstrip("/")
        elif choice == 6:
            print("当前选择: {}".format(describe_telegram_connection(candidate)))
        elif choice == 7:
            if initial:
                print("首次配置必须保存一种 Telegram 连接方式。")
                continue
            return None
        elif choice == 8:
            print("开始单独检测，本次检测不会保存配置...")
            if test_telegram_connection(candidate, force_ipv4=force_ipv4):
                print("单独检测完成，本次配置未保存。")
            prompt("按回车返回连接方式菜单")
        elif choice == 9:
            if not confirm_connection_change(candidate, active):
                print("已取消切换，当前连接方式和节点保持不变。")
                continue
            if test_telegram_connection(candidate, force_ipv4=force_ipv4):
                return candidate, True
            if yes_no("重新输入 Token 或 Chat ID", default=False):
                _set_telegram_identity(candidate)
            if yes_no("测试失败，仍保存当前 Telegram 配置", default=False):
                return candidate, False
        elif choice == 10:
            configure_telegram_control(candidate)
            return candidate, True


def configure_telegram(config, initial=False):
    title("Telegram 通知配置")
    current = config.setdefault("telegram", {})
    candidate = json.loads(json.dumps(current, ensure_ascii=False))
    print("Token、代理密码和节点链接只保存在本机 root 可读的配置文件中。")
    _set_telegram_identity(candidate)
    candidate.setdefault("control_enabled", True)
    candidate.setdefault("control_admin_ids", [])
    if initial:
        print("Telegram Bot 控制默认开启，未单独设置时使用正数私聊 Chat ID 授权。")
    candidate["timeout_seconds"] = prompt_int(
        "Telegram 请求超时（秒）", candidate.get("timeout_seconds", 12), 3, 60
    )
    candidate["retries"] = prompt_int(
        "Telegram 临时失败重试次数", candidate.get("retries", 3), 1, 5
    )
    result = configure_telegram_connection(
        candidate,
        force_ipv4=bool(config.get("force_ipv4", True)),
        initial=initial,
    )
    if result is None:
        print("已取消 Telegram 配置修改。")
        return None
    selected, test_ok = result
    current.clear()
    current.update(selected)
    return test_ok


def test_current_telegram(config):
    title("测试 Telegram 通知")
    telegram = config.get("telegram", {})
    print("当前连接: {}".format(describe_telegram_connection(telegram)))
    if config.get("force_ipv4", True):
        guard.enable_ipv4_only()
    try:
        username = run_telegram_connection_test(telegram)
        print("Telegram 测试成功，Bot: @{}".format(username))
        return True
    except Exception as exc:
        print(
            "Telegram 测试失败: {}".format(
                guard.compact_error(exc, secrets=guard.telegram_secrets(telegram))
            )
        )
        return False


def configure_telegram_connection_settings(config):
    current = config.setdefault("telegram", {})
    candidate = json.loads(json.dumps(current, ensure_ascii=False))
    result = configure_telegram_connection(
        candidate,
        force_ipv4=bool(config.get("force_ipv4", True)),
        initial=False,
        active=current,
    )
    if result is None:
        print("已取消 Telegram 连接方式修改。")
        return None
    selected, test_ok = result
    current.clear()
    current.update(selected)
    return test_ok


def schedule_text(user):
    schedule = guard.get_schedule_config(user)
    if not schedule["enabled"]:
        return "关闭"
    suffix = " (+1日)" if schedule["start_time"] > schedule["stop_time"] else ""
    return "{}-{}{}".format(
        schedule["start_time"], schedule["stop_time"], suffix
    )


def print_schedule_details(user):
    schedule = guard.get_schedule_config(user)
    now = dt.datetime.now().astimezone()
    print(
        "服务器时间: {} ({})".format(
            now.strftime("%Y-%m-%d %H:%M:%S"), now.strftime("%Z%z")
        )
    )
    if not schedule["enabled"]:
        print("当前计划: 已关闭")
        return
    target = guard.schedule_target(user, now)
    print("每日开机: {}".format(schedule["start_time"]))
    print("每日关机: {}".format(schedule["stop_time"]))
    if schedule["start_time"] > schedule["stop_time"]:
        print("运行时段: 跨午夜，关机时间属于次日")
    print("当前时段: {}".format("计划运行" if target == "running" else "计划关机"))
    next_event = guard.next_schedule_event(user, now)
    if next_event:
        event_at, action = next_event
        print(
            "下一动作: {} {}".format(
                event_at.strftime("%Y-%m-%d %H:%M"),
                "开机" if action == "start" else "关机",
            )
        )


def collect_schedule(existing_user=None, ask_enabled=True):
    existing_user = existing_user or {}
    current = guard.get_schedule_config(existing_user)
    title("每日定时开关机")
    print("计划按服务器本地时间执行；流量达到阈值时不会执行计划开机。")
    enabled = True
    if ask_enabled:
        enabled = yes_no("启用该实例的每日定时开关机", current["enabled"])
    if not enabled:
        return {
            "enabled": False,
            "start_time": current["start_time"],
            "stop_time": current["stop_time"],
        }
    while True:
        start_time = prompt_schedule_time("每日开机时间 (HH:MM)", current["start_time"])
        stop_time = prompt_schedule_time("每日关机时间 (HH:MM)", current["stop_time"])
        if start_time == stop_time:
            print("开机时间和关机时间不能相同。")
            continue
        schedule = {
            "enabled": True,
            "start_time": start_time,
            "stop_time": stop_time,
        }
        preview = dict(existing_user)
        preview["schedule"] = schedule
        print_schedule_details(preview)
        return schedule


def collect_user(existing=None, config=None):
    existing = dict(existing or {})
    title("{}监控实例".format("编辑" if existing else "添加"))
    user = dict(existing)
    user["name"] = prompt("备注名称", existing.get("name"), required=True)
    user["ak"] = prompt_secret("AccessKey ID", keep_existing=bool(existing.get("ak"))) or existing.get("ak", "")
    user["sk"] = prompt_secret("AccessKey Secret", keep_existing=bool(existing.get("sk"))) or existing.get("sk", "")
    user["region"] = choose_region(existing.get("region"))
    user["instance_id"] = prompt(
        "ECS 实例 ID（以 i- 开头）", existing.get("instance_id"), required=True
    )
    user["billing"] = configure_billing(existing)
    user.pop("bill_endpoint", None)
    user.pop("currency", None)
    user.pop("billing_enabled", None)
    user["traffic_limit_gb"] = prompt_float(
        "当月 CDT 流量关机阈值（GB）", existing.get("traffic_limit_gb", 180), 0.01
    )
    stop_mode = choose_stop_mode(existing, config)
    if stop_mode:
        user["stop_mode"] = stop_mode
    else:
        user.pop("stop_mode", None)
    user["actions_enabled"] = yes_no(
        "允许脚本自动启动/停止该实例", bool(existing.get("actions_enabled", True))
    )
    user["instance_log_enabled"] = yes_no(
        "为该实例启用独立日志",
        bool(existing.get("instance_log_enabled", False)),
    )
    user["schedule"] = collect_schedule(existing)
    user["paused"] = bool(existing.get("paused", False))
    return user


def test_user(user, config):
    print("\n正在只读校验 AccessKey、CDT 权限、ECS 区域和实例 ID...")
    result = guard.validate_user_connection(user, bool(config.get("force_ipv4", True)))
    if result["traffic_gb"] is not None:
        print("CDT 流量: {:.2f} GB".format(result["traffic_gb"]))
    if result["status"] is not None:
        print("ECS 状态: {}".format(result["status"]))
    if result["billing_enabled"] and result["bill_amount"] is not None:
        billing = guard.get_billing_config(user)
        symbol = billing.get("currency_symbol", "")
        print(
            "BSS 账单: {}{:.2f} ({})".format(
                symbol, result["bill_amount"], result["bill_currency"] or "未知币种"
            )
        )
    if result["ok"]:
        print("CDT、ECS 和 BSS 校验全部成功。")
        return True
    print("校验失败：")
    for error in result["errors"]:
        print(" - {}".format(error))
    return False


def add_user(config, require_success=False):
    while True:
        user = collect_user(config=config)
        duplicate = any(
            item.get("ak") == user.get("ak")
            and item.get("region") == user.get("region")
            and item.get("instance_id") == user.get("instance_id")
            for item in config.get("users", [])
        )
        if duplicate:
            print("该 AccessKey、区域和实例 ID 已存在，不能重复添加。")
            if yes_no("重新输入", True):
                continue
            return False
        if test_user(user, config):
            config.setdefault("users", []).append(user)
            save_config(config)
            print("实例已保存。")
            return True
        if not require_success and yes_no("校验失败，仍然保存该配置", False):
            config.setdefault("users", []).append(user)
            save_config(config)
            print("实例已保存，但定时检测会继续报告上述错误。")
            return True
        if not yes_no("重新输入实例配置", True):
            return False


def list_users(config):
    users = config.get("users", [])
    print()
    if not users:
        print("当前没有监控实例。")
        return
    print("序号  状态    名称                  Region                实例 ID                 定时计划               账单      停模      AccessKey")
    line("-")
    for index, user in enumerate(users, 1):
        status = "暂停" if user.get("paused") else "运行"
        billing = guard.get_billing_config(user)
        bill_site = {
            "china": "中国站",
            "international": "国际站",
            "custom": "自定义",
        }.get(billing.get("site"), "自定义") if billing.get("enabled", True) else "关闭"
        stop_mode = user.get("stop_mode", "")
        if not stop_mode:
            stop_mode = "全局"
        elif stop_mode == "KeepCharging":
            stop_mode = "普通"
        else:
            stop_mode = "节省"
        print(
            "{:<5} {:<7} {:<21} {:<21} {:<23} {:<22} {:<10} {:<8} {}".format(
                index,
                status,
                str(user.get("name", ""))[:20],
                str(user.get("region", ""))[:20],
                str(user.get("instance_id", ""))[:22],
                schedule_text(user),
                bill_site,
                stop_mode,
                mask_key(user.get("ak")),
            )
        )


def choose_user(config, action):
    users = config.get("users", [])
    if not users:
        print("当前没有监控实例。")
        return None
    list_users(config)
    index = prompt_int("选择要{}的实例序号".format(action), 1, 1, len(users))
    return index - 1


def edit_user(config):
    index = choose_user(config, "编辑")
    if index is None:
        return
    candidate = collect_user(config["users"][index], config)
    if test_user(candidate, config) or yes_no("校验失败，仍保存修改", False):
        config["users"][index] = candidate
        save_config(config)
        print("实例配置已更新。")


def edit_user_schedule(config):
    index = choose_user(config, "设置定时开关机")
    if index is None:
        return
    user = config["users"][index]
    title("{} - 定时开关机".format(user.get("name") or user.get("instance_id")))
    print_schedule_details(user)
    print("\n 1) 启用或修改计划")
    print(" 2) 关闭计划")
    print(" 3) 返回")
    choice = prompt_int("请输入序号", 1, 1, 3)
    if choice == 3:
        return
    if choice == 2:
        if not guard.get_schedule_config(user)["enabled"]:
            print("该实例的定时开关机已经关闭。")
            return
        if not yes_no("确认关闭该实例的定时开关机", False):
            print("已取消。")
            return
        current = guard.get_schedule_config(user)
        user["schedule"] = {
            "enabled": False,
            "start_time": current["start_time"],
            "stop_time": current["stop_time"],
        }
        save_config(config)
        print("定时开关机已关闭。")
        return
    user["schedule"] = collect_schedule(user, ask_enabled=False)
    if yes_no("保存以上定时计划", True):
        save_config(config)
        print("定时计划已保存，后台会在 1 分钟内读取新设置。")
    else:
        print("未保存修改。")


def _set_web_password(web):
    while True:
        password = prompt_secret("网页登录密码")
        confirm_password = prompt_secret("再次输入网页登录密码")
        if password != confirm_password:
            print("两次输入的密码不一致。")
            continue
        try:
            web["password_hash"] = web_panel.hash_password(password)
            return password
        except ValueError as exc:
            print(exc)


def print_web_panel_access(web):
    print("网页监听: http://{}:{}".format(web["host"], web["port"]))
    if web["host"] == "127.0.0.1":
        print("SSH 隧道: ssh -L {0}:127.0.0.1:{0} root@服务器IP".format(web["port"]))
    print("浏览器访问: {}".format(web_panel.browser_access_url(web)))
    print("HTTPS 反向代理: 支持（会话 Cookie 自动适配）")


def configure_web_panel(config, initial=False, restart=True):
    current = web_panel.get_web_config(config)
    title("网页控制面板")
    if not initial:
        print("当前状态: {}".format("已启用" if current["enabled"] else "已关闭"))
        if current["enabled"]:
            print_web_panel_access(current)
    enabled = yes_no("启用网页控制面板", current["enabled"] if not initial else True)
    candidate = dict(current)
    candidate["enabled"] = enabled
    if not enabled:
        config["web_panel"] = candidate
        save_config(config)
        if restart:
            run_control("restart")
        print("网页控制面板已关闭。")
        return False

    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        candidate["host"] = "0.0.0.0"
        candidate["port"] = int(
            os.environ.get("ALIYUN_GUARD_CONTAINER_WEB_PORT", "8765")
        )
        print("Docker 内部网页固定监听 0.0.0.0:{}。".format(candidate["port"]))
        print("公网 IP 和宿主机端口由 .env 与 Compose 映射控制。")
        print("公网 HTTP 会明文传输登录信息，建议限制来源并配置 HTTPS。")
    else:
        print("\n监听方式：")
        print(" 1) 仅本机（推荐，通过 SSH 隧道或 HTTPS 反向代理访问）")
        print(" 2) 所有 IPv4 网卡（必须配合防火墙，HTTP 会明文传输）")
        default_host = 2 if current["host"] == "0.0.0.0" else 1
        host_choice = prompt_int("监听方式序号", default_host, 1, 2)
        if host_choice == 2 and not yes_no("确认允许其他机器直接连接该端口", False):
            print("已改为仅本机监听。")
            host_choice = 1
        candidate["host"] = "0.0.0.0" if host_choice == 2 else "127.0.0.1"
        candidate["port"] = prompt_int("网页端口", current["port"], 1024, 65535)
    candidate["username"] = prompt(
        "网页登录用户名", current["username"] or "admin", required=True
    )
    candidate["cookie_secure"] = False
    if not current.get("password_hash") or yes_no("修改网页登录密码", False):
        _set_web_password(candidate)
    config["web_panel"] = candidate
    try:
        save_config(config)
    except Exception:
        config["web_panel"] = current
        raise
    if restart:
        if run_control("restart") != 0:
            print("配置已保存，但后台服务重启失败。")
    print("网页控制面板配置已保存。")
    print_web_panel_access(candidate)
    return True


def reset_web_password(config=None, restart=True):
    config = config or load_config()
    current = web_panel.get_web_config(config)
    title("重置网页登录密码")
    print("网页登录用户名: {}".format(current["username"]))
    if not current["enabled"]:
        print("提示: 网页控制面板当前未启用，密码仍会保存供下次启用时使用。")
    candidate = dict(current)
    password = _set_web_password(candidate)
    config["web_panel"] = candidate
    save_config(config)
    persisted = web_panel.get_web_config(load_config())
    if (
        persisted.get("password_hash") != candidate.get("password_hash")
        or not web_panel.verify_password(password, persisted.get("password_hash", ""))
    ):
        raise guard.GuardError("网页登录密码未能持久保存，请检查配置文件所在磁盘")
    print("网页登录密码已重置并持久保存。")
    if not restart:
        return True
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        print("请在宿主机执行 docker compose restart aliyun-guard，使已有登录会话立即失效。")
        return True
    if run_control("restart") != 0:
        print("密码已保存，但后台服务重启失败；新密码仍可用于新的登录请求。")
        return False
    print("后台服务已重启，已有网页登录会话已失效。")
    return True


def toggle_user(config):
    index = choose_user(config, "暂停/恢复")
    if index is None:
        return
    user = config["users"][index]
    user["paused"] = not bool(user.get("paused"))
    save_config(config)
    print("{} 已{}。".format(user.get("name"), "暂停" if user["paused"] else "恢复"))


def delete_user(config):
    index = choose_user(config, "删除")
    if index is None:
        return
    user = config["users"][index]
    if yes_no("确认删除 {} ({})".format(user.get("name"), user.get("instance_id")), False):
        config["users"].pop(index)
        save_config(config)
        print("实例已删除。")


def choose_notification_mode(current):
    modes = [
        ("always", "每轮检测完成都通知"),
        ("events", "仅动作、警告、错误或状态变化时通知"),
        ("errors", "仅检测错误时通知"),
    ]
    print("\n通知模式：")
    default_index = 1
    for index, (value, label) in enumerate(modes, 1):
        if value == current:
            default_index = index
        print(" {}) {}{}".format(index, label, "（当前）" if value == current else ""))
    return modes[prompt_int("模式序号", default_index, 1, len(modes)) - 1][0]


def edit_settings(config):
    title("全局设置")
    config["interval_seconds"] = prompt_int(
        "检测间隔（秒，最小 60）", config.get("interval_seconds", 300), 60, 86400
    )
    config["billing_cache_seconds"] = prompt_int(
        "账单缓存时间（秒，300-86400）",
        config.get("billing_cache_seconds", 3600),
        300,
        86400,
    )
    config["notification_mode"] = choose_notification_mode(config.get("notification_mode", "always"))
    config["force_ipv4"] = yes_no("网络请求优先使用 IPv4", bool(config.get("force_ipv4", True)))
    config["notify_on_daemon_start"] = yes_no(
        "服务每次启动时发送通知", bool(config.get("notify_on_daemon_start", False))
    )
    config["start_wait_seconds"] = prompt_int(
        "启动实例后等待确认时间（秒）", config.get("start_wait_seconds", 90), 0, 600
    )
    config["stop_wait_seconds"] = prompt_int(
        "停止实例后等待确认时间（秒）", config.get("stop_wait_seconds", 45), 0, 600
    )
    config["stop_mode"] = choose_stop_mode(config, config, allow_inherit=False)
    current_watchdog = config.get("watchdog", {})
    if not isinstance(current_watchdog, dict):
        current_watchdog = {}
    config["watchdog"] = {
        "enabled": yes_no(
            "启用监控失联告警与自动重启",
            bool(current_watchdog.get("enabled", True)),
        ),
        "timeout_seconds": prompt_int(
            "心跳失联超时（秒）",
            current_watchdog.get("timeout_seconds", 600),
            120,
            86400,
        ),
        "failure_threshold": prompt_int(
            "连续失败多少次后告警",
            current_watchdog.get("failure_threshold", 2),
            1,
            10,
        ),
    }
    save_config(config)
    print("全局设置已保存。服务会在下一轮自动读取新配置。")


def run_control(*arguments):
    if not CONTROL_FILE.exists():
        print("控制脚本不存在: {}".format(CONTROL_FILE))
        return 1
    return subprocess.call([str(CONTROL_FILE)] + list(arguments))


def run_once(dry_run=False):
    command = [sys.executable, str(APP_DIR / "aliyun_guard.py"), "once"]
    if dry_run:
        command.append("--dry-run")
    return subprocess.call(command)


def refresh_billing_once():
    command = [sys.executable, str(APP_DIR / "aliyun_guard.py"), "refresh-billing"]
    return subprocess.call(command)


def show_logs(config, lines=80):
    users = config.get("users", [])
    title("选择日志来源")
    print(" 1) 系统总日志")
    for index, user in enumerate(users, 2):
        status = "已启用" if guard.instance_log_enabled(user) else "已关闭"
        print(
            " {:>2}) {} ({})  [独立日志{}]".format(
                index,
                user.get("name") or user.get("instance_id"),
                user.get("instance_id"),
                status,
            )
        )
    choice = prompt_int("日志来源序号", 1, 1, len(users) + 1)
    if choice == 1:
        path = guard.LOG_FILE
        label = "系统总日志"
    else:
        user = users[choice - 2]
        path = guard.instance_log_path(user)
        label = "{} 独立日志".format(user.get("name") or user.get("instance_id"))
        if not guard.instance_log_enabled(user):
            print("该实例独立日志当前已关闭，仅显示已有历史记录。")
    print("\n{}（最近 {} 行）: {}".format(label, lines, path))
    if not path.exists():
        print("日志尚未生成: {}".format(path))
        return
    with path.open("r", encoding="utf-8", errors="replace") as handle:
        content = handle.readlines()[-lines:]
    print("".join(content), end="")


def download_update_file(url, timeout=30, retries=3):
    last_error = None
    for attempt in range(1, retries + 1):
        request = urllib.request.Request(url, headers={"User-Agent": "Aliyun-Guard-Updater"})
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.read()
        except Exception as exc:
            last_error = exc
            if attempt < retries:
                time.sleep(min(2 ** attempt, 8))
    raise guard.GuardError("下载失败（已重试 {} 次）: {}".format(retries, guard.compact_error(last_error)))


def parse_release_id(value):
    release_id = str(value or "").strip().lower()
    if len(release_id) != 64 or any(char not in "0123456789abcdef" for char in release_id):
        raise guard.GuardError("版本构建标识格式无效")
    return release_id


def parse_version_manifest(payload):
    if isinstance(payload, bytes):
        payload = payload.decode("utf-8", "strict")
    data = json.loads(payload)
    if not isinstance(data, dict):
        raise guard.GuardError("GitHub 版本清单格式无效")
    version = str(data.get("version", "")).strip()
    allowed = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"
    if not version or len(version) > 32 or any(char not in allowed for char in version):
        raise guard.GuardError("GitHub 版本号格式无效")
    return {
        "version": version,
        "release_id": parse_release_id(data.get("release_id")),
    }


def local_release_id():
    try:
        return parse_release_id(LOCAL_RELEASE_ID)
    except Exception:
        pass
    for path in (APP_DIR / "version.json", APP_DIR.parent / "version.json"):
        try:
            return parse_version_manifest(path.read_text(encoding="utf-8"))[
                "release_id"
            ]
        except (OSError, ValueError, guard.GuardError):
            continue
    raise guard.GuardError("本地版本构建标识无效")


def check_for_github_update():
    """Return remote release details, or None when the startup check is unavailable."""
    try:
        current_release_id = local_release_id()
    except Exception:
        return None
    try:
        payload = download_update_file(
            UPDATE_BASE_URL + "/" + UPDATE_MANIFEST_NAME,
            timeout=UPDATE_CHECK_TIMEOUT_SECONDS,
            retries=1,
        )
        remote = parse_version_manifest(payload)
    except Exception:
        return None
    remote["available"] = remote["release_id"] != current_release_id
    return remote


def update_from_github(confirm_update=True, release_info=None):
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        title("更新 GitHub 版本")
        print("Docker 部署请在宿主机执行：")
        print("git pull && docker compose up -d --build")
        return False
    title("更新 GitHub 版本")
    print("当前版本: v{}".format(APP_VERSION))
    try:
        if load_config().get("force_ipv4", True):
            guard.enable_ipv4_only()
    except Exception:
        pass
    if release_info is None:
        release_info = check_for_github_update()
    target_version = release_info.get("version") if release_info else None
    if target_version and not release_info.get("available"):
        print("当前版本已经是最新版本了。")
        return None
    if target_version:
        print("最新版本: v{}".format(target_version))
    else:
        print("最新版本: 暂时无法获取（仍可继续更新）")
    asset_base_url = update_asset_base_url(target_version)
    print("更新来源: {}".format(asset_base_url))
    print("现有 config.json、state.json 和日志会保留。")
    confirm_text = "下载并安装 GitHub main 分支最新版本"
    if target_version:
        confirm_text = "下载并安装 GitHub v{}".format(target_version)
    if confirm_update and not yes_no(confirm_text, True):
        print("已取消更新。")
        return None

    installer_url = asset_base_url + "/install.sh"
    checksum_url = asset_base_url + "/install.sh.sha256"
    print("正在下载更新和校验文件...")
    try:
        installer = download_update_file(installer_url)
        checksum_text = download_update_file(checksum_url).decode("ascii", "strict").strip()
        expected = checksum_text.split()[0].lower()
        if len(expected) != 64 or any(char not in "0123456789abcdef" for char in expected):
            raise guard.GuardError("GitHub 校验文件格式无效")
        actual = hashlib.sha256(installer).hexdigest()
        if actual != expected:
            raise guard.GuardError("SHA-256 校验失败，已拒绝安装")
    except Exception as exc:
        print("更新下载失败: {}".format(guard.compact_error(exc)))
        return False

    temporary_path = None
    try:
        snapshot = backup_manager.create_program_snapshot(APP_DIR, APP_VERSION)
        print("更新前程序快照: {}".format(snapshot))
        with tempfile.NamedTemporaryFile(prefix="aliyun-guard-update-", suffix=".sh", delete=False) as handle:
            handle.write(installer)
            temporary_path = handle.name
        os.chmod(temporary_path, 0o700)
        print("SHA-256 校验通过: {}".format(actual))
        result = subprocess.call(
            ["/bin/sh", temporary_path, "--update"],
            stdin=subprocess.DEVNULL,
        )
    except Exception as exc:
        print("执行更新失败: {}".format(guard.compact_error(exc)))
        return False
    finally:
        if temporary_path:
            try:
                os.unlink(temporary_path)
            except OSError:
                pass

    if result != 0:
        print("更新安装器退出码: {}".format(result))
        return False
    print("GitHub 最新版本已安装，后台服务已重启。")
    return True


def backup_restore_menu():
    while True:
        title("备份、恢复与版本回滚")
        snapshots = backup_manager.list_program_snapshots(app_dir=APP_DIR)
        print("程序回滚快照: {} 个".format(len(snapshots)))
        print(" 1) 创建加密备份")
        print(" 2) 预览备份差异")
        print(" 3) 恢复加密备份")
        print(" 4) 回滚到更新前程序版本")
        print(" 5) 返回")
        choice = prompt_int("请输入序号", 1, 1, 5)
        if choice == 5:
            return
        try:
            if choice == 1:
                password = prompt_secret("备份密码（至少 8 个字符）")
                confirmation = prompt_secret("再次输入备份密码")
                if password != confirmation:
                    print("两次输入的密码不一致。")
                    continue
                path = backup_manager.create_backup(
                    password,
                    guard.CONFIG_FILE.parent,
                    include_state=yes_no("包含状态文件", True),
                    include_logs=yes_no("包含日志", True),
                )
                print("加密备份已创建: {}".format(path))
            elif choice in (2, 3):
                path = Path(prompt("备份文件完整路径", required=True)).expanduser()
                password = prompt_secret("备份密码")
                preview = backup_manager.preview_restore(
                    path, password, guard.CONFIG_FILE.parent
                )
                summary = preview.get("summary", {})
                print(
                    "备份配置: {} 个实例，{} 个节点".format(
                        summary.get("instances", 0), summary.get("nodes", 0)
                    )
                )
                for item in preview.get("files", []):
                    print(" - {:<9} {}".format(item["action"], item["path"]))
                if choice == 3 and yes_no("确认按以上差异恢复", False):
                    result = backup_manager.restore_backup(
                        path, password, guard.CONFIG_FILE.parent
                    )
                    print("已恢复 {} 个文件。".format(len(result["restored"])))
                    print("恢复前安全备份: {}".format(result["safety_backup"]))
                    run_control("restart")
            elif choice == 4:
                if not snapshots:
                    print("当前没有程序回滚快照。")
                    continue
                for index, path in enumerate(snapshots, 1):
                    print(" {:>2}) {}".format(index, path.name))
                index = prompt_int("选择快照", 1, 1, len(snapshots)) - 1
                if yes_no("确认恢复程序文件并重启服务", False):
                    result = backup_manager.restore_program_snapshot(
                        snapshots[index], APP_DIR
                    )
                    print("程序已回滚到快照版本: {}".format(result["version"]))
                    run_control("restart")
        except backup_manager.BackupError as exc:
            print("操作失败: {}".format(exc))


def collect_s3_backup_settings(config):
    current = s3_backup.normalized_config(config.get("s3_backup", {}))
    title("S3 自动备份设置")
    candidate = dict(current)
    candidate["enabled"] = yes_no("启用 S3 自动备份", current["enabled"])
    candidate["bucket"] = prompt(
        "Bucket 名称", current["bucket"], required=candidate["enabled"]
    )
    candidate["region"] = prompt("AWS/S3 Region", current["region"], required=True)
    candidate["endpoint_url"] = prompt(
        "自定义 Endpoint（AWS S3 留空）", current["endpoint_url"]
    ).rstrip("/")
    candidate["prefix"] = prompt("对象目录前缀", current["prefix"])
    styles = [("auto", "自动"), ("path", "路径寻址"), ("virtual", "虚拟主机寻址")]
    print("\nS3 寻址方式：")
    default_style = next(
        (index for index, item in enumerate(styles, 1) if item[0] == current["addressing_style"]),
        1,
    )
    for index, (_value, label) in enumerate(styles, 1):
        print(" {}) {}".format(index, label))
    candidate["addressing_style"] = styles[
        prompt_int("寻址方式", default_style, 1, len(styles)) - 1
    ][0]
    use_role = yes_no("使用 EC2 IAM Role/环境凭据", not bool(current["access_key_id"]))
    if use_role:
        candidate["access_key_id"] = ""
        candidate["secret_access_key"] = ""
        candidate["session_token"] = ""
    else:
        candidate["access_key_id"] = prompt_secret(
            "AWS Access Key ID",
            keep_existing=not candidate["enabled"] or bool(current["access_key_id"]),
        ) or current["access_key_id"]
        candidate["secret_access_key"] = prompt_secret(
            "AWS Secret Access Key",
            keep_existing=not candidate["enabled"] or bool(current["secret_access_key"]),
        ) or current["secret_access_key"]
        candidate["session_token"] = prompt_secret(
            "AWS Session Token（长期密钥留空）", keep_existing=True
        ) or current["session_token"]
    candidate["backup_password"] = prompt_secret(
        "自动备份加密密码（至少 8 位）",
        keep_existing=not candidate["enabled"] or bool(current["backup_password"]),
    ) or current["backup_password"]
    schedules = [("hourly", "每小时"), ("daily", "每天"), ("weekly", "每周")]
    print("\n自动备份周期：")
    default_schedule = next(
        (index for index, item in enumerate(schedules, 1) if item[0] == current["schedule"]),
        2,
    )
    for index, (_value, label) in enumerate(schedules, 1):
        print(" {}) {}".format(index, label))
    candidate["schedule"] = schedules[
        prompt_int("周期", default_schedule, 1, len(schedules)) - 1
    ][0]
    candidate["time"] = prompt(
        "执行时间 HH:MM（每小时仅使用分钟）", current["time"], required=True
    )
    if candidate["schedule"] == "weekly":
        candidate["weekday"] = prompt_int(
            "星期（0=周一，6=周日）", current["weekday"], 0, 6
        )
    candidate["retention"] = prompt_int(
        "云端和本地保留份数", current["retention"], 1, 365
    )
    candidate["include_state"] = yes_no("包含运行状态", current["include_state"])
    candidate["include_logs"] = yes_no("包含日志", current["include_logs"])
    notifications = [("errors", "仅失败通知"), ("always", "成功和失败都通知"), ("none", "不通知")]
    print("\nTelegram 通知：")
    default_notice = next(
        (index for index, item in enumerate(notifications, 1) if item[0] == current["notification_mode"]),
        1,
    )
    for index, (_value, label) in enumerate(notifications, 1):
        print(" {}) {}".format(index, label))
    candidate["notification_mode"] = notifications[
        prompt_int("通知方式", default_notice, 1, len(notifications)) - 1
    ][0]
    encryptions = [("AES256", "SSE-S3"), ("aws:kms", "SSE-KMS"), ("", "关闭服务端加密")]
    print("\nS3 服务端加密：")
    default_encryption = next(
        (index for index, item in enumerate(encryptions, 1) if item[0] == current["server_side_encryption"]),
        1,
    )
    for index, (_value, label) in enumerate(encryptions, 1):
        print(" {}) {}".format(index, label))
    candidate["server_side_encryption"] = encryptions[
        prompt_int("加密方式", default_encryption, 1, len(encryptions)) - 1
    ][0]
    if candidate["server_side_encryption"] == "aws:kms":
        candidate["kms_key_id"] = prompt_secret(
            "KMS Key ID/ARN", keep_existing=bool(current["kms_key_id"])
        ) or current["kms_key_id"]
    else:
        candidate["kms_key_id"] = ""
    return s3_backup.validate_config(candidate, require_ready=candidate["enabled"])


def print_s3_backups(items):
    if not items:
        print("云端没有 Aliyun Guard 加密备份。")
        return
    for index, item in enumerate(items, 1):
        print(
            " {:>3}) {:<42} {:>8.2f} MiB  {}".format(
                index,
                item["name"][:42],
                float(item["size"]) / 1048576,
                item.get("modified_at", ""),
            )
        )


def s3_backup_menu(config):
    while True:
        current = s3_backup.normalized_config(config.get("s3_backup", {}))
        status = s3_backup.read_status(CONFIG_FILE.parent)
        title("AWS S3 / S3 兼容存储自动备份")
        print("状态: {}".format("已启用" if current["enabled"] else "已关闭"))
        print("Bucket: {}".format(current["bucket"] or "未配置"))
        print("最近成功: {}".format(status.get("last_success_at") or "尚未运行"))
        if status.get("last_error"):
            print("最近错误: {}".format(status["last_error"]))
        print("\n 1) 配置自动备份")
        print(" 2) 测试当前 S3 连接")
        print(" 3) 立即创建并上传加密备份")
        print(" 4) 查看云端备份")
        print(" 5) 从云端预览并恢复")
        print(" 6) 返回")
        choice = prompt_int("请输入序号", 6, 1, 6)
        if choice == 6:
            return
        try:
            if choice == 1:
                candidate = collect_s3_backup_settings(config)
                if candidate["enabled"]:
                    print("正在测试 S3 连接...")
                    result = s3_backup.test_connection(candidate)
                    print("连接成功，延迟约 {} ms。".format(result["latency_ms"]))
                config["s3_backup"] = candidate
                save_config(config)
                print("S3 自动备份设置已保存。")
            elif choice == 2:
                result = s3_backup.test_connection(current)
                print("连接成功：{} / {}，延迟约 {} ms。".format(result["bucket"], result["endpoint"], result["latency_ms"]))
            elif choice == 3:
                result = s3_backup.create_and_upload(current, CONFIG_FILE.parent)
                print("上传成功: s3://{}/{}".format(result["bucket"], result["key"]))
                print("已清理云端旧备份 {} 份。".format(len(result["deleted"])))
            elif choice in (4, 5):
                items = s3_backup.list_backups(current, limit=100)
                print_s3_backups(items)
                if choice == 5 and items:
                    index = prompt_int("选择要恢复的备份", 1, 1, len(items)) - 1
                    path = s3_backup.download_backup(current, items[index]["key"], CONFIG_FILE.parent)
                    try:
                        preview = backup_manager.preview_restore(path, current["backup_password"], CONFIG_FILE.parent)
                        for item in preview.get("files", []):
                            print(" - {:<9} {}".format(item["action"], item["path"]))
                        if yes_no("确认按以上差异恢复并重启服务", False):
                            result = backup_manager.restore_backup(
                                path,
                                current["backup_password"],
                                CONFIG_FILE.parent,
                                include_logs=yes_no("恢复备份中的日志", True),
                            )
                            print("恢复完成，恢复前安全备份: {}".format(result["safety_backup"]))
                            run_control("restart")
                    finally:
                        path.unlink(missing_ok=True)
        except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
            print("S3 备份操作失败: {}".format(exc))


def discover_instances_menu(config):
    title("自动发现阿里云 ECS")
    ak = prompt_secret("AccessKey ID")
    sk = prompt_secret("AccessKey Secret")
    regions_text = prompt(
        "扫描 Region（逗号分隔，留空扫描内置 Region）", ""
    )
    regions = [
        item.strip()
        for item in regions_text.replace(";", ",").split(",")
        if item.strip()
    ]
    if not regions:
        print("正在从阿里云账号读取可用 Region...")
        regions = guard.discover_ecs_regions(ak, sk)
    tag_key = prompt("标签键筛选（可留空）", "")
    tag_value = prompt("标签值筛选（可留空）", "") if tag_key else ""
    if config.get("force_ipv4", True):
        guard.enable_ipv4_only()
    result = guard.discover_ecs_instances(ak, sk, regions, tag_key, tag_value)
    instances = result.get("instances", [])
    for error in result.get("errors", []):
        print("[{}] 扫描失败: {}".format(error["region"], error["error"]))
    if not instances:
        print("没有发现符合条件的 ECS 实例。")
        return
    title("发现 {} 台 ECS".format(len(instances)))
    for index, item in enumerate(instances, 1):
        print(
            "{:>3}) {:<20} {:<18} {:<22} {}".format(
                index,
                item["region"],
                item["status"],
                item["instance_id"],
                item["name"],
            )
        )
    selection = prompt("选择序号（逗号分隔，输入 all 全选）", "all")
    if selection.lower() == "all":
        indexes = list(range(len(instances)))
    else:
        try:
            indexes = sorted(
                {
                    int(value.strip()) - 1
                    for value in selection.replace(";", ",").split(",")
                    if value.strip()
                }
            )
        except ValueError:
            print("选择格式无效。")
            return
    selected = [instances[index] for index in indexes if 0 <= index < len(instances)]
    if not selected:
        print("没有选择有效实例。")
        return
    limit = prompt_float("统一 CDT 关机阈值（GB）", 180, 0.01)
    actions_enabled = yes_no("允许自动开关机", True)
    billing = configure_billing({})
    existing = {
        (str(item.get("ak")), str(item.get("region")), str(item.get("instance_id")))
        for item in config.get("users", [])
    }
    imported = 0
    for item in selected:
        identity = (ak, item["region"], item["instance_id"])
        if identity in existing:
            continue
        config.setdefault("users", []).append(
            {
                "name": item["name"] or item["instance_id"],
                "ak": ak,
                "sk": sk,
                "region": item["region"],
                "instance_id": item["instance_id"],
                "traffic_limit_gb": limit,
                "actions_enabled": actions_enabled,
                "instance_log_enabled": False,
                "paused": False,
                "billing": dict(billing),
                "schedule": dict(guard.DEFAULT_SCHEDULE),
            }
        )
        existing.add(identity)
        imported += 1
    if imported:
        save_config(config)
    print("已导入 {} 台实例，重复实例已跳过。".format(imported))


def show_status(config):
    title("运行状态")
    run_control("backend-status")
    print()
    guard.show_status()
    list_users(config)


def initial_setup(force=False):
    if CONFIG_FILE.exists() and not force:
        config = load_config()
        if config.get("users"):
            print("已有有效配置，不执行首次设置。")
            return 0
    config = default_config()
    title("阿里云保活与 Telegram 通知 - 首次设置")
    print("保活规则：当月 CDT 流量低于阈值时确保 ECS 运行；达到阈值时停止 ECS。")
    print("BSS 账单错误会单独通知，但不会阻断基于 CDT 流量的保活判断。")
    config["interval_seconds"] = prompt_int("检测间隔（秒）", 300, 60, 86400)
    config["notification_mode"] = choose_notification_mode("always")
    config["force_ipv4"] = yes_no("网络请求优先使用 IPv4", True)
    configure_telegram(config, initial=True)
    save_config(config)
    while True:
        if add_user(config, require_success=False):
            if not yes_no("继续添加其他账号或实例", False):
                break
        elif not config.get("users"):
            print("首次安装至少需要一个监控实例。")
            continue
        else:
            break
    configure_web_panel(config, initial=True, restart=False)
    save_config(config)
    print("\n首次配置完成。")
    return 0


def menu():
    setup_needed = not CONFIG_FILE.exists()
    if not setup_needed:
        try:
            setup_needed = not bool(load_config().get("users"))
        except Exception:
            setup_needed = True
    if setup_needed:
        if initial_setup(force=CONFIG_FILE.exists()) != 0:
            return 2
        print("\n首次配置已保存，正在启动后台服务...")
        if run_control("start") != 0:
            print("后台服务启动失败，请在管理面板查看运行状态或日志。")
    update_info = None
    update_checked = False
    while True:
        try:
            config = load_config()
        except Exception as exc:
            print("配置加载失败: {}".format(exc))
            return 2
        if not update_checked:
            if config.get("force_ipv4", True):
                guard.enable_ipv4_only()
            update_info = check_for_github_update()
            update_checked = True
        title("阿里云保活与通知 v{} - 管理面板".format(APP_VERSION))
        if update_info and update_info.get("available"):
            print(yellow_text("发现新版本: v{}（请选择 16 更新）".format(update_info["version"])))
        print(" 1) 查看运行状态")
        print(" 2) 立即执行一轮检测")
        print(" 3) 演练一轮（不执行开关机）")
        print(" 4) 测试 Telegram 通知")
        print(" 5) Telegram 连接与 Bot 控制")
        print(" 6) 查看监控实例")
        print(" 7) 添加监控实例")
        print(" 8) 编辑监控实例")
        print(" 9) 定时开关机设置")
        print("10) 网页控制面板")
        print("11) 暂停/恢复监控实例")
        print("12) 删除监控实例")
        print("13) 修改全局设置")
        print("14) 查看最近日志")
        print("15) 重启后台服务")
        update_hint = ""
        if update_info and update_info.get("available"):
            update_hint = "  " + yellow_text("[有新版本 v{}]".format(update_info["version"]))
        print("16) 更新 GitHub 版本{}".format(update_hint))
        print("17) 备份、恢复与版本回滚")
        print("18) 自动发现并批量导入 ECS")
        print("19) 退出")
        print("20) AWS S3 自动备份")
        print("21) 重置网页登录密码")
        print("22) CDT 流量调度（分组 / DDNS / EIP）")
        choice = prompt_int("请输入序号", 19, 1, 22)
        try:
            if choice == 1:
                show_status(config)
            elif choice == 2:
                run_once(False)
            elif choice == 3:
                run_once(True)
            elif choice == 4:
                test_current_telegram(config)
            elif choice == 5:
                if configure_telegram_connection_settings(config) is not None:
                    save_config(config)
            elif choice == 6:
                list_users(config)
            elif choice == 7:
                add_user(config)
            elif choice == 8:
                edit_user(config)
            elif choice == 9:
                edit_user_schedule(config)
            elif choice == 10:
                configure_web_panel(config)
            elif choice == 11:
                toggle_user(config)
            elif choice == 12:
                delete_user(config)
            elif choice == 13:
                edit_settings(config)
            elif choice == 14:
                show_logs(config)
            elif choice == 15:
                run_control("restart")
            elif choice == 16:
                if update_from_github(release_info=update_info) is True:
                    return 0
            elif choice == 17:
                backup_restore_menu()
            elif choice == 18:
                discover_instances_menu(config)
            elif choice == 19:
                return 0
            elif choice == 20:
                s3_backup_menu(config)
            elif choice == 21:
                reset_web_password(config)
            elif choice == 22:
                cdt_menu.cdt_menu(guard)
        except KeyboardInterrupt:
            print("\n操作已取消。")
        if choice != 19:
            prompt("按回车返回菜单")


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description="阿里云保活交互式管理器")
    subparsers = parser.add_subparsers(dest="command")
    setup = subparsers.add_parser("setup", help="执行首次设置")
    setup.add_argument("--force", action="store_true", help="忽略已有配置并重新设置")
    subparsers.add_parser("menu", help="打开管理面板")
    subparsers.add_parser("status", help="显示状态")
    subparsers.add_parser("add", help="添加实例")
    subparsers.add_parser("refresh-billing", help="强制刷新账单缓存")
    update = subparsers.add_parser("update", help="从 GitHub 更新程序")
    update.add_argument("--yes", action="store_true", help="无需交互确认")
    subparsers.add_parser("version", help="显示当前版本")
    subparsers.add_parser("web", help="显示网页控制面板状态")
    subparsers.add_parser("reset-web-password", help="重置网页登录密码")
    return parser.parse_args(argv)


def main(argv=None):
    guard.configure_logging(console=False)
    args = parse_args(argv)
    try:
        if args.command == "setup":
            return initial_setup(args.force)
        if args.command == "status":
            show_status(load_config())
            return 0
        if args.command == "add":
            config = load_config()
            add_user(config)
            return 0
        if args.command == "refresh-billing":
            return refresh_billing_once()
        if args.command == "update":
            result = update_from_github(confirm_update=not args.yes)
            return 1 if result is False else 0
        if args.command == "version":
            print("Aliyun Guard v{}".format(APP_VERSION))
            return 0
        if args.command == "web":
            return web_panel.show_status()
        if args.command == "reset-web-password":
            return 0 if reset_web_password() else 1
        return menu()
    except guard.GuardError as exc:
        print("错误: {}".format(exc), file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("\n已退出。")
        return 130


if __name__ == "__main__":
    sys.exit(main())
__AG_MANAGER_PY_EOF__
    cat > "$APP_DIR/control.sh" <<'__AG_CONTROL_SH_EOF__'
#!/bin/sh
set -u

APP_DIR=${ALIYUN_GUARD_HOME:-/opt/aliyun-guard}
PYTHON="$APP_DIR/venv/bin/python"
APP="$APP_DIR/aliyun_guard.py"
MANAGER="$APP_DIR/manager.py"
WEB="$APP_DIR/web_panel.py"
BACKEND_FILE="$APP_DIR/service_backend"
SERVICE_NAME="aliyun-guard"

mark_enabled() {
    rm -f "$APP_DIR/disabled"
}

mark_disabled() {
    : > "$APP_DIR/disabled"
    chmod 600 "$APP_DIR/disabled"
}

enable_watchdog_cron() {
    command -v crontab >/dev/null 2>&1 || return 0
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    grep -v '# aliyun-guard-watchdog' "$cron_old" > "$cron_new" || :
    printf '* * * * * ALIYUN_GUARD_HOME=%s ALIYUN_GUARD_CONFIG=%s/config.json ALIYUN_GUARD_STATE=%s/state.json %s %s/watchdog.py >> %s/logs/watchdog.log 2>&1 # aliyun-guard-watchdog\n' \
        "$APP_DIR" "$APP_DIR" "$APP_DIR" "$PYTHON" "$APP_DIR" "$APP_DIR" >> "$cron_new"
    crontab "$cron_new"
    rm -f "$cron_old" "$cron_new"
}

disable_watchdog_cron() {
    command -v crontab >/dev/null 2>&1 || return 0
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    grep -v '# aliyun-guard-watchdog' "$cron_old" > "$cron_new" || :
    if [ -s "$cron_new" ]; then
        crontab "$cron_new"
    else
        crontab -r >/dev/null 2>&1 || true
    fi
    rm -f "$cron_old" "$cron_new"
}

backend() {
    if [ -r "$BACKEND_FILE" ]; then
        sed -n '1p' "$BACKEND_FILE"
    else
        printf '%s\n' unknown
    fi
}

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        printf '%s\n' "请使用 root 权限运行。" >&2
        exit 1
    fi
}

backend_status() {
    current=$(backend)
    printf '调度后端: %s\n' "$current"
    case "$current" in
        systemd)
            systemctl is-enabled "$SERVICE_NAME.service" 2>/dev/null || true
            systemctl is-active "$SERVICE_NAME.service" 2>/dev/null || true
            systemctl is-active "$SERVICE_NAME-watchdog.timer" 2>/dev/null || true
            ;;
        openrc)
            rc-service "$SERVICE_NAME" status 2>/dev/null || true
            ;;
        cron)
            if [ -e "$APP_DIR/disabled" ]; then
                printf '%s\n' "状态: 已暂停"
            else
                printf '%s\n' "状态: 已启用"
            fi
            crontab -l 2>/dev/null | grep '# aliyun-guard' || true
            ;;
        *)
            printf '%s\n' "未识别调度后端，请重新运行安装器修复。"
            return 1
            ;;
    esac
}

start_service() {
    need_root
    current=$(backend)
    case "$current" in
        systemd)
            mark_enabled
            systemctl enable --now "$SERVICE_NAME.service"
            systemctl enable --now "$SERVICE_NAME-watchdog.timer"
            ;;
        openrc)
            mark_enabled
            enable_watchdog_cron
            rc-update add "$SERVICE_NAME" default >/dev/null 2>&1 || true
            rc-service "$SERVICE_NAME" start
            ;;
        cron)
            mark_enabled
            enable_watchdog_cron
            "$PYTHON" "$WEB" ensure >/dev/null 2>&1 || true
            printf '%s\n' "cron 调度已启用。"
            ;;
        *)
            printf '%s\n' "未知调度后端: $current" >&2
            return 1
            ;;
    esac
}

stop_service() {
    need_root
    current=$(backend)
    case "$current" in
        systemd)
            mark_disabled
            systemctl disable --now "$SERVICE_NAME-watchdog.timer" >/dev/null 2>&1 || true
            systemctl disable --now "$SERVICE_NAME.service"
            ;;
        openrc)
            mark_disabled
            disable_watchdog_cron
            rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
            rc-service "$SERVICE_NAME" stop
            ;;
        cron)
            mark_disabled
            disable_watchdog_cron
            "$PYTHON" "$WEB" stop >/dev/null 2>&1 || true
            printf '%s\n' "cron 调度已暂停。"
            ;;
        *)
            printf '%s\n' "未知调度后端: $current" >&2
            return 1
            ;;
    esac
}

restart_service() {
    need_root
    current=$(backend)
    case "$current" in
        systemd)
            mark_enabled
            systemctl restart "$SERVICE_NAME.service"
            systemctl enable --now "$SERVICE_NAME-watchdog.timer"
            systemctl is-active "$SERVICE_NAME.service"
            ;;
        openrc)
            mark_enabled
            enable_watchdog_cron
            rc-service "$SERVICE_NAME" restart
            ;;
        cron)
            mark_enabled
            enable_watchdog_cron
            "$PYTHON" "$APP" scheduled
            "$PYTHON" "$WEB" restart
            ;;
        *)
            printf '%s\n' "未知调度后端: $current" >&2
            return 1
            ;;
    esac
}

show_help() {
    cat <<'EOF'
用法: aliyun-guard [命令]

不带命令             打开交互式管理面板
status                查看服务和最近检测状态
run                    立即执行一轮检测并通知
dry-run                演练一轮，不执行开关机
test-telegram          发送 Telegram 测试消息
refresh-billing        强制刷新所有实例账单缓存
web                    查看网页控制面板地址和状态
reset-web-password     重置网页登录密码
update                 从 GitHub 下载并安装最新版本
version                显示当前版本号
logs                   查看最近 100 行日志
logs-follow            持续查看日志
start|stop|restart     管理后台调度
add                    交互式添加实例
uninstall              交互式卸载
help                   显示本帮助
EOF
}

if [ ! -x "$PYTHON" ] || [ ! -f "$APP" ]; then
    printf '%s\n' "程序不完整，请重新运行安装器。" >&2
    exit 1
fi

command_name=${1:-menu}
case "$command_name" in
    menu)
        exec "$PYTHON" "$MANAGER" menu
        ;;
    status)
        backend_status
        printf '\n'
        exec "$PYTHON" "$APP" status
        ;;
    backend-status)
        backend_status
        ;;
    run|once)
        exec "$PYTHON" "$APP" once
        ;;
    dry-run)
        exec "$PYTHON" "$APP" once --dry-run
        ;;
    test-telegram)
        exec "$PYTHON" "$APP" test-telegram
        ;;
    refresh-billing)
        exec "$PYTHON" "$APP" refresh-billing
        ;;
    web)
        exec "$PYTHON" "$MANAGER" web
        ;;
    reset-web-password)
        exec "$PYTHON" "$MANAGER" reset-web-password
        ;;
    update)
        exec "$PYTHON" "$MANAGER" update
        ;;
    version|-V|--version)
        exec "$PYTHON" "$MANAGER" version
        ;;
    logs)
        if [ -f "$APP_DIR/logs/guard.log" ]; then
            tail -n 100 "$APP_DIR/logs/guard.log"
        else
            printf '%s\n' "日志尚未生成。"
        fi
        ;;
    logs-follow)
        touch "$APP_DIR/logs/guard.log"
        exec tail -f "$APP_DIR/logs/guard.log"
        ;;
    start)
        start_service
        ;;
    stop)
        stop_service
        ;;
    restart)
        restart_service
        ;;
    add)
        exec "$PYTHON" "$MANAGER" add
        ;;
    uninstall)
        need_root
        exec "$APP_DIR/uninstall.sh"
        ;;
    help|-h|--help)
        show_help
        ;;
    *)
        printf '未知命令: %s\n\n' "$command_name" >&2
        show_help >&2
        exit 2
        ;;
esac
__AG_CONTROL_SH_EOF__
    cat > "$APP_DIR/uninstall.sh" <<'__AG_UNINSTALL_SH_EOF__'
#!/bin/sh
set -eu

APP_DIR=${ALIYUN_GUARD_HOME:-/opt/aliyun-guard}
BACKEND_FILE="$APP_DIR/service_backend"
SERVICE_NAME="aliyun-guard"

if [ "$(id -u)" -ne 0 ]; then
    printf '%s\n' "请使用 root 权限运行。" >&2
    exit 1
fi

if [ -r /dev/tty ]; then
    exec 3</dev/tty
else
    exec 3<&0
fi

printf '%s\n' "此操作将停止服务并删除 $APP_DIR。"
while true; do
    printf '%s' "确认卸载？输入 Y/N : "
    if ! IFS= read -r answer <&3; then
        printf '\n%s\n' "无法读取确认输入，已取消卸载。"
        exit 1
    fi
    case "$answer" in
        y|Y) break ;;
        n|N)
            printf '%s\n' "已取消卸载。"
            exit 0
            ;;
        *) printf '%s\n' "输入无效，请输入 Y 或 N。" ;;
    esac
done

printf '%s' "卸载前备份 config.json 到 /root？[Y/n]: "
IFS= read -r backup <&3 || backup=""
case "$backup" in
    n|N|no|NO) ;;
    *)
        if [ -f "$APP_DIR/config.json" ]; then
            backup_dir="/root/aliyun-guard-backup-$(date +%Y%m%d-%H%M%S)"
            mkdir -p "$backup_dir"
            cp "$APP_DIR/config.json" "$backup_dir/config.json"
            chmod 600 "$backup_dir/config.json"
            printf '配置已备份到 %s\n' "$backup_dir/config.json"
        fi
        ;;
esac

backend=unknown
if [ -r "$BACKEND_FILE" ]; then
    backend=$(sed -n '1p' "$BACKEND_FILE")
fi

if [ -x "$APP_DIR/venv/bin/python" ] && [ -f "$APP_DIR/web_panel.py" ]; then
    "$APP_DIR/venv/bin/python" "$APP_DIR/web_panel.py" stop >/dev/null 2>&1 || true
fi

case "$backend" in
    systemd)
        systemctl disable --now "$SERVICE_NAME.service" >/dev/null 2>&1 || true
        systemctl disable --now "$SERVICE_NAME-watchdog.timer" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/$SERVICE_NAME.service" \
            "/etc/systemd/system/$SERVICE_NAME-watchdog.service" \
            "/etc/systemd/system/$SERVICE_NAME-watchdog.timer"
        systemctl daemon-reload >/dev/null 2>&1 || true
        ;;
    openrc)
        rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
        rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/$SERVICE_NAME"
        rm -f "/etc/periodic/1min/$SERVICE_NAME-watchdog"
        ;;
    cron)
        cron_old=$(mktemp)
        cron_new=$(mktemp)
        crontab -l > "$cron_old" 2>/dev/null || :
        grep -v '# aliyun-guard' "$cron_old" > "$cron_new" || :
        if [ -s "$cron_new" ]; then
            crontab "$cron_new"
        else
            crontab -r >/dev/null 2>&1 || true
        fi
        rm -f "$cron_old" "$cron_new"
        ;;
esac

if [ -L /usr/local/bin/aliyun-guard ] || [ -f /usr/local/bin/aliyun-guard ]; then
    rm -f /usr/local/bin/aliyun-guard
fi
if [ -L /usr/local/bin/ag ] && [ "$(readlink /usr/local/bin/ag 2>/dev/null || true)" = "$APP_DIR/control.sh" ]; then
    rm -f /usr/local/bin/ag
fi
rm -rf "$APP_DIR"
printf '%s\n' "阿里云保活程序已卸载。"
__AG_UNINSTALL_SH_EOF__
    chmod 700 "$APP_DIR/control.sh" "$APP_DIR/uninstall.sh"
    chmod 700 "$APP_DIR/aliyun_guard.py" "$APP_DIR/manager.py" "$APP_DIR/backup_manager.py" "$APP_DIR/s3_backup.py" "$APP_DIR/watchdog.py" "$APP_DIR/telegram_proxy.py" "$APP_DIR/telegram_control.py" "$APP_DIR/web_actions.py" "$APP_DIR/web_panel.py" "$APP_DIR/cdt_engine.py" "$APP_DIR/cdt_panel.py" "$APP_DIR/cdt_actions.py" "$APP_DIR/cdt_bot.py" "$APP_DIR/aliyun_rpc.py" "$APP_DIR/ddns.py" "$APP_DIR/notify_templates.py" "$APP_DIR/cdt_menu.py"
    chmod 600 "$APP_DIR/web_panel.html" "$APP_DIR/web_panel_cdt.html" "$APP_DIR/web_panel_cdt.css" "$APP_DIR/web_panel_cdt.js"
    chmod 700 "$APP_DIR"
    chmod 700 "$APP_DIR/logs"
    [ ! -f "$APP_DIR/config.json" ] || chmod 600 "$APP_DIR/config.json"
    [ ! -f "$APP_DIR/state.json" ] || chmod 600 "$APP_DIR/state.json"
    "$VENV_DIR/bin/python" -m py_compile \
        "$APP_DIR/aliyun_guard.py" \
        "$APP_DIR/manager.py" \
        "$APP_DIR/backup_manager.py" \
        "$APP_DIR/s3_backup.py" \
        "$APP_DIR/watchdog.py" \
        "$APP_DIR/telegram_proxy.py" \
        "$APP_DIR/telegram_control.py" \
        "$APP_DIR/web_actions.py" \
        "$APP_DIR/cdt_engine.py" \
        "$APP_DIR/cdt_panel.py" \
        "$APP_DIR/cdt_actions.py" \
        "$APP_DIR/cdt_bot.py" \
        "$APP_DIR/aliyun_rpc.py" \
        "$APP_DIR/ddns.py" \
        "$APP_DIR/notify_templates.py" "$APP_DIR/cdt_menu.py" \
        "$APP_DIR/web_panel.py"
    sh -n "$APP_DIR/control.sh"
    sh -n "$APP_DIR/uninstall.sh"
    mkdir -p /usr/local/bin
    ln -sf "$APP_DIR/control.sh" "$BIN_LINK"
    existing_shortcut=$(command -v ag 2>/dev/null || true)
    if [ -n "$existing_shortcut" ] && [ "$existing_shortcut" != "$SHORT_BIN_LINK" ]; then
        say "${YELLOW}快捷命令 ag 已被其他程序占用（$existing_shortcut），仅安装完整命令 aliyun-guard。${RESET}"
    elif [ -e "$SHORT_BIN_LINK" ] || [ -L "$SHORT_BIN_LINK" ]; then
        if [ "$(readlink "$SHORT_BIN_LINK" 2>/dev/null || true)" = "$APP_DIR/control.sh" ]; then
            ln -sf "$APP_DIR/control.sh" "$SHORT_BIN_LINK"
            SHORTCUT_AVAILABLE=yes
        else
            say "${YELLOW}快捷命令 ag 已被其他程序占用，仅安装完整命令 aliyun-guard。${RESET}"
        fi
    else
        ln -s "$APP_DIR/control.sh" "$SHORT_BIN_LINK"
        SHORTCUT_AVAILABLE=yes
    fi
}

remove_cron_entry() {
    if ! command -v crontab >/dev/null 2>&1; then
        return
    fi
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    grep -v '# aliyun-guard' "$cron_old" > "$cron_new" || :
    if [ -s "$cron_new" ]; then
        crontab "$cron_new"
    else
        crontab -r >/dev/null 2>&1 || true
    fi
    rm -f "$cron_old" "$cron_new"
}

setup_watchdog_cron() {
    command -v crontab >/dev/null 2>&1 || return 0
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    grep -v '# aliyun-guard-watchdog' "$cron_old" > "$cron_new" || :
    if [ "$START_BACKEND" = yes ]; then
        printf '* * * * * %s/bin/python %s/watchdog.py >> %s/logs/watchdog.log 2>&1 # aliyun-guard-watchdog\n' \
            "$VENV_DIR" "$APP_DIR" "$APP_DIR" >> "$cron_new"
    fi
    crontab "$cron_new"
    rm -f "$cron_old" "$cron_new"
}

setup_systemd() {
    cat > "/etc/systemd/system/$SERVICE_NAME.service" <<EOF
[Unit]
Description=Aliyun ECS keepalive and CDT traffic guard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
Environment=PYTHONUNBUFFERED=1
Environment=ALIYUN_GUARD_HOME=$APP_DIR
Environment=ALIYUN_GUARD_CONFIG=$APP_DIR/config.json
Environment=ALIYUN_GUARD_STATE=$APP_DIR/state.json
ExecStart=$VENV_DIR/bin/python $APP_DIR/aliyun_guard.py daemon
Restart=always
RestartSec=10
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
    cat > "/etc/systemd/system/$SERVICE_NAME-watchdog.service" <<EOF
[Unit]
Description=Aliyun Guard heartbeat watchdog
After=network-online.target

[Service]
Type=oneshot
User=root
WorkingDirectory=$APP_DIR
Environment=PYTHONUNBUFFERED=1
Environment=ALIYUN_GUARD_HOME=$APP_DIR
Environment=ALIYUN_GUARD_CONFIG=$APP_DIR/config.json
Environment=ALIYUN_GUARD_STATE=$APP_DIR/state.json
ExecStart=$VENV_DIR/bin/python $APP_DIR/watchdog.py
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
EOF
    cat > "/etc/systemd/system/$SERVICE_NAME-watchdog.timer" <<EOF
[Unit]
Description=Check Aliyun Guard heartbeat every minute

[Timer]
OnBootSec=3min
OnUnitActiveSec=60s
AccuracySec=10s
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 644 "/etc/systemd/system/$SERVICE_NAME.service"
    chmod 644 "/etc/systemd/system/$SERVICE_NAME-watchdog.service" "/etc/systemd/system/$SERVICE_NAME-watchdog.timer"
    if [ -f "/etc/init.d/$SERVICE_NAME" ]; then
        rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/$SERVICE_NAME"
    fi
    remove_cron_entry
    printf '%s\n' systemd > "$APP_DIR/service_backend"
    systemctl daemon-reload
    if [ "$START_BACKEND" = yes ]; then
        rm -f "$APP_DIR/disabled"
        systemctl enable --now "$SERVICE_NAME.service"
        systemctl enable --now "$SERVICE_NAME-watchdog.timer"
    else
        : > "$APP_DIR/disabled"
        chmod 600 "$APP_DIR/disabled"
        systemctl disable "$SERVICE_NAME.service" >/dev/null 2>&1 || true
        systemctl stop "$SERVICE_NAME.service" >/dev/null 2>&1 || true
        systemctl disable "$SERVICE_NAME-watchdog.timer" >/dev/null 2>&1 || true
        systemctl stop "$SERVICE_NAME-watchdog.timer" >/dev/null 2>&1 || true
    fi
}

setup_openrc() {
    cat > "/etc/init.d/$SERVICE_NAME" <<EOF
#!/sbin/openrc-run
name="Aliyun ECS keepalive and CDT traffic guard"
description="Aliyun ECS keepalive and CDT traffic guard"
command="$VENV_DIR/bin/python"
command_args="$APP_DIR/aliyun_guard.py daemon"
command_background="yes"
pidfile="/run/$SERVICE_NAME.pid"
output_log="$APP_DIR/logs/service.log"
error_log="$APP_DIR/logs/service.log"
export ALIYUN_GUARD_HOME="$APP_DIR"
export ALIYUN_GUARD_CONFIG="$APP_DIR/config.json"
export ALIYUN_GUARD_STATE="$APP_DIR/state.json"

depend() {
    need net
    after firewall
}
EOF
    chmod 755 "/etc/init.d/$SERVICE_NAME"
    rm -f "/etc/systemd/system/$SERVICE_NAME.service"
    rm -f "/etc/systemd/system/$SERVICE_NAME-watchdog.service" "/etc/systemd/system/$SERVICE_NAME-watchdog.timer"
    remove_cron_entry
    printf '%s\n' openrc > "$APP_DIR/service_backend"
    if [ "$START_BACKEND" = yes ]; then
        rm -f "$APP_DIR/disabled"
        setup_watchdog_cron
        rc-update add "$SERVICE_NAME" default >/dev/null 2>&1 || true
        rc-service "$SERVICE_NAME" restart >/dev/null 2>&1 || rc-service "$SERVICE_NAME" start
    else
        : > "$APP_DIR/disabled"
        chmod 600 "$APP_DIR/disabled"
        rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
        rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
    fi
}

start_cron_service() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
    elif command -v rc-service >/dev/null 2>&1; then
        rc-update add crond default >/dev/null 2>&1 || true
        rc-service crond start >/dev/null 2>&1 || true
    elif command -v service >/dev/null 2>&1; then
        service cron start >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true
    elif command -v crond >/dev/null 2>&1; then
        crond >/dev/null 2>&1 || true
    fi
}

setup_cron() {
    command -v crontab >/dev/null 2>&1 || die "系统没有 systemd/OpenRC，也没有 crontab，无法安装调度任务。"
    cron_old=$(mktemp)
    cron_new=$(mktemp)
    crontab -l > "$cron_old" 2>/dev/null || :
    grep -v '# aliyun-guard' "$cron_old" > "$cron_new" || :
    printf '* * * * * ALIYUN_GUARD_HOME=%s ALIYUN_GUARD_CONFIG=%s/config.json ALIYUN_GUARD_STATE=%s/state.json %s/bin/python %s/aliyun_guard.py scheduled >> %s/logs/cron.log 2>&1 # aliyun-guard\n' \
        "$APP_DIR" "$APP_DIR" "$APP_DIR" "$VENV_DIR" "$APP_DIR" "$APP_DIR" >> "$cron_new"
    printf '* * * * * ALIYUN_GUARD_HOME=%s ALIYUN_GUARD_CONFIG=%s/config.json ALIYUN_GUARD_STATE=%s/state.json %s/bin/python %s/web_panel.py ensure >> %s/logs/web-supervisor.log 2>&1 # aliyun-guard-web\n' \
        "$APP_DIR" "$APP_DIR" "$APP_DIR" "$VENV_DIR" "$APP_DIR" "$APP_DIR" >> "$cron_new"
    if [ "$START_BACKEND" = yes ]; then
        printf '* * * * * ALIYUN_GUARD_HOME=%s ALIYUN_GUARD_CONFIG=%s/config.json ALIYUN_GUARD_STATE=%s/state.json %s/bin/python %s/watchdog.py >> %s/logs/watchdog.log 2>&1 # aliyun-guard-watchdog\n' \
            "$APP_DIR" "$APP_DIR" "$APP_DIR" "$VENV_DIR" "$APP_DIR" "$APP_DIR" >> "$cron_new"
    fi
    crontab "$cron_new"
    rm -f "$cron_old" "$cron_new"
    if [ "$START_BACKEND" = yes ]; then
        rm -f "$APP_DIR/disabled"
    else
        : > "$APP_DIR/disabled"
        chmod 600 "$APP_DIR/disabled"
    fi
    printf '%s\n' cron > "$APP_DIR/service_backend"
    start_cron_service
    if [ "$START_BACKEND" = yes ]; then
        "$VENV_DIR/bin/python" "$APP_DIR/web_panel.py" ensure >/dev/null 2>&1 || \
            say "${YELLOW}网页面板暂未启动，cron 将在一分钟内自动重试。${RESET}"
    fi
}

setup_backend() {
    say "${YELLOW}[5/6] 配置后台调度...${RESET}"
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] && systemctl show-environment >/dev/null 2>&1; then
        setup_systemd
    elif command -v rc-service >/dev/null 2>&1 && rc-status >/dev/null 2>&1; then
        setup_openrc
    else
        setup_cron
    fi
    chmod 600 "$APP_DIR/service_backend"
}

prepare_configuration() {
    say "${YELLOW}[4/6] 检查首次配置状态...${RESET}"
    if [ -s "$APP_DIR/config.json" ]; then
        chmod 600 "$APP_DIR/config.json"
        START_BACKEND=yes
        say "${GREEN}已保留现有配置，安装完成后自动恢复后台服务。${RESET}"
    else
        START_BACKEND=no
        say "${YELLOW}尚未配置账号。安装完成后需手动输入管理命令。${RESET}"
    fi
}

finish() {
    say "${YELLOW}[6/6] 验证运行状态...${RESET}"
    sleep 1
    "$APP_DIR/control.sh" backend-status || true
    say ""
    say "${GREEN}安装完成。${RESET}"
    version_text=$("$VENV_DIR/bin/python" "$APP_DIR/manager.py" version)
    say "当前版本: ${CYAN}$version_text${RESET}"
    if [ "$START_BACKEND" = no ]; then
        say "${YELLOW}管理面板不会自动打开。请返回命令行后手动输入以下命令：${RESET}"
        say "完整命令: ${CYAN}aliyun-guard${RESET}"
        if [ "$SHORTCUT_AVAILABLE" = yes ]; then
            say "快捷命令: ${CYAN}ag${RESET}"
        fi
        say "首次打开时会进入配置向导；配置成功后后台服务才会启动。"
        return
    fi
    say "管理面板: ${CYAN}aliyun-guard${RESET}"
    if [ "$SHORTCUT_AVAILABLE" = yes ]; then
        say "快捷面板: ${CYAN}ag${RESET}"
    fi
    say "立即检测: ${CYAN}aliyun-guard run${RESET}"
    say "演练检测: ${CYAN}aliyun-guard dry-run${RESET}"
    say "查看状态: ${CYAN}aliyun-guard status${RESET}"
    say "查看日志: ${CYAN}aliyun-guard logs${RESET}"
    say "网页面板: ${CYAN}aliyun-guard web${RESET}"
    say "更新版本: ${CYAN}aliyun-guard update${RESET}"
}

detect_os
existing_menu
handle_legacy_monitor
install_packages
find_python
mkdir -p "$APP_DIR"
create_venv
stop_old_backend
preserve_local_data
write_payload
restore_local_data
prepare_configuration
setup_backend
finish
