#!/bin/sh

WORK_DIR="/root/sb"
SB_BIN="$WORK_DIR/sing-box"
CF_BIN="$WORK_DIR/cloudflared"
SB_CONF="$WORK_DIR/config.json"
INFO_FILE="$WORK_DIR/node_info.txt"
SB_SVC="/etc/systemd/system/sing-box.service"
CF_SVC="/etc/systemd/system/cloudflared.service"

# 1. 基础环境检查
check_env() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "错误：请使用 root 用户运行此脚本！"
        exit 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "错误：当前系统未检测到 systemctl (systemd)，不支持此脚本管理服务。"
        exit 1
    fi
}

# 2. 安装依赖
install_deps() {
    need_pkg=""
    command -v curl >/dev/null 2>&1 || need_pkg="$need_pkg curl"
    command -v tar >/dev/null 2>&1 || need_pkg="$need_pkg tar"
    if [ -n "$need_pkg" ]; then
        echo "正在安装缺失的基础工具:$need_pkg ..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y && apt-get install -y $need_pkg
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y $need_pkg
        elif command -v yum >/dev/null 2>&1; then
            yum install -y $need_pkg
        else
            echo "无法自动安装依赖，请手动安装:$need_pkg"
            return 1
        fi
    fi
    return 0
}

# 3. 检测系统架构
detect_arch() {
    raw_arch=$(uname -m)
    case "$raw_arch" in
        x86_64|amd64)
            ARCH="amd64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            echo "错误：不支持的 CPU 架构 ($raw_arch)，仅支持 amd64/x86_64 和 arm64/aarch64。"
            return 1
            ;;
    esac
    return 0
}

