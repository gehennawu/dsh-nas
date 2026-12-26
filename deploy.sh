#!/usr/bin/env bash
# ============================================================
# dsh-nas Linux NAS 一键部署脚本
# 检查：环境 / 文件完整性 / 密钥与域名占位符 / 数据目录权限
#       / 端口冲突 / 代理连通性；进入构建阶段前交互选择 dsh 版本
#       （Dockerfile 锁定 / npm latest 正式版 / npm next 预览版 / npm alpha 预览版，写回 Dockerfile），
#       然后构建并启动、等待健康，最后验证 dsh 仅监听回环；
#       全部通过后仅清理带本项目专用标签的 dangling 旧 dsh 镜像。
# 用法:
#   ./deploy.sh                     # 完整检查 + 构建 + 启动
#   ./deploy.sh --skip-build        # 跳过构建，直接用现有镜像启动
#   ./deploy.sh --proxy-host 192.168.1.5:7890   # 代理不在本机时指定（构建+运行时，写入 .env）
#   ./deploy.sh --alpha                     # 升级到 npm alpha 预览版
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTHELIA_CONF="$SCRIPT_DIR/authelia/configuration.yml"
USERS_DB="$SCRIPT_DIR/authelia/users_database.yml"
CADDYFILE="$SCRIPT_DIR/caddy/Caddyfile"
# 手机 PWA 兼容规则（三个入口模式共用）：Edge Android 把已安装 PWA 窗口的启动导航标为
# Sec-Fetch-Site: cross-site，DSH 请求信任栅栏会在认证前返回 403；且 DSH cookie 为
# SameSite=Strict，跨站标记导航不携带 cookie，冷启动会反复要求配对。对策：顶层文档导航
# 删除该标记（API/fetch 等其它请求仍被 DSH 拦截）；launch.html 顶层导航改由 200
# meta-refresh 跳板承接，使冷启动先落同源页面、cookie 得以携带。注意：本变量以单引号
# 定义（内含反引号 Caddyfile 字面量），heredoc 里经 $PWA_COMPAT_RULES 展开不会二次求值。
PWA_COMPAT_RULES='    @pwa_xsdoc {
        header Sec-Fetch-Site cross-site
        header Sec-Fetch-Mode navigate
        header Sec-Fetch-Dest document
    }
    header @pwa_xsdoc -Sec-Fetch-Site
    @pwa_launch {
        header Sec-Fetch-Dest document
        header Sec-Fetch-Mode navigate
        path /dsh-pwa/launch.html
    }
    header @pwa_launch Content-Type "text/html; charset=utf-8"
    header @pwa_launch Cache-Control "no-store"
    header @pwa_launch Referrer-Policy "no-referrer"
    respond @pwa_launch `<!doctype html><html lang=zh-CN><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>DSH</title><p>正在打开 DSH… <a href=/>继续</a></p><script>location.replace("/")</script><meta http-equiv=refresh content="1; url=/">` 200'
DATA_DIR="$SCRIPT_DIR/data/dsh"
WORKSPACE_DIR="$SCRIPT_DIR/data/workspace"
PROXY=""                       # 默认值在参数解析后按探测到的局域网 IP 生成；空值 = 直连
PROXY_RESOLVED=0               # 代理决策是否已解析（--proxy-host 参数/.env 已保存/交互询问任一即置 1）
LAN_IP=""                      # 本机出口局域网 IP（构建代理建议值的来源）
SKIP_BUILD=0
SETUP_FORCE=0
SETUP_WIZARD_RAN=0
DSH_TRUSTED_DOMAIN_CHANGED=0
COOKIE_MAX_AGE_ARG=0
COOKIE_MAX_AGE_ARG_VALUE=""
DSH_COOKIE_MAX_AGE_DAYS=""
DSH_COOKIE_MAX_AGE_CHANGED=0
UPGRADE_MODE=0
LATEST_MODE=0
ALPHA_MODE=0
UPGRADE_ROLLBACK_ARMED=0
UPGRADE_COMMITTED=0
UPGRADE_SWITCHED=0
UPGRADE_SWITCH_ATTEMPTED=0
UPGRADE_LOCK_FD=9
UPGRADE_TXN_DIR=""
# 升级快照和锁放在 root-only 状态目录，脱离一切 UID 1000 可写/可改名的项目路径
# （README 的 chown 只覆盖 data/dsh 与 data/workspace），避免回滚时被容器篡改。
# 升级只能由宿主机 CLI 以 root（sudo）执行。
UPGRADE_STATE_ROOT="/var/lib/dsh-nas-upgrade"
UPGRADE_BACKUP_ROOT="$UPGRADE_STATE_ROOT/config-backup"
UPGRADE_ENV_EARLY_DIR=""
COMPOSE=""
UPGRADE_OLD_DSH_EXISTS=0
UPGRADE_OLD_AUTHELIA_EXISTS=0
UPGRADE_OLD_CADDY_EXISTS=0
UPGRADE_OLD_DSH_RUNNING=0
UPGRADE_OLD_AUTHELIA_RUNNING=0
UPGRADE_OLD_CADDY_RUNNING=0
UPGRADE_OLD_STACK_RUNNING=0
UPGRADE_OLD_DSH_CONTAINER_ID=""
UPGRADE_OLD_AUTHELIA_CONTAINER_ID=""
UPGRADE_OLD_CADDY_CONTAINER_ID=""
UPGRADE_OLD_DSH_IMAGE_REF=""
UPGRADE_OLD_AUTHELIA_IMAGE_REF=""
UPGRADE_OLD_CADDY_IMAGE_REF=""
UPGRADE_ENV_SNAPSHOT_READY=0
UPGRADE_ENV_ROLLBACK_ARMED=0
UPGRADE_FULL_SNAPSHOT_READY=0
INTERNAL_PORT=13080     # 反代入口模式（lucky/CF）Caddy 内部 http 监听端口
FRONT_BIND_ADDRESS=127.0.0.1  # Caddy 反代入口监听地址；远程 Lucky 时为本机局域网 IP
FRONT_PROXY_SOURCE_IP=""      # 远程 Lucky 的直连来源 IP；空值表示同机/不启用来源限制
MODE_DIRECT_80_443='direct-80-443'
MODE_DIRECT_443_ONLY='direct-443-only'
MODE_FRONT_PROXY='front-proxy'
ENTRY_MODE="$MODE_DIRECT_443_ONLY"  # 向导生成并写入 Caddyfile 标记；旧配置兼容回退为 443-only
PUBLIC_PORT=443         # 公网访问 HTTPS 端口（前置反代监听端口；443 则 URL 不带端口）

# 公网 URL 辅助：443 端口省略，非标端口带上 :PORT
pub_url() { # $1=host
  if [ "$PUBLIC_PORT" = "443" ]; then echo "https://$1"; else echo "https://$1:$PUBLIC_PORT"; fi
}

# ---------- 一次性 token URL 辅助 ----------
# 从 dsh 容器日志取最新一条带 `?token=` 的 `dsh web:` 行（token 行之后 dsh 还会打一行
# "opening the default browser" 提示，必须以 ?token= 过滤掉；进程重启后旧 token 失效，取最新一条）。
dsh_web_token() {
  docker logs dsh 2>/dev/null | grep 'dsh web:' | grep -E '\?token=' | tail -n 1 | grep -oE '\?token=[^ )]+' | head -n 1 | sed 's/^?token=//'
}
# Caddyfile 站点行中的 dsh 域名；剥掉协议与行内端口（反代模式行内是内部端口 $INTERNAL_PORT，不是公网端口）。
caddyfile_dsh_host() { # $1=Caddyfile
  grep -oE '^https?://dsh\.[^ {]+' "$1" 2>/dev/null | head -n 1 | sed -E 's#^https?://##; s#:[0-9]+$##'
}
# 反代入口模式下从 authelia_url 还原公网 HTTPS 端口；缺失或直连模式按 443 处理。
caddyfile_public_port() { # $1=Caddyfile
  local p
  p=$(grep -oE 'authelia_url=https?://[^[:space:]{}]+' "$1" 2>/dev/null | head -n 1 | sed -n 's#.*:\([0-9][0-9]*\)$#\1#p')
  [ -n "$p" ] && printf '%s' "$p" || printf '443'
}
# 拼接完整公网 token URL（https://host[:端口]/?token=…）；域名或 token 缺失时输出空串。
web_token_url() { # $1=host $2=port $3=token
  [ -n "$1" ] && [ -n "$3" ] || return 0
  if [ "$2" = "443" ] || [ -z "$2" ]; then printf 'https://%s/?token=%s' "$1" "$3"
  else printf 'https://%s:%s/?token=%s' "$1" "$2" "$3"; fi
}
SET_PROXY_ARG=0
PROFILE_ARGS=""

# ---------- 输出样式 ----------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
  C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_G=""; C_Y=""; C_R=""; C_B=""; C_0=""
fi
PASS=0; FAIL=0; WARN=0
ok()   { PASS=$((PASS+1)); echo "  ${C_G}✓${C_0} $1"; }
warn() { WARN=$((WARN+1)); echo "  ${C_Y}⚠${C_0} $1"; }
fail() { FAIL=$((FAIL+1)); echo "  ${C_R}✗${C_0} $1"; }
UI_STARTED_AT=$SECONDS
elapsed_time() {
  local elapsed=$((SECONDS - UI_STARTED_AT))
  printf '%s分%02d秒' "$((elapsed / 60))" "$((elapsed % 60))"
}
section() {
  local title="$1"
  if [[ "$title" =~ ^([1-8])\.\ (.*)$ ]]; then
    printf '\n%s[%s/8] %s%s\n' "$C_B" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$C_0"
    printf '  累计耗时: %s\n' "$(elapsed_time)"
  else
    printf '\n%s== %s ==%s\n' "$C_B" "$title" "$C_0"
  fi
}
health_label() {
  case "$1" in
    healthy) printf '已就绪' ;;
    starting) printf '启动中' ;;
    unhealthy) printf '检查未通过' ;;
    missing) printf '状态不可读' ;;
    *) printf '%s' "$1" ;;
  esac
}
# 保留普通文本行；首次、状态变化或每约 15 秒更新，避免长等待无反馈或日志刷屏。
health_progress() { # $1=场景 $2=等待秒数 $3=dsh $4=Authelia $5=Caddy
  printf '  %s · 已等待 %s秒 / 等待窗口约240秒\n' "$1" "$2"
  printf '    dsh: %s | Authelia: %s | Caddy: %s\n' \
    "$(health_label "$3")" "$(health_label "$4")" "$(health_label "$5")"
}

usage() {
  echo "用法: $0 [--skip-build] [--proxy-host HOST:PORT] [--setup] [--upgrade] [--latest|--alpha]"
  echo "  --skip-build        跳过镜像构建，直接用现有镜像"
  echo "  --proxy-host ADDR   代理地址（如 192.168.1.5:7890）；构建与运行时都生效，"
  echo "                      写入 .env 的 DSH_PROXY（compose 自动读取）"
  echo ""
  echo "代理选择：Docker 环境检查通过后（以及同意自动安装/升级前）会交互询问是否"
  echo "使用代理，选择持久化到 .env（DSH_PROXY= 空值表示直连）；--proxy-host 参数"
  echo "或 .env 已配置时不再询问"
  echo "  --setup             强制重跑配置向导（可换域名/入口/密码；原文件备份为 .bak，Authelia 密钥保留）"
  echo "                      向导还会选择是否启用/更新 DSH 反代域名 patch，并保存 DSH_TRUSTED_DOMAIN"
  echo "                      前置反代可选择同机 Lucky 或跨机 Lucky（跨机时限制来源 IP）"
  echo "  --upgrade           升级需 root（sudo）；跳过 Caddy/Authelia 向导，但仍询问是否启用/更新 dsh 域名 patch；"
  echo "                      若 127.0.0.1:3080 被非预期进程/容器占用，会询问手动停止或由脚本自动停止"
  echo "  --latest            自动升级到 npm 最新正式版：查询 @deepseek-ai/dsh latest，更新版本号后"
  echo "                      构建（隐含 --upgrade；需已完成一次正常部署；仍询问 patch）"
  echo "  --alpha             自动升级到 npm alpha 预览版：查询 @deepseek-ai/dsh alpha，更新版本号后"
  echo "                      构建（隐含 --upgrade；需已完成一次正常部署；仍询问 patch）"
  echo "  --cookie-max-age DAYS"
  echo "                      dsh Web 浏览器会话 cookie 有效期（正整数天数）。v0.1.2+ 一次性 token"
  echo "                      认证用它签发 cookie（默认 30 天）；写入 .env 的 DSH_COOKIE_MAX_AGE_DAYS，"
  echo "                      entrypoint 生成 --patch overlay，无需改镜像"
  echo ""
  echo "  ./deploy.sh url     打印最新一条 dsh web 启动 URL 并自动拼接公网地址"
  echo "                      （https://dsh.example.com[:端口]/?token=…，浏览器打开即完成/续期会话 cookie；token 属敏感信息）"
  echo "  ./deploy.sh update-script"
  echo "                      升级本脚本（git 拉取远端 main，只允许快进；自动保护 Caddyfile/"
  echo "                      Authelia 配置与 Dockerfile 版本选择，不触碰 .env 与 data/）"
  echo "                      如有未保护的本地修改或暂存内容与上游不一致，停止更新。"
  echo ""
  echo "交互构建前会询问要安装的 dsh 版本：Dockerfile 锁定版（默认）/ npm latest"
  echo "正式版 / npm next 预览版 / npm alpha 预览版，选择后写入 Dockerfile；--skip-build 不构建不询问，"
  echo "--latest/--alpha 已自动选定对应 dist-tag 不再询问"
}

