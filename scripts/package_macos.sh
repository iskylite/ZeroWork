#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
VERSION_INFO=$(python3 - <<'PY'
import pathlib,re

version=re.search(r'\.version\s*=\s*"([^"]+)"', pathlib.Path("build.zig.zon").read_text()).group(1)
match=re.fullmatch(r'([0-9]+\.[0-9]+\.[0-9]+)(?:-(?:(alpha\.?|beta\.|rc)([0-9]{1,3})|(beta)))?',version)
if match is None:
    raise SystemExit("Unsupported package version; expected X.Y.Z, X.Y.Z-alpha.N, X.Y.Z-alphaNN, X.Y.Z-beta, X.Y.Z-beta.N or X.Y.Z-rcN")
short_version,stage,ordinal,beta=match.groups()
build_version=short_version
if stage:
    number=int(ordinal)
    spelling=f"{number:02d}" if stage == 'alpha' else str(number)
    if not 1 <= number <= 255 or ordinal != spelling:
        raise SystemExit("Invalid prerelease build number; expected alpha.1..alpha.255, alpha01..alpha255, beta.1..beta.255 or rc1..rc255")
    build_version+={'alpha':'a', 'alpha.':'a', 'beta.':'b', 'rc':'fc'}[stage]+str(number)
if beta:
    build_version+='b1'
print(version,short_version,build_version,'0' if stage else '1')
PY
)
read -r VERSION SHORT_VERSION BUILD_VERSION UPDATE_ARTIFACTS <<EOF
$VERSION_INFO
EOF
DMG_ONLY=0
FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dmg-only)
      DMG_ONLY=1
      UPDATE_ARTIFACTS=0
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done
OUT="${1:-$ROOT/dist}"
ZIP="$OUT/ZeroWork-$VERSION-arm64.zip"
FEED="$OUT/update.json"
if [ "$UPDATE_ARTIFACTS" -eq 1 ]; then
  if [ "$FORCE" -eq 1 ]; then
    rm -f "$ZIP" "$FEED"
  else
    [ ! -e "$ZIP" ] && [ ! -e "$FEED" ] || { echo "Refusing to overwrite automatic update artifacts" >&2; exit 1; }
  fi
  python3 scripts/update_manifest.py verify-key
fi
DMG="$OUT/ZeroWork-$VERSION-arm64.dmg"
if [ "$FORCE" -eq 1 ]; then
  rm -f "$DMG" "$DMG.sha256"
else
  [ ! -e "$DMG" ] || { echo "Refusing to overwrite $DMG" >&2; exit 1; }