# 4. 选项 a：安装 sing-box 和 cloudflared
do_install() {
    install_deps || return 1
    detect_arch || return 1

    echo "========================================"
    echo " 检测到系统架构: $ARCH"
    echo " 安装目录: $WORK_DIR"
    echo "========================================"

    # 如果已有旧服务运行，先停止，防止覆盖二进制时报错 Text file busy
    systemctl stop sing-box cloudflared 2>/dev/null || true
    mkdir -p "$WORK_DIR"

    # 下载 sing-box
    echo "[1/4] 正在获取 sing-box 最新版本..."
    LATEST_URL=$(curl -sIL -o /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest)
    LATEST_URL=${LATEST_URL%/}
    TAG=${LATEST_URL##*/}
    VER=${TAG#v}

    if [ -z "$VER" ] || [ "$TAG" = "latest" ]; then
        echo "获取 sing-box 最新版本失败，请检查网络连接！"
        return 1
    fi

    SB_URL="https://github.com/SagerNet/sing-box/releases/download/${TAG}/sing-box-${VER}-linux-${ARCH}.tar.gz"
    TMP_DIR=$(mktemp -d)
    echo "正在下载 sing-box ($TAG - $ARCH)..."
    if ! curl -fL "$SB_URL" -o "$TMP_DIR/sb.tar.gz"; then
        echo "sing-box 下载失败：$SB_URL"
        rm -rf "$TMP_DIR"
        return 1
    fi

    if ! tar -xzf "$TMP_DIR/sb.tar.gz" -C "$TMP_DIR"; then
        echo "sing-box 解压失败！"
        rm -rf "$TMP_DIR"
        return 1
    fi

    FOUND_SB=$(find "$TMP_DIR" -type f -name "sing-box" | head -n 1)
    if [ -z "$FOUND_SB" ]; then
        echo "解压后未找到 sing-box 可执行文件！"
        rm -rf "$TMP_DIR"
        return 1
    fi
    mv -f "$FOUND_SB" "$SB_BIN"
    chmod +x "$SB_BIN"
    rm -rf "$TMP_DIR"
    echo "sing-box 下载完成：$SB_BIN"

    # 下载 cloudflared
    echo "[2/4] 正在下载 cloudflared ($ARCH)..."
    CF_URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}"
    if ! curl -fL "$CF_URL" -o "$CF_BIN"; then
        echo "cloudflared 下载失败：$CF_URL"
        return 1
    fi
    chmod +x "$CF_BIN"
    echo "cloudflared 下载完成：$CF_BIN"

    # 获取用户输入
    echo "[3/4] 配置参数..."
    while true; do
        printf "请输入 VLESS 本地监听端口 [直接回车默认 42000]: "
        read -r INPUT_PORT
        [ -z "$INPUT_PORT" ] && INPUT_PORT="42000"
        case "$INPUT_PORT" in
            ''|*[!0-9]*)
                echo "端口必须为纯数字，请重新输入！"
                continue
                ;;
        esac
        if [ "$INPUT_PORT" -ge 1 ] && [ "$INPUT_PORT" -le 65535 ]; then
            PORT="$INPUT_PORT"
            break
        else
            echo "端口范围必须在 1 到 65535 之间！"
        fi
    done

    while true; do
        printf "请输入 Cloudflare Tunnel Token (可粘贴整段命令或 eyJ... 字符串): "
        read -r RAW_TOKEN
        CF_TOKEN=$(printf '%s' "$RAW_TOKEN" | tr -d "\r\n\"'" | awk '{print $NF}')
        if [ -z "$CF_TOKEN" ]; then
            echo "Token 不能为空，请重新输入！"
        else
            break
        fi
    done

    printf "请选择 cloudflared 隧道协议: [1] http2 (推荐，防NAT/LXD容器断UDP) [2] auto (默认QUIC) [默认 1]: "
    read -r PROTO_CHOICE
    if [ "$PROTO_CHOICE" = "2" ]; then
        CF_ARGS="tunnel --no-autoupdate run --token $CF_TOKEN"
        CF_PROTO="auto"
    else
        CF_ARGS="tunnel --no-autoupdate --protocol http2 run --token $CF_TOKEN"
        CF_PROTO="http2"
    fi

    # 自动随机生成 UUID 和 WS Path
    UUID=$("$SB_BIN" generate uuid)
    RAND_STR=$("$SB_BIN" generate uuid | tr -d '-' | cut -c 1-10)
    WS_PATH="/$RAND_STR"

    # 写入 sing-box 配置文件
    cat << EOF > "$SB_CONF"
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "127.0.0.1",
      "listen_port": $PORT,
      "users": [
        {
          "uuid": "$UUID"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "$WS_PATH"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    if ! "$SB_BIN" check -c "$SB_CONF"; then
        echo "错误：生成的 sing-box 配置文件校验未通过！"
        return 1
    fi

    # 写入 systemd 服务文件
    echo "[4/4] 正在创建并启动系统自启动服务..."
    cat << EOF > "$SB_SVC"
[Unit]
Description=sing-box service
After=network.target

[Service]
Type=simple
WorkingDirectory=$WORK_DIR
ExecStart=$SB_BIN run -c $SB_CONF
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    cat << EOF > "$CF_SVC"
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
ExecStart=$CF_BIN $CF_ARGS
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable --now sing-box cloudflared

    # 保存节点信息方便日后查看
    cat << EOF > "$INFO_FILE"
================ 节点配置信息 ================
监听地址 : 127.0.0.1:$PORT
协议     : VLESS + WS (无本地TLS，由CF边缘提供TLS)
UUID     : $UUID
WS 路径  : $WS_PATH
隧道协议 : $CF_PROTO

--- Cloudflare Zero Trust 网页后台配置 ---
服务类型 : HTTP
URL      : 127.0.0.1:$PORT

--- 客户端连接参数 ---
地址     : 你的CF域名 或 优选域名/优选IP
端口     : 443
UUID     : $UUID
流控     : 留空
传输协议 : ws
路径     : $WS_PATH
Host/SNI : 你在CF隧道绑定的真实域名
TLS      : 开启 (tls)
==============================================
EOF

    echo ""
    echo "安装并启动完成！"
    cat "$INFO_FILE"
}

# 5. 选项 b：管理服务（启动 / 停止 / 重启 / 状态 / 日志）
do_manage() {
    if [ ! -f "$SB_SVC" ] || [ ! -f "$CF_SVC" ]; then
        echo "未检测到系统服务文件，请先执行选项 a 进行安装！"
        return 1
    fi

    while true; do
        echo ""
        echo "------ 服务管理 ------"
        echo "1. 启动 sing-box 和 cloudflared"
        echo "2. 停止 sing-box 和 cloudflared"
        echo "3. 重启 sing-box 和 cloudflared"
        echo "4. 查看运行状态"
        echo "5. 查看 sing-box 实时日志 (Ctrl+C 退出)"
        echo "6. 查看 cloudflared 实时日志 (Ctrl+C 退出)"
        echo "0. 返回主菜单"
        printf "请选择 [0-6]: "
        read -r sub_choice

        case "$sub_choice" in
            1)
                systemctl start sing-box cloudflared
                echo "已发送启动指令。"
                systemctl --no-pager status sing-box cloudflared | grep -E "●|Active:"
                ;;
            2)
                systemctl stop sing-box cloudflared
                echo "已停止服务。"
                ;;
            3)
                systemctl daemon-reload
                systemctl restart sing-box cloudflared
                echo "已重启服务。"
                systemctl --no-pager status sing-box cloudflared | grep -E "●|Active:"
                ;;
            4)
                systemctl --no-pager status sing-box cloudflared
                ;;
            5)
                journalctl -u sing-box -f
                ;;
            6)
                journalctl -u cloudflared -f
                ;;
            0)
                break
                ;;
            *)
                echo "无效选项，请重新输入。"
                ;;
        esac
    done
}