# ---------- ./deploy.sh url：打印最新一条 dsh web 启动 URL（含一次性 token）并拼好公网地址 ----------
if [ "${1:-}" = "url" ]; then
  if [ $# -ne 1 ]; then echo "错误: url 不接受其它参数"; exit 1; fi
  line=$(docker logs dsh 2>/dev/null | grep 'dsh web:' | tail -n 1)
  if [ -z "$line" ]; then
    echo "未找到 dsh web 启动 URL；容器 dsh 可能未运行或日志为空。"
    echo "首次部署请先运行: $0"
    exit 1
  fi
  url_token=$(dsh_web_token)
  url_host=$(caddyfile_dsh_host "$CADDYFILE")
  url_port=$(caddyfile_public_port "$CADDYFILE")
  if [ -n "$url_token" ] && [ -n "$url_host" ]; then
    echo "  ${C_B}$(web_token_url "$url_host" "$url_port" "$url_token")${C_0}"
  else
    # 日志里无 ?token= 行时回退原始输出（仅剩浏览器打开提示行等，无法拼 URL）
    echo "$line"
  fi
  echo "提示: v0.1.2-alpha.1+ 该 URL 带一次性 token（属敏感信息，勿外传）；"
  echo "      浏览器打开后自动签发/续期会话 cookie（默认 30 天，可用 --cookie-max-age 调整）。"
  exit 0
fi

# ---------- ./deploy.sh update-script：升级本脚本（只更新脚本文件，不碰任何配置） ----------
if [ "${1:-}" = "update-script" ]; then
  [ $# -eq 1 ] || { echo "错误: update-script 不接受其它参数"; exit 1; }
  [ -d "$SCRIPT_DIR/.git" ] || {
    echo "错误: $SCRIPT_DIR 不是 git 仓库（当初未用 git clone 部署？），无法自升级。"
    echo "      请手动替换脚本文件，或改用它法：git clone https://github.com/gehennawu/dsh-nas.git"
    exit 1
  }
  command -v git >/dev/null 2>&1 || { echo "错误: 未找到 git 命令（NAS 缺 git？）"; exit 1; }
  cd "$SCRIPT_DIR" || exit 1

  # 该分支整体先由 bash 解析完成，再更新磁盘上的 deploy.sh。
  set -e
  update_fail() { echo "错误: $*" >&2; exit 1; }
  exec 8>>.git/dsh-update.lock
  flock -n 8 || update_fail '已有脚本更新正在执行'
  for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply index.lock; do
    [ ! -e ".git/$state" ] || update_fail "请先完成 Git 操作：$state"
  done
  git symbolic-ref -q HEAD >/dev/null || update_fail '请切回部署分支后再更新'
  git fetch origin main || update_fail '拉取 origin/main 失败，未更新本地文件'
  old=$(git rev-parse HEAD)
  new=$(git rev-parse 'FETCH_HEAD^{commit}')
  if [ "$old" = "$new" ]; then
    echo "脚本已是最新（${old:0:8}），无需更新"
    exit 0
  fi
  git merge-base --is-ancestor "$old" "$new" || update_fail '无法快进，请先检查分叉或浅克隆历史'
  echo "本地: ${old:0:8} -> 远端: ${new:0:8}"
  protected=(caddy/Caddyfile authelia/configuration.yml authelia/users_database.yml)
  exclude=()
  for file in "${protected[@]}" Dockerfile; do
    [ -f "$file" ] && [ ! -L "$file" ] && [[ $(git ls-tree "$new" -- "$file") == '100644 blob '* ]] ||
      update_fail "本地或远端缺少普通配置文件：$file"
    exclude+=(":(exclude)$file")
  done
  git diff --quiet -- . "${exclude[@]}" || update_fail '存在未暂存修改，请先备份并处理（git diff --stat）'
  git diff --cached --quiet "$old" -- Dockerfile "${protected[@]}" || update_fail '配置或版本锁有暂存修改，请先检查'
  # 已暂存的补丁仅在对应条目与上游完全一致时接收，绝不清空本地修改。
  staged=$(git write-tree)
  tmp=$(mktemp -d .git/dsh-update.XXXXXXXX)
  applied=0
  cleanup_update() {
    local rc=$?
    trap - EXIT INT TERM HUP
    if [ "$rc" != 0 ] && [ "$(git rev-parse HEAD)" = "$old" ] && [ "$applied" = 1 ]; then
      echo "更新失败，正在还原；恢复副本保留在 $tmp" >&2
      if [ -s "$tmp/package.patch" ] && git apply -R --check --whitespace=nowarn "$tmp/package.patch" 2>/dev/null; then
        git apply -R --whitespace=nowarn "$tmp/package.patch" || echo '请检查工作区差异' >&2
      fi
      cp -p "$tmp/Dockerfile" Dockerfile || echo '请从恢复副本还原 Dockerfile' >&2
      cp -p "$tmp/index" .git/index || echo '请从恢复副本还原索引' >&2
    else
      case "$tmp" in .git/dsh-update.????????) rm -r -- "$tmp" ;; esac
    fi
  }
  trap cleanup_update EXIT
  trap 'exit 130' INT TERM HUP
  git diff --cached --no-renames --name-only -z "$old" > "$tmp/staged"
  while IFS= read -r -d '' file; do
    git --literal-pathspecs diff --cached --quiet "$new" -- "$file" || update_fail "暂存修改与上游不一致：$file"
  done < "$tmp/staged"
  git diff --quiet "$old" "$new" -- .env data authelia/data caddy/data caddy/config || update_fail '上游涉及运行数据，拒绝自动更新'
  # 先生成已经嵌入本机版本的完整新 Dockerfile，绝不把上游默认版本写到部署路径。
  pin=$(sed -n 's/^ARG DSH_VERSION=//p' Dockerfile)
  [[ $pin =~ ^[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9.+-]*$ ]] || update_fail '无法识别 Dockerfile 版本锁'
  for rev in "$old" "$new"; do
    git show "$rev:Dockerfile" > "$tmp/template"
    [ "$(grep -c '^ARG DSH_VERSION=' "$tmp/template")" = 1 ] || update_fail '上游 Dockerfile 版本声明已变更'
    sed "s/^ARG DSH_VERSION=.*/ARG DSH_VERSION=$pin/" "$tmp/template" > "$tmp/pinned"
    if [ "$rev" = "$old" ]; then
      cmp -s Dockerfile "$tmp/pinned" || update_fail 'Dockerfile 除版本号外还有本地修改'
    fi
  done
  git diff --src-prefix=a/ --dst-prefix=b/ --binary --no-renames --no-ext-diff --no-textconv "$staged" "$new" -- . "${exclude[@]}" > "$tmp/package.patch"
  cp -p Dockerfile "$tmp/Dockerfile"
  cp -p .git/index "$tmp/index"
  if [ -s "$tmp/package.patch" ]; then
    git apply --index --check --whitespace=nowarn "$tmp/package.patch" || update_fail '本地路径冲突，请先备份并处理'
  fi
  applied=1
  if [ -s "$tmp/package.patch" ]; then git apply --index --whitespace=nowarn "$tmp/package.patch"; fi
  git reset -q "$new" -- Dockerfile "${protected[@]}"
  git update-index --skip-worktree "${protected[@]}"
  [ "$(git write-tree)" = "$(git rev-parse "$new^{tree}")" ] || update_fail '暂存树校验失败'
  if ! cmp -s Dockerfile "$tmp/pinned"; then
    chmod --reference=Dockerfile "$tmp/pinned"
    mv -f -- "$tmp/pinned" Dockerfile
  fi
  git update-ref -m 'update-script: fast-forward origin/main' HEAD "$new" "$old"
  echo "脚本已更新：${new:0:8}；保留 DSH $pin 和本地认证配置，未重启服务。"
  exit 0
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    --setup) SETUP_FORCE=1 ;;
    --upgrade) UPGRADE_MODE=1 ;;
    --latest) LATEST_MODE=1; UPGRADE_MODE=1 ;;
    --alpha) ALPHA_MODE=1; UPGRADE_MODE=1 ;;
    --proxy-host)
      [ $# -ge 2 ] || { echo "错误: --proxy-host 需要一个地址（如 192.168.1.5:7890）"; exit 1; }
      PROXY="http://$2"; SET_PROXY_ARG=1; shift ;;
    --cookie-max-age)
      [ $# -ge 2 ] || { echo "错误: --cookie-max-age 需要一个正整数天数"; exit 1; }
      COOKIE_MAX_AGE_ARG=1; COOKIE_MAX_AGE_ARG_VALUE="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1"; usage; exit 1 ;;
  esac
  shift
done

if [ "$LATEST_MODE" -eq 1 ] && [ "$ALPHA_MODE" -eq 1 ]; then
  echo "错误: --latest 与 --alpha 不能同时使用；请选择一个 npm dist-tag"
  exit 1
fi

if [ "$UPGRADE_MODE" -eq 1 ] && [ "$SKIP_BUILD" -eq 1 ]; then
  echo "错误: --upgrade/--latest/--alpha 不能与 --skip-build 同时使用；升级必须重新构建 dsh 镜像"
  exit 1
fi

# ---------- 默认代理地址：探测本机出口局域网 IP ----------
# 为什么默认不用 127.0.0.1：构建（docker compose build）的 RUN 步骤在 BuildKit 独立
# 网络命名空间里执行，容器内的 127.0.0.1 是构建容器自身而非宿主——即使 Clash 就装在
# NAS 本机，构建阶段也必须用宿主局域网 IP（且代理需允许局域网访问 allow-lan）。
# 运行时容器是 host 网络，127.0.0.1 与局域网 IP 都可达；单一地址取两者交集 = 局域网 IP。
detect_lan_ip() {
  local ip=""
  # 首选：去 1.1.1.1 的路由源地址 = 真实出口网卡 IP（不受 docker/libvirt 网桥干扰）
  if command -v ip >/dev/null 2>&1; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
      | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
  fi
  # 兜底：hostname -I 过滤回环/CGNAT/docker 网桥/链路本地段后取第一个
  if [ -z "$ip" ] && command -v hostname >/dev/null 2>&1; then
    ip=$(hostname -I 2>/dev/null | tr ' ' '\n' \
      | grep -vE '^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.12[27]\.|169\.254\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' \
      | head -n 1)
  fi
  [ -n "$ip" ] && printf '%s' "$ip"
}
LAN_IP="$(detect_lan_ip || true)"
if [ -n "$PROXY" ]; then
  :   # --proxy-host 已显式指定
elif [ -n "$LAN_IP" ]; then
  PROXY="http://${LAN_IP}:7890"
else
  PROXY="http://127.0.0.1:7890"   # 探测失败；交互阶段会提示构建可能需要局域网地址
fi

# ---------- .env 幂等写入（保留其它配置行） ----------
# 升级模式必须先锁定并保存原始 .env，再允许 --proxy-host/patch 选择写入新值。
# 该早期快照只负责恢复 .env；完整配置快照在环境检查阶段继续建立。
capture_upgrade_env_before_mutation() {
  [ "$UPGRADE_MODE" -eq 1 ] || return 0
  [ "$UPGRADE_ENV_SNAPSHOT_READY" -eq 1 ] && return 0
  mkdir -p "$UPGRADE_ENV_EARLY_DIR" || return 1
  chmod 700 "$UPGRADE_ENV_EARLY_DIR" 2>/dev/null || return 1
  rm -f "$UPGRADE_ENV_EARLY_DIR/.env.before" "$UPGRADE_ENV_EARLY_DIR/.env.absent" 2>/dev/null || true
  if [ -f "$ENV_FILE" ]; then
    cp -p "$ENV_FILE" "$UPGRADE_ENV_EARLY_DIR/.env.before" || return 1
    chmod 600 "$UPGRADE_ENV_EARLY_DIR/.env.before" 2>/dev/null || return 1
    UPGRADE_ENV_EXISTED=1
  else
    : > "$UPGRADE_ENV_EARLY_DIR/.env.absent" || return 1
    chmod 600 "$UPGRADE_ENV_EARLY_DIR/.env.absent" 2>/dev/null || return 1
    UPGRADE_ENV_EXISTED=0
  fi
  UPGRADE_ENV_SNAPSHOT_READY=1
  UPGRADE_ENV_ROLLBACK_ARMED=1
}
env_upsert() { # $1=key $2=value
  local key="$1" value="$2" tmp
  touch "$ENV_FILE" 2>/dev/null || return 1
  tmp=$(mktemp "${ENV_FILE}.tmp.XXXXXX") || return 1
  if ! awk -v key="$key" -v value="$value" '
    BEGIN { prefix = key "="; found = 0 }
    index($0, prefix) == 1 {
      if (!found) { print prefix value; found = 1 }
      next
    }
    { print }
    END { if (!found) print prefix value }
  ' "$ENV_FILE" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! atomic_replace_file "$tmp" "$ENV_FILE"; then
    rm -f "$tmp"
    return 1
  fi
}

# ---------- DSH 反代域名 patch 选择 ----------
# DSH_TRUSTED_DOMAIN 只保存 hostname，不含协议、端口或路径。
# 空值表示保持原始 loopback-only 行为；非空值由 Compose 作为 Docker build arg
# 传给 Dockerfile，在 root 构建阶段 patch dsh-client-connection 的 client bundle 与 Host API 栅栏。
valid_trusted_domain() { # $1=hostname
  local domain="$1"
  [ -n "$domain" ] || return 0
  [[ "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

valid_cookie_max_age() { # $1=天数；空值 = 关闭（用 dsh 默认 30 天）
  local days="$1"
  [ -n "$days" ] || return 0
  [[ "$days" =~ ^[0-9]+$ ]] || return 1
  [ "$days" -ge 1 ] && [ "$days" -le 3650 ] 2>/dev/null
}

valid_ipv4() { # $1=IPv4 address
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do
    [ "$octet" -le 255 ] 2>/dev/null || return 1
  done
}

valid_front_bind_address() { # $1=Caddy bind address；允许 127.0.0.1 或具体局域网 IPv4，拒绝 wildcard
  valid_ipv4 "$1" || return 1
  [ "$1" != "0.0.0.0" ] || return 1
  [ "$1" = "127.0.0.1" ] && return 0
  [[ "$1" != 127.* ]]
}

valid_front_proxy_source_ip() { # $1=Lucky 直连来源；拒绝 wildcard、loopback 和组播地址
  valid_ipv4 "$1" || return 1
  local first=${1%%.*}
  [ "$1" != "0.0.0.0" ] && [ "$1" != "255.255.255.255" ] \
    && [ "$first" -lt 224 ] 2>/dev/null || return 1
  [[ "$1" != 127.* ]]
}

configure_front_proxy_network() {
  local selection="" bind="" source="" default_bind=""
  FRONT_PROXY_CONFIG_CHANGED=0
  echo
  echo "  前置代理位置："
  echo "    1) Lucky 与 DSH 同机（Caddy 仅监听 127.0.0.1）"
  echo "    2) Lucky 在其它机器（Caddy 监听指定局域网 IP，并限制 Lucky 来源）"
  printf "  请输入 1 或 2 [1]: "
  read_line selection || return 1
  [ -z "$selection" ] && selection=1
  case "$selection" in
    1)
      FRONT_BIND_ADDRESS=127.0.0.1
      FRONT_PROXY_SOURCE_IP=""
      FRONT_PROXY_CONFIG_CHANGED=1
      ok "已选择同机前置代理：Caddy 仅监听 127.0.0.1:$INTERNAL_PORT"
      ;;
    2)
      # 这是入站安全配置，不复用 LAN_IP（它是出站代理建议地址，可能来自 VPN/WAN 网卡）。
      # 默认值针对本项目的 NAS/Lucky 拓扑；向导仍要求用户确认并可修改。
      default_bind="192.168.123.131"
      printf "  DSH/NAS 局域网 IPv4（Caddy 监听地址）[%s]: " "$default_bind"
      read_line bind || return 1
      [ -z "$bind" ] && bind="$default_bind"
      if ! valid_front_bind_address "$bind"; then
        fail "无效 Caddy 监听地址: $bind（必须是本机具体局域网 IPv4，不能是 0.0.0.0 或 127.0.0.1）"
        return 1
      fi
      printf "  Lucky 局域网 IPv4（仅允许此来源访问 Caddy）[%s]: " "${SAVED_FRONT_PROXY_SOURCE_IP:-192.168.123.1}"
      read_line source || return 1
      [ -z "$source" ] && source="${SAVED_FRONT_PROXY_SOURCE_IP:-192.168.123.1}"
      [ "$source" = "$bind" ] && { fail "Lucky 来源地址不能与 Caddy 监听地址相同"; return 1; }
      if ! valid_front_proxy_source_ip "$source"; then
        fail "无效 Lucky 来源地址: $source（必须是 IPv4）"
        return 1
      fi
      FRONT_BIND_ADDRESS="$bind"
      FRONT_PROXY_SOURCE_IP="$source"
      FRONT_PROXY_CONFIG_CHANGED=1
      ok "已选择跨机前置代理：Caddy 监听 $FRONT_BIND_ADDRESS:$INTERNAL_PORT，仅允许 Lucky $FRONT_PROXY_SOURCE_IP"
      echo "  ${C_Y}  防火墙仍需允许 $FRONT_PROXY_SOURCE_IP → $FRONT_BIND_ADDRESS:$INTERNAL_PORT，拒绝其它来源${C_0}"
      ;;
    *)
      fail "无效前置代理位置: $selection（应为 1 或 2）"
      return 1
      ;;
  esac
}

configure_trusted_domain() { # $1=已保存 hostname $2=当前 Caddy dsh hostname（可选）
  local saved_domain="$1" suggested_domain="${2:-}" answer="" domain="" confirm=""
  if [ ! -t 0 ]; then
    fail "DSH patch 选择需要交互终端；请在 SSH 终端运行升级，不能通过非交互管道跳过选择"
    return 1
  fi

  saved_domain="${saved_domain,,}"
  suggested_domain="${suggested_domain,,}"
  if [ -n "$saved_domain" ] && ! valid_trusted_domain "$saved_domain"; then
    fail ".env 中的 DSH_TRUSTED_DOMAIN 无效: $saved_domain（只允许 hostname，不含协议、端口、路径或空格）"
    return 1
  fi
  if [ -n "$suggested_domain" ] && ! valid_trusted_domain "$suggested_domain"; then
    fail "Caddyfile 中的 dsh hostname 无效: $suggested_domain"
    return 1
  fi

  DSH_TRUSTED_DOMAIN_CHANGED=0
  echo
  echo "  DSH 反代域名 patch（可选）"
  echo "  作用：让反向代理域名访问时也能使用 rc8+ 的 settings/credentials 等特权 RPC。"
  echo "  安全前提：必须已有 HTTPS + Authelia/其它独立认证层。"
  if [ -n "$saved_domain" ]; then
    echo "  .env 当前 hostname: $saved_domain"
    if [ -n "$suggested_domain" ] && [ "$saved_domain" != "$suggested_domain" ]; then
      echo "  Caddy 当前 dsh hostname: $suggested_domain"
      printf "  回车使用 Caddy 当前 hostname，输入 n 关闭，或输入新的 hostname: "
      read_line answer || return 1
      case "$answer" in
        "") domain="$suggested_domain" ;;
        n|N|no|NO|否) domain="" ;;
        *) domain="$answer" ;;
      esac
    else
      printf "  回车保留，输入 n 关闭，或输入新的 hostname 更换: "
      read_line answer || return 1
      case "$answer" in
        "") domain="$saved_domain" ;;
        n|N|no|NO|否) domain="" ;;
        *) domain="$answer" ;;
      esac
    fi
  else
    printf "  是否启用 patch？[y/N]: "
    read_line answer || return 1
    case "$answer" in
      y|Y|yes|YES|是)
        if [ -n "$suggested_domain" ]; then
          printf "  输入 DSH 公网 hostname [%s]（不含协议/端口）: " "$suggested_domain"
        else
          printf "  输入 DSH 公网 hostname（如 dsh.example.com，不含协议/端口）: "
        fi
        read_line domain || return 1
        [ -n "$domain" ] || domain="$suggested_domain"
        ;;
      *)
        domain=""
        ;;
    esac
  fi

  domain="${domain,,}"
  if [ -n "$domain" ] && ! valid_trusted_domain "$domain"; then
    fail "无效 DSH patch hostname: $domain（只允许 hostname，不含协议、端口、路径或空格）"
    return 1
  fi
  if [ -n "$domain" ]; then
    printf "  确认启用 patch，hostname = %s？[Y/n]: " "$domain"
    read_line confirm || return 1
    case "$confirm" in
      n|N|no|NO|否) domain="" ;;
    esac
  fi

  DSH_TRUSTED_DOMAIN="$domain"
  [ "$saved_domain" = "$DSH_TRUSTED_DOMAIN" ] || DSH_TRUSTED_DOMAIN_CHANGED=1
  if [ -n "$DSH_TRUSTED_DOMAIN" ]; then
    ok "已启用 DSH 反代域名 patch: $DSH_TRUSTED_DOMAIN"
  else
    ok "不启用 DSH 反代域名 patch，保持原始 loopback-only 行为"
  fi
}

persist_trusted_domain() {
  if [ "$DSH_TRUSTED_DOMAIN_CHANGED" -eq 1 ] || ! grep -q '^DSH_TRUSTED_DOMAIN=' "$ENV_FILE" 2>/dev/null; then
    env_upsert DSH_TRUSTED_DOMAIN "$DSH_TRUSTED_DOMAIN" || return 1
    ok "已保存 DSH_TRUSTED_DOMAIN=${DSH_TRUSTED_DOMAIN:-（未启用 patch）}"
  fi
}

# ---------- dsh Web 浏览器会话 cookie 有效期（v0.1.2+ 一次性 token 认证） ----------
# DSH_COOKIE_MAX_AGE_DAYS 空值 = 用 dsh 默认 30 天；非空正整数由 entrypoint.sh
# 生成 --patch overlay 覆盖 connection 行，无需重新构建镜像。
configure_cookie_max_age() { # $1=已保存天数（可为空）
  local saved="$1" answer="" days=""
  if [ ! -t 0 ]; then
    fail "DSH cookie 有效期选择需要交互终端；请在 SSH 终端运行，或用 --cookie-max-age DAYS 参数"
    return 1
  fi

  DSH_COOKIE_MAX_AGE_CHANGED=0
  echo
  echo "  dsh Web 浏览器会话 cookie 有效期（v0.1.2+ 一次性 token 签发，默认 30 天）"
  if [ -n "$saved" ]; then
    printf "  当前 %s 天；回车保留，输入数字更换，输入 off 恢复 dsh 默认 30 天: " "$saved"
  else
    printf "  留空使用 dsh 默认 30 天，或输入天数（如 90）: "
  fi
  read_line answer || return 1
  case "$answer" in
    "") days="$saved" ;;
    off|OFF|n|N) days="" ;;
    *) days="$answer" ;;
  esac
  if ! valid_cookie_max_age "$days"; then
    fail "无效 cookie 有效期: $answer（正整数天数，或留空/off）"
    return 1
  fi
  DSH_COOKIE_MAX_AGE_DAYS="$days"
  [ "$saved" = "$days" ] || DSH_COOKIE_MAX_AGE_CHANGED=1
  ok "dsh 浏览器会话 cookie 有效期 = ${days:-dsh 默认 30 天}"
}

persist_cookie_max_age() {
  if [ "$DSH_COOKIE_MAX_AGE_CHANGED" -eq 1 ] || ! grep -q '^DSH_COOKIE_MAX_AGE_DAYS=' "$ENV_FILE" 2>/dev/null; then
    env_upsert DSH_COOKIE_MAX_AGE_DAYS "$DSH_COOKIE_MAX_AGE_DAYS" || return 1
    ok "已保存 DSH_COOKIE_MAX_AGE_DAYS=${DSH_COOKIE_MAX_AGE_DAYS:-（空 = dsh 默认 30 天）}"
  fi
}

persist_front_proxy_network() {
  [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ] || return 0
  if [ "$FRONT_PROXY_CONFIG_CHANGED" -eq 1 \
     ] || ! grep -q '^FRONT_PROXY_BIND_ADDRESS=' "$ENV_FILE" 2>/dev/null \
     || ! grep -q '^FRONT_PROXY_SOURCE_IP=' "$ENV_FILE" 2>/dev/null; then
    env_upsert FRONT_PROXY_BIND_ADDRESS "$FRONT_BIND_ADDRESS" || return 1
    env_upsert FRONT_PROXY_SOURCE_IP "$FRONT_PROXY_SOURCE_IP" || return 1
    ok "已保存前置代理网络：Caddy=$FRONT_BIND_ADDRESS:$INTERNAL_PORT，Lucky 来源=$FRONT_PROXY_SOURCE_IP"
  fi
}

# 同目录临时文件 + fsync + rename，避免版本/状态文件半写入。
atomic_replace_file() { # $1=temporary file $2=target file
  local tmp="$1" target="$2" dir
  [ -f "$tmp" ] || return 1
  if [ -e "$target" ]; then
    chmod --reference="$target" "$tmp" 2>/dev/null || return 1
    chown --reference="$target" "$tmp" 2>/dev/null || true
  fi
  sync -d "$tmp" 2>/dev/null || sync
  mv -f "$tmp" "$target" || return 1
  dir=$(dirname "$target")
  sync -d "$dir" 2>/dev/null || true
}
valid_dsh_version() { # $1=版本号（semver + 预发布段，与 Dockerfile 唯一版本来源一致）
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]]
}
update_dsh_version_atomic() { # $1=validated version
  local version="$1" file="$SCRIPT_DIR/Dockerfile" tmp count
  valid_dsh_version "$version" || return 1
  count=$(grep -cE '^ARG DSH_VERSION=' "$file" 2>/dev/null || true)
  [ "$count" -eq 1 ] || return 1
  tmp=$(mktemp "${file}.tmp.XXXXXX") || return 1
  if ! cp -p "$file" "$tmp" \
     || ! sed -i -E "s/^ARG DSH_VERSION=.*/ARG DSH_VERSION=$version/" "$tmp" \
     || ! atomic_replace_file "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
}

# ---------- 构建前 dsh 版本选择 ----------
# npm dist-tags：latest = 正式版，next/alpha = 预览版（dist-tags 端点一次返回所有 tag，体积远小于完整元数据）。
npm_dist_tag_version() { # $1=dist-tags JSON $2=tag 名
  printf '%s' "$1" | grep -o "\"$2\": *\"[^\"]*\"" | head -n 1 | cut -d'"' -f4
}

# no-cache GET：curl/wget 自身不缓存，但中间层（转发代理上游、CDN、镜像缓存）可能按 URL
# 缓存响应。版本号查询命中旧缓存会显示/安装过期版本，因此双保险穿透：
#   1) 每次请求追加唯一时间戳参数（date+PID+RANDOM）→ URL 每次不同，
#      按 URL 键控的缓存必然未命中；
#   2) Cache-Control: no-cache / Pragma: no-cache 请求头 → 要求遵守 HTTP 语义的
#      缓存层重新向上游验证。
http_get_nocache() { # $1=超时秒 $2=url [$3=代理URL]
  local timeout="$1" url="$2" proxy="${3:-}" sep nc
  case "$url" in
    *\?*) sep="&" ;;
    *)    sep="?" ;;
  esac
  nc="$(date +%s)-$$-${RANDOM}"
  url="${url}${sep}_nc=${nc}"
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$proxy" ]; then
      curl -s -m "$timeout" -x "$proxy" \
        -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' "$url"
    else
      curl -s -m "$timeout" \
        -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' "$url"
    fi
  elif command -v wget >/dev/null 2>&1; then
    # wget 不认 -x；代理经 https_proxy/http_proxy 环境变量传入
    if [ -n "$proxy" ]; then
      https_proxy="$proxy" http_proxy="$proxy" \
        wget -qO- -T "$timeout" \
          --header='Cache-Control: no-cache' --header='Pragma: no-cache' "$url"
    else
      wget -qO- -T "$timeout" \
        --header='Cache-Control: no-cache' --header='Pragma: no-cache' "$url"
    fi
  else
    return 1
  fi
}

# npm dist-tags 统一入口：直连优先，失败走代理（未配置代理时只试直连）；两次尝试各自独立穿透缓存。
npm_fetch_dist_tags() { # stdout: dist-tags JSON（失败输出空）
  local reg_base="https://registry.npmjs.org/-/package/@deepseek-ai/dsh/dist-tags" out=""
  out=$(http_get_nocache 10 "$reg_base") || out=""
  if [ -z "$out" ] && [ -n "$PROXY" ]; then
    out=$(http_get_nocache 15 "$reg_base" "$PROXY") || out=""
  fi
  printf '%s' "$out"
}

# 进入构建阶段前交互确认要安装的 dsh 版本：
#   1) Dockerfile 当前锁定版本（默认）  2) npm latest 正式版
#   3) npm next 预览版  4) npm alpha 预览版
# 选 2/3/4 时把版本号原子写回 Dockerfile 再构建。
# - --latest/--alpha 已在前面的升级流程自动写入对应 dist-tag，这里不再询问（保持无人值守语义）；
# - --skip-build 不构建，调用方不触发本函数；
# - 非 TTY 或 registry 不可达时降级为保持 Dockerfile 锁定版本（只警告，不阻断）；
# - 升级模式下本函数运行在 backup_upgrade_configs() 之后，选择新版本后若构建/健康失败，
#   EXIT trap 仍会恢复快照中的旧版本号，回滚语义不变。
select_dsh_version() {
  local dockerfile_v latest_v="" next_v="" alpha_v="" tags_json="" answer version
  dockerfile_v=$(sed -n 's/^ARG DSH_VERSION=//p' "$SCRIPT_DIR/Dockerfile" | head -n 1)
  if ! valid_dsh_version "$dockerfile_v"; then
    fail "无法从 Dockerfile 读取有效的 DSH_VERSION: ${dockerfile_v:-（缺失）}"
    return 1
  fi
  [ "$LATEST_MODE" -eq 1 ] && return 0
  [ "$ALPHA_MODE" -eq 1 ] && return 0

  echo
  echo "  正在查询 @deepseek-ai/dsh 的 npm 版本号（latest 正式版 / next、alpha 预览版；每次强制穿透缓存）..."
  tags_json=$(npm_fetch_dist_tags)
  if [ -z "$tags_json" ]; then
    if [ -n "$PROXY" ]; then
      warn "npm registry 直连与代理 $PROXY 均不可达；本次按 Dockerfile 锁定版本 $dockerfile_v 构建"
    else
      warn "npm registry 直连不可达（未配置代理）；本次按 Dockerfile 锁定版本 $dockerfile_v 构建"
    fi
    return 0
  fi
  latest_v=$(npm_dist_tag_version "$tags_json" latest)
  if ! valid_dsh_version "$latest_v"; then
    latest_v=""
    warn "npm dist-tags 未返回有效的 latest 正式版"
  fi
  next_v=$(npm_dist_tag_version "$tags_json" next)
  if ! valid_dsh_version "$next_v"; then
    next_v=""
    warn "npm dist-tags 未返回有效的 next 预览版"
  fi
  alpha_v=$(npm_dist_tag_version "$tags_json" alpha)
  if ! valid_dsh_version "$alpha_v"; then
    alpha_v=""
    warn "npm dist-tags 未返回有效的 alpha 预览版"
  fi
  if [ -z "$latest_v" ] && [ -z "$next_v" ] && [ -z "$alpha_v" ]; then
    warn "npm dist-tags 无可用版本号；本次按 Dockerfile 锁定版本 $dockerfile_v 构建"
    return 0
  fi
  if [ ! -t 0 ]; then
    echo "  非交互环境：跳过版本选择，按 Dockerfile 锁定版本 $dockerfile_v 构建（npm latest=${latest_v:-不可用} next=${next_v:-不可用} alpha=${alpha_v:-不可用}）"
    return 0
  fi

  echo "  选择要安装的 dsh 版本（选择后写入 Dockerfile 的 ARG DSH_VERSION 再构建）："
  echo "    1) Dockerfile 锁定版本: $dockerfile_v（默认，回车保持）"
  [ -n "$latest_v" ] && echo "    2) npm 正式版 (latest): $latest_v"
  [ -n "$next_v" ] && echo "    3) npm 预览版 (next):   $next_v"
  [ -n "$alpha_v" ] && echo "    4) npm 预览版 (alpha):  $alpha_v"
  printf "  请选择 [1]: "
  read_line answer || return 1
  [ -z "$answer" ] && answer=1
  case "$answer" in
    1) version="$dockerfile_v" ;;
    2)
      [ -n "$latest_v" ] || { fail "npm 正式版 (latest) 不可用，无法选择 2"; return 1; }
      version="$latest_v" ;;
    3)
      [ -n "$next_v" ] || { fail "npm 预览版 (next) 不可用，无法选择 3"; return 1; }
      version="$next_v" ;;
    4)
      [ -n "$alpha_v" ] || { fail "npm 预览版 (alpha) 不可用，无法选择 4"; return 1; }
      version="$alpha_v" ;;
    *) fail "无效选项: $answer（应为 1、2、3 或 4）"; return 1 ;;
  esac

  if [ "$version" = "$dockerfile_v" ]; then
    ok "保持 Dockerfile 锁定版本: $dockerfile_v"
    return 0
  fi
  update_dsh_version_atomic "$version" || { fail "无法原子更新 Dockerfile 的 DSH_VERSION"; return 1; }
  ok "dsh 版本已更新: $dockerfile_v → $version"
  return 0
}

