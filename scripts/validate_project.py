#!/usr/bin/env python3
"""ZeehoLite 静态工程契约校验脚本（可在 Windows / macOS / CI 无 Xcode 环境下运行）"""
import os
import pathlib
import plistlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ERRORS = []
WARNINGS = []


def err(msg: str):
    ERRORS.append(msg)


def warn(msg: str):
    WARNINGS.append(msg)


def check_required_files():
    required = [
        "project.yml",
        ".github/workflows/build-ipa.yml",
        "App/Info.plist",
        "App/ZeehoLite.entitlements",
        "App/ZeehoLiteApp.swift",
        "App/Assets.xcassets/Contents.json",
        "App/Assets.xcassets/AppIcon.appiconset/Contents.json",
        "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png",
        "Widgets/Info.plist",
        "Widgets/ZeehoLiteWidgets.entitlements",
        "Widgets/ZeehoLiteWidgets.swift",
        "LiveActivity/Info.plist",
        "LiveActivity/ZeehoLiteLiveActivity.entitlements",
        "LiveActivity/ZeehoLiteLiveActivity.swift",
        "Broadcast/Info.plist",
        "Broadcast/ZeehoLiteBroadcast.entitlements",
        "Broadcast/SampleHandler.swift",
        "Shared/AppGroupResolver.swift",
        "Shared/VehicleSnapshot.swift",
        "Shared/ChargeActivityAttributes.swift",
        "Core/Cast/CastProtocol.swift",
        "Core/Cast/CastEncoder.swift",
        "Core/Cast/CastEngine.swift",
        "Core/Cast/DashFrameRenderer.swift",
        "Features/Cast/CastHubView.swift",
    ]
    for rel in required:
        if not (ROOT / rel).exists():
            err(f"缺失必要文件: {rel}")


def check_plists():
    plists = list(ROOT.rglob("*.plist")) + list(ROOT.rglob("*.entitlements"))
    for p in plists:
        try:
            data = plistlib.loads(p.read_bytes())
            if not isinstance(data, dict):
                err(f"{p.relative_to(ROOT)} 根节点不是 dict")
        except Exception as e:
            err(f"Plist 解析失败 {p.relative_to(ROOT)}: {e}")

    # 检查 Broadcast 扩展必须包含 NSExtensionPrincipalClass
    bc = plistlib.loads((ROOT / "Broadcast/Info.plist").read_bytes())
    ext = bc.get("NSExtension", {})
    if ext.get("NSExtensionPointIdentifier") != "com.apple.broadcast-services-upload":
        err("Broadcast/Info.plist 缺少正确的 NSExtensionPointIdentifier")
    if "SampleHandler" not in str(ext.get("NSExtensionPrincipalClass", "")):
        err("Broadcast/Info.plist 的 NSExtensionPrincipalClass 未指向 SampleHandler")

    # 检查所有目标 App Group 一致
    groups = {}
    for ent in ROOT.rglob("*.entitlements"):
        data = plistlib.loads(ent.read_bytes())
        groups[str(ent.relative_to(ROOT))] = data.get("com.apple.security.application-groups", [])
    unique = {tuple(v) for v in groups.values()}
    if len(unique) != 1:
        err(f"各 Target 的 App Group 不一致: {groups}")


