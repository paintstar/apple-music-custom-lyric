#!/bin/bash
# scripts/audit-outbound.sh — 现行脚本路线的出站与播放边界静态审计
#
# App 与各包（含测试）禁止直接网络/子进程调用；本地歌词不通过这些原语出站。
# ShinLyricsProvider 是唯一允许歌词 HTTP 出站的模块
# （仅 music.163.com、interface3.music.163.com、lrclib.net 与 raw.githubusercontent.com）；测试经 URLProtocol 拦截，不打真实网络。
# Packages/ShinAppServices/Sources/ShinAppServices/AudioLinkImportService.swift 是唯一允许使用
# Foundation.Process 的文件，仅通过参数数组（禁止 shell）调用本机 yt-dlp 与 ffmpeg。
# MusicKit 与私有播放 API 禁止使用；Apple Events 原语只能位于 ShinMusicScript。
# 当前 App 的文件/设置操作均不使用 AppleScript，没有需要放行的非 Music 脚本。
# 若新增此类用途，须按具体固定目标审查，不能整目录豁免脚本执行能力。
# 本检查是静态门槛；公开词典命令、参数白名单与真实权限需在本机单独验证。
# 幂等、只读；任一部分失败即返回非 0。
set -euo pipefail

cd "$(dirname "$0")/.."
FAILURES=0