# 6. 选项 c：彻底卸载
do_uninstall() {
    printf "警告：确定要停止服务并彻底删除 /root/sb 及所有配置和自启动文件吗？[y/N]: "
    read -r confirm
    case "$confirm" in
        y|Y|yes|YES)
            echo "正在停止并禁用服务..."
            systemctl stop sing-box cloudflared 2>/dev/null || true
            systemctl disable sing-box cloudflared 2>/dev/null || true
            echo "正在删除自启动文件..."
            rm -f "$SB_SVC" "$CF_SVC"
            systemctl daemon-reload
            echo "正在删除二进制文件与配置目录 ($WORK_DIR)..."
            rm -rf "$WORK_DIR"
            echo "卸载完成！所有二进制文件、配置及系统服务已清除。"
            ;;
        *)
            echo "已取消卸载。"
            ;;
    esac
}

# 7. 选项 d：查看当前节点信息
do_show_info() {
    if [ -f "$INFO_FILE" ]; then
        cat "$INFO_FILE"
    elif [ -f "$SB_CONF" ]; then
        echo "未找到汇总文件，直接输出配置文件内容："
        cat "$SB_CONF"
    else
        echo "当前尚未安装或配置文件不存在。"
    fi
}

# 主菜单
main() {
    check_env
    while true; do
        echo ""
        echo "========================================"
        echo "  sing-box + Cloudflare Tunnel 管理脚本"
        echo "========================================"
        echo "  a. 安装 sing-box 和 cloudflared (到 /root/sb)"
        echo "  b. 启动 / 停止 / 重启 / 查看日志"
        echo "  c. 卸载并彻底删除二进制、配置及自启动文件"
        echo "  d. 查看当前节点配置信息 (端口/UUID/Path)"
        echo "  0. 退出脚本"
        echo "========================================"
        printf "请输入选项 [a/b/c/d/0]: "
        read -r choice

        case "$choice" in
            a|A) do_install ;;
            b|B) do_manage ;;
            c|C) do_uninstall ;;
            d|D) do_show_info ;;
            0)
                echo "退出脚本。"
                exit 0
                ;;
            *)
                echo "输入有误，请输入 a、b、c、d 或 0。"
                ;;
        esac
    done
}

main
