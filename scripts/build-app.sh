#!/bin/bash
# 组装 OpenLess.app —— SwiftPM 不能直接产出 .app bundle。
#
# 用法：
#   CODESIGN_ID="OpenLess Dev" ./scripts/build-app.sh            # 稳定自签证书（强烈推荐）
#   CODESIGN_ID="OpenLess Dev" ./scripts/build-app.sh --install  # 构建后安装到 /Applications 并重启
#   ./scripts/build-app.sh                                       # ad-hoc 签名（仅一次性试用）
#
# ad-hoc 签名没有稳定身份，每次重新构建后：
#   1. 辅助功能授权失效，需到系统设置重新勾选；
#   2. Keychain 里的 Gemini key 因 ACL 绑定旧签名而读不出（弹密码框/静默降级）。
# 一次性创建自签证书即可两者全免：钥匙串访问 → 证书助理 → 创建证书 →
#   名称 "OpenLess Dev"，证书类型选「代码签名」，存入登录钥匙串。
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    *) echo "未知参数：$arg（支持 --install）" >&2; exit 2 ;;
  esac
done

# 尽早失败：指定的签名身份不存在时，codesign 会在拷贝完成后才报
# "no identity found"，留下一个看似成功、实为 ad-hoc 的半成品。
if [[ -n "${CODESIGN_ID:-}" ]] && ! security find-identity -v -p codesigning | grep -qF "$CODESIGN_ID"; then
  echo "错误：钥匙串中没有代码签名身份 \"$CODESIGN_ID\"。" >&2
  echo "一次性创建：钥匙串访问 → 证书助理 → 创建证书 → 名称 \"$CODESIGN_ID\"、证书类型「代码签名」→ 存入登录钥匙串。" >&2
  echo "或不带 CODESIGN_ID 运行改用 ad-hoc 签名（每次重建需到系统设置重新勾选辅助功能）。" >&2
  exit 1
fi

swift build -c release

APP=dist/OpenLess.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/openless-cli "$APP/Contents/MacOS/openless-cli"
cp Info.plist "$APP/Contents/Info.plist"

codesign --force --sign "${CODESIGN_ID:--}" "$APP"

echo "已生成 ${APP}（签名：${CODESIGN_ID:-ad-hoc}）"

if [[ "$INSTALL" == "1" ]]; then
  # 顺序必须是 杀干净 → 等真正退出 → 替换 bundle → open：
  # killall 发完 SIGTERM 就返回，紧跟 open 会撞 Launch Services 的 procNotFound
  # （-600）竞态；旧实例运行中原地替换 bundle 也会加大命中概率。
  killall openless-cli 2>/dev/null || true
  for _ in $(seq 1 50); do
    pgrep -xq openless-cli || break
    sleep 0.1
  done
  if pgrep -xq openless-cli; then
    echo "错误：旧实例 5s 内未退出，放弃安装（pgrep -fl openless-cli 排查）。" >&2
    exit 1
  fi
  ditto "$APP" /Applications/OpenLess.app
  open /Applications/OpenLess.app
  echo "已安装并启动 /Applications/OpenLess.app"
else
  echo "安装：ditto ${APP} /Applications/OpenLess.app && open /Applications/OpenLess.app（或直接加 --install）"
fi