# 只检查项目源码，不把 SwiftPM 依赖、构建缓存作为产品实现。
source_files() {
  find App Packages -type d \( -name .build -o -name .swiftpm -o -name build -o -name DerivedData -o -name '*.xcodeproj' \) -prune -o \
    -type f \( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.h' -o -name '*.c' \) \
    -print | LC_ALL=C sort
}

AUDIO_IMPORT_SERVICE="Packages/ShinAppServices/Sources/ShinAppServices/AudioLinkImportService.swift"
APP_UPDATE_NETWORK_CLIENT="Packages/ShinAppServices/Sources/ShinAppServices/AppUpdateNetworkClient.swift"
APP_UPDATE_INSTALLER="Packages/ShinAppServices/Sources/ShinAppServices/AppUpdateInstaller.swift"
APP_UPDATE_CLIENT_TESTS="Packages/ShinAppServices/Tests/ShinAppServicesTests/AppUpdateClientTests.swift"
APP_UPDATE_INSTALLER_TESTS="Packages/ShinAppServices/Tests/ShinAppServicesTests/AppUpdateInstallerTests.swift"

FORBIDDEN_NETWORK=(
  -e 'URLSession|NSURLConnection|dataTask|downloadTask|uploadTask'
  -e 'import[[:space:]]+Network|NWConnection|NWListener|NWPathMonitor'
)
FORBIDDEN_SUBPROCESS=(
  -e '(^|[^[:alnum:]_])(Process([[:space:]]*\(|[.])|NSTask|posix_spawn|popen[[:space:]]*\()'
  # 不把 SwiftUI 的 Font.system(...) 当成 C system()。
  -e '(^|[^[:alnum:]_.])system[[:space:]]*\('
  -e '(Darwin|Glibc)[.]system[[:space:]]*\('
)
FORBIDDEN_OUTBOUND=(
  "${FORBIDDEN_NETWORK[@]}"
  "${FORBIDDEN_SUBPROCESS[@]}"
)

echo "== 1) App 与所有包的网络/子进程禁令（ShinLyricsProvider、ShinAIProvider、AudioLinkImportService.swift 与 AppUpdate 例外分别单审）=="
FOUND=0
while IFS= read -r file; do
  case "$file" in
    Packages/ShinLyricsProvider/*|Packages/ShinAIProvider/*|"$AUDIO_IMPORT_SERVICE"|"$APP_UPDATE_NETWORK_CLIENT"|"$APP_UPDATE_INSTALLER"|"$APP_UPDATE_CLIENT_TESTS"|"$APP_UPDATE_INSTALLER_TESTS") continue ;;
  esac
  hits="$(grep -nE "${FORBIDDEN_OUTBOUND[@]}" "$file" | grep -vE ':[[:space:]]*//' || true)"
  if [ -n "$hits" ]; then
    echo "  FAIL $file:$hits"
    FOUND=$((FOUND + 1))
  fi
done < <(source_files)
if [ "$FOUND" -eq 0 ]; then
  echo "  通过：除单审例外外，项目源码未发现直接网络或子进程原语。"
else
  FAILURES=$((FAILURES + 1))
fi

echo "== 1b) ShinLyricsProvider：集中 host 与匿名歌词端点白名单 =="
if python3 - <<'AUDIT_PY'
from pathlib import Path
import re
from urllib.parse import urlsplit

root = Path("Packages/ShinLyricsProvider")
sources_dir = root / "Sources"
netease_client = root / "Sources/ShinLyricsProvider/NeteaseLyricsClient.swift"
lrclib_client = root / "Sources/ShinLyricsProvider/LRCLibLyricsClient.swift"
amll_client = root / "Sources/ShinLyricsProvider/AMLLTTMLClient.swift"
lrclib_tests = root / "Tests/ShinLyricsProviderTests/LRCLibLyricsClientTests.swift"
allowed_urlsession_files = {netease_client, lrclib_client, amll_client}
allowed_hosts = {
    "music.163.com",
    "interface3.music.163.com",
    "lrclib.net",
    "raw.githubusercontent.com",
}
expected_lrclib_user_agent = "ShinApple/1.0 (https://github.com/paintstar/apple-music-custom-lyric)"
lrclib_user_agent_literal = f'"{expected_lrclib_user_agent}"'

expected_client_constants = {
    netease_client: {
        "apiHost": "music.163.com",
        "eapiHost": "interface3.music.163.com",
        "searchPath": "/api/search/get",
        "eapiLyricPath": "/eapi/song/lyric/v1",
        "eapiLyricAPIPath": "/api/song/lyric/v1",
    },
    lrclib_client: {
        "apiHost": "lrclib.net",
        "searchPath": "/api/search",
        "getPathPrefix": "/api/get/",
        "userAgent": expected_lrclib_user_agent,
    },
    amll_client: {
        "rawHost": "raw.githubusercontent.com",
        "rawIndexPath": "/amll-dev/amll-ttml-db/main/metadata/raw-lyrics-index.jsonl",
        "ncmLyricsPathPrefix": "/amll-dev/amll-ttml-db/main/ncm-lyrics/",
        "rawLyricsPathPrefix": "/amll-dev/amll-ttml-db/main/raw-lyrics/",
    },
}
allowed_host_assignments = {
    netease_client: {"Self.apiHost", "Self.eapiHost"},
    lrclib_client: {"Self.apiHost"},
    amll_client: {"Self.rawHost"},
}
allowed_path_assignments = {
    netease_client: {"Self.searchPath", "Self.eapiLyricPath"},
    lrclib_client: {"Self.searchPath", "Self.getPathPrefix + String(trackId)"},
    amll_client: {
        "Self.rawIndexPath",
        "Self.rawLyricsPathPrefix + validatedFilename",
        'Self.ncmLyricsPathPrefix + String(songId) + ".ttml"',
    },
}
failures = 0

def fail(path, number, reason):
    global failures
    failures += 1
    print(f"  FAIL {path}:{number} {reason}")

for client_path, constants in expected_client_constants.items():
    if not client_path.is_file():
        fail(client_path, 0, "缺少歌词客户端文件")
        continue
    text = client_path.read_text()
    for name, value in constants.items():
        pattern = rf'\bstatic let {name} = "{re.escape(value)}"'
        if len(re.findall(pattern, text)) != 1:
            fail(client_path, 0, f"缺少集中常量 {name}，或定义不唯一")

# HTTP 出站例外不包括下载、上传、原始 socket、子进程或账号凭据。
forbidden = re.compile(
    r"NSURLConnection|downloadTask|uploadTask|import\s+Network|NWConnection|NWListener|"
    r"\b(?:NSTask|posix_spawn|popen|URLCredential)\b|"
    r"\bProcess\s*(?:\(|\.)|(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\("
)
for path in sorted(root.rglob("*.swift")):
    if ".build" in path.parts or ".swiftpm" in path.parts:
        continue
    is_source_file = sources_dir in path.parents
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        if is_source_file and "URLSession" in line and path not in allowed_urlsession_files:
            fail(path, number, "Sources 中 URLSession 仅允许出现在 NeteaseLyricsClient.swift、LRCLibLyricsClient.swift 与 AMLLTTMLClient.swift")
        if forbidden.search(line):
            fail(path, number, "出现歌词 HTTP 例外之外的出站或凭据原语")
        line_for_url_check = line
        if path in {lrclib_client, lrclib_tests} and lrclib_user_agent_literal in line:
            # LRCLIB 客户端规范要求 User-Agent 携带项目标识 URL；仅作为请求头标识，不作为出站目标。
            if path == lrclib_client and "static let userAgent =" not in line:
                fail(path, number, "LRCLIB 项目标识 URL 仅允许出现在 userAgent 集中常量中")
            line_for_url_check = line.replace(lrclib_user_agent_literal, '""')
        for match in re.finditer(r'https?://[^\s"<>]+', line_for_url_check):
            if urlsplit(match.group()).hostname not in allowed_hosts:
                fail(path, number, "URL 目标不在精确 host 白名单")
        host_assignment = re.search(r'\.host\s*=(?!=)\s*(.*)', line)
        if host_assignment and (
            path not in allowed_host_assignments
            or host_assignment.group(1).strip() not in allowed_host_assignments[path]
        ):
            fail(path, number, "host 必须引用客户端集中常量")
        if is_source_file:
            path_assignment = re.search(r'\.path\s*=(?!=)\s*(.*)', line)
        else:
            path_assignment = re.search(r'components\.path\s*=(?!=)\s*(.*)', line)
        if path_assignment and (
            path not in allowed_path_assignments
            or path_assignment.group(1).strip() not in allowed_path_assignments[path]
        ):
            fail(path, number, "请求 path 必须引用搜索或歌词集中常量")
if failures:
    raise SystemExit(1)
print("  通过：四项精确 host 白名单（music.163.com、interface3.music.163.com、lrclib.net、raw.githubusercontent.com）、URLSession 范围、搜索/歌词端点与出站原语符合当前匿名获取范围。")
AUDIT_PY
then
  :
else
  FAILURES=$((FAILURES + 1))
fi

echo "== 1c) AudioLinkImportService.swift：仅允许 Foundation.Process（禁止网络/shell/其它子进程原语）=="
if [ ! -f "$AUDIO_IMPORT_SERVICE" ]; then
  echo "  FAIL 缺少文件：$AUDIO_IMPORT_SERVICE"
  FAILURES=$((FAILURES + 1))
else
  FORBIDDEN_IN_AUDIO_IMPORT=(
    "${FORBIDDEN_NETWORK[@]}"
    -e '(^|[^[:alnum:]_])(NSTask|posix_spawn|popen[[:space:]]*\()'
    -e '(^|[^[:alnum:]_.])system[[:space:]]*\('
    -e '(Darwin|Glibc)[.]system[[:space:]]*\('
    -e '/bin/(sh|zsh|bash)'
  )
  hits="$(grep -nE "${FORBIDDEN_IN_AUDIO_IMPORT[@]}" "$AUDIO_IMPORT_SERVICE" | grep -vE ':[[:space:]]*//' || true)"
  if [ -n "$hits" ]; then
    echo "  FAIL $AUDIO_IMPORT_SERVICE:$hits"
    FAILURES=$((FAILURES + 1))
  else
    echo "  通过：AudioLinkImportService.swift 未发现网络、shell 或 Process 之外的子进程原语。"
  fi
fi

echo "== 1d) ShinAIProvider：受控 AI 出站与密钥边界 =="
if python3 - <<'AUDIT_AI_PY'
from pathlib import Path
import re

root = Path("Packages/ShinAIProvider")
client = root / "Sources/ShinAIProvider/OpenAICompatibleClient.swift"
keychain_store = root / "Sources/ShinAIProvider/AIKeychainStore.swift"
config_file = root / "Sources/ShinAIProvider/AIProviderConfiguration.swift"
failures = 0

def fail(path, number, reason):
    global failures
    failures += 1
    print(f"  FAIL {path}:{number} {reason}")

if not client.is_file():
    fail(client, 0, "缺少唯一允许 URLSession 的客户端文件")
if not keychain_store.is_file():
    fail(keychain_store, 0, "缺少钥匙串凭据存储文件")
if not config_file.is_file():
    fail(config_file, 0, "缺少配置与端点校验文件")

if keychain_store.is_file():
    kc_text = keychain_store.read_text()
    if 'serviceName = "com.shinapple.ai-credentials"' not in kc_text:
        fail(keychain_store, 0, "缺少统一钥匙串 Service 常量 com.shinapple.ai-credentials")
    if "UserDefaults" in kc_text:
        fail(keychain_store, 0, "钥匙串存储文件禁止引用 UserDefaults")

if config_file.is_file() and "validatedEndpointURL(" not in config_file.read_text():
    fail(config_file, 0, "缺少端点协议安全校验函数 validatedEndpointURL")

forbidden_primitives = re.compile(
    r"NSURLConnection|downloadTask|uploadTask|import\s+Network|NWConnection|NWListener|NWPathMonitor|"
    r"\b(?:NSTask|posix_spawn|popen|URLCredential)\b|"
    r"\bProcess\s*(?:\(|\.)|(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\(|"
    r"\b(?:NSAppleScript|NSUserAppleScriptTask|NSAppleEventDescriptor|NSAppleEventManager|"
    r"SBApplication|SBObject|AESend|AESendMessage|AECreateAppleEvent|AECreateDesc|OSAExecute)\b|"
    r"import\s+ScriptingBridge|executeAndReturnError|sendEventWithClass|"
    r"tell\s+(?:application|app)\s|com\.apple\.Music|/usr/bin/osascript"
)
hardcoded_secret = re.compile(
    r"(?:sk-[A-Za-z0-9_-]{16,}|AIza[0-9A-Za-z_-]{20,}|xox[baprs]-[A-Za-z0-9-]{16,}|"
    r"ghp_[A-Za-z0-9]{20,}|Bearer\s+[A-Za-z0-9_+/.-]{20,})"
)

for path in sorted(root.rglob("*.swift")):
    if ".build" in path.parts or ".swiftpm" in path.parts:
        continue
    for number, line in enumerate(path.read_text().splitlines(), 1):
        stripped = line.lstrip()
        if stripped.startswith("//"):
            continue
        if "URLSession" in line and path != client:
            fail(path, number, "URLSession 仅允许出现在 OpenAICompatibleClient.swift")
        if forbidden_primitives.search(line):
            fail(path, number, "出现 AI HTTP 例外之外的出站、子进程或 Apple Events 原语")
        if hardcoded_secret.search(line):
            fail(path, number, "出现疑似硬编码第三方 API Key")

if failures:
    raise SystemExit(1)
print("  通过：URLSession 限于 OpenAICompatibleClient.swift，未发现禁止原语或硬编码 API Key。")
AUDIT_AI_PY
then
  :
else
  FAILURES=$((FAILURES + 1))
fi

echo "== 1e) AppUpdateNetworkClient.swift 与 AppUpdateInstaller.swift：GitHub Releases 更新检查、下载与原子安装边界 =="
if python3 - <<'AUDIT_UPDATE_PY'
from pathlib import Path
import re
from urllib.parse import urlsplit

services_dir = Path("Packages/ShinAppServices/Sources/ShinAppServices")
tests_dir = Path("Packages/ShinAppServices/Tests/ShinAppServicesTests")
net_client = services_dir / "AppUpdateNetworkClient.swift"
net_parsing = services_dir / "AppUpdateNetworkClient+Parsing.swift"
installer = services_dir / "AppUpdateInstaller.swift"
installer_cleanup = services_dir / "AppUpdateInstaller+Cleanup.swift"
update_service = services_dir / "AppUpdateService.swift"
test_files = [
    tests_dir / "AppUpdateClientTests.swift",
    tests_dir / "AppUpdateInstallerTests.swift",
]

allowed_update_hosts = {
    "api.github.com",
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "github-releases.githubusercontent.com",
}
failures = 0

def fail(path, number, reason):
    global failures
    failures += 1
    print(f"  FAIL {path}:{number} {reason}")

if not net_client.is_file():
    fail(net_client, 0, "缺少 AppUpdateNetworkClient.swift")
else:
    net_text = net_client.read_text()
    required_net_snippets = [
        'static let apiHost = "api.github.com"',
        'static let githubHost = "github.com"',
        'static let latestReleasePath = "/repos/paintstar/apple-music-custom-lyric/releases/latest"',
        'static let allowedDownloadHosts: Set<String> =',
        '.ephemeral',
        'httpCookieStorage = nil',
        'httpCookieAcceptPolicy = .never',
        'httpShouldSetCookies = false',
        'httpShouldHandleCookies = false',
        'urlCredentialStorage = nil',
        'urlCache = nil',
        'willPerformHTTPRedirection',
    ]
    for snippet in required_net_snippets:
        if snippet not in net_text:
            fail(net_client, 0, f"缺少更新网络客户端安全要素：{snippet}")
    for host in ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com", "github-releases.githubusercontent.com"]:
        if f'"{host}"' not in net_text:
            fail(net_client, 0, f"allowedDownloadHosts 缺少白名单域名：{host}")

    forbidden_in_net = re.compile(
        r"NSURLConnection|import\s+Network|NWConnection|NWListener|NWPathMonitor|"
        r"\b(?:NSTask|posix_spawn|popen|URLCredential)\b|"
        r"\bProcess\s*(?:\(|\.)|(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\(|"
        r"/bin/(?:sh|zsh|bash)|/usr/bin/(?:ditto|hdiutil|codesign|osascript)|"
        r"\b(?:NSAppleScript|SBApplication|NSAppleEventDescriptor|executeAndReturnError)\b|com\.apple\.Music"
    )
    for number, line in enumerate(net_text.splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        if forbidden_in_net.search(line):
            fail(net_client, number, "出现更新网络客户端禁止的子进程、脚本或非受控原语")
        for match in re.finditer(r'https?://[^\s"<>]+', line):
            parsed = urlsplit(match.group())
            if parsed.scheme != "https" or parsed.hostname not in allowed_update_hosts:
                fail(net_client, number, "URL 字面量必须为 HTTPS 且属于 GitHub Releases 白名单域名")

for companion in [net_parsing, installer_cleanup, update_service]:
    if not companion.is_file():
        fail(companion, 0, f"缺少更新服务辅助文件：{companion.name}")
        continue
    forbidden_companion = re.compile(
        r"URLSession|NSURLConnection|dataTask|downloadTask|uploadTask|"
        r"import\s+Network|NWConnection|NWListener|NWPathMonitor|"
        r"\bProcess\s*(?:\(|\.)|\b(?:NSTask|posix_spawn|popen)\b|"
        r"(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\(|"
        r"\b(?:NSAppleScript|SBApplication|NSAppleEventDescriptor|executeAndReturnError)\b|com\.apple\.Music|/usr/bin/osascript"
    )
    for number, line in enumerate(companion.read_text().splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        if forbidden_companion.search(line):
            fail(companion, number, "更新辅助文件禁止直接持有网络、Process 或 Apple Events 原语")
        for match in re.finditer(r'https?://[^\s"<>]+', line):
            parsed = urlsplit(match.group())
            if parsed.scheme != "https" or parsed.hostname not in allowed_update_hosts:
                fail(companion, number, "URL 字面量必须为 HTTPS 且属于 GitHub Releases 白名单域名")

if not installer.is_file():
    fail(installer, 0, "缺少 AppUpdateInstaller.swift")
else:
    inst_text = installer.read_text()
    for tool in ["/usr/bin/ditto", "/usr/bin/hdiutil", "/usr/bin/codesign", "/bin/zsh"]:
        if f'"{tool}"' not in inst_text:
            fail(installer, 0, f"缺少受控安装工具白名单常量：{tool}")
    if "allowedRunExecutables" not in inst_text or "allowedDetachedExecutable" not in inst_text:
        fail(installer, 0, "缺少 allowedRunExecutables / allowedDetachedExecutable 守卫常量")

    process_calls = sum(
        1 for line in inst_text.splitlines()
        if not line.lstrip().startswith("//") and re.search(r"\bProcess\s*\(", line)
    )
    if process_calls != 2:
        fail(installer, 0, f"AppUpdateInstaller.swift 仅允许恰好 2 处 Process()（run 与 launchDetached），当前发现 {process_calls} 处")

    script_match = re.search(r'static let atomicReplaceScript = #"""(.*?)"""#', inst_text, re.DOTALL)
    if not script_match:
        fail(installer, 0, "缺少静态原子替换脚本常量 atomicReplaceScript")
    elif r"\(" in script_match.group(1):
        fail(installer, 0, "atomicReplaceScript 禁止任何 Swift 字符串插值")

    forbidden_in_inst = re.compile(
        r"URLSession|NSURLConnection|dataTask|downloadTask|uploadTask|"
        r"import\s+Network|NWConnection|NWListener|NWPathMonitor|"
        r"\b(?:NSTask|posix_spawn|popen)\b|"
        r"(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\(|"
        r"\b(?:NSAppleScript|SBApplication|NSAppleEventDescriptor|executeAndReturnError)\b|com\.apple\.Music|/usr/bin/osascript"
    )
    for number, line in enumerate(inst_text.splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        if forbidden_in_inst.search(line):
            fail(installer, number, "AppUpdateInstaller 禁止网络或 Apple Events 原语")

forbidden_in_tests = re.compile(
    r"URLSession\.shared|URLSession\s*\(|NSURLConnection|dataTask|downloadTask|uploadTask|"
    r"import\s+Network|NWConnection|NWListener|NWPathMonitor|"
    r"\bProcess\s*(?:\(|\.)|\b(?:NSTask|posix_spawn|popen)\b|"
    r"(?<![\w.])system\s*\(|(?:Darwin|Glibc)\.system\s*\(|"
    r"\b(?:NSAppleScript|SBApplication|NSAppleEventDescriptor|executeAndReturnError)\b|com\.apple\.Music"
)
for tests_file in test_files:
    if not tests_file.is_file():
        fail(tests_file, 0, f"缺少更新测试文件：{tests_file.name}")
        continue
    for number, line in enumerate(tests_file.read_text().splitlines(), 1):
        if line.lstrip().startswith("//"):
            continue
        if forbidden_in_tests.search(line):
            fail(tests_file, number, "测试仅允许注入 URLSessionConfiguration + URLProtocol 与 MockAppUpdateProcessRunner")

if failures:
    raise SystemExit(1)
print("  通过：GitHub Releases 更新白名单、Cookie 禁用与原子替换安装边界符合要求。")
AUDIT_UPDATE_PY
then
  :
else
  FAILURES=$((FAILURES + 1))
fi

echo "== 2) 播放 API 边界：仅允许公开脚本 =="
FORBIDDEN_PLAYBACK=(
  -e 'MusicKit|MediaRemote|MRMediaRemote|MPMusicPlayerController'
  -e '(^|[^[:alnum:]_])(ApplicationMusicPlayer|SystemMusicPlayer|MusicPlayer|MusicAuthorization|MusicSubscription|MusicDataRequest|MusicLibraryRequest|MusicCatalog[A-Za-z]*Request)([^[:alnum:]_]|$)'
  -e 'PrivateFrameworks/'
)
FOUND=0
while IFS= read -r file; do
  hits="$(grep -nE "${FORBIDDEN_PLAYBACK[@]}" "$file" || true)"
  if [ -n "$hits" ]; then
    echo "  FAIL $file:$hits"
    FOUND=$((FOUND + 1))
  fi
done < <(source_files)
if [ "$FOUND" -eq 0 ]; then
  echo "  通过：未发现 MusicKit 或私有播放 API。"
else
  FAILURES=$((FAILURES + 1))
fi

echo "== 3) Music Apple Events 仅由 ShinMusicScript 发送 =="
SCRIPT_PRIMITIVES=(
  -e '(^|[^[:alnum:]_])(NSAppleScript|NSUserAppleScriptTask|NSAppleEventDescriptor|NSAppleEventManager|SBApplication|SBObject|AESend|AESendMessage|AECreateAppleEvent|AECreateDesc|OSAExecute)([^[:alnum:]_]|$)'
  -e 'import[[:space:]]+ScriptingBridge|executeAndReturnError|executeAppleEvent|sendEventWithClass'
  -e 'tell[[:space:]]+(application|app)[[:space:]]|com\.apple\.Music|/usr/bin/osascript'
)
FOUND=0
while IFS= read -r file; do
  case "$file" in Packages/ShinMusicScript/*) continue ;; esac
  hits="$(grep -nE "${SCRIPT_PRIMITIVES[@]}" "$file" || true)"
  if [ -n "$hits" ]; then
    echo "  FAIL $file:$hits"
    FOUND=$((FOUND + 1))
  fi
done < <(source_files)
if [ "$FOUND" -eq 0 ]; then
  echo "  通过：App/领域/存储/引擎/服务没有直接脚本或 Apple Events 调用。"
else
  FAILURES=$((FAILURES + 1))
fi
# 列出实际执行入口以便复核播放边界。
echo "  ShinMusicScript 执行入口："
while IFS= read -r file; do
  grep -nE '(NSAppleScript|SBApplication)[[:space:]]*\(|executeAndReturnError|executeAppleEvent' "$file" \
    | grep -vE '^[0-9]+:[[:space:]]*//' \
    | while IFS= read -r hit; do echo "    $file:$hit"; done || true
done < <(find Packages/ShinMusicScript/Sources -type f -name '*.swift' | LC_ALL=C sort)

echo "== 4) 禁止仓库内复制 SDK/脚本依赖 =="
FOUND=0
while IFS= read -r file; do
  [ -e "$file" ] || continue
  echo "  FAIL 跟踪文件含 vendored 痕迹：$file"
  FOUND=$((FOUND + 1))
done < <(git ls-files | grep -iE '\.js$|\.framework($|/)|\.xcframework|node_modules|Vendor/|ThirdParty/' || true)
while IFS= read -r file; do
  echo "  FAIL 工作树含 vendored 痕迹：$file"
  FOUND=$((FOUND + 1))
done < <(find . -type d \( -name .git -o -name .build -o -name .swiftpm -o -name build -o -name DerivedData -o -name '*.xcodeproj' \) -prune -o \
  \( -type d \( -name '*.framework' -o -name '*.xcframework' -o -name node_modules \) -print -prune \) -o \
  -type f -name '*.js' -print | LC_ALL=C sort)
if [ "$FOUND" -eq 0 ]; then
  echo "  通过：未发现复制的 SDK/脚本依赖；GRDB 由 SwiftPM 解析。"
else
  FAILURES=$((FAILURES + 1))
fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "audit-outbound：通过。播放集成限于 ShinMusicScript → 本机 Music.app 公开脚本；"
  echo "网络出站限于 ShinLyricsProvider → music.163.com / interface3.music.163.com / lrclib.net / raw.githubusercontent.com（搜索与歌词文本），"
  echo "ShinAIProvider/OpenAICompatibleClient.swift → 用户配置的 HTTPS/本地回环 OpenAI 兼容端点，"
  echo "以及 AppUpdateNetworkClient.swift → GitHub Releases 公开版本检查与安装包下载；"
  echo "本地子进程限于 AudioLinkImportService.swift（yt-dlp/ffmpeg）与 AppUpdateInstaller.swift（ditto/hdiutil/codesign/zsh 原子替换）；"
  echo "其余源码未发现网络/子进程原语。静态检查不替代真实 Music 人工验证。"
  exit 0
fi
echo "audit-outbound：$FAILURES 个审计部分未通过。"
exit 1