fi
SIGNING_IDENTITY=$(python3 scripts/macos_signing.py identity)
STAGING=$(mktemp -d "${TMPDIR:-/tmp}/zerowork-package.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT HUP INT TERM
APP="$STAGING/image/ZeroWork.app"

python3 scripts/verify_vendor_zenit.py
if [ ! -s vendor/libssh2/src/.libs/libssh2.a ] || [ ! -s vendor/mbedtls/library/libmbedcrypto.a ]; then
  sh scripts/build_ssh_deps.sh
fi
zig build -j2 -Doptimize=ReleaseFast -Dtest-mode=false -Dembed-build-metadata=true --prefix "$STAGING/build" --summary all
mkdir -p "$APP/Contents/Helpers" "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OUT"
cp "$STAGING/build/bin/ZeroWorkUpdater" "$APP/Contents/Helpers/ZeroWorkUpdater"
cp "$STAGING/build/bin/ZeroWorkSandboxRunner" "$APP/Contents/Helpers/ZeroWorkSandboxRunner"
cp "$STAGING/build/bin/zerowork" "$APP/Contents/MacOS/ZeroWork"
cp "$STAGING/build/bin/zw_ipc.so" "$APP/Contents/MacOS/zw_ipc.so"
cp "$STAGING/build/bin/zw_execution.so" "$APP/Contents/MacOS/zw_execution.so"
cp "$STAGING/build/bin/zw_secret_consume.so" "$APP/Contents/MacOS/zw_secret_consume.so"
cp "$STAGING/build/bin/zw_execution_guard" "$APP/Contents/MacOS/zw_execution_guard"
cp -R "$STAGING/build/share/zerowork/ssh-bootstrap" "$APP/Contents/Resources/ssh-bootstrap"
cp assets/macos/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp vendor/DEPENDENCIES.md "$APP/Contents/Resources/DEPENDENCIES.md"
cp -R vendor/mcp-json-schema/licenses "$APP/Contents/Resources/MCP-JSON-Schema-Licenses"
cp assets/fonts/Inter-OFL.txt "$APP/Contents/Resources/Inter-OFL.txt"
cp assets/fonts/JetBrainsMono-OFL.txt "$APP/Contents/Resources/JetBrainsMono-OFL.txt"
cp assets/fonts/FiraCode-OFL.txt "$APP/Contents/Resources/FiraCode-OFL.txt"
cp assets/fonts/SourceCodePro-OFL.txt "$APP/Contents/Resources/SourceCodePro-OFL.txt"
xcrun strip -S "$APP/Contents/MacOS/ZeroWork" "$APP/Contents/Helpers/ZeroWorkSandboxRunner" "$APP/Contents/MacOS/zw_ipc.so" "$APP/Contents/MacOS/zw_execution.so" "$APP/Contents/MacOS/zw_secret_consume.so" "$APP/Contents/MacOS/zw_execution_guard"
python3 scripts/verify_release_environment.py "$APP/Contents/MacOS/ZeroWork"
python3 scripts/verify_release_environment.py "$APP/Contents/Helpers/ZeroWorkUpdater"
python3 scripts/verify_release_environment.py "$APP/Contents/Helpers/ZeroWorkSandboxRunner"
python3 scripts/verify_release_environment.py "$APP/Contents/MacOS/zw_ipc.so"
python3 scripts/verify_release_environment.py "$APP/Contents/MacOS/zw_execution.so"
python3 scripts/verify_release_environment.py "$APP/Contents/MacOS/zw_secret_consume.so"
python3 scripts/verify_release_environment.py "$APP/Contents/MacOS/zw_execution_guard"
python3 - "$APP" "$VERSION" "$SHORT_VERSION" "$BUILD_VERSION" <<'PY'
import pathlib,plistlib,subprocess,sys
sys.path.insert(0, str(pathlib.Path('scripts').resolve()))
from macos_info_plist import apply_system_integration
app=pathlib.Path(sys.argv[1]);version,short_version,build_version=sys.argv[2:]
info={'CFBundleExecutable':'ZeroWork','CFBundleIdentifier':'com.zerowork.app','CFBundleName':'ZeroWork','CFBundleDisplayName':'ZeroWork','CFBundleIconFile':'AppIcon','CFBundlePackageType':'APPL','CFBundleShortVersionString':short_version,'CFBundleVersion':build_version,'ZeroWorkReleaseVersion':version,'LSMinimumSystemVersion':'13.0','LSArchitecturePriority':['arm64']}
# The browser can open user-configured HTTP services. Native app requests keep ATS.
info['NSAppTransportSecurity']={'NSAllowsArbitraryLoadsInWebContent':True}
apply_system_integration(info, 'ZeroWork')
with (app/'Contents/Info.plist').open('wb') as f: plistlib.dump(info,f)
binary=(app/'Contents/MacOS/ZeroWork').read_bytes()
commit=subprocess.check_output(['git','rev-parse','--short=12','HEAD'],text=True).strip()
branch=subprocess.check_output(['git','rev-parse','--abbrev-ref','HEAD'],text=True).strip()
dirty=bool(subprocess.check_output(['git','status','--porcelain','--untracked-files=normal'],text=True).strip())
metadata=f'{branch}@{commit}{"*" if dirty else ""} · '.encode()
if metadata not in binary:
    raise SystemExit('Packaged build metadata does not match current Git state; refusing stale package')
for marker in [b'fixture_probe',b'fixture_uprobe',b'/zerowork/windows']:
    if marker in binary: raise SystemExit('Refusing to package a fixture or Harness build')
PY
# Always resolve a persistent identity before the build; never fall back to ad-hoc.
python3 scripts/build_credential_agent.py "$APP" --identifier com.zerowork.app --identity "$SIGNING_IDENTITY"
python3 scripts/build_dock_icon_plugin.py "$APP" --identifier com.zerowork.app --identity "$SIGNING_IDENTITY"
codesign --force --sign "$SIGNING_IDENTITY" --identifier com.zerowork.updater "$APP/Contents/Helpers/ZeroWorkUpdater"
codesign --force --sign "$SIGNING_IDENTITY" --identifier com.zerowork.sandbox-runner --entitlements assets/macos/sandbox_runner.entitlements "$APP/Contents/Helpers/ZeroWorkSandboxRunner"
for binary in "$APP"/Contents/MacOS/zw_*; do
  codesign --force --sign "$SIGNING_IDENTITY" "$binary"
done
codesign --force --sign "$SIGNING_IDENTITY" --identifier com.zerowork.app "$APP"
codesign --verify --deep --strict "$APP"
codesign --verify --strict -R '=identifier "com.zerowork.updater"' "$APP/Contents/Helpers/ZeroWorkUpdater"
codesign --verify --strict -R '=identifier "com.zerowork.sandbox-runner"' "$APP/Contents/Helpers/ZeroWorkSandboxRunner"
python3 scripts/build_ssh_bootstrap.py --output "$APP/Contents/Resources/ssh-bootstrap/v1" --verify-only
# Build both archives from this exact signed app for stable and beta releases.
if [ "$UPDATE_ARTIFACTS" -eq 1 ]; then
  ditto -c -k --keepParent --norsrc --noextattr "$APP" "$STAGING/ZeroWork-$VERSION-arm64.zip"
  python3 scripts/update_manifest.py manifest "$STAGING/ZeroWork-$VERSION-arm64.zip" --version "$VERSION" --output "$STAGING/update.json"
  python3 scripts/update_manifest.py verify "$STAGING/ZeroWork-$VERSION-arm64.zip" "$STAGING/update.json"
fi
SIGNING_NOTICE="应用已使用固定代码签名证书签名；本打包流程未执行 Apple 公证。"
ln -s /Applications "$STAGING/image/Applications"
cat > "$STAGING/image/安装说明.txt" <<TXT
ZeroWork $VERSION · Apple Silicon · macOS 13 或更新版本

将 ZeroWork.app 拖入 Applications，即可安装。

首次打开被 macOS 拦截时：
1. 从「应用程序」打开 ZeroWork；如果提示无法验证开发者或 Apple 无法检查是否包含恶意软件，关闭提示。
2. 确认应用来自可信来源后，打开「系统设置」→「隐私与安全性」，向下滚动到「安全性」区域。
3. 找到 ZeroWork 被阻止的提示，点击「仍要打开」，按系统提示完成身份验证，并在再次出现的提示中点击「打开」。
4. 系统会保存此次允许，之后通常可直接打开。如果没有看到「仍要打开」，请先再次尝试打开 ZeroWork，再返回此页面。
操作参考：https://support.apple.com/zh-cn/102445

本安装包不包含测试 Harness、测试插件、服务器密码或用户配置。
应用数据存于 ~/Library/Application Support/com.zerowork.app，诊断日志与缓存存于 Library/Logs 和 Library/Caches 下同名目录。
可在「数据与日志」中选择仅当前用户可读写的本地凭据存储或 macOS 钥匙串。
首次启动兼容迁移旧 ~/.zerowork。仅将 App 移到废纸篓会保留数据；彻底清理请在设置 → 数据中选择“清除全部应用数据…”。
$SIGNING_NOTICE
TXT
hdiutil create -volname "ZeroWork $VERSION" -srcfolder "$STAGING/image" -format UDZO "$DMG"
hdiutil verify "$DMG"
(cd "$OUT" && shasum -a 256 "ZeroWork-$VERSION-arm64.dmg" > "ZeroWork-$VERSION-arm64.dmg.sha256")
if [ "$UPDATE_ARTIFACTS" -eq 1 ]; then
  mv "$STAGING/ZeroWork-$VERSION-arm64.zip" "$ZIP"
  mv "$STAGING/update.json" "$FEED"
  echo "Created $ZIP and $FEED"
  case "$VERSION" in
    *-beta) echo "Publish as a prerelease. The stable update channel only accepts stable versions." ;;
    *) echo "Upload all assets to a draft stable Release before publishing it as Latest." ;;
  esac
else
  if [ "$DMG_ONLY" -eq 1 ]; then
    echo "Local DMG only: no ZIP or automatic update manifest was generated."
  else
    echo "Prerelease DMG only: no ZIP or stable automatic update manifest was generated."
  fi
fi
echo "Created $DMG"