def check_swift_syntax_basic():
    swift_files = sorted(ROOT.rglob("*.swift"))
    print(f"扫描 Swift 源码文件: {len(swift_files)} 个")
    for p in swift_files:
        rel = p.relative_to(ROOT)
        text = p.read_text(encoding="utf-8")

        # 1. 括号/大括号/中括号配对检查（完整支持注释、原始字符串与嵌套 \(...) 字符串插值）
        stack = []
        pairs = {"(": ")", "[": "]", "{": "}"}
        closing = {")": "(", "]": "[", "}": "{"}
        # mode_stack 记录嵌套上下文: ("code",) 或 ("str", hashes, paren_depth_at_interp)
        mode_stack = ["code"]
        i = 0
        n = len(text)
        line_no = 1
        in_line_comment = False
        block_comment_depth = 0

        while i < n:
            ch = text[i]
            nxt = text[i + 1] if i + 1 < n else ""
            if ch == "\n":
                line_no += 1
                in_line_comment = False
                i += 1
                continue
            if in_line_comment:
                i += 1
                continue
            if block_comment_depth > 0:
                if ch == "/" and nxt == "*":
                    block_comment_depth += 1
                    i += 2
                    continue
                if ch == "*" and nxt == "/":
                    block_comment_depth -= 1
                    i += 2
                    continue
                i += 1
                continue

            cur_mode = mode_stack[-1]
            if isinstance(cur_mode, tuple) and cur_mode[0] == "str":
                hashes = cur_mode[1]
                # 检查字符串插值 \#*( 或 \(
                if ch == "\\":
                    if hashes == 0 and nxt == "(":
                        mode_stack.append(("interp", len(stack)))
                        stack.append(("(", line_no))
                        i += 2
                        continue
                    if hashes > 0 and text[i + 1 : i + 1 + hashes] == "#" * hashes and (
                        i + 1 + hashes < n and text[i + 1 + hashes] == "("
                    ):
                        mode_stack.append(("interp", len(stack)))
                        stack.append(("(", line_no))
                        i += 2 + hashes
                        continue
                    if hashes == 0:
                        i += 2
                        continue
                if ch == "\"":
                    if hashes == 0:
                        mode_stack.pop()
                        i += 1
                        continue
                    elif text[i + 1 : i + 1 + hashes] == "#" * hashes:
                        mode_stack.pop()
                        i += 1 + hashes
                        continue
                i += 1
                continue

            # 代码模式（顶层或插值表达式内部）
            if ch == "/" and nxt == "/":
                in_line_comment = True
                i += 2
                continue
            if ch == "/" and nxt == "*":
                block_comment_depth = 1
                i += 2
                continue
            # 原始字符串 #"..."#
            if ch == "#":
                j = i
                while j < n and text[j] == "#":
                    j += 1
                if j < n and text[j] == "\"":
                    mode_stack.append(("str", j - i))
                    i = j + 1
                    continue
            if ch == "\"":
                mode_stack.append(("str", 0))
                i += 1
                continue

            if ch in pairs:
                stack.append((ch, line_no))
            elif ch in closing:
                if not stack:
                    err(f"{rel}:{line_no}: 多余的闭合符 '{ch}'")
                else:
                    top, top_line = stack.pop()
                    if top != closing[ch]:
                        err(f"{rel}:{line_no}: 括号不匹配，期望闭合 L{top_line} 的 '{top}'，却遇到 '{ch}'")
                    elif isinstance(cur_mode, tuple) and cur_mode[0] == "interp" and len(stack) == cur_mode[1]:
                        # 闭合了字符串插值 \(...)，回到外层字符串模式
                        mode_stack.pop()
            i += 1

        if stack:
            err(f"{rel}: 存在未闭合符号 {stack[:4]}")
        if len(mode_stack) != 1:
            err(f"{rel}: 字符串字面量或插值未正确闭合 (mode_stack={mode_stack})")

        # 2. 检查常见框架导入缺失
        import_rules = [
            (r"\bCBCentralManager\b|\bCBPeripheral\b|\bCBUUID\b", "CoreBluetooth"),
            (r"\bCCCrypt\b|\bkCCAlgorithmAES\b", "CommonCrypto"),
            (r"\bInsecure\.SHA1\b|\bInsecure\.MD5\b", "CryptoKit"),
            (r"\bNWConnection\b|\bNWListener\b|\bNWPathMonitor\b", "Network"),
            (r"\bNEHotspotConfigurationManager\b|\bNEHotspotNetwork\b", "NetworkExtension"),
            (r"\bVTCompressionSession\b", "VideoToolbox"),
            (r"\bRPBroadcastSampleHandler\b|\bRPSystemBroadcastPickerView\b", "ReplayKit"),
            (r"\bMapPolyline\b|\bMap\s*\{", "MapKit"),
            (r"\bWidgetConfiguration\b|\bTimelineProvider\b|\bWidgetCenter\b", "WidgetKit"),
            (r"\bActivityAttributes\b|\bActivityConfiguration\b", "ActivityKit"),
            (r"\bSecKeyCreateRandomKey\b|\bSecItemCopyMatching\b", "Security"),
            (r"\bCVPixelBufferGetWidth\b", "CoreVideo"),
        ]
        imports = set(re.findall(r"^\s*import\s+([A-Za-z0-9_]+)", text, re.MULTILINE))
        for pattern, fw in import_rules:
            if re.search(pattern, text) and fw not in imports:
                err(f"{rel}: 使用了 {fw} API 但缺少 `import {fw}`")

        # 3. 检查合规安全红线：禁止包含社区自动发帖/点赞/评论/转发接口
        forbidden_endpoints = [
            "saveArticle",
            "likeFavoriteInfo",
            "article/share",
            "adjustByShare",
            "deleteArticle",
        ]
        for ep in forbidden_endpoints:
            if ep in text:
                err(f"{rel}: 检测到禁止的社区写接口 `{ep}`")


def check_extension_isolation():
    """验证 3 个独立 Extension 目标不引用宿主专用类型"""
    host_only = ["AppState", "ZeehoAPIClient", "DiagnosticsStore", "BLEVehicleManager", "AntBMSManager", "ZeehoTheme"]
    ext_dirs = ["Widgets", "LiveActivity", "Broadcast"]
    ext_files = [
        ROOT / "Core/Cast/CastProtocol.swift",
        ROOT / "Core/Cast/CastEncoder.swift",
        ROOT / "Core/Cast/CastEngine.swift",
    ]
    for d in ext_dirs:
        ext_files.extend((ROOT / d).rglob("*.swift"))
    for p in ext_files:
        if not p.exists():
            continue
        text = p.read_text(encoding="utf-8")
        for sym in host_only:
            if re.search(rf"\b{sym}\b", text):
                err(f"{p.relative_to(ROOT)}: 扩展目标不应引用宿主类型 `{sym}`")


def check_target_main_entries():
    for target_dir in ["App", "Widgets", "LiveActivity"]:
        mains = []
        for p in (ROOT / target_dir).rglob("*.swift"):
            if re.search(r"^\s*@main\b", p.read_text(encoding="utf-8"), re.MULTILINE):
                mains.append(str(p.relative_to(ROOT)))
        if len(mains) != 1:
            err(f"{target_dir}/ 应恰好有 1 个 @main 入口，实际找到: {mains}")


def main():
    check_required_files()
    check_plists()
    check_swift_syntax_basic()
    check_extension_isolation()
    check_target_main_entries()

    for w in WARNINGS:
        print(f"[WARN] {w}")
    if ERRORS:
        print("\n校验失败，共发现以下错误:")
        for e in ERRORS:
            print(f"  [ERR] {e}")
        sys.exit(1)
    print("全部静态契约校验通过！（所有 Plist、Entitlements、Swift 导入、扩展隔离与安全规则均正常）")


if __name__ == "__main__":
    main()