# 升级模式只允许改版本并构建 dsh；配置文件由调用方完整保留。
# 升级快照包含版本文件、配置文件、.env、旧镜像 ID 和运行容器配置。
upgrade_lock() {
  [ "$UPGRADE_MODE" -eq 1 ] || return 0
  mkdir -p "$UPGRADE_STATE_ROOT" "$UPGRADE_BACKUP_ROOT" \
    || { echo "错误: 无法创建宿主机升级状态目录: $UPGRADE_STATE_ROOT（升级需要 root，请使用 sudo 运行）"; exit 1; }
  chmod 700 "$UPGRADE_STATE_ROOT" "$UPGRADE_BACKUP_ROOT" 2>/dev/null \
    || { echo "错误: 无法限制宿主机升级状态目录权限"; exit 1; }
  if [ "$(id -u)" -eq 0 ]; then
    chown root:root "$UPGRADE_STATE_ROOT" "$UPGRADE_BACKUP_ROOT" 2>/dev/null \
      || { echo "错误: 宿主机升级状态目录必须属于 root"; exit 1; }
  fi
  local state_mode state_owner
  state_mode=$(stat -c '%a' "$UPGRADE_STATE_ROOT" 2>/dev/null || echo 0)
  state_owner=$(stat -c '%u' "$UPGRADE_STATE_ROOT" 2>/dev/null || echo -1)
  [ "$state_mode" = 700 ] && [ "$state_owner" = 0 ] \
    || { echo "错误: 宿主机升级状态目录必须为 root:root 0700: $UPGRADE_STATE_ROOT"; exit 1; }
  if [ ! -f "$UPGRADE_STATE_ROOT/.upgrade.lock" ]; then
    : > "$UPGRADE_STATE_ROOT/.upgrade.lock" || { echo "错误: 无法创建升级锁文件"; exit 1; }
    chmod 600 "$UPGRADE_STATE_ROOT/.upgrade.lock" 2>/dev/null || exit 1
    [ "$(id -u)" -ne 0 ] || chown root:root "$UPGRADE_STATE_ROOT/.upgrade.lock" 2>/dev/null || exit 1
  fi
  if ! eval "exec $UPGRADE_LOCK_FD>\"$UPGRADE_STATE_ROOT/.upgrade.lock\""; then
    echo "错误: 无法打开升级锁文件（升级需要 root，请使用 sudo 运行）" >&2
    exit 1
  fi
  if command -v flock >/dev/null 2>&1; then
    flock -n "$UPGRADE_LOCK_FD" || { echo "错误: 已有另一个升级/部署事务运行；请等待其完成"; exit 1; }
  else
    echo "错误: 升级需要 GNU flock 以防止并发覆盖版本和镜像"
    exit 1
  fi
  local suffix="$(date +%Y%m%d-%H%M%S)-$$"
  UPGRADE_TXN_DIR="$UPGRADE_BACKUP_ROOT/$suffix"
  while ! mkdir -m 700 "$UPGRADE_TXN_DIR" 2>/dev/null; do
    suffix="$(date +%Y%m%d-%H%M%S)-$$-$RANDOM"
    UPGRADE_TXN_DIR="$UPGRADE_BACKUP_ROOT/$suffix"
  done
  # 事务快照只保留最近 5 次，避免长期升级无限累积
  ls -1dt "$UPGRADE_BACKUP_ROOT"/*/ 2>/dev/null | tail -n +6 | xargs -r rm -rf --
  UPGRADE_BACKUP_DIR="$UPGRADE_TXN_DIR"
  UPGRADE_ENV_EARLY_DIR="$UPGRADE_BACKUP_DIR/.env-before"
  mkdir -m 700 "$UPGRADE_ENV_EARLY_DIR" || { echo "错误: 无法创建 .env 早期快照目录"; exit 1; }
}
UPGRADE_BACKUP_DIR=""
UPGRADE_OLD_VERSION=""
UPGRADE_OLD_IMAGE_ID=""
UPGRADE_OLD_CONTAINER_CONFIG=""
UPGRADE_ENV_EXISTED=0
backup_upgrade_configs() {
  local backup_dir="$UPGRADE_BACKUP_DIR"
  mkdir -p "$backup_dir" || return 1
  if [ "$UPGRADE_ENV_SNAPSHOT_READY" -eq 0 ]; then
    capture_upgrade_env_before_mutation || return 1
  fi
  [ -n "$UPGRADE_OLD_VERSION" ] || true
  local version_count
  version_count=$(grep -cE '^ARG DSH_VERSION=' "$SCRIPT_DIR/Dockerfile" 2>/dev/null || true)
  [ "$version_count" -eq 1 ] || { echo "升级快照失败: Dockerfile 必须恰好有一处 DSH_VERSION"; return 1; }
  for f in "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR/docker-compose.yml" "$CADDYFILE" "$AUTHELIA_CONF" "$USERS_DB" "$ENV_FILE"; do
    [ -f "$f" ] || continue
    cp -p "$f" "$backup_dir/$(basename "$f").before" || return 1
    chmod 600 "$backup_dir/$(basename "$f").before" 2>/dev/null || return 1
  done
  UPGRADE_OLD_VERSION=$(sed -n 's/^ARG DSH_VERSION=//p' "$SCRIPT_DIR/Dockerfile")
  UPGRADE_OLD_IMAGE_ID=$(docker image inspect dsh:local --format '{{.Id}}' 2>/dev/null || true)
  if [ -z "$UPGRADE_OLD_IMAGE_ID" ]; then
    echo "升级快照失败: dsh:local 旧镜像不存在，无法提供可恢复升级"
    return 1
  fi
  [ -n "$UPGRADE_OLD_VERSION" ] || { echo "升级快照失败: Dockerfile DSH_VERSION 为空"; return 1; }
  if docker inspect dsh >"$backup_dir/dsh.inspect.before" 2>/dev/null; then
    UPGRADE_OLD_DSH_EXISTS=1
    [ "$(docker inspect -f '{{.State.Running}}' dsh 2>/dev/null || echo false)" = true ] && UPGRADE_OLD_DSH_RUNNING=1
    UPGRADE_OLD_DSH_CONTAINER_ID=$(docker inspect -f '{{.Id}}' dsh 2>/dev/null || true)
    UPGRADE_OLD_DSH_IMAGE_REF=$(docker inspect -f '{{.Config.Image}}' dsh 2>/dev/null || true)
  fi
  if docker inspect dsh-caddy >"$backup_dir/dsh-caddy.inspect.before" 2>/dev/null; then
    UPGRADE_OLD_CADDY_EXISTS=1
    [ "$(docker inspect -f '{{.State.Running}}' dsh-caddy 2>/dev/null || echo false)" = true ] && UPGRADE_OLD_CADDY_RUNNING=1
    UPGRADE_OLD_CADDY_CONTAINER_ID=$(docker inspect -f '{{.Id}}' dsh-caddy 2>/dev/null || true)
    UPGRADE_OLD_CADDY_IMAGE_REF=$(docker inspect -f '{{.Config.Image}}' dsh-caddy 2>/dev/null || true)
  fi
  if docker inspect authelia >"$backup_dir/authelia.inspect.before" 2>/dev/null; then
    UPGRADE_OLD_AUTHELIA_EXISTS=1
    [ "$(docker inspect -f '{{.State.Running}}' authelia 2>/dev/null || echo false)" = true ] && UPGRADE_OLD_AUTHELIA_RUNNING=1
    UPGRADE_OLD_AUTHELIA_CONTAINER_ID=$(docker inspect -f '{{.Id}}' authelia 2>/dev/null || true)
    UPGRADE_OLD_AUTHELIA_IMAGE_REF=$(docker inspect -f '{{.Config.Image}}' authelia 2>/dev/null || true)
  fi
  if [ "$UPGRADE_OLD_DSH_RUNNING" -eq 1 ] || [ "$UPGRADE_OLD_AUTHELIA_RUNNING" -eq 1 ] || [ "$UPGRADE_OLD_CADDY_RUNNING" -eq 1 ]; then
    UPGRADE_OLD_STACK_RUNNING=1
  fi
  printf '%s\n' "$UPGRADE_OLD_VERSION" > "$backup_dir/old-version"
  printf '%s\n' "$UPGRADE_OLD_IMAGE_ID" > "$backup_dir/old-image-id"
  chmod 600 "$backup_dir"/* 2>/dev/null || true
  chmod 700 "$backup_dir" 2>/dev/null || true
  UPGRADE_ROLLBACK_ARMED=1
}
restore_upgrade_version() {
  local restore_ok=1 target f
  if [ -n "$UPGRADE_OLD_VERSION" ] && [ -f "$SCRIPT_DIR/Dockerfile" ]; then
    update_dsh_version_atomic "$UPGRADE_OLD_VERSION" || restore_ok=0
  fi
  # .env 不使用完整快照中的副本：完整快照可能在 --proxy-host 写入之后建立，
  # 必须使用升级锁建立的最早副本恢复升级前状态。
  for f in Dockerfile docker-compose.yml Caddyfile configuration.yml users_database.yml; do
    if [ -f "$UPGRADE_BACKUP_DIR/$f.before" ]; then
      case "$f" in
        Caddyfile) target="$CADDYFILE" ;;
        configuration.yml) target="$AUTHELIA_CONF" ;;
        users_database.yml) target="$USERS_DB" ;;
        *) target="$SCRIPT_DIR/$f" ;;
      esac
      cp -p "$UPGRADE_BACKUP_DIR/$f.before" "$target" 2>/dev/null || restore_ok=0
    fi
  done
  if [ "$UPGRADE_ENV_ROLLBACK_ARMED" -eq 1 ]; then
    if [ "$UPGRADE_ENV_EXISTED" -eq 1 ] && [ -f "$UPGRADE_ENV_EARLY_DIR/.env.before" ]; then
      cp -p "$UPGRADE_ENV_EARLY_DIR/.env.before" "$ENV_FILE" 2>/dev/null || restore_ok=0
    elif [ "$UPGRADE_ENV_EXISTED" -eq 0 ]; then
      rm -f "$ENV_FILE" 2>/dev/null || restore_ok=0
      [ ! -e "$ENV_FILE" ] || restore_ok=0
    else
      echo "  ${C_R}回滚: 缺少升级前 .env 快照${C_0}"
      restore_ok=0
    fi
    UPGRADE_ENV_ROLLBACK_ARMED=0
  fi
  # restore_ok 是布尔标记（1 = 全部成功），Shell 退出码则以 0 表示成功。
  [ "$restore_ok" -eq 1 ]
}
restore_upgrade_image() {
  [ -n "$UPGRADE_OLD_IMAGE_ID" ] || return 1
  docker tag "$UPGRADE_OLD_IMAGE_ID" dsh:local >/dev/null 2>&1 || return 1
  [ "$(docker image inspect dsh:local --format '{{.Id}}' 2>/dev/null)" = "$UPGRADE_OLD_IMAGE_ID" ]
}
wait_for_stack_healthy() {
  local i status authelia_status caddy_status dsh_state dsh_exit
  for i in $(seq 1 80); do
    status=$(docker inspect -f '{{.State.Health.Status}}' dsh 2>/dev/null || echo missing)
    authelia_status=$(docker inspect -f '{{.State.Health.Status}}' authelia 2>/dev/null || echo missing)
    caddy_status=$(docker inspect -f '{{.State.Health.Status}}' dsh-caddy 2>/dev/null || echo missing)
    if [ "$status" = healthy ] && [ "$authelia_status" = healthy ] && [ "$caddy_status" = healthy ]; then
      return 0
    fi
    # 容器已退出（error/exited）时立即失败，避免干等：退出码与日志是根因证据
    dsh_state=$(docker inspect -f '{{.State.Status}}' dsh 2>/dev/null || echo missing)
    if [ "$dsh_state" != "running" ]; then
      dsh_exit=$(docker inspect -f '{{.State.ExitCode}}' dsh 2>/dev/null || echo '?')
      echo "  ${C_R}回滚健康状态: dsh 容器已退出（status=$dsh_state exit=$dsh_exit）；请运行 docker logs dsh 查看启动错误${C_0}"
      return 1
    fi
    sleep 3
  done
  echo "  ${C_R}回滚健康状态: dsh=${status:-unknown}, authelia=${authelia_status:-unknown}, caddy=${caddy_status:-unknown}${C_0}"
  return 1
}

# 专用 label 仅由本项目 Dockerfile 的最终 dsh 阶段写入。
# 不使用 -a：只清理匹配标签的 dangling 镜像，由 Docker 排除所有容器引用。
# 历史未标记镜像、其它项目及 Caddy/Authelia 镜像保留；不做全局清理。
# 标签是清理归属约定，不是安全认证；其它构建不要复用此标签。
cleanup_dangling_images() {
  local before after removed
  local project_filter='label=io.github.gehennawu.dsh-nas.cleanup=dsh'
  echo "  镜像清理：仅本项目已标记的悬空 dsh 镜像；未标记历史镜像及其它项目镜像保留。"
  before=$(docker image ls --filter dangling=true --filter "$project_filter" --quiet 2>/dev/null \
    | sort -u \
    | awk 'NF { count++ } END { print count + 0 }') || {
      warn "无法列出本项目镜像，已跳过清理（不影响已通过健康检查的服务）"
      return 0
    }
  if [ "$before" -eq 0 ]; then
    ok "本项目没有待清理的已标记悬空镜像"
    return 0
  fi

  if ! docker image prune --force --filter "$project_filter" >/dev/null 2>&1; then
    warn "本项目悬空镜像清理失败，已跳过（不影响已通过健康检查的服务）"
    return 0
  fi

  after=$(docker image ls --filter dangling=true --filter "$project_filter" --quiet 2>/dev/null \
    | sort -u \
    | awk 'NF { count++ } END { print count + 0 }') || {
      warn "本项目镜像清理已执行，但无法读取清理后数量"
      return 0
    }
  removed=$((before - after))
  [ "$removed" -lt 0 ] && removed=0
  ok "本项目悬空镜像清理完成：数量减少 $removed 个（前后快照统计；容器引用镜像保留）"
}

# ---------- 构建产物核验（patch 可见性） ----------
# patch 在 Dockerfile 的 RUN 步骤内以 root 执行，BuildKit 的 TTY 进度 UI 会折叠 RUN 输出，
# 部署过程因此看不到 patch 脚本自己的打印。这里在构建后直接进入镜像实测并把结论打印进
# 部署日志（不依赖构建日志的展示方式）：
#   1) dsh-client-connection 各 bundle（alpha.3+ 为 client.browser.js / client.node.js /
#      index.js；旧版为 client.js / index.js）的 patch 标记与反代域名是否真的写入；
#   2) 镜像内安装的 dsh 版本是否与 Dockerfile 锁定一致（版本选择是否真正生效）；
#   3) 真实入口脚本是否为 node 用户可读可执行（避免只用 --entrypoint node 绕过入口权限问题）。
# 逐行查看 patch 脚本原始输出可运行: BUILDKIT_PROGRESS=plain docker compose build dsh
verify_dsh_image() { # $1=阶段标签（如 "构建后" / "--skip-build "）
  local stage="$1" image="dsh:local" domain="${DSH_TRUSTED_DOMAIN:-}" probe
  local dockerfile_v entrypoint_state image_v line rest
  local browser_state browser_dom node_state node_dom legacy_state legacy_dom index_state index_dom
  dockerfile_v=$(sed -n 's/^ARG DSH_VERSION=//p' "$SCRIPT_DIR/Dockerfile" | head -n 1)
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    fail "镜像 $image 不存在（${stage}核验）"
    return 1
  fi
  probe=$(docker run --rm --entrypoint node "$image" -e '
    const fs = require("node:fs");
    const domain = (process.argv[1] || "").toLowerCase();
    const pkg = "/usr/local/lib/node_modules/@deepseek-ai/dsh/package.json";
    // alpha.3+ 把 client bundle 拆为 client.browser.js / client.node.js，更早版本是单一
    // client.js；npm 也可能把 dsh-client-connection 提升到全局 node_modules 根。
    // 候选顺序与 patch 脚本一致，按实际存在的 bundle 决定核验目标。
    const bases = [
      "/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-client-connection/lib",
      "/usr/local/lib/node_modules/@deepseek-ai/dsh-client-connection/lib",
    ];
    const variants = [["client.browser.js", "client.node.js"], ["client.js"]];
    let resolved;
    for (const base of bases) {
      for (const clients of variants) {
        const names = [...clients, "index.js"];
        if (names.every(name => fs.existsSync(base + "/" + name))) {
          resolved = { base, names };
          break;
        }
      }
      if (resolved) break;
    }
    if (!resolved) throw new Error("未找到同目录的完整 connection bundle，拒绝跨目录拼接");
    const { base, names } = resolved;
    console.log("bundle-base=" + base);
    const { spawnSync } = require("node:child_process");
    const marker = "dsh-nas: trusted-domain patch";
    const declaration = /function isLoopbackHostname\(hostname\)\s*\{/g;
    const injected = ` if (hostname === ${JSON.stringify(domain)}) return true; /* ${marker} */\n`;
    const entrypoint = "/usr/local/bin/dsh-entrypoint";
    try {
      const st = fs.statSync(entrypoint);
      fs.accessSync(entrypoint, fs.constants.R_OK | fs.constants.X_OK);
      console.log("entrypoint=ok,mode=" + (st.mode & 0o777).toString(8) + ",owner=" + st.uid + ":" + st.gid);
    } catch (error) {
      console.log("entrypoint=invalid," + (error.code || "access-failed"));
    }
    console.log("version=" + JSON.parse(fs.readFileSync(pkg, "utf8")).version);
    for (const name of names) {
      const file = base + "/" + name;
      let src;
      try {
        src = fs.readFileSync(file, "utf8");
      } catch {
        console.log(name + "=missing,no-file");
        continue;
      }
      // 只解析、不执行 bundle；--skip-build 和未启用 patch 的镜像也必须通过。
      const checked = spawnSync(process.execPath, ["--input-type=module", "--check"], {
        input: src, encoding: "utf8",
      });
      if (checked.error || checked.status !== 0) {
        throw new Error(`bundle 语法校验失败: ${file}\n${checked.error?.message ?? checked.stderr}`);
      }
      const declarations = [...src.matchAll(declaration)];
      const markers = src.split(marker).length - 1;
      if (!domain) {
        if (markers) throw new Error(`未启用 patch 但发现补丁标记: ${file}`);
        console.log(name + "=original,no-marker");
      } else {
        const match = declarations[0];
        if (declarations.length !== 1 || markers !== 1 ||
            src.slice(match.index + match[0].length, match.index + match[0].length + injected.length) !== injected) {
          throw new Error(`补丁结构校验失败（旧注释、域名不匹配或非预期注入），请重新构建: ${file}`);
        }
        console.log(name + "=patched,domain-ok");
      }
    }
  ' "$domain") || { fail "镜像 $image 静态核验失败（详见上方错误），拒绝启动；请重新构建"; return 1; }

  entrypoint_state=""; image_v=""
  browser_state=""; browser_dom=""; node_state=""; node_dom=""
  legacy_state=""; legacy_dom=""; index_state=""; index_dom=""
  while IFS= read -r line; do
    case "$line" in
      entrypoint=*)
        entrypoint_state="${line#entrypoint=}" ;;
      version=*)
        image_v="${line#version=}" ;;
      client.browser.js=*)
        rest="${line#client.browser.js=}"; browser_state="${rest%%,*}"; browser_dom="${rest#*,}" ;;
      client.node.js=*)
        rest="${line#client.node.js=}"; node_state="${rest%%,*}"; node_dom="${rest#*,}" ;;
      client.js=*)
        rest="${line#client.js=}"; legacy_state="${rest%%,*}"; legacy_dom="${rest#*,}" ;;
      index.js=*)
        rest="${line#index.js=}"; index_state="${rest%%,*}"; index_dom="${rest#*,}" ;;
    esac
  done <<< "$probe"

  if [[ "$entrypoint_state" == ok,* ]]; then
    ok "入口脚本可读可执行（${stage}实测，node 用户；${entrypoint_state#*,}）"
  else
    fail "入口脚本权限核验失败（${stage}实测，node 用户无法读取/执行）: ${entrypoint_state:-未返回结果}"
    return 1
  fi

  if [ -z "$image_v" ]; then
    fail "无法从镜像 $image 读取 dsh 版本（${stage}核验）"
    return 1
  fi
  if [ "$image_v" = "$dockerfile_v" ]; then
    ok "镜像内 dsh 版本: $image_v（${stage}实测，与 Dockerfile 锁定一致）"
  else
    fail "镜像内 dsh 版本 $image_v 与 Dockerfile 锁定 $dockerfile_v 不一致（${stage}实测）"
    return 1
  fi

  if [ -n "$domain" ]; then
    if { [ "$browser_state" = "patched" ] && [ "$node_state" = "patched" ] && [ "$index_state" = "patched" ] \
         && [ "$browser_dom" = "domain-ok" ] && [ "$node_dom" = "domain-ok" ] && [ "$index_dom" = "domain-ok" ]; } \
       || { [ "$legacy_state" = "patched" ] && [ "$index_state" = "patched" ] \
         && [ "$legacy_dom" = "domain-ok" ] && [ "$index_dom" = "domain-ok" ]; }; then
      ok "DSH patch 结构与语法检查通过（${stage}静态核验）: 全部 connection bundle 注入域名 $domain"
      return 0
    fi
    fail "DSH patch 核验未通过（${stage}实测，期望所有 bundle 均接受 $domain）: client.browser.js=${browser_state:-?}/${browser_dom:-?} client.node.js=${node_state:-?}/${node_dom:-?} client.js=${legacy_state:-?}/${legacy_dom:-?} index.js=${index_state:-?}/${index_dom:-?}"
    return 1
  else
    if { [ "$browser_state" = "original" ] && [ "$node_state" = "original" ] && [ "$index_state" = "original" ]; } \
       || { [ "$legacy_state" = "original" ] && [ "$index_state" = "original" ]; }; then
      ok "DSH patch 未启用（${stage}实测）: client bundle + index.js 保持原始 loopback-only 行为"
      return 0
    fi
    fail "DSH patch 核验异常（${stage}实测，.env 未启用 patch 但镜像内发现 patch 标记）: client.browser.js=${browser_state:-?} client.node.js=${node_state:-?} client.js=${legacy_state:-?} index.js=${index_state:-?}"
    return 1
  fi
}

upgrade_stack_changed() {
  local current running
  if [ "$UPGRADE_OLD_DSH_EXISTS" -eq 1 ]; then
    current=$(docker inspect -f '{{.Id}}' dsh 2>/dev/null || true)
    [ -n "$current" ] || return 0
    [ "$current" = "$UPGRADE_OLD_DSH_CONTAINER_ID" ] || return 0
    running=$(docker inspect -f '{{.State.Running}}' dsh 2>/dev/null || true)
    if [ "$UPGRADE_OLD_DSH_RUNNING" -eq 1 ]; then
      [ "$running" = true ] || return 0
    else
      [ "$running" != true ] || return 0
    fi
  elif docker inspect dsh >/dev/null 2>&1; then
    return 0
  fi
  if [ "$UPGRADE_OLD_AUTHELIA_EXISTS" -eq 1 ]; then
    current=$(docker inspect -f '{{.Id}}' authelia 2>/dev/null || true)
    [ -n "$current" ] || return 0
    [ "$current" = "$UPGRADE_OLD_AUTHELIA_CONTAINER_ID" ] || return 0
    running=$(docker inspect -f '{{.State.Running}}' authelia 2>/dev/null || true)
    if [ "$UPGRADE_OLD_AUTHELIA_RUNNING" -eq 1 ]; then
      [ "$running" = true ] || return 0
    else
      [ "$running" != true ] || return 0
    fi
  elif docker inspect authelia >/dev/null 2>&1; then
    return 0
  fi
  if [ "$UPGRADE_OLD_CADDY_EXISTS" -eq 1 ]; then
    current=$(docker inspect -f '{{.Id}}' dsh-caddy 2>/dev/null || true)
    [ -n "$current" ] || return 0
    [ "$current" = "$UPGRADE_OLD_CADDY_CONTAINER_ID" ] || return 0
    running=$(docker inspect -f '{{.State.Running}}' dsh-caddy 2>/dev/null || true)
    if [ "$UPGRADE_OLD_CADDY_RUNNING" -eq 1 ]; then
      [ "$running" = true ] || return 0
    else
      [ "$running" != true ] || return 0
    fi
  elif docker inspect dsh-caddy >/dev/null 2>&1; then
    return 0
  fi
  return 1
}
validate_restored_stack() {
  local listeners
  wait_for_stack_healthy || return 1
  listeners=$(listener_addresses 3080 2>/dev/null || true)
  if [ "$listeners" != "127.0.0.1:3080" ]; then
    echo "  ${C_R}回滚 listener: dsh 实际为 $(printf '%s ' "$listeners")${C_0}"
    return 1
  fi
  listeners=$(listener_addresses 9091 2>/dev/null || true)
  if [ "$listeners" != "127.0.0.1:9091" ]; then
    echo "  ${C_R}回滚 listener: Authelia 实际为 $(printf '%s ' "$listeners")${C_0}"
    return 1
  fi
  if ! http_get 5 "http://127.0.0.1:9091/api/health" | grep -q '"status":"OK"'; then
    echo "  ${C_R}回滚 API: Authelia /api/health 未通过${C_0}"
    return 1
  fi
  CADDY_LISTENERS=$(caddy_listeners 2>/dev/null || true)
  if [ -z "$CADDY_LISTENERS" ] || ! caddy_listener_set_ok; then
    echo "  ${C_R}回滚 listener: Caddy 实际为 $(printf '%s ' "$CADDY_LISTENERS")${C_0}"
    return 1
  fi
  if declare -F validate_front_proxy_policy >/dev/null 2>&1; then
    validate_front_proxy_policy || return 1
  fi
  return 0
}
rollback_upgrade() {
  [ "$UPGRADE_MODE" -eq 1 ] || return 0
  [ "$UPGRADE_ROLLBACK_ARMED" -eq 1 ] || return 0
  local rollback_ok=1 stack_changed=0
  echo "  ${C_Y}升级验证失败，恢复旧版本和旧 dsh 镜像...${C_0}"
  if [ "$UPGRADE_SWITCHED" -eq 1 ]; then
    stack_changed=1
  elif [ "$UPGRADE_SWITCH_ATTEMPTED" -eq 1 ] && upgrade_stack_changed; then
    stack_changed=1
  fi
  restore_upgrade_version || rollback_ok=0
  if ! restore_upgrade_image; then
    echo "  ${C_R}回滚: 旧 dsh 镜像不可用或无法恢复 tag${C_0}"
    rollback_ok=0
  fi
  if [ "$stack_changed" -eq 1 ] && [ -n "$COMPOSE" ]; then
    echo "  ${C_Y}回滚: 停止当前 Compose 栈...${C_0}"
    if ! compose_down_current; then
      echo "  ${C_R}回滚: 无法停止当前 Compose 栈；请查看 docker compose ps${C_0}"
      rollback_ok=0
    fi
    if [ "$UPGRADE_OLD_STACK_RUNNING" -eq 1 ]; then
      if ! restore_upgrade_image; then
        echo "  ${C_R}回滚: 无法重新标记旧 dsh 镜像${C_0}"
        rollback_ok=0
      fi
      echo "  ${C_Y}回滚: 启动旧 Compose 栈...${C_0}"
      if ! $COMPOSE $PROFILE_ARGS up -d; then
        echo "  ${C_R}回滚: 无法重新启动旧 Compose 栈；请查看上方 Compose 输出${C_0}"
        rollback_ok=0
      elif ! validate_restored_stack; then
        rollback_ok=0
      fi
    else
      echo "  ${C_Y}回滚: 升级前没有运行中的完整栈，已清理失败的新栈，不重新启动服务${C_0}"
    fi
  fi
  if [ "$rollback_ok" -eq 1 ]; then
    echo "  ${C_G}旧版本恢复完成${C_0}"
  else
    echo "  ${C_R}旧版本恢复失败；请立即检查 Dockerfile、dsh:local 和 Compose 状态${C_0}"
  fi
  UPGRADE_ROLLBACK_ARMED=0
  [ "$rollback_ok" -eq 1 ]
}
upgrade_exit_trap() {
  local rc=$?
  trap - EXIT INT TERM
  [ -n "${PULL_PID:-}" ] && kill "$PULL_PID" 2>/dev/null || true
  [ -n "${TIMER_PID:-}" ] && kill "$TIMER_PID" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ "$UPGRADE_COMMITTED" -eq 0 ]; then
    if [ "$UPGRADE_ROLLBACK_ARMED" -eq 1 ]; then
      rollback_upgrade || rc=1
    elif [ "$UPGRADE_ENV_ROLLBACK_ARMED" -eq 1 ]; then
      echo "  ${C_Y}升级尚未完成，恢复升级前 .env...${C_0}"
      restore_upgrade_version || rc=1
    fi
  fi
  exit "$rc"
}
upgrade_signal_trap() {
  local signal="$1" code=130
  [ "$signal" = TERM ] && code=143
  trap - INT TERM
  # 显式以 130/143 退出，让 EXIT trap 必然执行 rollback_upgrade；不依赖信号到达时的 `$?`。
  exit "$code"
}

# 升级必须在任何 .env 修改前取得锁并创建事务目录；同时安装失败 trap。
if [ "$UPGRADE_MODE" -eq 1 ]; then
  upgrade_lock
  trap upgrade_exit_trap EXIT
  trap 'upgrade_signal_trap INT' INT
  trap 'upgrade_signal_trap TERM' TERM
fi

# ---------- 运行时代理地址（.env 的 DSH_PROXY，compose 自动读取插值） ----------
# --proxy-host 显式传入 → 写入 .env 持久化；未传入但 .env 有保存值 → 沿用
# 代理地址必须带 scheme：Node/undici 运行时代理只认完整 URL，curl 却容忍裸 host:port，
# 不规范化会出现「部署期连通性检查通过、运行时静默失败」。
normalize_proxy() { # $1=addr
  case "$1" in
    http://*|https://*) printf '%s' "$1" ;;
    *) printf 'http://%s' "$1" ;;
  esac
}
ENV_FILE="$SCRIPT_DIR/.env"
SAVED_PROXY=""
SAVED_PROXY_KEY_EXISTS=0
SAVED_TRUSTED_DOMAIN=""
SAVED_COOKIE_MAX_AGE=""
SAVED_FRONT_PROXY_BIND_ADDRESS=""
SAVED_FRONT_PROXY_SOURCE_IP=""
FRONT_PROXY_BIND_COUNT=0
FRONT_PROXY_SOURCE_COUNT=0
FRONT_PROXY_CONFIG_CHANGED=0
TRUSTED_DOMAIN_COUNT=0
if [ -f "$ENV_FILE" ]; then
  # DSH_PROXY 键存在但值为空 = 显式选择直连（与键不存在区分开，避免每次重跑都再问一遍）
  SAVED_PROXY_COUNT=$(grep -c '^DSH_PROXY=' "$ENV_FILE" 2>/dev/null || true)
  if [ "$SAVED_PROXY_COUNT" -gt 1 ]; then
    echo "错误: $ENV_FILE 中存在多个 DSH_PROXY，无法安全判断代理配置"
    exit 1
  fi
  [ "$SAVED_PROXY_COUNT" -eq 1 ] && SAVED_PROXY_KEY_EXISTS=1
  SAVED_PROXY=$(sed -n 's/^DSH_PROXY=//p' "$ENV_FILE" | head -n 1)
  TRUSTED_DOMAIN_COUNT=$(grep -c '^DSH_TRUSTED_DOMAIN=' "$ENV_FILE" 2>/dev/null || true)
  if [ "$TRUSTED_DOMAIN_COUNT" -gt 1 ]; then
    echo "错误: $ENV_FILE 中存在多个 DSH_TRUSTED_DOMAIN，无法安全判断 patch 状态"
    exit 1
  fi
  SAVED_TRUSTED_DOMAIN=$(sed -n 's/^DSH_TRUSTED_DOMAIN=//p' "$ENV_FILE" | head -n 1)
  COOKIE_MAX_AGE_COUNT=$(grep -c '^DSH_COOKIE_MAX_AGE_DAYS=' "$ENV_FILE" 2>/dev/null || true)
  if [ "$COOKIE_MAX_AGE_COUNT" -gt 1 ]; then
    echo "错误: $ENV_FILE 中存在多个 DSH_COOKIE_MAX_AGE_DAYS，无法安全判断 cookie 有效期配置"
    exit 1
  fi
  SAVED_COOKIE_MAX_AGE=$(sed -n 's/^DSH_COOKIE_MAX_AGE_DAYS=//p' "$ENV_FILE" | head -n 1)
  FRONT_PROXY_BIND_COUNT=$(grep -c '^FRONT_PROXY_BIND_ADDRESS=' "$ENV_FILE" 2>/dev/null || true)
  FRONT_PROXY_SOURCE_COUNT=$(grep -c '^FRONT_PROXY_SOURCE_IP=' "$ENV_FILE" 2>/dev/null || true)
  if [ "$FRONT_PROXY_BIND_COUNT" -gt 1 ] || [ "$FRONT_PROXY_SOURCE_COUNT" -gt 1 ]; then
    echo "错误: $ENV_FILE 中存在重复的前置代理网络配置，无法安全判断"
    exit 1
  fi
  SAVED_FRONT_PROXY_BIND_ADDRESS=$(sed -n 's/^FRONT_PROXY_BIND_ADDRESS=//p' "$ENV_FILE" | head -n 1)
  SAVED_FRONT_PROXY_SOURCE_IP=$(sed -n 's/^FRONT_PROXY_SOURCE_IP=//p' "$ENV_FILE" | head -n 1)
fi
SAVED_PROXY="${SAVED_PROXY%$'\r'}"   # .env 被 Windows 编辑器存成 CRLF 时剥掉回车
SAVED_TRUSTED_DOMAIN="${SAVED_TRUSTED_DOMAIN%$'\r'}"
SAVED_COOKIE_MAX_AGE="${SAVED_COOKIE_MAX_AGE%$'\r'}"
SAVED_FRONT_PROXY_BIND_ADDRESS="${SAVED_FRONT_PROXY_BIND_ADDRESS%$'\r'}"
SAVED_FRONT_PROXY_SOURCE_IP="${SAVED_FRONT_PROXY_SOURCE_IP%$'\r'}"
if [ -n "$SAVED_FRONT_PROXY_BIND_ADDRESS" ] && ! valid_front_bind_address "$SAVED_FRONT_PROXY_BIND_ADDRESS"; then
  echo "错误: $ENV_FILE 中的 FRONT_PROXY_BIND_ADDRESS 无效: $SAVED_FRONT_PROXY_BIND_ADDRESS（必须是具体 IPv4，不能是 wildcard）"
  exit 1
fi
if [ -n "$SAVED_FRONT_PROXY_SOURCE_IP" ] && ! valid_front_proxy_source_ip "$SAVED_FRONT_PROXY_SOURCE_IP"; then
  echo "错误: $ENV_FILE 中的 FRONT_PROXY_SOURCE_IP 无效: $SAVED_FRONT_PROXY_SOURCE_IP（必须是可作为 Lucky 直连来源的单播 IPv4）"
  exit 1
fi
if ! valid_trusted_domain "$SAVED_TRUSTED_DOMAIN"; then
  echo "错误: $ENV_FILE 中的 DSH_TRUSTED_DOMAIN 无效: $SAVED_TRUSTED_DOMAIN（只允许 hostname，不含协议、端口或路径）"
  exit 1
fi
if ! valid_cookie_max_age "$SAVED_COOKIE_MAX_AGE"; then
  echo "错误: $ENV_FILE 中的 DSH_COOKIE_MAX_AGE_DAYS 无效: $SAVED_COOKIE_MAX_AGE（正整数天数或空值）"
  exit 1
fi
DSH_TRUSTED_DOMAIN="$SAVED_TRUSTED_DOMAIN"
DSH_COOKIE_MAX_AGE_DAYS="$SAVED_COOKIE_MAX_AGE"
FRONT_BIND_ADDRESS="${SAVED_FRONT_PROXY_BIND_ADDRESS:-127.0.0.1}"
FRONT_PROXY_SOURCE_IP="${SAVED_FRONT_PROXY_SOURCE_IP:-}"
if [ "$UPGRADE_MODE" -eq 1 ] && ! capture_upgrade_env_before_mutation; then
  echo "错误: 无法在升级前保存原始 .env，拒绝继续升级"
  exit 1
fi
if [ "$SET_PROXY_ARG" -eq 1 ]; then
  if [ "$UPGRADE_MODE" -eq 1 ] && ! capture_upgrade_env_before_mutation; then
    echo "错误: 无法在升级前保存原始 .env，拒绝修改代理配置"
    exit 1
  fi
  if [ "$PROXY" != "$SAVED_PROXY" ]; then
    env_upsert DSH_PROXY "$PROXY" || return 1
    ok "运行时代理已写入 $ENV_FILE：DSH_PROXY=$PROXY"
  fi
elif [ "$SAVED_PROXY_KEY_EXISTS" -eq 1 ]; then
  if [ -n "$SAVED_PROXY" ]; then
    PROXY="$(normalize_proxy "$SAVED_PROXY")"
    echo "  沿用 .env 保存的代理: $PROXY（--proxy-host 可覆盖）"
  else
    PROXY=""
    echo "  沿用 .env 保存的代理配置: 不使用代理，直连（--proxy-host 可覆盖）"
  fi
fi

# ---------- 升级模式 ----------
# 升级只允许由 NAS 宿主机上的命令行执行；网页升级和 Docker socket 路径已关闭。
# ---------- HTTP 辅助（curl 优先，wget 兜底） ----------
# 用法: http_get <timeout秒> <url> [可选代理URL]
http_get() {
  if command -v curl >/dev/null 2>&1; then
    if [ $# -ge 3 ]; then curl -s -m "$1" -x "$3" "$2"
    else curl -s -m "$1" "$2"; fi
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- -T "$1" "$2"
  else
    return 1
  fi
}

# ---------- 端口监听检测 ----------
port_listening() { # $1=port
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"
  else
    (echo > "/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1
  fi
}

# 读取本机 listener 地址；ss/netstat 不可用时返回失败，安全校验不能猜测。
listener_addresses() { # $1=port
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$" ) {print $4}'
  elif command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$" ) {print $4}'
  else
    return 1
  fi
}

# Caddy admin API 中的实际 HTTP listener（按行输出，如 :443 或 192.168.1.100:13080）。
caddy_listeners() {
  local config
  config=$(docker exec dsh-caddy wget -qO- http://127.0.0.1:2019/config/ 2>/dev/null) || return 1
  # 仅去除引号、水平空白和 CR；必须保留 LF，避免多个监听地址被拼成一行。
  printf '%s' "$config" \
    | grep -oE '"listen"[[:space:]]*:[[:space:]]*\[[^]]*\]' \
    | sed -E 's/.*\[(.*)\].*/\1/' \
    | tr ',' '\n' \
    | tr -d '"[:blank:]\r'
}

listener_tool_available() {
  command -v ss >/dev/null 2>&1 || command -v netstat >/dev/null 2>&1
}

caddy_container_owns_port() { # $1=port；admin API 不可读时保守返回失败
  local port="$1"
  [ -n "${CADDY_CURRENT_LISTENERS:-}" ] \
    && printf '%s\n' "$CADDY_CURRENT_LISTENERS" | grep -qE "(^|:)${port}$"
}

# 检查 Caddy admin API 返回的 listener 是否与入口模式完全一致。
caddy_listener_set_ok() {
  case "$ENTRY_MODE" in
    "$MODE_FRONT_PROXY")
      printf '%s\n' "$CADDY_LISTENERS" | grep -Fxq "$FRONT_BIND_ADDRESS:$INTERNAL_PORT" \
        && [ "$(printf '%s\n' "$CADDY_LISTENERS" | sort -u | wc -l)" -eq 1 ]
      ;;
    "$MODE_DIRECT_80_443")
      printf '%s\n' "$CADDY_LISTENERS" | grep -Fxq ':80' \
        && printf '%s\n' "$CADDY_LISTENERS" | grep -Fxq ':443' \
        && [ "$(printf '%s\n' "$CADDY_LISTENERS" | sort -u | wc -l)" -eq 2 ]
      ;;
    "$MODE_DIRECT_443_ONLY")
      printf '%s\n' "$CADDY_LISTENERS" | grep -Fxq ':443' \
        && [ "$(printf '%s\n' "$CADDY_LISTENERS" | sort -u | wc -l)" -eq 1 ]
      ;;
    *) return 1 ;;
  esac
}

# ---------- 配置向导：域名 / 邮箱 / 密钥 / 鉴权密码 自动写入 ----------
backup_file() { # $1=path
  if [ -f "$1" ]; then
    cp "$1" "$1.bak"
    chmod 600 "$1.bak" 2>/dev/null || true
  fi
}

# 随机密钥（openssl 优先，/dev/urandom 兜底）
gen_secret() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 32
  else head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; fi
}

# Authelia argon2id 密码哈希（需要 docker 拉取 authelia 镜像）
authelia_hash() { # $1=password；成功输出哈希到 stdout
  local out
  out=$(docker run --rm authelia/authelia:4.39 authelia crypto hash generate argon2 --password "$1" 2>/dev/null) || return 1
  printf '%s' "$out" | grep -o '\$argon2id\$[^[:space:]]*' | head -n 1
}

# 读取一行输入（IFS 含 \r：剥离 Windows 管道可能注入的回车符，保留内部空格）
read_line() { # $1=变量名
  local name="$1" rc
  IFS=$'\t\n\r' read -r "$name"; rc=$?
  return "$rc"
}

# 读取隐藏密码（不回显；\r 同样剥离）
read_secret() { # $1=变量名
  local name="$1" rc
  IFS=$'\n\r' read -s -r "$name"; rc=$?
  echo
  return "$rc"
}

run_setup_wizard() {
  # 已配置且未强制 --setup → 跳过
  if [ "$SETUP_FORCE" -eq 0 ]; then
    local need=0
    # 主方案（Authelia）：密钥、密码、域名都要就绪。
    # Basic Auth 已删除；旧的 :PORT 配置在后面的配置检查中明确拒绝。
    grep -q 'CHANGE_ME_' "$AUTHELIA_CONF" && need=1
    grep -q 'p=8\$\.\.\.' "$USERS_DB" && need=1
    grep -vE '^\s*#' "$CADDYFILE" | grep -q 'example\.com' && need=1
    grep -vE '^\s*#' "$AUTHELIA_CONF" | grep -q 'example\.com' && need=1
    # 模板 Caddyfile 的 example.com 全在注释里，活跃检查发现不了；
    # 若 Caddyfile 活跃配置行太少（无任何站点块/http_port），视为未配置。
    active_lines=$(grep -cE '^\s*[^#[:space:]]' "$CADDYFILE" 2>/dev/null) || active_lines=0
    [ "$active_lines" -lt 3 ] && need=1
    if [ "$need" -eq 0 ]; then
      ok "配置已就绪，跳过向导（用 --setup 可强制重跑）"
      return 0
    fi
  fi
  if [ ! -t 0 ]; then
    fail "检测到配置未完成，但当前不是交互终端；请 SSH 交互运行本脚本，或按 README 手动修改配置"
    return 1
  fi
  SETUP_WIZARD_RAN=1
  echo
  echo "  ${C_B}== 配置向导 ==${C_0}（检测到占位配置，将自动写入；原文件备份为 .bak）"
  # 代理在环境检查阶段已完成选择/沿用（ensure_proxy_configured；--proxy-host 与 .env 优先），
  # 此处只提示不重复询问，避免同一次运行问两遍。
  echo "  代理: ${PROXY:-（直连）}（如需更换: $0 --proxy-host HOST:PORT 或改 .env 的 DSH_PROXY 后重跑）"

  echo "  访问方案：域名 + Authelia 双因素（需要可用域名，如 example.com）"
  MODE_SEL=1
  # ---------- 域名 + Authelia ----------
    printf "  输入根域（如 example.com，不要带 http://）: "
    read_line ROOT || return 1
    ROOT="${ROOT#http://}"; ROOT="${ROOT#https://}"
    case "$ROOT" in
      ""|*" "*|*"/"*|*":"*) fail "无效根域: $ROOT（应为 example.com 形式，不带端口/路径）"; return 1 ;;
    esac
    printf "  Let's Encrypt 证书邮箱 [默认 admin@%s]: " "$ROOT"
    read_line EMAIL || return 1
    [ -z "$EMAIL" ] && EMAIL="admin@$ROOT"
    case "$EMAIL" in
      ""|*" "*) fail "无效邮箱: $EMAIL"; return 1 ;;
    esac

    # 公网入口方式：Caddy 直连 443-only、直连 80/443，或由 lucky/CF 反代终结 TLS。
    echo "  选择公网入口方式："
    echo "    1) Caddy 直连 443-only（仅需空闲 443；不提供 HTTP 自动跳转）"
    echo "    2) Caddy 直连 80/443（80 用于 HTTP→HTTPS 跳转/ACME HTTP-01）"
    echo "    3) lucky / CF Tunnel 等前置反代（公网 TLS 终结，Caddy 只监听内部端口）"
    printf "  请输入 1、2 或 3 [1]: "
    read_line ENTRY_SEL || return 1
    [ -z "$ENTRY_SEL" ] && ENTRY_SEL=1
    case "$ENTRY_SEL" in
      1) ENTRY_MODE="$MODE_DIRECT_443_ONLY" ;;
      2) ENTRY_MODE="$MODE_DIRECT_80_443" ;;
      3)
        ENTRY_MODE="$MODE_FRONT_PROXY"
        # 公网 HTTPS 端口 = lucky/CF 反代监听的端口（浏览器访问时带 :端口）
        printf "  公网 HTTPS 端口（lucky/CF 监听端口，浏览器访问用）[443]: "
        read_line NEW_PUBLIC_PORT || return 1
        if [ -n "$NEW_PUBLIC_PORT" ]; then
          case "$NEW_PUBLIC_PORT" in
            *[!0-9]*) fail "无效端口: $NEW_PUBLIC_PORT（应为 1-65535 的数字）"; return 1 ;;
          esac
          if [ "$NEW_PUBLIC_PORT" -lt 1 ] || [ "$NEW_PUBLIC_PORT" -gt 65535 ]; then
            fail "端口超出范围: $NEW_PUBLIC_PORT（应为 1-65535）"; return 1
          fi
          PUBLIC_PORT="$NEW_PUBLIC_PORT"
        fi
        if [ "$PUBLIC_PORT" != "443" ]; then
          echo "  ${C_Y}  公网访问将是 https://dsh.$ROOT:$PUBLIC_PORT / https://auth.$ROOT:$PUBLIC_PORT（记得防火墙放行 $PUBLIC_PORT）${C_0}"
        fi
        configure_front_proxy_network || return 1
        ;;
      *) fail "无效入口方式: $ENTRY_SEL（应为 1、2 或 3）"; return 1 ;;
    esac

    # 修改 authelia 配置前先备份（与 usage 承诺的 .bak 一致）
    backup_file "$AUTHELIA_CONF"
    backup_file "$USERS_DB"

    # 密钥：自动生成并替换 CHANGE_ME_*（已生成过的保留，避免作废现有会话/2FA）
    if grep -q 'CHANGE_ME_' "$AUTHELIA_CONF"; then
      SESSION_SECRET=$(gen_secret); RESET_SECRET=$(gen_secret); STORAGE_SECRET=$(gen_secret)
      if [ -z "$SESSION_SECRET" ] || [ -z "$RESET_SECRET" ] || [ -z "$STORAGE_SECRET" ]; then
        fail "密钥生成失败"; return 1
      fi
      sed -i "s|CHANGE_ME_session_secret|$SESSION_SECRET|" "$AUTHELIA_CONF"
      sed -i "s|CHANGE_ME_reset_password_jwt_secret|$RESET_SECRET|" "$AUTHELIA_CONF"
      sed -i "s|CHANGE_ME_storage_encryption_key|$STORAGE_SECRET|" "$AUTHELIA_CONF"
      ok "已自动生成 Authelia 密钥"
      echo "  ${C_Y}  请保存以下密钥（忘记只能重置配置）:${C_0}"
      echo "    session: $SESSION_SECRET"
      echo "    reset:   $RESET_SECRET"
      echo "    storage: $STORAGE_SECRET"
    fi

    # 域名：先读出配置里当前生效的域名（模板占位 example.com 或上次配置的域名），
    # 再统一替换为本次输入——--setup 换域名时旧域名不是 example.com，只认占位符会漏替换。
    CUR_DOMAIN=$(sed -n "s#^.*authelia_url: 'https://auth\.\([^':]*\).*#\1#p" "$AUTHELIA_CONF" | head -n 1)
    sed -i "s/example\.com/$ROOT/g" "$AUTHELIA_CONF" "$USERS_DB"
    if [ -n "$CUR_DOMAIN" ] && [ "$CUR_DOMAIN" != "example.com" ] && [ "$CUR_DOMAIN" != "$ROOT" ]; then
      sed -i "s/$CUR_DOMAIN/$ROOT/g" "$AUTHELIA_CONF" "$USERS_DB"
      ok "域名已从 $CUR_DOMAIN 改为 $ROOT"
    fi
    # 公网端口：先清掉 URL 里历史残留的 :端口，再按本次入口模式统一追加（幂等，支持换端口）
    sed -i -E "s#(auth\.$ROOT|dsh\.$ROOT):[0-9]+#\1#g" "$AUTHELIA_CONF"
    if [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ] && [ "$PUBLIC_PORT" != "443" ]; then
      sed -i "s#https://auth\.$ROOT'#https://auth.$ROOT:$PUBLIC_PORT'#g" "$AUTHELIA_CONF"
      sed -i "s#https://dsh\.$ROOT'#https://dsh.$ROOT:$PUBLIC_PORT'#g" "$AUTHELIA_CONF"
    fi
    ok "已写入域名: auth.$ROOT / dsh.$ROOT"

    # Authelia 登录密码 → argon2id 哈希（--setup 重跑时直接回车可保留现有密码）
    PW_PLACEHOLDER=0
    grep -q 'p=8\$\.\.\.' "$USERS_DB" && PW_PLACEHOLDER=1
    if [ "$PW_PLACEHOLDER" -eq 1 ] || [ "$SETUP_FORCE" -eq 1 ]; then
      if [ "$PW_PLACEHOLDER" -eq 1 ]; then
        printf "  输入 admin 登录密码（Authelia 用，不回显）: "
      else
        printf "  输入新的 admin 登录密码（不回显；直接回车 = 保留现有密码）: "
      fi
      read_secret PW1 || return 1
      if [ -z "$PW1" ] && [ "$PW_PLACEHOLDER" -eq 1 ]; then
        fail "密码不能为空"; return 1
      fi
      if [ -n "$PW1" ]; then
        printf "  再次输入确认: "
        read_secret PW2 || return 1
        if [ "$PW1" != "$PW2" ]; then fail "两次密码不一致"; return 1; fi
        echo "  正在生成 argon2id 哈希（首次需拉取 authelia 镜像，请稍候）..."
        AUTH_HASH=$(authelia_hash "$PW1")
        if [ -z "$AUTH_HASH" ]; then
          fail "密码哈希生成失败（docker 或网络问题）；请手动运行: docker run --rm authelia/authelia:4.39 authelia crypto hash generate argon2 --password '你的密码' 后填入 users_database.yml"
          return 1
        fi
        # 整行替换 password（占位符有公共前缀，片段替换会残留）
        sed -i "s|^\(\s*password: \).*|\1'$AUTH_HASH'|" "$USERS_DB"
        ok "admin 密码已写入（argon2id）"
      else
        ok "保留现有 admin 密码"
      fi
    fi

    # 生成 Caddyfile（主方案，按三种入口模式生成）
    backup_file "$CADDYFILE"
    if [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ]; then
      # lucky / CF Tunnel 反代入口：TLS 由前置终结，Caddy 内部 http（$INTERNAL_PORT）
      # authelia_url 用公网 URL（含 lucky 监听端口，如 https://auth.example.com:16666）
      AUTH_URL=$(pub_url "auth.$ROOT")
      if [ "$FRONT_BIND_ADDRESS" = "127.0.0.1" ]; then
        FRONT_NETWORK_DESC="同机回环"
      else
        FRONT_NETWORK_DESC="跨机地址 $FRONT_BIND_ADDRESS（仅允许 Lucky $FRONT_PROXY_SOURCE_IP）"
      fi
      if [ -n "$FRONT_PROXY_SOURCE_IP" ]; then
        FRONT_AUTH_OPEN="    @lucky remote_ip $FRONT_PROXY_SOURCE_IP
    handle @lucky {"
        FRONT_AUTH_CLOSE="    }
    handle {
        respond \"Forbidden\" 403
    }"
        FRONT_DSH_OPEN="$FRONT_AUTH_OPEN"
        FRONT_DSH_CLOSE="$FRONT_AUTH_CLOSE"
      else
        FRONT_AUTH_OPEN=""
        FRONT_AUTH_CLOSE=""
        FRONT_DSH_OPEN=""
        FRONT_DSH_CLOSE=""
      fi
      cat > "$CADDYFILE" <<EOF
# dsh-nas-entry-mode: front-proxy
# dsh-nas-front-proxy-bind: $FRONT_BIND_ADDRESS
# dsh-nas-front-proxy-source: ${FRONT_PROXY_SOURCE_IP:-none}
# 由 deploy.sh 配置向导生成（模式：lucky/CF 反代入口，Caddy 内部 http）（原始文件备份于同目录 .bak）
{
    auto_https off
    http_port $INTERNAL_PORT
    default_bind $FRONT_BIND_ADDRESS
}

http://auth.$ROOT:$INTERNAL_PORT {
$FRONT_AUTH_OPEN
    reverse_proxy 127.0.0.1:9091 {
        header_up X-Forwarded-Proto https
    }
$FRONT_AUTH_CLOSE
}

http://dsh.$ROOT:$INTERNAL_PORT {
$FRONT_DSH_OPEN
$PWA_COMPAT_RULES
    forward_auth 127.0.0.1:9091 {
        uri /api/authz/forward-auth?authelia_url=$AUTH_URL
        copy_headers Remote-User Remote-Groups Remote-Email Remote-Name
        header_up X-Forwarded-Proto https
        # Caddy 响应匹配器必须是命名 matcher（@ 开头），不能直接写状态码
        @authfail {
            status 401
        }
        handle_response @authfail {
            redir {http.response.header.Location} 302
        }
    }
    reverse_proxy 127.0.0.1:3080 {
        header_up Host 127.0.0.1:3080
        header_up Origin http://127.0.0.1:3080
        header_up X-Forwarded-Proto https
    }
$FRONT_DSH_CLOSE
}
EOF
      ok "已生成 Caddyfile（反代入口，Caddy $FRONT_BIND_ADDRESS:$INTERNAL_PORT，$FRONT_NETWORK_DESC，域名 $ROOT）"
      if [ -n "$FRONT_PROXY_SOURCE_IP" ]; then
        echo "  ${C_Y}  Lucky 后端填 http://$FRONT_BIND_ADDRESS:$INTERNAL_PORT；Caddy 与防火墙均只允许来源 $FRONT_PROXY_SOURCE_IP。${C_0}"
      else
        echo "  ${C_Y}  同机 Lucky 后端填 http://127.0.0.1:$INTERNAL_PORT。${C_0}"
      fi
      echo "  ${C_Y}  dsh.$ROOT 和 auth.$ROOT 都需转发，并设 X-Forwarded-Proto: https；Lucky→Caddy 使用明文 HTTP，请确保局域网可信。${C_0}"
    else
      if [ "$ENTRY_MODE" = "$MODE_DIRECT_80_443" ]; then
        # Caddy 直连公网：80/443，保留 HTTP→HTTPS 跳转并允许 ACME HTTP-01。
        cat > "$CADDYFILE" <<EOF
# dsh-nas-entry-mode: direct-80-443
# 由 deploy.sh 配置向导生成（模式：Caddy 直连公网，80/443）（原始文件备份于同目录 .bak）
{
    email $EMAIL
}

https://auth.$ROOT {
    reverse_proxy 127.0.0.1:9091
}

https://dsh.$ROOT {
$PWA_COMPAT_RULES
    forward_auth 127.0.0.1:9091 {
        uri /api/authz/forward-auth?authelia_url=https://auth.$ROOT
        copy_headers Remote-User Remote-Groups Remote-Email Remote-Name
        @authfail {
            status 401
        }
        handle_response @authfail {
            redir {http.response.header.Location} 302
        }
    }
    reverse_proxy 127.0.0.1:3080 {
        header_up Host 127.0.0.1:3080
        header_up Origin http://127.0.0.1:3080
    }
}
EOF
        ok "已生成 Caddyfile（直连模式，80/443 + HTTP→HTTPS，域名 $ROOT）"
        echo "  ${C_Y}  提示: 确保域名解析到 NAS，防火墙放行 80 和 443${C_0}"
      else
        # Caddy 直连公网：443-only，证书默认使用 ACME TLS-ALPN-01（不依赖 80，
        # NAS 系统占用 80 无碍）。disable_redirects 只关闭自动 HTTP 跳转，保留证书自动化。
        cat > "$CADDYFILE" <<EOF
# dsh-nas-entry-mode: direct-443-only
# 由 deploy.sh 配置向导生成（模式：Caddy 直连公网，443-only）（原始文件备份于同目录 .bak）
{
    email $EMAIL
    auto_https disable_redirects
}

https://auth.$ROOT {
    reverse_proxy 127.0.0.1:9091
}

https://dsh.$ROOT {
$PWA_COMPAT_RULES
    forward_auth 127.0.0.1:9091 {
        uri /api/authz/forward-auth?authelia_url=https://auth.$ROOT
        copy_headers Remote-User Remote-Groups Remote-Email Remote-Name
        # Caddy 响应匹配器必须是命名 matcher（@ 开头），不能直接写状态码
        @authfail {
            status 401
        }
        handle_response @authfail {
            redir {http.response.header.Location} 302
        }
    }
    reverse_proxy 127.0.0.1:3080 {
        header_up Host 127.0.0.1:3080
        header_up Origin http://127.0.0.1:3080
    }
}
EOF
        ok "已生成 Caddyfile（直连模式，443-only + TLS-ALPN-01，域名 $ROOT）"
        echo "  ${C_Y}  提示: 确保域名解析到 NAS（DDNS/lucky），防火墙放行 443${C_0}"
      fi
    fi

  echo "  ${C_G}配置向导完成，继续检查...${C_0}"
}

# ============================================================
printf '\n%sDSH NAS · 部署助手%s\n' "$C_B" "$C_0"
if [ "$UPGRADE_MODE" -eq 1 ]; then
  echo "  本次操作: 升级现有服务（失败时尝试回滚）"
elif [ "$SKIP_BUILD" -eq 1 ]; then
  echo "  本次操作: 使用现有镜像检查并启动"
else
  echo "  本次操作: 检查配置、构建并启动"
fi
section "1. 环境检查"
# ---------- docker / compose ----------
COMPOSE=""
# Docker 环境检查返回码（命名常量：check_docker_env 与 docker_env_recover、
# 最终错误处理共用同一状态语义，裸数字会漂移）
readonly DOCKER_ENV_OK=0
readonly DOCKER_ENV_MISSING=1
readonly DOCKER_ENV_DAEMON_DOWN=2
readonly DOCKER_ENV_NO_PERM=3
readonly DOCKER_ENV_ENGINE_OLD=4
readonly DOCKER_ENV_NO_COMPOSE=5
readonly DOCKER_ENV_V1=6
# Docker Engine 版本门槛：20.10（Compose V2 插件随 20.10.10+ 分发，compose-spec 的
# profiles / depends_on condition 依赖 V2；更老的引擎在 Debian/Ubuntu 老版本 NAS 上常见）。
docker_engine_version_ok() { # $1=docker version --format '{{.Server.Version}}' 输出
  local v="$1" major minor
  [[ "$v" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
  major="${BASH_REMATCH[1]}"; minor="${BASH_REMATCH[2]}"
  { [ "$major" -gt 20 ] || { [ "$major" -eq 20 ] && [ "$minor" -ge 10 ]; }; }
}
# 根权限执行：已 root 直接跑，否则 sudo（代理变量不靠 -E，需要时显式 env 传入）
run_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}
# 网络相关根命令：先直连，失败自动改走代理重试（apt 在无代理环境可能本来就通）
root_net_retry() {
  run_root "$@" && return 0
  if [ -z "$PROXY" ]; then
    echo "  直连失败（未配置代理）；如需代理可配置 .env 的 DSH_PROXY 或用 --proxy-host 重跑"
    return 1
  fi
  echo "  直连失败，改走代理 $PROXY 重试..."
  run_root env http_proxy="$PROXY" https_proxy="$PROXY" "$@"
}
# Docker 官方脚本安装/原位升级（Debian/Ubuntu/Fedora 等；脚本会保留现有配置与数据）
docker_install_official() {
  local script_url="https://get.docker.com"
  command -v curl >/dev/null 2>&1 \
    || { echo "  宿主机没有 curl，无法自动安装；请参考 https://docs.docker.com/engine/install/ 手动处理"; return 1; }
  if [ -n "$PROXY" ]; then
    echo "  通过官方脚本安装/升级 Docker（先直连，失败自动改走代理）..."
    if curl -fsSL "$script_url" | run_root sh; then return 0; fi
    echo "  直连失败，改走代理 $PROXY 重试..."
    curl -fsSL -x "$PROXY" "$script_url" \
      | run_root env http_proxy="$PROXY" https_proxy="$PROXY" sh
  else
    echo "  通过官方脚本安装/升级 Docker（直连，未配置代理）..."
    curl -fsSL "$script_url" | run_root sh
  fi
}

# ---------- 代理选择（交互，幂等：每次运行最多问一次） ----------
# 优先级：--proxy-host 参数 > .env 已保存（DSH_PROXY= 空值也算已选直连）> 交互询问。
# 询问时机：① 用户同意执行需要联网的安装/升级动作前；② Docker 环境检查通过后
# （后续 npm 版本查询、镜像构建、dsh 运行时出站都依赖该选择）。
# 选择立即持久化到 .env；升级模式下此时 .env 早期快照已建立，失败回滚可恢复原值。
ensure_proxy_configured() {
  [ "$PROXY_RESOLVED" -eq 1 ] && return 0
  if [ "$SET_PROXY_ARG" -eq 1 ] || [ "$SAVED_PROXY_KEY_EXISTS" -eq 1 ]; then
    PROXY_RESOLVED=1
    return 0
  fi
  if [ ! -t 0 ]; then
    PROXY_RESOLVED=1
    warn "非交互环境且未配置代理，使用默认值 $PROXY（--proxy-host 参数或 .env 的 DSH_PROXY 可指定；DSH_PROXY= 空值表示直连）"
    return 0
  fi
  local answer addr
  echo
  echo "  代理选择（用于 npm 查询/下载、Docker 构建、dsh 运行时出站；国内网络通常需要）"
  echo "  ${C_Y}注意：构建容器网络独立，127.0.0.1 在构建阶段不可达（是构建容器自身，不是 NAS）。${C_0}"
  echo "  即使代理装在 NAS 本机，也要填 NAS 的局域网地址，并在代理端允许局域网访问（如 Clash allow-lan）。"
  printf "  是否使用代理？[Y/n]: "
  read_line answer || return 1
  PROXY_RESOLVED=1
  case "$answer" in
    n|N|no|NO|否)
      PROXY=""
      env_upsert DSH_PROXY "" || return 1
      ok "不使用代理：构建与运行全部直连（已保存 .env：DSH_PROXY= 空值）"
      ;;
    *)
      printf "  输入代理地址 [%s]: " "$PROXY"
      read_line addr || return 1
      [ -n "$addr" ] || addr="$PROXY"
      PROXY="$(normalize_proxy "$addr")"
      case "$PROXY" in
        http://127.0.0.1:*|http://localhost:*)
          warn "127.0.0.1/localhost 代理只在运行时（host 网络）可用；构建阶段不可达。"
          echo "  如构建失败，请改填 NAS 局域网地址（如 http://${LAN_IP:-192.168.x.x}:7890）并开启 allow-lan 后重跑"
          ;;
      esac
      env_upsert DSH_PROXY "$PROXY" || return 1
      ok "代理已配置并保存到 .env: $PROXY"
      ;;
  esac
  return 0
}

# 检测 Docker 环境。返回码：见 DOCKER_ENV_* 常量。
# 通过项打印 ✓；问题项只描述不计数——由调用方在放弃补救后统一 fail() 一次，
# 避免补救重查时把同一问题重复计入 FAIL。
check_docker_env() {
  command -v docker >/dev/null 2>&1 || { echo "  问题: docker 未安装"; return "$DOCKER_ENV_MISSING"; }
  if ! docker info >/dev/null 2>&1; then
    # daemon 可达性必须先查：docker compose version 是纯客户端命令，daemon 挂了也会通过。
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
      echo "  问题: Docker daemon 正在运行，但当前用户（$(id -un)）无权访问 /var/run/docker.sock"
      return "$DOCKER_ENV_NO_PERM"
    fi
    echo "  问题: Docker daemon 未运行"
    return "$DOCKER_ENV_DAEMON_DOWN"
  fi
  ok "Docker daemon 正在运行"
  local server_v
  server_v=$(docker version --format '{{.Server.Version}}' 2>/dev/null)
  if [[ "$server_v" =~ ^[0-9]+\.[0-9]+ ]]; then
    if docker_engine_version_ok "$server_v"; then
      ok "Docker Engine $server_v ≥ 20.10"
    else
      echo "  问题: Docker Engine 版本 $server_v 过低（需要 ≥ 20.10，Compose V2 支持）"
      return "$DOCKER_ENV_ENGINE_OLD"
    fi
  else
    warn "无法解析 Docker Engine 版本: ${server_v:-（空）}；跳过版本检查（需 ≥ 20.10）"
  fi
  if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"; ok "docker 与 docker compose 可用"
    return "$DOCKER_ENV_OK"
  fi
  if command -v docker-compose >/dev/null 2>&1; then
    if docker-compose version 2>/dev/null | head -n 1 | grep -q 'version v2'; then
      # 独立版二进制也叫 docker-compose，但必须是 V2：compose 文件用了 profiles 和
      # depends_on condition，V1（python 版）解析不了，兜底接受它只会在 up 时才报错。
      COMPOSE="docker-compose"; ok "docker-compose（Compose V2 独立版）可用"
      return "$DOCKER_ENV_OK"
    fi
    echo "  问题: docker-compose 是旧版 V1，不支持本项目 compose 文件（profiles / depends_on condition）"
    return "$DOCKER_ENV_V1"
  fi
  echo "  问题: docker 已安装但没有 Compose V2（docker compose 插件或 v2 独立版）"
  return "$DOCKER_ENV_NO_COMPOSE"
}

# 交互补救：按问题码询问是否安装/升级/启动。返回 0=已执行动作应重查；1=无法或放弃。
docker_env_recover() { # $1=check_docker_env 返回码
  local rc="$1" answer
  [ -t 0 ] || { echo "  （非交互环境，无法提供自动安装/升级；请按上方提示处理后重跑）"; return 1; }
  case "$rc" in
    "$DOCKER_ENV_MISSING")
      echo "  可通过 Docker 官方脚本安装 Engine + Compose 插件（Debian/Ubuntu/Fedora 等，保留现有配置）:"
      echo "    curl -fsSL https://get.docker.com | sh"
      printf "  是否现在自动安装？[y/N]: "
      read_line answer || return 1
      case "$answer" in
        y|Y|yes|YES|是)
          ensure_proxy_configured || return 1
          docker_install_official || return 1
          run_root systemctl start docker 2>/dev/null || run_root service docker start 2>/dev/null || true
          return 0 ;;
        *) return 1 ;;
      esac ;;
    "$DOCKER_ENV_DAEMON_DOWN")
      printf "  是否现在启动 Docker daemon？[Y/n]: "
      read_line answer || return 1
      case "$answer" in n|N|no|NO|否) return 1 ;; esac
      if command -v systemctl >/dev/null 2>&1 && run_root systemctl start docker; then return 0; fi
      if command -v service >/dev/null 2>&1 && run_root service docker start; then return 0; fi
      echo "  无法通过 systemctl/service 启动；请手动启动 dockerd 后重跑"
      return 1 ;;
    "$DOCKER_ENV_NO_PERM")
      echo "  两种解决方式:"
      echo "    a) 把 $(id -un) 加入 docker 组（需注销重新登录后生效，长期方案）"
      echo "    b) 直接用 sudo 重新运行本脚本"
      printf "  是否现在把当前用户加入 docker 组？[y/N]: "
      read_line answer || return 1
      case "$answer" in
        y|Y|yes|YES|是)
          run_root usermod -aG docker "$(id -un)" || return 1
          echo "  已加入 docker 组；请注销重新登录（或直接 sudo 重跑本脚本）后再次执行"
          ;;
      esac
      return 1 ;;
    "$DOCKER_ENV_ENGINE_OLD")
      echo "  ${C_Y}注意: 升级 Engine 会重启 docker daemon，运行中的容器会短暂中断。${C_0}"
      echo "  官方脚本会在原位升级（保留配置、容器与数据）: curl -fsSL https://get.docker.com | sh"
      printf "  是否现在自动升级？[y/N]: "
      read_line answer || return 1
      case "$answer" in
        y|Y|yes|YES|是)
          ensure_proxy_configured || return 1
          docker_install_official || return 1
          return 0 ;;
        *) return 1 ;;
      esac ;;
    "$DOCKER_ENV_NO_COMPOSE"|"$DOCKER_ENV_V1")
      [ "$rc" = "$DOCKER_ENV_V1" ] && echo "  旧版 V1 二进制可保留；脚本优先使用插件版 docker compose。"
      echo "  安装 Compose V2 插件: apt-get install docker-compose-plugin（或官方脚本一并安装）"
      printf "  是否现在自动安装？[y/N]: "
      read_line answer || return 1
      case "$answer" in
        y|Y|yes|YES|是)
          ensure_proxy_configured || return 1
          if command -v apt-get >/dev/null 2>&1; then
            echo "  通过 apt 安装 docker-compose-plugin..."
            if root_net_retry apt-get update && root_net_retry apt-get install -y docker-compose-plugin; then
              return 0
            fi
            echo "  apt 安装失败，改用官方脚本（含 compose 插件）..."
          fi
          docker_install_official ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
}

# 检查 → 交互补救 → 重查（最多 3 轮）；放弃或补救失败则 fail 并中止。
DOCKER_ENV_RC=-1
for _ in 1 2 3; do
  check_docker_env
  DOCKER_ENV_RC=$?
  [ "$DOCKER_ENV_RC" -eq "$DOCKER_ENV_OK" ] && break
  docker_env_recover "$DOCKER_ENV_RC" || break
done
if [ "$DOCKER_ENV_RC" -ne "$DOCKER_ENV_OK" ]; then
  case "$DOCKER_ENV_RC" in
    "$DOCKER_ENV_MISSING") fail "docker 未安装且未完成自动安装；可手动: curl -fsSL https://get.docker.com | sh" ;;
    "$DOCKER_ENV_DAEMON_DOWN") fail "Docker daemon 未运行；请启动后重跑（systemctl start docker）" ;;
    "$DOCKER_ENV_NO_PERM") fail "当前用户无权访问 Docker；请 sudo 重跑本脚本，或把用户加入 docker 组后重新登录" ;;
    "$DOCKER_ENV_ENGINE_OLD") fail "Docker Engine 版本过低（需 ≥ 20.10）；升级参考: https://docs.docker.com/engine/install/" ;;
    "$DOCKER_ENV_NO_COMPOSE") fail "缺少 Compose V2；请安装 docker-compose-plugin（apt）或 v2 独立版" ;;
    "$DOCKER_ENV_V1") fail "docker-compose 为 V1，不支持本项目；请安装 Compose V2" ;;
    *) fail "Docker 环境检查未通过（码 $DOCKER_ENV_RC）" ;;
  esac
  echo "${C_R}${C_B}Docker 环境未就绪，中止部署。${C_0}"
  exit 1
fi
# Docker 环境就绪后统一确认代理选择（后续 npm 版本查询、构建与运行时出站都依赖；
# 若补救动作前已问过，这里直接跳过）
ensure_proxy_configured || { fail "代理配置失败"; exit 1; }

# ---------- 必要文件 ----------
section "2. 文件完整性"
for f in Dockerfile entrypoint.sh patch-trusted-domain.mjs docker-compose.yml \
          caddy/Caddyfile authelia/configuration.yml authelia/users_database.yml; do
  if [ -f "$SCRIPT_DIR/$f" ]; then ok "$f"; else fail "$f 缺失"; fi
done

# ---------- 配置向导（检测到占位符时自动交互配置） ----------
section "3. 配置向导"
if [ "$UPGRADE_MODE" -eq 1 ]; then
  ok "升级模式：跳过 Caddy/Authelia 配置向导（dsh patch 仍会单独询问）"
  backup_upgrade_configs || {
    fail "无法创建升级前配置快照；为保护版本和 Caddy/Authelia，停止升级"
    exit 1
  }
  # --latest/--alpha：从 npm registry 取对应 dist-tag 写入版本文件（与网页端升级同一数据源；
  # 同样经 npm_fetch_dist_tags 穿透缓存，避免拿到过期的 dist-tag）
  if [ "$LATEST_MODE" -eq 1 ] || [ "$ALPHA_MODE" -eq 1 ]; then
    TARGET_TAG="latest"
    TARGET_LABEL="npm latest"
    [ "$ALPHA_MODE" -eq 1 ] && TARGET_TAG="alpha" && TARGET_LABEL="npm alpha"
    TARGET_JSON=$(npm_fetch_dist_tags)
    TARGET_V=$(npm_dist_tag_version "$TARGET_JSON" "$TARGET_TAG")
    if ! valid_dsh_version "$TARGET_V"; then
      fail "获取 npm $TARGET_TAG 版本失败（registry 直连与代理均不可达，或返回异常）"
      echo "  可手动改 Dockerfile 的 DSH_VERSION 后，不带 --latest/--alpha 重跑"
      exit 1
    fi
    OLD_V=$(sed -n 's/^ARG DSH_VERSION=//p' "$SCRIPT_DIR/Dockerfile" | head -n 1)
    if [ -z "$OLD_V" ]; then
      fail "Dockerfile 中缺少唯一的 DSH_VERSION 版本来源"
      exit 1
    fi
    if ! update_dsh_version_atomic "$TARGET_V"; then
      fail "无法原子更新 Dockerfile 的 DSH_VERSION"
      exit 1
    fi
    if [ "$OLD_V" = "$TARGET_V" ]; then
      ok "$TARGET_LABEL $TARGET_V 与当前一致（构建走缓存）"
    else
      ok "dsh 版本已更新: ${OLD_V:-?} → $TARGET_V（$TARGET_LABEL）"
    fi
  fi
else
  run_setup_wizard || exit 1
fi

# 首次部署/--setup 与 --upgrade/--latest/--alpha 都独立询问 patch；升级时必须在
# backup_upgrade_configs() 之后进行，这样 .env 的最早快照已经就绪，可以安全回滚。
ACTIVE_CADDY=$(sed '/^[[:space:]]*#/d' "$CADDYFILE")
CURRENT_DSH_HOST=""
CURRENT_DSH_HOST=$(printf '%s\n' "$ACTIVE_CADDY" \
  | grep -oE '^(https?://)dsh\.[^ {]+' \
  | head -n 1 \
  | sed -E 's#^https?://##; s#:[0-9]+$##')
if [ "$UPGRADE_MODE" -eq 1 ] || [ "$SETUP_WIZARD_RAN" -eq 1 ]; then
  configure_trusted_domain "$SAVED_TRUSTED_DOMAIN" "$CURRENT_DSH_HOST" || exit 1
  if [ "$DSH_TRUSTED_DOMAIN_CHANGED" -eq 1 ] && [ "$SKIP_BUILD" -eq 1 ]; then
    fail "DSH_TRUSTED_DOMAIN 已改变，但 --skip-build 不会重建镜像；请去掉 --skip-build"
    exit 1
  fi
  persist_trusted_domain || {
    fail "无法保存 DSH_TRUSTED_DOMAIN 到 $ENV_FILE"
    exit 1
  }
fi
# cookie 有效期独立于 Caddy/Authelia 向导：--cookie-max-age 参数在任何模式下生效；
# 首次部署/--setup 时随向导询问一次；普通 --upgrade 不重复打扰（沿用 .env 已保存值）。
if [ "$COOKIE_MAX_AGE_ARG" -eq 1 ]; then
  if ! valid_cookie_max_age "$COOKIE_MAX_AGE_ARG_VALUE"; then
    fail "无效 --cookie-max-age: $COOKIE_MAX_AGE_ARG_VALUE（正整数天数）"
    exit 1
  fi
  DSH_COOKIE_MAX_AGE_DAYS="$COOKIE_MAX_AGE_ARG_VALUE"
  DSH_COOKIE_MAX_AGE_CHANGED=1
elif [ "$SETUP_WIZARD_RAN" -eq 1 ]; then
  configure_cookie_max_age "$SAVED_COOKIE_MAX_AGE" || exit 1
fi
persist_cookie_max_age || {
  fail "无法保存 DSH_COOKIE_MAX_AGE_DAYS 到 $ENV_FILE"
  exit 1
}
if [ "$SETUP_WIZARD_RAN" -eq 1 ]; then
  persist_front_proxy_network || {
    fail "无法保存前置代理网络配置到 $ENV_FILE"
    exit 1
  }
fi
if [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ] && [ "$SETUP_WIZARD_RAN" -eq 0 ]; then
  if [ "$FRONT_BIND_ADDRESS" != "127.0.0.1" ] && [ -z "$FRONT_PROXY_SOURCE_IP" ]; then
    fail "检测到跨机 Caddy 监听地址 $FRONT_BIND_ADDRESS，但缺少 FRONT_PROXY_SOURCE_IP；请运行 ./deploy.sh --setup"
    exit 1
  fi
  if ! valid_front_bind_address "$FRONT_BIND_ADDRESS" || { [ -n "$FRONT_PROXY_SOURCE_IP" ] && ! valid_front_proxy_source_ip "$FRONT_PROXY_SOURCE_IP"; }; then
    fail "前置反代网络配置无效；请运行 ./deploy.sh --setup 重新配置"
    exit 1
  fi
fi

# Basic Auth 已删除：过滤注释后，发现旧的裸端口站点或 basic_auth 指令时直接要求迁移。
if printf '%s\n' "$ACTIVE_CADDY" | grep -qE '(^|[[:space:]])(:[0-9]+|basic_auth|basicauth)([[:space:]]|\{|$)'; then
  fail "检测到已删除的 Basic Auth/裸端口 Caddy 配置（$CADDYFILE）；请先保留备份，再运行 ./deploy.sh --setup 迁移到域名 + Authelia 或前置反代/Tunnel。旧 Basic Auth 密码不会自动迁移。"
  exit 1
fi

# 入口模式通过向导写入的显式标记恢复；无标记的旧手工配置只做兼容性探测，
# 探测失败时拒绝继续，避免错误检查 443/13080 和输出错误访问地址。
# front-proxy 的同机/跨机拓扑由 .env 中的 bind/source 配置恢复；同机默认回环。
# 旧版本生成的 front-proxy 配置没有模式标记时，由站点地址和默认回环兼容识别。
MODE_MARKER=$(sed -n 's/^# dsh-nas-entry-mode: //p' "$CADDYFILE" | head -n 1)
if [ -n "$MODE_MARKER" ]; then
  case "$MODE_MARKER" in
    "$MODE_DIRECT_80_443"|"$MODE_DIRECT_443_ONLY"|"$MODE_FRONT_PROXY") ENTRY_MODE="$MODE_MARKER" ;;
    *) fail "Caddyfile 的入口模式标记无效: $MODE_MARKER"; exit 1 ;;
  esac
else
  # 只看站点地址行首；不能把 reverse_proxy 的 Origin http://127.0.0.1:3080
  # 误识别为前置反代模式。
  if printf '%s\n' "$ACTIVE_CADDY" | grep -qE '^[[:space:]]*http://'; then
    ENTRY_MODE="$MODE_FRONT_PROXY"
  elif printf '%s\n' "$ACTIVE_CADDY" | grep -qE '^[[:space:]]*https://'; then
    ENTRY_MODE="$MODE_DIRECT_443_ONLY"
  else
    fail "无法确定 Caddy 入口模式；请运行 ./deploy.sh --setup 重新生成带模式标记的配置"
    exit 1
  fi
  warn "Caddyfile 缺少入口模式标记，已根据活跃站点兼容探测为 $ENTRY_MODE；这是兼容回退，建议运行 ./deploy.sh --setup 固化模式"
fi

# 主方案始终启动 Authelia；Basic Auth 已删除。
PROFILE_ARGS="--profile auth"

# Authelia 配置必须先通过官方镜像校验，避免错误配置进入 Compose。
validate_authelia_config() {
  if ! docker run --rm --entrypoint authelia \
       -v "$SCRIPT_DIR/authelia:/config:ro" \
       -v "$SCRIPT_DIR/authelia/data:/config/data:ro" \
       authelia/authelia:4.39 --config /config/configuration.yml config validate >/dev/null 2>&1; then
    fail "Authelia 配置校验失败；请运行 docker run --rm --entrypoint authelia -v \"$SCRIPT_DIR/authelia:/config:ro\" -v \"$SCRIPT_DIR/authelia/data:/config/data:ro\" authelia/authelia:4.39 --config /config/configuration.yml config validate 查看详情"
    return 1
  fi
  ok "Authelia 4.39 配置校验通过"
}
validate_compose_config() {
  if ! $COMPOSE config --quiet >/dev/null 2>&1; then
    fail "$COMPOSE config 校验失败；请修复 Compose 文件或变量后重试"
    return 1
  fi
  ok "Docker Compose 配置校验通过"
}
validate_caddy_config() {
  if ! docker run --rm -i caddy:2-alpine caddy validate --config - --adapter caddyfile <"$CADDYFILE" >/dev/null 2>&1; then
    fail "Caddyfile 语法校验失败；请运行 docker run --rm -i caddy:2-alpine caddy validate --config - --adapter caddyfile < \"$CADDYFILE\" 查看详情"
    return 1
  fi
  ok "Caddyfile 语法校验通过"
}

validate_front_proxy_policy() {
  [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ] || return 0
  local active auth_site dsh_site remote_count fallback_count
  active=$(sed '/^[[:space:]]*#/d' "$CADDYFILE")
  if ! printf '%s\n' "$active" | grep -qE "^[[:space:]]*default_bind[[:space:]]+$FRONT_BIND_ADDRESS[[:space:]]*$"; then
    fail "前置反代 Caddy 未绑定期望地址 $FRONT_BIND_ADDRESS；请运行 ./deploy.sh --setup"
    return 1
  fi
  if printf '%s\n' "$active" | grep -qE '(^|[[:space:]])(client_ip|trusted_proxies|proxy_protocol|listener_wrappers)([[:space:]]|$)'; then
    fail "前置反代配置使用了不允许的转发来源机制；请使用直接 TCP 对端 remote_ip，禁止 client_ip/X-Forwarded-For/PROXY protocol"
    return 1
  fi
  auth_site=$(printf '%s\n' "$active" | grep -cE "^[[:space:]]*http://auth\\.[^[:space:]]+:$INTERNAL_PORT[[:space:]]*\\{" || true)
  dsh_site=$(printf '%s\n' "$active" | grep -cE "^[[:space:]]*http://dsh\\.[^[:space:]]+:$INTERNAL_PORT[[:space:]]*\\{" || true)
  if [ "$FRONT_BIND_ADDRESS" = "127.0.0.1" ]; then
    # 同机模式的旧配置可能省略站点地址中的 :13080：Caddy 会将无端口
    # 的 http:// 站点绑定到 http_port 13080，功能和安全边界不变；同时允许新旧
    # 两种同机写法，避免仅因升级前的配置格式而误判为跨机。
    if [ "$auth_site" -ne 1 ]; then
      auth_site=$(printf '%s\n' "$active" | grep -cE "^[[:space:]]*http://auth\\.[^[:space:]:]+(:$INTERNAL_PORT)?[[:space:]]*\\{" || true)
    fi
    if [ "$dsh_site" -ne 1 ]; then
      dsh_site=$(printf '%s\n' "$active" | grep -cE "^[[:space:]]*http://dsh\\.[^[:space:]:]+(:$INTERNAL_PORT)?[[:space:]]*\\{" || true)
    fi
    if [ "$auth_site" -ne 1 ] || [ "$dsh_site" -ne 1 ]; then
      fail "同机前置反代必须存在 auth/dsh HTTP 站点；请运行 ./deploy.sh --setup 重新生成配置"
      return 1
    fi
  elif [ "$auth_site" -ne 1 ] || [ "$dsh_site" -ne 1 ]; then
    fail "跨机前置反代必须为 auth/dsh 站点显式声明内部端口 $INTERNAL_PORT"
    return 1
  fi
  if [ "$FRONT_BIND_ADDRESS" = "127.0.0.1" ]; then
    [ -z "$FRONT_PROXY_SOURCE_IP" ] || {
      fail "同机前置反代不应配置远程 Lucky 来源 ACL"
      return 1
    }
    return 0
  fi
  if ! valid_front_proxy_source_ip "$FRONT_PROXY_SOURCE_IP" || [ "$FRONT_PROXY_SOURCE_IP" = "$FRONT_BIND_ADDRESS" ]; then
    fail "跨机前置反代缺少有效 Lucky 来源 IP"
    return 1
  fi
  remote_count=$(printf '%s\n' "$active" | grep -cF "@lucky remote_ip $FRONT_PROXY_SOURCE_IP" || true)
  fallback_count=$(printf '%s\n' "$active" | grep -cF 'respond "Forbidden" 403' || true)
  if [ "$remote_count" -ne 2 ] || [ "$fallback_count" -ne 2 ]; then
    fail "跨机前置反代必须在 auth/dsh 两个站点启用 remote_ip $FRONT_PROXY_SOURCE_IP 及 403 fallback"
    return 1
  fi
  ok "跨机前置反代策略通过：$FRONT_BIND_ADDRESS:$INTERNAL_PORT，仅允许 TCP 来源 $FRONT_PROXY_SOURCE_IP"
}
if [ "$UPGRADE_MODE" -eq 0 ]; then
  validate_authelia_config || exit 1
fi
if [ -n "$COMPOSE" ]; then
  validate_compose_config || exit 1
fi
validate_caddy_config || exit 1
validate_front_proxy_policy || exit 1

# 反代入口模式下从 authelia_url 还原公网端口；缺失或非法时不静默回退。
if [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ]; then
  if [ -z "$SAVED_FRONT_PROXY_BIND_ADDRESS" ]; then
    FRONT_BIND_ADDRESS=127.0.0.1
  fi
  if [ -z "$FRONT_PROXY_SOURCE_IP" ]; then
    FRONT_PROXY_SOURCE_IP=""
  fi
  if [ "$FRONT_BIND_ADDRESS" != "127.0.0.1" ] && [ -z "$FRONT_PROXY_SOURCE_IP" ]; then
    fail "跨机前置反代缺少 FRONT_PROXY_SOURCE_IP；请运行 ./deploy.sh --setup"
    exit 1
  fi
  CADDY_PUBLIC_PORT=$(printf '%s\n' "$ACTIVE_CADDY" | grep -oE 'authelia_url=https?://[^[:space:]{}]+' | head -n 1 | sed -n 's#.*:\([0-9][0-9]*\)$#\1#p')
  if [ -n "$CADDY_PUBLIC_PORT" ]; then
    if [ "$CADDY_PUBLIC_PORT" -lt 1 ] || [ "$CADDY_PUBLIC_PORT" -gt 65535 ]; then
      fail "Caddyfile 的公网端口无效: $CADDY_PUBLIC_PORT"; exit 1
    fi
    PUBLIC_PORT="$CADDY_PUBLIC_PORT"
  else
    warn "反代 Caddyfile 未在 authelia_url 中声明公网端口，按 443 处理；请确认前置代理实际监听 443"
  fi
fi

# ---------- 配置占位符 ----------
section "4. 配置检查（密钥 / 密码 / 域名）"
  if grep -q 'CHANGE_ME_' "$AUTHELIA_CONF"; then
    fail "authelia/configuration.yml 仍有 CHANGE_ME_* 占位密钥（用 openssl rand -hex 32 生成后替换）"
  else
    ok "Authelia 密钥已配置"
  fi
  if grep -q 'p=8\$\.\.\.' "$USERS_DB"; then
    fail "users_database.yml 仍是占位密码哈希（运行: docker run --rm authelia/authelia:4.39 authelia crypto hash generate argon2 --password '你的密码'）"
  else
    ok "用户密码哈希已配置"
  fi
  # 只检查活跃配置（过滤注释行）；Caddyfile 全局 email 也会被捕获，一并提示
  if grep -vE '^\s*#' "$CADDYFILE" | grep -q 'example\.com' \
     || grep -vE '^\s*#' "$AUTHELIA_CONF" | grep -q 'example\.com'; then
    warn "活跃配置中仍有 example.com（域名或证书邮箱）"
  else
    ok "域名占位符已替换"
  fi
  # Authelia 配置含会话/JWT/存储密钥和密码哈希，宿主上必须 0600，防止同机其它用户读取
  for f in "$AUTHELIA_CONF" "$USERS_DB" "$AUTHELIA_CONF.bak" "$USERS_DB.bak"; do
    [ -f "$f" ] || continue
    if [ "$(stat -c '%a' "$f" 2>/dev/null)" = "600" ]; then
      ok "$(basename "$f") 权限为 0600"
    elif chmod 600 "$f" 2>/dev/null; then
      ok "已收紧 $(basename "$f") 权限为 0600"
    else
      fail "$(basename "$f") 含密钥/密码哈希但无法收紧到 0600；请手动执行 chmod 600"
    fi
  done

# ---------- 数据目录权限 ----------
section "5. 数据目录权限（容器内以 UID 1000 运行）"
chown_dir() { # $1=path
  if [ "$(id -u)" -eq 0 ]; then chown -R 1000:1000 "$1"
  elif command -v sudo >/dev/null 2>&1; then sudo chown -R 1000:1000 "$1"
  else return 1; fi
}
check_dir_perm() { # $1=path $2=用途说明
  local dir="$1" label="$2"
  local OWNER
  if [ ! -d "$dir" ]; then
    if mkdir -p "$dir" 2>/dev/null; then
      if chown_dir "$dir" 2>/dev/null; then ok "已创建 $dir 并 chown 1000:1000（$label）"
      else fail "已创建 $dir 但无法 chown 1000:1000（$label）；请手动修复权限"; fi
    else
      fail "无法创建 $dir（$label）；请手动创建并确保 UID 1000 可写"
    fi
  else
    OWNER=$(stat -c %u "$dir" 2>/dev/null || echo "?")
    if [ "$OWNER" = "1000" ]; then
      ok "$dir 属主 = 1000（$label）"
    elif [ "$OWNER" = "?" ]; then
      fail "无法读取 $dir 属主（$label）；请确认 NAS 支持 GNU stat 并手动检查权限"
    elif chown_dir "$dir" 2>/dev/null; then
      ok "已 chown -R 1000:1000（$label，原属主 $OWNER）"
    else
      fail "$dir 属主为 $OWNER 且无法修复（应为 1000，$label）"
    fi
  fi
}
check_container_dir_perm() { # $1=path $2=用途说明
  local dir="$1" label="$2"
  if [ ! -d "$dir" ]; then
    if mkdir -p "$dir" 2>/dev/null; then
      ok "已创建 $dir（$label）"
    else
      fail "无法创建 $dir（$label）；请手动创建并确保容器可写"
    fi
  elif [ -L "$dir" ]; then
    fail "$dir 不能是符号链接（$label）"
  else
    ok "$dir 已存在（$label；由对应容器用户写入）"
  fi
}
write_test_as_container_root() { # $1=directory $2=用途说明 $3=image
  # 注意：local 一行内的赋值是先展开后赋值，probe 引用 probe_name 必须拆成第二条 local
  local dir="$1" label="$2" image="$3" probe_name=".dsh-nas-root-write-test.$$"
  local probe="$dir/$probe_name"
  if [ "$(id -u)" -eq 0 ] \
     && sh -c 'p="$1"; printf "ok\\n" >"$p" && rm -f "$p"' sh "$probe" >/dev/null 2>&1 \
     && [ ! -e "$probe" ]; then
    ok "$dir 实际写入和删除测试通过（$label，宿主 root/容器 root）"
  elif command -v docker >/dev/null 2>&1 \
       && docker run --rm --entrypoint sh -v "$dir:/probe" "$image" \
            -c 'p="/probe/$1"; printf "ok\\n" >"$p" && rm -f "$p"' sh "$probe_name" >/dev/null 2>&1 \
       && [ ! -e "$probe" ]; then
    ok "$dir 实际写入和删除测试通过（$label，容器 root）"
  else
    rm -f "$probe" 2>/dev/null || true
    fail "$dir 实际写入测试失败（$label）；请确认对应容器用户可以创建、写入和删除文件"
  fi
}
write_test_as_uid1000() { # $1=directory $2=用途说明
  # 注意：local 一行内的赋值是先展开后赋值，probe 引用 probe_name 必须拆成第二条 local
  local dir="$1" label="$2" probe_name=".dsh-nas-write-test.$$"
  local probe="$dir/$probe_name"
  # 首次部署时镜像尚未构建，优先用真实 UID 1000 做宿主文件系统测试。
  if [ "$(id -u)" -eq 1000 ] \
     && sh -c 'p="$1"; printf "ok\\n" >"$p" && rm -f "$p"' sh "$probe" >/dev/null 2>&1 \
     && [ ! -e "$probe" ]; then
    ok "$dir 实际写入和删除测试通过（$label，当前 UID 1000）"
  elif [ "$(id -u)" -eq 0 ] && command -v setpriv >/dev/null 2>&1 \
       && setpriv --reuid=1000 --regid=1000 --init-groups \
            sh -c 'p="$1"; printf "ok\\n" >"$p" && rm -f "$p"' sh "$probe" >/dev/null 2>&1 \
       && [ ! -e "$probe" ]; then
    ok "$dir 实际写入和删除测试通过（$label，宿主 UID 1000）"
  elif command -v docker >/dev/null 2>&1 && docker image inspect dsh:local >/dev/null 2>&1 \
       && docker run --rm --entrypoint node -v "$dir:/probe" dsh:local \
            -e 'const fs=require("node:fs"); const p="/probe/"+process.argv[1]; fs.writeFileSync(p,"ok\\n"); fs.unlinkSync(p)' "$probe_name" >/dev/null 2>&1 \
       && [ ! -e "$probe" ]; then
    ok "$dir 实际写入和删除测试通过（$label，dsh node UID 1000）"
  else
    rm -f "$probe" 2>/dev/null || true
    fail "$dir 实际写入测试失败（$label）；请确认本地文件系统允许 UID 1000 创建、写入和删除文件"
  fi
}
check_dir_perm "$DATA_DIR" "DSH 数据目录（配置/凭据/会话/存储）"
check_dir_perm "$WORKSPACE_DIR" "工作区目录（Web 目录选择器新建落点）"
check_dir_perm "$DATA_DIR/profiles" "插件 profile 目录（node 用户必须可写）"
check_dir_perm "$DATA_DIR/profiles/node_modules" "插件 node_modules 目录（node 用户必须可写）"
check_container_dir_perm "$SCRIPT_DIR/caddy/data" "Caddy 证书和运行数据"
check_container_dir_perm "$SCRIPT_DIR/caddy/config" "Caddy 配置状态"
check_container_dir_perm "$SCRIPT_DIR/authelia/data" "Authelia SQLite 和通知文件"
if [ "$FAIL" -eq 0 ]; then
  write_test_as_uid1000 "$DATA_DIR" "DSH 数据目录"
  write_test_as_uid1000 "$WORKSPACE_DIR" "工作区目录"
  write_test_as_uid1000 "$DATA_DIR/profiles" "插件 profile 目录"
  write_test_as_uid1000 "$DATA_DIR/profiles/node_modules" "插件 node_modules 目录"
  write_test_as_container_root "$SCRIPT_DIR/caddy/data" "Caddy 数据目录" caddy:2-alpine
  write_test_as_container_root "$SCRIPT_DIR/caddy/config" "Caddy 配置目录" caddy:2-alpine
  write_test_as_container_root "$SCRIPT_DIR/authelia/data" "Authelia 数据目录" authelia/authelia:4.39
fi

# ---------- 端口与代理 ----------
section "6. 端口与代理检查"
# 只对实际持有目标端口的同名服务容器跳过冲突检查；不能因任一旧容器运行
# 就跳过其它服务的端口检查。
container_running() {
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$1"
}

# 识别 3080 占用者：host 网络下容器进程的 pid 会出现在 ss 中，
# 优先匹配到容器，否则按宿主进程处理。stdout 输出人类可读描述。
holder_info_3080() { # $1=pid
  local pid="$1" c cp iname
  for c in $(docker ps -q 2>/dev/null); do
    cp=$(docker inspect -f '{{.State.Pid}}' "$c" 2>/dev/null || true)
    if [ -n "$cp" ] && [ "$cp" = "$pid" ]; then
      iname=$(docker inspect -f '{{.Name}}' "$c" 2>/dev/null | sed 's#^/##')
      printf '容器 %s（pid=%s）' "${iname:-未知}" "$pid"
      return 0
    fi
  done
  printf '宿主进程 %s（pid=%s）' "$(ps -p "$pid" -o comm= 2>/dev/null || echo 未知)" "$pid"
}

# 升级模式：127.0.0.1:3080 被非预期进程/容器占用时，让用户选择
# 手动停止占用者（重跑）或由脚本自动停止（容器 stop+rm、宿主进程 kill）。
# 端口释放成功返回 0；用户选择手动或自动停止失败返回 1。
handle_3080_conflict() { # $1=当前 3080 listener 列表
  local listeners="$1" pids pid picked holder cname
  [ -n "$listeners" ] || return 0
  if [ "$UPGRADE_MODE" -ne 1 ]; then
    fail "宿主 3080 端口已被占用（实际 listener: $(printf '%s ' "$listeners")；host 网络下 dsh 无法绑定）"
    return 1
  fi
  if [ ! -t 0 ]; then
    fail "宿主 3080 端口已被占用（实际 listener: $(printf '%s ' "$listeners")）；非交互环境无法选择处理方式，请停止占用者后重跑"
    return 1
  fi
  pids=$(ss -ltnp 2>/dev/null | grep -E ':3080[[:space:]]' | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u)
  echo
  echo "  ${C_Y}⚠ 升级检测到 127.0.0.1:3080 已被占用（新 dsh 容器无法绑定）：${C_0}"
  if [ -n "$pids" ]; then
    for pid in $pids; do
      echo "    - $(holder_info_3080 "$pid")"
    done
  else
    echo "    占用者: $(printf '%s ' "$listeners")（无法解析 pid；可能需以 root 运行才能识别）"
  fi
  echo "    1) 我手动停止占用者（可先确认占用者身份，停止后重跑本脚本）"
  echo "    2) 脚本自动停止占用者（容器将 stop+rm，宿主进程将 kill）"
  printf "  请输入 1 或 2: "
  read_line picked || return 1
  case "$picked" in
    2)
      for pid in $pids; do
        holder=$(holder_info_3080 "$pid")
        case "$holder" in
          容器*)
            cname=$(for c in $(docker ps -q 2>/dev/null); do
                      [ "$(docker inspect -f '{{.State.Pid}}' "$c" 2>/dev/null || true)" = "$pid" ] \
                        && { docker inspect -f '{{.Name}}' "$c" 2>/dev/null | sed 's#^/##'; break; }
                    done)
            [ -n "$cname" ] || cname="未知容器(pid=$pid)"
            echo "  停止并删除容器 $cname（仅容器，镜像与挂载数据保留）..."
            docker stop "$cname" >/dev/null 2>&1 || true
            docker rm -f "$cname" >/dev/null 2>&1 || true
            ;;
          *)
            echo "  终止宿主进程（$holder）..."
            kill "$pid" 2>/dev/null || true
            sleep 2
            kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
            ;;
        esac
      done
      if [ -z "$(listener_addresses 3080 2>/dev/null || true)" ]; then
        ok "3080 端口已释放，可以继续升级"
        return 0
      fi
      fail "3080 仍被占用（$(printf '%s ' "$(listener_addresses 3080 2>/dev/null || true)")）；请手动停止占用者后重跑"
      return 1
      ;;
    *)
      fail "3080 已被占用（$(printf '%s ' "$listeners")）；请手动停止占用者后重新运行升级"
      return 1
      ;;
  esac
}

# 代理监听检测：从 $PROXY 解析目标（本机才检测监听，远程代理只测连通性）；直连模式跳过
if [ -z "$PROXY" ]; then
  ok "未配置代理（直连模式），跳过代理监听检测"
else
  PROXY_HOSTPORT="${PROXY#http://}"; PROXY_HOSTPORT="${PROXY_HOSTPORT#https://}"
  PROXY_HOST="${PROXY_HOSTPORT%%:*}"
  PROXY_PORT="${PROXY_HOSTPORT##*:}"
  if [ "$PROXY_HOST" = "127.0.0.1" ] || [ "$PROXY_HOST" = "localhost" ] \
     || { [ -n "$LAN_IP" ] && [ "$PROXY_HOST" = "$LAN_IP" ]; }; then
    case "$PROXY_PORT" in
      *[!0-9]*|'') warn "代理地址缺端口: $PROXY；dsh 出站可能失败" ;;
      *)
        if port_listening "$PROXY_PORT"; then
          ok "宿主代理端口 $PROXY_PORT 在监听"
        else
          warn "宿主 $PROXY_PORT 端口未监听（代理未运行？部署可继续但 dsh 出站会失败）"
        fi ;;
    esac
  else
    echo "  代理在远程主机 $PROXY_HOSTPORT（跳过本机监听检测，仅测连通性）"
  fi
fi
if http_get 8 "https://api.deepseek.com" >/dev/null 2>&1; then
  ok "直连出站正常"
elif [ -n "$PROXY" ] && http_get 8 "https://api.deepseek.com" "$PROXY" >/dev/null 2>&1; then
  ok "经代理 $PROXY 出站正常"
elif [ -n "$PROXY" ]; then
  warn "经代理 $PROXY 访问 api.deepseek.com 失败（代理可能未就绪，部署可继续但模型请求会失败）"
else
  warn "直连访问 api.deepseek.com 失败（未配置代理）；国内网络通常需要代理，可重跑并用 --proxy-host 指定"
fi

CADDY_CURRENT_LISTENERS=""
if container_running dsh-caddy; then
  CADDY_CURRENT_LISTENERS=$(caddy_listeners 2>/dev/null || true)
fi

if ! listener_tool_available; then
  fail "无法读取宿主 listener 地址（需要 ss 或 netstat）；拒绝继续部署"
elif [ -n "$(listener_addresses 3080 2>/dev/null || true)" ]; then
  DSH_CURRENT_LISTENERS=$(listener_addresses 3080 2>/dev/null || true)
  if container_running dsh \
     && printf '%s\n' "$DSH_CURRENT_LISTENERS" | grep -Fxq '127.0.0.1:3080' \
     && [ "$(printf '%s\n' "$DSH_CURRENT_LISTENERS" | sort -u | wc -l)" -eq 1 ]; then
    ok "dsh 容器已运行，确认仅占用 127.0.0.1:3080"
  elif container_running dsh; then
    fail "现有 dsh listener 不符合回环安全预期（实际：$(printf '%s ' "$DSH_CURRENT_LISTENERS")）"
  else
    # 升级模式下 3080 被非预期占用时让用户选择：手动停止占用者后重跑，
    # 或由脚本自动停止（容器 stop+rm / 宿主进程 kill）；非升级模式保持直接失败。
    handle_3080_conflict "$DSH_CURRENT_LISTENERS" || exit 1
  fi
else
  ok "dsh 端口 3080 空闲"
fi

if [ "$ENTRY_MODE" = "$MODE_FRONT_PROXY" ]; then
  # 反代入口（lucky/CF）：Caddy 只监听 FRONT_BIND_ADDRESS:$INTERNAL_PORT，公网端口由前置反代负责。
  FRONT_LISTENERS=$(listener_addresses "$INTERNAL_PORT" 2>/dev/null || true)
  if [ -n "$FRONT_LISTENERS" ]; then
    if container_running dsh-caddy \
       && printf '%s\n' "$CADDY_CURRENT_LISTENERS" | grep -Fxq "$FRONT_BIND_ADDRESS:$INTERNAL_PORT" \
       && [ "$(printf '%s\n' "$CADDY_CURRENT_LISTENERS" | sort -u | wc -l)" -eq 1 ]; then
      ok "dsh-caddy 容器已运行，确认占用 $FRONT_BIND_ADDRESS:$INTERNAL_PORT"
    elif container_running dsh-caddy && [ -n "$CADDY_CURRENT_LISTENERS" ]; then
      fail "现有 dsh-caddy listener 不符合前置反代模式（期望 $FRONT_BIND_ADDRESS:$INTERNAL_PORT，实际：$(printf '%s ' "$CADDY_CURRENT_LISTENERS")）"
    elif container_running dsh-caddy; then
      fail "现有 dsh-caddy 已运行但无法读取 admin API listener；拒绝假定其占用端口安全"
    else
      fail "宿主 $INTERNAL_PORT 端口已被占用（实际 listener: $(printf '%s ' "$FRONT_LISTENERS")；Caddy 需绑定 $FRONT_BIND_ADDRESS:$INTERNAL_PORT）"
    fi
  else
    ok "Caddy 内部端口 $INTERNAL_PORT 空闲（绑定 $FRONT_BIND_ADDRESS）"
  fi
elif [ "$ENTRY_MODE" = "$MODE_DIRECT_80_443" ]; then
  for required_port in 80 443; do
    REQUIRED_LISTENERS=$(listener_addresses "$required_port" 2>/dev/null || true)
    if [ -n "$REQUIRED_LISTENERS" ]; then
      if container_running dsh-caddy && caddy_container_owns_port "$required_port"; then
        ok "dsh-caddy 容器已运行，保留端口 $required_port；启动后仍会校验完整 80/443 listener"
      elif container_running dsh-caddy; then
        fail "现有 dsh-caddy 未在 admin API 中声明端口 $required_port；拒绝假定端口冲突可复用"
      else
        fail "宿主 $required_port 端口已被占用（实际 listener: $(printf '%s ' "$REQUIRED_LISTENERS")；直连 80/443 模式需要该端口）"
      fi
    else
      ok "Caddy 端口 $required_port 空闲（直连 80/443 模式）"
    fi
  done
else
  # 直连 443-only：不需要 80，且启动后必须确认没有 80 listener。
  REQUIRED_LISTENERS=$(listener_addresses 443 2>/dev/null || true)
  if [ -n "$REQUIRED_LISTENERS" ]; then
    if container_running dsh-caddy \
       && printf '%s\n' "$CADDY_CURRENT_LISTENERS" | grep -Fxq ':443' \
       && [ "$(printf '%s\n' "$CADDY_CURRENT_LISTENERS" | sort -u | wc -l)" -eq 1 ]; then
      ok "dsh-caddy 容器已运行，确认占用 443"
    elif container_running dsh-caddy && [ -n "$CADDY_CURRENT_LISTENERS" ]; then
      fail "现有 dsh-caddy listener 不符合 443-only 预期（实际：$(printf '%s ' "$CADDY_CURRENT_LISTENERS")）"
    elif container_running dsh-caddy; then
      fail "现有 dsh-caddy 已运行但无法读取 admin API listener；拒绝假定 443-only 安全"
    else
      fail "宿主 443 端口已被占用（实际 listener: $(printf '%s ' "$REQUIRED_LISTENERS")；Caddy 直连模式需要该端口）"
    fi
  else
    ok "Caddy 端口 443 空闲（443-only 模式）"
  fi
fi

# ============================================================
if [ "$FAIL" -gt 0 ]; then
  echo
  echo "${C_R}${C_B}有 $FAIL 项检查未通过，中止部署。${C_0}"
  echo "修复后重新运行: $0"
  exit 1
fi

# ---------- 构建与启动 ----------
section "7. 构建与启动"
cd "$SCRIPT_DIR"
compose_up() {
  # --profile 是 compose 顶层 flag，必须置于子命令之前：docker compose --profile auth up -d
  if [ "$UPGRADE_MODE" -eq 1 ]; then
    UPGRADE_SWITCH_ATTEMPTED=1
  fi
  if $COMPOSE $PROFILE_ARGS up -d; then
    UP_OK=1
    if [ "$UPGRADE_MODE" -eq 1 ]; then
      if upgrade_stack_changed; then
        UPGRADE_SWITCHED=1
      else
        echo "  ${C_Y}升级: Compose 成功但未确认容器或镜像已切换；后续失败不会停止原栈${C_0}"
      fi
    fi
    ok "容器已启动"
    return 0
  fi
  fail "$COMPOSE up -d 失败；运行 $COMPOSE logs 排查（常见: Caddyfile 语法错误 / 端口绑定失败）"
  # 失败现场自动采集：容器状态/退出码 + 3080 占用方 + dsh 日志尾部，
  # 避免「dsh 启动即退出」时还需要人工再查一次。
  echo "  ${C_Y}── compose up 失败现场 ──${C_0}"
  $COMPOSE $PROFILE_ARGS ps -a 2>&1 | sed 's/^/    /'
  for name in dsh authelia dsh-caddy; do
    state=$(docker inspect -f "{{.State.Status}}/exit={{.State.ExitCode}}" "$name" 2>/dev/null || echo "missing")
    echo "    $name: $state"
  done
  if command -v ss >/dev/null 2>&1; then
    echo "    3080 占用: $(ss -ltnp 2>/dev/null | grep -E '[:.]3080\s' || echo '空闲')"
  fi
  echo "    dsh 日志尾部:"
  docker logs --tail 40 dsh 2>&1 | sed 's/^/      [dsh] /'
  return 1
}
compose_down_current() {
  [ -n "$COMPOSE" ] || return 1
  $COMPOSE $PROFILE_ARGS down
}
UP_OK=0
if [ "$SKIP_BUILD" -eq 1 ]; then
  ok "跳过构建，直接启动"
  # 即使不构建也核验现有镜像：patch 状态与版本必须与当前配置一致，否则反代域名 RPC 会静默失败
  if ! verify_dsh_image "--skip-build "; then
    echo "  ${C_R}现有 dsh:local 镜像与当前配置不一致，拒绝以此镜像启动；请去掉 --skip-build 重新构建。${C_0}"
    exit 1
  fi
  if ! compose_up; then
    echo "  ${C_R}Compose 启动失败，进入统一失败处理。${C_0}"
  fi
else
  # 构建前交互确认 dsh 版本（Dockerfile 锁定 / npm latest 正式版 / npm next、alpha 预览版），写回 Dockerfile
  if ! select_dsh_version; then
    echo "${C_R}版本选择失败，中止构建。${C_0}"
    exit 1
  fi
  # 构建代理参数：直连模式（PROXY 空）不注入 HTTP_PROXY/HTTPS_PROXY build-arg，
  # 容器内 apt/npm 全部直连
  BUILD_ARGS=(--build-arg "DSH_TRUSTED_DOMAIN=$DSH_TRUSTED_DOMAIN")
  if [ -n "$PROXY" ]; then
    BUILD_ARGS=(--build-arg "HTTP_PROXY=$PROXY" --build-arg "HTTPS_PROXY=$PROXY" "${BUILD_ARGS[@]}")
  fi
  if [ -n "$PROXY" ]; then
    echo "  构建镜像（首次约 10 分钟，native 依赖编译；npm 走代理 $PROXY；DSH patch=${DSH_TRUSTED_DOMAIN:-关闭}）..."
  else
    echo "  构建镜像（首次约 10 分钟，native 依赖编译；npm 直连；DSH patch=${DSH_TRUSTED_DOMAIN:-关闭}）..."
  fi
  echo "  （patch 在构建 RUN 步骤内执行，BuildKit 进度 UI 会折叠其输出；构建完成后脚本会进入镜像实测 patch 与版本）"
  # 只限基础镜像预拉取，不限制耗时较长的 apt/npm/native 编译。镜像站选择仅作用于本次构建。
  # Docker daemon 拉取发生在 build 之前；不能用 --build-arg HTTP_PROXY 代理这个阶段。
  NODE_BASE_IMAGE=node:26-bookworm
  BASE_PULL_TIMEOUT="${DSH_BASE_PULL_TIMEOUT:-600}"
  if [[ ! "$BASE_PULL_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$BASE_PULL_TIMEOUT" -lt 30 ] || [ "$BASE_PULL_TIMEOUT" -gt 3600 ]; then
    fail "DSH_BASE_PULL_TIMEOUT 应为 30–3600 秒的整数"
    exit 1
  fi
  PULL_PID=""
  TIMER_PID=""
  if [ "$UPGRADE_MODE" -ne 1 ]; then
    trap '[ -n "${PULL_PID:-}" ] && kill "$PULL_PID" 2>/dev/null || true; [ -n "${TIMER_PID:-}" ] && kill "$TIMER_PID" 2>/dev/null || true' EXIT INT TERM
  fi
  while :; do
    echo "  拉取基础镜像 $NODE_BASE_IMAGE（拉取超过 ${BASE_PULL_TIMEOUT}s 时提示选择，不中断当前下载；显示下载进度）..."
    docker pull "$NODE_BASE_IMAGE" &
    PULL_PID=$!

    pull_done=0
    pull_rc=0
    while [ "$pull_done" -eq 0 ]; do
      sleep "${BASE_PULL_TIMEOUT}s" &
      TIMER_PID=$!

      wait -n "$PULL_PID" "$TIMER_PID" 2>/dev/null || true

      if kill -0 "$TIMER_PID" 2>/dev/null; then
        kill "$TIMER_PID" 2>/dev/null || true
        wait "$TIMER_PID" 2>/dev/null || true
        TIMER_PID=""
        wait "$PULL_PID" 2>/dev/null
        pull_rc=$?
        PULL_PID=""
        pull_done=1
      else
        wait "$TIMER_PID" 2>/dev/null || true
        TIMER_PID=""
        if ! kill -0 "$PULL_PID" 2>/dev/null; then
          wait "$PULL_PID" 2>/dev/null
          pull_rc=$?
          PULL_PID=""
          pull_done=1
        else
          warn "拉取超过 ${BASE_PULL_TIMEOUT}s，当前下载仍在后台进行中（未中断）。"
          if [ ! -t 0 ]; then
            kill "$PULL_PID" 2>/dev/null || true
            wait "$PULL_PID" 2>/dev/null || true
            PULL_PID=""
            fail "基础镜像拉取未完成且需要交互终端选择镜像源；请在终端重跑"
            exit 1
          fi
          while [ -n "$PULL_PID" ] && kill -0 "$PULL_PID" 2>/dev/null; do
            echo "    1) 继续等待当前下载（保持下载，重置等待上限）"
            echo "    2) 改用镜像站（中止当前下载，来源与缓存由第三方管理）"
            echo "    3) 退出（中止当前下载；升级模式进入回滚）"
            printf "  请选择 [1/2/3]（后台下载完成后自动继续）: "
            pull_choice=""
            while [ -n "$PULL_PID" ] && kill -0 "$PULL_PID" 2>/dev/null; do
              read_rc=0
              IFS=$'\t\n\r' read -t 1 -r pull_choice || read_rc=$?
              if [ "$read_rc" -eq 0 ]; then
                break
              elif [ "$read_rc" -le 128 ]; then
                echo
                echo "  终端输入已关闭，等待后台基础镜像下载完成..."
                wait "$PULL_PID" 2>/dev/null
                pull_rc=$?
                PULL_PID=""
                if [ "$pull_rc" -eq 0 ]; then
                  ok "基础镜像已在后台下载完成，自动继续构建..."
                  pull_done=1
                fi
                break 2
              fi
            done

            # 若在等待用户输入时后台下载已结束：
            if [ -n "$PULL_PID" ] && ! kill -0 "$PULL_PID" 2>/dev/null; then
              echo
              wait "$PULL_PID" 2>/dev/null
              pull_rc=$?
              PULL_PID=""
              if [ "$pull_rc" -eq 0 ]; then
                ok "基础镜像已在后台下载完成，自动继续构建..."
                pull_done=1
              else
                warn "后台基础镜像拉取失败（退出码 $pull_rc）。"
              fi
              break
            fi

            case "$pull_choice" in
              1)
                if [ -n "$PULL_PID" ] && kill -0 "$PULL_PID" 2>/dev/null; then
                  echo "  继续等待当前基础镜像下载..."
                else
                  if [ -n "$PULL_PID" ]; then
                    wait "$PULL_PID" 2>/dev/null
                    pull_rc=$?
                    PULL_PID=""
                    pull_done=1
                  else
                    NODE_BASE_IMAGE=node:26-bookworm
                    pull_done=2
                  fi
                fi
                break
                ;;
              2)
                kill "$PULL_PID" 2>/dev/null || true
                wait "$PULL_PID" 2>/dev/null || true
                PULL_PID=""
                echo "    1) mirror.gcr.io（已核对 node:26-bookworm 清单，缓存可能过期或缺失）"
                echo "    2) 手填可信的 HTTPS 镜像站域名（不含协议/路径/凭据）"
                printf "  请选择 [1/2]: "
                read_line mirror_choice || exit 1
                case "$mirror_choice" in
                  1) mirror_host=mirror.gcr.io ;;
                  2)
                    printf "  镜像站域名: "
                    read_line mirror_host || exit 1
                    if [[ ! "$mirror_host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] || [[ "$mirror_host" != *.* ]] || [[ "$mirror_host" == *..* ]]; then
                      warn "镜像站域名无效；仅接受无协议、端口、路径和凭据的 DNS 域名"
                      continue
                    fi ;;
                  *) warn "无效选择，继续提示"; continue ;;
                esac
                NODE_BASE_IMAGE="$mirror_host/library/node:26-bookworm"
                warn "将从 $mirror_host 获取基础镜像；请仅选择信任的镜像站，不能保证其内容与官方实时一致。"
                pull_done=2
                break
                ;;
              3)
                kill "$PULL_PID" 2>/dev/null || true
                wait "$PULL_PID" 2>/dev/null || true
                PULL_PID=""
                fail "用户选择退出构建"
                exit 1
                ;;
              *)
                warn "无效选择，继续提示"
                ;;
            esac
          done
        fi
      fi
    done

    [ "$pull_done" -eq 2 ] && continue
    [ "$pull_rc" -eq 0 ] && break

    warn "基础镜像拉取失败（退出码 $pull_rc）。"
    if [ ! -t 0 ]; then
      fail "基础镜像拉取未完成且需要交互终端选择镜像源；请在终端重跑"
      exit 1
    fi
    while :; do
      echo "    1) 继续尝试官方源（重新拉取）"
      echo "    2) 改用镜像站（来源与缓存由第三方管理）"
      echo "    3) 退出（保留旧容器；升级模式进入回滚）"
      printf "  请选择 [1/2/3]: "
      read_line pull_choice || exit 1
      case "$pull_choice" in
        1) NODE_BASE_IMAGE=node:26-bookworm; break ;;
        2)
          echo "    1) mirror.gcr.io（已核对 node:26-bookworm 清单，缓存可能过期或缺失）"
          echo "    2) 手填可信的 HTTPS 镜像站域名（不含协议/路径/凭据）"
          printf "  请选择 [1/2]: "
          read_line mirror_choice || exit 1
          case "$mirror_choice" in
            1) mirror_host=mirror.gcr.io ;;
            2)
              printf "  镜像站域名: "
              read_line mirror_host || exit 1
              if [[ ! "$mirror_host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] || [[ "$mirror_host" != *.* ]] || [[ "$mirror_host" == *..* ]]; then
                warn "镜像站域名无效；仅接受无协议、端口、路径和凭据的 DNS 域名"
                continue
              fi ;;
            *) warn "无效选择，继续提示"; continue ;;
          esac
          NODE_BASE_IMAGE="$mirror_host/library/node:26-bookworm"
          warn "将从 $mirror_host 获取基础镜像；请仅选择信任的镜像站，不能保证其内容与官方实时一致。"
          break ;;
        3) fail "用户选择退出构建"; exit 1 ;;
        *) warn "无效选择，继续提示" ;;
      esac
    done
  done
  if [ "$UPGRADE_MODE" -ne 1 ]; then
    trap - EXIT INT TERM
  fi
  BUILD_ARGS+=(--build-arg "NODE_BASE_IMAGE=$NODE_BASE_IMAGE")
  if $COMPOSE build "${BUILD_ARGS[@]}"; then
    ok "构建完成"
    if ! verify_dsh_image "构建后"; then
      echo "${C_R}构建产物核验失败，镜像与配置不符；中止启动。${C_0}"
      exit 1
    fi
  else
    echo "${C_R}构建失败。${C_0}"
    echo "  ${C_Y}常见原因与处理：${C_0}"
    echo "  1) apt 阶段失败：apt 与 npm 一样走构建代理（默认 Debian 源）——检查代理是否可达（地址正确、Clash 开了 allow-lan）；"
    echo "     可换可用代理重跑: $0 --proxy-host <宿主IP>:7890"
    echo "  2) npm 阶段失败：构建容器内的 127.0.0.1 是容器自身，不是宿主——"
    echo "     必须用宿主可达地址重跑：${C_B}./deploy.sh --proxy-host 192.168.1.10:7890${C_0}（换成 NAS 局域网 IP）"
    echo "     并确认 Clash 允许局域网访问（allow-lan: true，监听 0.0.0.0:7890）。"
    echo "  修复后重跑本脚本即可。"
    exit 1
  fi
  if ! compose_up; then
    echo "  ${C_R}Compose 启动失败，进入统一失败处理。${C_0}"
  fi
fi

# ---------- 等待健康 ----------
section "8. 等待服务就绪与安全验证"
if [ "$UP_OK" -ne 1 ]; then
  fail "容器未成功启动，跳过健康等待与安全验证"
else
  STATUS="starting"
  AUTHELIA_STATUS="starting"
  CADDY_STATUS="starting"
  DSH_STATE=""
  DSH_EXIT=""
  HEALTH_WAIT_STARTED=$SECONDS
  HEALTH_LAST_REPORT=$SECONDS
  HEALTH_LAST_STATE=""
  # healthcheck 参数（interval 30s / start_period dsh 30s、authelia 60s）叠加后，
  # 三者最坏可在 200s 左右才全部 healthy；120s 窗口会误杀正常启动，这里放宽到 240s。
  for i in $(seq 1 80); do
    STATUS=$(docker inspect -f '{{.State.Health.Status}}' dsh 2>/dev/null || echo "starting")
    AUTHELIA_STATUS=$(docker inspect -f '{{.State.Health.Status}}' authelia 2>/dev/null || echo "starting")
    CADDY_STATUS=$(docker inspect -f '{{.State.Health.Status}}' dsh-caddy 2>/dev/null || echo "starting")
    [ "$STATUS" = "healthy" ] && [ "$AUTHELIA_STATUS" = "healthy" ] && [ "$CADDY_STATUS" = "healthy" ] && break
    HEALTH_CURRENT_STATE="$STATUS/$AUTHELIA_STATUS/$CADDY_STATUS"
    if [ "$HEALTH_CURRENT_STATE" != "$HEALTH_LAST_STATE" ] || [ "$((SECONDS - HEALTH_LAST_REPORT))" -ge 15 ]; then
      health_progress "等待服务就绪" "$((SECONDS - HEALTH_WAIT_STARTED))" "$STATUS" "$AUTHELIA_STATUS" "$CADDY_STATUS"
      HEALTH_LAST_STATE="$HEALTH_CURRENT_STATE"
      HEALTH_LAST_REPORT=$SECONDS
    fi
    # 容器已退出（error/exited）时立即失败并给出退出码，不要白等；日志是根因证据
    DSH_STATE=$(docker inspect -f '{{.State.Status}}' dsh 2>/dev/null || echo "missing")
    if [ "$DSH_STATE" != "running" ]; then
      DSH_EXIT=$(docker inspect -f '{{.State.ExitCode}}' dsh 2>/dev/null || echo '?')
      fail "dsh 容器状态异常: ${DSH_STATE}（exit=$DSH_EXIT）"
      echo "  ${C_Y}    3080 占用: $(ss -ltnp 2>/dev/null | grep -E '[:.]3080\s' || echo '空闲')${C_0}"
      echo "  ${C_Y}    dsh 日志尾部:${C_0}"
      docker logs --tail 40 dsh 2>&1 | sed 's/^/      [dsh] /'
      break
    fi
    sleep 3
  done
  if [ "$STATUS" = "healthy" ]; then
    ok "dsh 健康检查通过"
  else
    fail "dsh 未在 240 秒内 healthy；运行 docker compose logs dsh 排查"
  fi
  if [ "$AUTHELIA_STATUS" = "healthy" ]; then
    ok "Authelia 容器健康检查通过"
  else
    fail "Authelia 容器未在 240 秒内 healthy；运行 docker compose logs authelia 排查"
  fi
  if [ "$CADDY_STATUS" = "healthy" ]; then
    ok "Caddy 容器 healthcheck 通过"
  else
    fail "Caddy 容器未在 240 秒内 healthy；运行 docker compose logs caddy 排查"
  fi

  # 安全验证：host 网络下 dsh 必须只绑定回环，否则局域网可绕过 Caddy+Authelia 直连
  LISTEN_3080=""
  if command -v ss >/dev/null 2>&1; then
    LISTEN_3080=$(ss -ltn 2>/dev/null | awk '{print $4}' | grep -E '[:.]3080$')
  elif command -v netstat >/dev/null 2>&1; then
    LISTEN_3080=$(netstat -ltn 2>/dev/null | awk '{print $4}' | grep -E '[:.]3080$')
  fi
  if [ -z "$LISTEN_3080" ]; then
    fail "无法读取 3080 绑定地址（ss/netstat 不可用）；拒绝继续部署，请安装 ss 或 netstat 后重试"
  elif printf '%s\n' "$LISTEN_3080" | grep -qvE '^127\.0\.0\.1:3080$'; then
    fail "dsh 监听在非回环地址（$(printf '%s' "$LISTEN_3080" | tr '\n' ' ')）——局域网可绕过鉴权直连！立即处理: docker compose stop dsh，确认 entrypoint.sh 的 --host 127.0.0.1 未被改动"
  else
    ok "dsh 仅监听 127.0.0.1:3080（无法绕过 Caddy+Authelia 直连）"
  fi

  # Authelia 同样必须只绑定回环；否则可绕过 Caddy 的访问控制接口。
  LISTEN_9091=$(listener_addresses 9091 2>/dev/null || true)
  if [ -z "$LISTEN_9091" ]; then
    fail "无法读取 Authelia 9091 绑定地址（ss/netstat 不可用或服务未监听）；拒绝继续部署"
  elif printf '%s\n' "$LISTEN_9091" | grep -qvE '^127\.0\.0\.1:9091$' \
       || [ "$(printf '%s\n' "$LISTEN_9091" | sort -u | wc -l)" -ne 1 ]; then
    fail "Authelia 监听在非预期地址（$(printf '%s' "$LISTEN_9091" | tr '\n' ' ')）；应仅为 127.0.0.1:9091"
  else
    ok "Authelia 仅监听 127.0.0.1:9091"
  fi

  if [ "$AUTHELIA_STATUS" = "healthy" ] && http_get 5 "http://127.0.0.1:9091/api/health" | grep -q '"status":"OK"'; then
    ok "Authelia 健康"
  else
    fail "Authelia 未通过健康检查；运行 docker compose logs authelia 排查（常见: 密钥未替换/配置报错）"
  fi

  if [ "$CADDY_STATUS" = "healthy" ]; then
    ok "Caddy admin API 健康"
  else
    fail "Caddy 未通过 healthcheck；运行 docker compose logs caddy 排查（常见: Caddyfile 语法错误/端口绑定失败）"
  fi

  CADDY_LISTENERS=$(caddy_listeners 2>/dev/null || true)
  if [ -z "$CADDY_LISTENERS" ]; then
    fail "无法从 Caddy admin API 读取 HTTP listener；拒绝继续部署"
  elif caddy_listener_set_ok; then
    if ! validate_front_proxy_policy; then
      :
    else
      case "$ENTRY_MODE" in
        "$MODE_FRONT_PROXY") ok "Caddy 反代模式仅监听 $FRONT_BIND_ADDRESS:$INTERNAL_PORT（来源限制：${FRONT_PROXY_SOURCE_IP:-无，同机回环}）" ;;
        "$MODE_DIRECT_80_443") ok "Caddy 直连 80/443 模式仅监听 80 和 443" ;;
        "$MODE_DIRECT_443_ONLY") ok "Caddy 443-only 模式仅监听 443，未发现 80 listener" ;;
      esac
    fi
  else
    fail "Caddy listener 不符合入口模式 $ENTRY_MODE 的安全预期（实际：$(printf '%s ' "$CADDY_LISTENERS")）"
  fi
fi

if [ "$FAIL" -gt 0 ] || [ "$UP_OK" -ne 1 ]; then
  # 升级模式的 EXIT trap 会在退出前恢复版本；普通部署停止当前失败栈，避免留下 unhealthy 服务。
  if [ "$UPGRADE_MODE" -eq 1 ]; then
    exit 1
  fi
  compose_down_current || true
fi

if [ "$FAIL" -eq 0 ] && [ "$UP_OK" -eq 1 ]; then
  # 健康检查和 listener 安全验证均通过后，提交升级事务，再清理旧镜像。
  # prune 可能删除旧 dangling dsh 镜像，因此之后不再尝试回滚。
  UPGRADE_COMMITTED=1
  UPGRADE_ROLLBACK_ARMED=0
  cleanup_dangling_images
fi

# ---------- 总结 ----------
section "结果"
if [ "$FAIL" -eq 0 ] && [ "$UP_OK" -eq 1 ]; then
  echo "  ${C_G}${C_B}部署完成${C_0}"
else
  echo "  ${C_R}${C_B}部署未完成，请先处理下方失败提示${C_0}"
fi
echo "  ${C_B}$PASS 项通过 | $WARN 项警告 | $FAIL 项失败${C_0}"
echo "  总耗时: $(elapsed_time)"
if [ "$WARN" -gt 0 ]; then
  echo "  有 $WARN 项提醒，请检查上方 ⚠ 内容。"
fi
if [ "$FAIL" -eq 0 ]; then
  # 从 Caddyfile 提取实际域名（直连模式行首 https://，反代入口模式行首 http://host:$INTERNAL_PORT，
  # 统一剥掉协议与行内端口）。
  DSH_DOMAIN=$(grep -oE '^https?://dsh\.[^ {]+' "$CADDYFILE" | head -n 1 | sed -E 's#^https?://##; s#:[0-9]+$##')
  AUTH_DOMAIN=$(grep -oE '^https?://auth\.[^ {]+' "$CADDYFILE" | head -n 1 | sed -E 's#^https?://##; s#:[0-9]+$##')
  [ -z "$DSH_DOMAIN" ] && DSH_DOMAIN="dsh.example.com"
  [ -z "$AUTH_DOMAIN" ] && AUTH_DOMAIN="auth.example.com"
  # pub_url：反代入口非 443 端口时自动带 :端口，直连 443 时省略。
  echo "  访问: ${C_B}$(pub_url "$DSH_DOMAIN")${C_0}"
  echo "  首次使用: 打开 $(pub_url "$AUTH_DOMAIN") 登录，按提示注册 TOTP（验证码见 authelia/data/notifications.txt）"
  # 一次性 token 会话链接：直接从 dsh 容器日志取最新 token，拼好公网地址（进程重启后旧 token 失效）。
  url_token=$(dsh_web_token)
  if [ -n "$url_token" ]; then
    echo "  会话链接（含一次性 token，浏览器打开即完成/续期 cookie）: ${C_B}$(web_token_url "$DSH_DOMAIN" "$PUBLIC_PORT" "$url_token")${C_0}"
  else
    echo "  会话链接（含一次性 token）: 日志中暂无 ?token= 行（容器可能刚启动），稍后运行 $0 url"
  fi
  echo "  查看日志: docker compose logs -f dsh"
  echo "  重启服务: docker compose restart dsh（社区插件增删后同样需要重启）"
fi
if [ "$FAIL" -gt 0 ] || [ "$UP_OK" -ne 1 ]; then
  echo "  ${C_R}部署流程结束，但有检查或启动失败；退出码置为 1，修复后重跑: $0${C_0}"
  exit 1
fi
exit 0
