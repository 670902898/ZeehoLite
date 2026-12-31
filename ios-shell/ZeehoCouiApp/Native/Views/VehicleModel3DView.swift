import CryptoKit
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// 离线 3D GLB 模型准备、远程缓存下载与同源协议服务管理器
enum Vehicle3DAssetManager {
    static let customScheme = "zeeho-model"
    static let messageHandlerName = "zeehoModelStatus"

    /// lswlc33/zeeho-3d-models 极核官方全系 3D/2D 车模库动态目录条目（100% 对齐原版 AndroidMediaCloud.kt：models/pic3d.json & pic.json）
    struct RepoModelEntry: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let file: String
        let origin: String
        let is3D: Bool

        var candidateURLs: [String] {
            let dir = is3D ? "pic3d" : "pic"
            let encodedFile = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file
            var list: [String] = []
            if origin.lowercased().hasPrefix("https://") { list.append(origin) }
            list.append("https://cdn.jsdelivr.net/gh/lswlc33/zeeho-3d-models@main/models/\(dir)/\(encodedFile)")
            list.append("https://lswlc33.github.io/zeeho-3d-models/models/\(dir)/\(encodedFile)")
            list.append("https://raw.githubusercontent.com/lswlc33/zeeho-3d-models/main/models/\(dir)/\(encodedFile)")
            return list
        }
    }

    private static let catalogBases = [
        "https://cdn.jsdelivr.net/gh/lswlc33/zeeho-3d-models@main/",
        "https://lswlc33.github.io/zeeho-3d-models/",
        "https://raw.githubusercontent.com/lswlc33/zeeho-3d-models/main/",
    ]

    /// 从 zeeho-3d-models 三路镜像拉取真实 3D (pic3d.json) 或 2D (pic.json) 车模目录
    static func fetchRepoCatalog(is3D: Bool) async -> [RepoModelEntry] {
        let file = is3D ? "pic3d" : "pic"
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        let session = URLSession(configuration: cfg)

        for base in catalogBases {
            guard let url = URL(string: "\(base)models/\(file).json") else { continue }
            do {
                let (data, resp) = try await session.data(from: url)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = root["items"] as? [[String: Any]] else { continue }
                let parsed: [RepoModelEntry] = rows.compactMap { row in
                    guard let fname = JSONValue.string(row["file"]), !fname.isEmpty, !fname.contains("..") else { return nil }
                    let label = JSONValue.string(row["name"] ?? row["title"] ?? row["model"])
                        ?? fname.replacingOccurrences(of: ".glb", with: "").replacingOccurrences(of: ".png", with: "")
                    let origin = JSONValue.string(row["origin"]) ?? ""
                    return RepoModelEntry(id: "\(file):\(fname)", name: label, file: fname, origin: origin, is3D: is3D)
                }
                if !parsed.isEmpty {
                    return parsed
                }
            } catch {
                continue
            }
        }
        return []
    }

    static func viewerRootDirectory() throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = caches.appendingPathComponent("native-model-viewer-v2", isDirectory: true)
        if !FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        return root
    }

    static func customArtDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = appSupport.appendingPathComponent("native-vehicle-art-v1", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 确保 Bundle 内置离线 model-viewer 引擎与 Draco/KTX2/Meshopt 解码器已就位到同源目录
    static func ensureOfflineEngineStaged() throws -> URL {
        let root = try viewerRootDirectory()
        let targetEngineDir = root.appendingPathComponent("vehicle-viewer", isDirectory: true)
        let entryJS = targetEngineDir.appendingPathComponent("model-viewer-umd.min.js")

        if !FileManager.default.fileExists(atPath: entryJS.path) {
            let bundleCandidates: [URL?] = [
                Bundle.main.resourceURL?.appendingPathComponent("vehicle-viewer", isDirectory: true),
                Bundle.main.resourceURL?.appendingPathComponent("Resources/vehicle-viewer", isDirectory: true),
            ]
            if let sourceDir = bundleCandidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("model-viewer-umd.min.js").path) }) {
                if FileManager.default.fileExists(atPath: targetEngineDir.path) {
                    try? FileManager.default.removeItem(at: targetEngineDir)
                }
                try FileManager.default.copyItem(at: sourceDir, to: targetEngineDir)
            }
        }
        return root
    }

    /// 解析或下载 GLB 到同源目录 `models/<hash>.glb`，返回相对路径 `models/<hash>.glb`
    static func stageModelToViewerRoot(
        preference: VehicleArtworkPreference,
        official3dURL: String?,
        vehicleModelHint: String = "AE3"
    ) async throws -> String {
        let root = try ensureOfflineEngineStaged()
        let modelsDir = root.appendingPathComponent("models", isDirectory: true)
        if !FileManager.default.fileExists(atPath: modelsDir.path) {
            try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        }

        // 1. 本地导入的自定义 .glb
        if !preference.localGlbFilename.isEmpty,
           let artDir = try? customArtDirectory() {
            let src = artDir.appendingPathComponent(preference.localGlbFilename)
            if FileManager.default.fileExists(atPath: src.path) {
                let dstName = "local-\(preference.localGlbFilename)"
                let dst = modelsDir.appendingPathComponent(dstName)
                if !FileManager.default.fileExists(atPath: dst.path) {
                    try? FileManager.default.copyItem(at: src, to: dst)
                }
                return "models/\(dstName)"
            }
        }

        // 2. 组装候选远程 GLB URL（用户选定的 zeeho-3d-models 文件 / 官方 vehiclePic3dUrl / 动态匹配 pic3d.json）
        var urlsToTry: [String] = []
        let custom = preference.custom3dUrlOrPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if custom.hasPrefix("pic3d:") {
            let fname = String(custom.dropFirst("pic3d:".count))
            let entry = RepoModelEntry(id: custom, name: fname, file: fname, origin: "", is3D: true)
            urlsToTry.append(contentsOf: entry.candidateURLs)
        } else if custom.lowercased().hasPrefix("https://") || custom.lowercased().hasPrefix("http://") {
            urlsToTry.append(custom)
        } else if let official = official3dURL?.trimmingCharacters(in: .whitespacesAndNewlines), !official.isEmpty {
            urlsToTry.append(official)
        }

        // 若还没有候选或官方地址不可用，从 zeeho-3d-models/models/pic3d.json 真实目录匹配当前车型
        let catalog = await fetchRepoCatalog(is3D: true)
        if !catalog.isEmpty {
            let normHint = vehicleModelHint.uppercased().replacingOccurrences(of: " ", with: "")
            let matched = catalog.first(where: { $0.name.uppercased().replacingOccurrences(of: " ", with: "").contains(normHint) })
                ?? catalog.first(where: { $0.name.uppercased().contains("AE3") || $0.file.uppercased().contains("AE3") })
                ?? catalog.first
            if let matched {
                urlsToTry.append(contentsOf: matched.candidateURLs)
            }
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 120
        let session = URLSession(configuration: cfg)

        for rawURL in urlsToTry {
            let hash = SHA256.hash(data: Data(rawURL.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            let fileName = "cached-\(hash).glb"
            let dst = modelsDir.appendingPathComponent(fileName)

            if let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 512 {
                return "models/\(fileName)"
            }

            guard let url = URL(string: rawURL) else { continue }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count > 512,
                      data.prefix(4) == Data([0x67, 0x6C, 0x54, 0x46]) else { // "glTF" magic
                    continue
                }
                try data.write(to: dst, options: .atomic)
                DiagnosticsStore.log("3D", "3D 车模下载缓存完成（\(data.count / 1024) KB）", level: .ok)
                return "models/\(fileName)"
            } catch {
                continue
            }
        }
        throw NSError(domain: "Vehicle3D", code: -1, userInfo: [NSLocalizedDescriptionKey: "3D 模型下载暂不可用"])
    }

    /// 构造同源 HTML 宿主文件（零外部网络请求，全部通过 zeeho-model://local/... 加载）
    static func writeHostHTML(modelRelPath: String, paintHex: String, finish: VehicleArtworkPreference.PaintFinish) throws -> URL {
        let root = try ensureOfflineEngineStaged()
        let htmlURL = root.appendingPathComponent("viewer-host.html")
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>
        html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden;-webkit-user-select:none;}
        model-viewer{width:100%;height:100%;background:transparent;--poster-color:transparent;--progress-bar-height:0px;}
        model-viewer::part(default-progress-bar){display:none;}
        </style>
        <script>
        window.ModelViewerElement = window.ModelViewerElement || {};
        window.ModelViewerElement.dracoDecoderLocation = 'zeeho-model://local/vehicle-viewer/draco/1.5.6/';
        window.ModelViewerElement.ktx2TranscoderLocation = 'zeeho-model://local/vehicle-viewer/basis/2021-04-15-ba1c3e4/';
        window.ModelViewerElement.meshoptDecoderLocation = 'zeeho-model://local/vehicle-viewer/meshopt/0.18.1/meshopt_decoder.js';
        </script>
        <script src="zeeho-model://local/vehicle-viewer/model-viewer-umd.min.js"></script>
        </head>
        <body>
        <model-viewer id="mv"
          src="zeeho-model://local/\(modelRelPath)"
          camera-controls
          disable-pan
          disable-zoom
          auto-rotate
          auto-rotate-delay="1800"
          rotation-per-second="10deg"
          interaction-prompt="none"
          shadow-intensity="0.28"
          exposure="1.06"
          camera-orbit="-32deg 78deg 105%"
          min-camera-orbit="auto 55deg auto"
          max-camera-orbit="auto 92deg auto">
        </model-viewer>
        <script>
        const mv = document.getElementById('mv');
        function post(msg){
          try{ window.webkit.messageHandlers.\(messageHandlerName).postMessage(msg); }catch(e){}
        }
        window.setVehicleSpinActive = function(active){
          if(!mv) return;
          if(active){ mv.setAttribute('auto-rotate', ''); }
          else { mv.removeAttribute('auto-rotate'); }
        };
        window.applyVehiclePaint = function(hex, finish){
          if(!mv || !mv.model || !mv.model.materials) return;
          if(!hex || hex.length < 7) return;
          const r = parseInt(hex.slice(1,3),16)/255.0;
          const g = parseInt(hex.slice(3,5),16)/255.0;
          const b = parseInt(hex.slice(5,7),16)/255.0;
          for(const mat of mv.model.materials){
            const name = (mat.name || '').toLowerCase();
            const isTireOrGlass = name.includes('tire') || name.includes('wheel') || name.includes('glass') || name.includes('light') || name.includes('screen') || name.includes('seat') || name.includes('black');
            if(isTireOrGlass && mv.model.materials.length > 2) continue;
            const pbr = mat.pbrMetallicRoughness;
            if(!pbr) continue;
            pbr.setBaseColorFactor([r, g, b, 1.0]);
            if(finish === 'matte'){ pbr.setMetallicFactor(0.15); pbr.setRoughnessFactor(0.72); }
            else if(finish === 'metallic'){ pbr.setMetallicFactor(0.82); pbr.setRoughnessFactor(0.24); }
            else { pbr.setMetallicFactor(0.35); pbr.setRoughnessFactor(0.18); }
          }
        };
        mv.addEventListener('load', () => {
          window.applyVehiclePaint('\(paintHex)', '\(finish.rawValue)');
          post('loaded');
        });
        mv.addEventListener('error', () => post('error'));
        </script>
        </body>
        </html>
        """
        try Data(html.utf8).write(to: htmlURL, options: .atomic)
        return root
    }
}

/// 同源 zeeho-model:// WKURLSchemeHandler（支持 Range 分段读取，完全离线无 CORS）
private final class NativeSchemeHandler: NSObject, WKURLSchemeHandler {
    private let rootURL: URL
    private let taskLock = NSLock()
    private var activeTaskIDs = Set<ObjectIdentifier>()

    init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
        super.init()
    }

    private func beginTask(_ task: WKURLSchemeTask) {
        taskLock.lock()
        activeTaskIDs.insert(ObjectIdentifier(task))
        taskLock.unlock()
    }

    private func consumeActiveTask(_ task: WKURLSchemeTask) -> Bool {
        taskLock.lock()
        let active = activeTaskIDs.remove(ObjectIdentifier(task)) != nil
        taskLock.unlock()
        return active
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        beginTask(urlSchemeTask)
        guard let url = urlSchemeTask.request.url else {
            if consumeActiveTask(urlSchemeTask) {
                urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))
            }
            return
        }
        let rel = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rel.isEmpty, !rel.contains("..") else {
            if consumeActiveTask(urlSchemeTask) {
                urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            }
            return
        }
        let fileURL = rootURL.appendingPathComponent(rel).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix),
              let data = try? Data(contentsOf: fileURL) else {
            if consumeActiveTask(urlSchemeTask) {
                urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            }
            return
        }

        let mime: String
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html; charset=utf-8"
        case "js": mime = "application/javascript; charset=utf-8"
        case "wasm": mime = "application/wasm"
        case "glb": mime = "model/gltf-binary"
        case "json": mime = "application/json; charset=utf-8"
        default: mime = "application/octet-stream"
        }

        let total = data.count
        var statusCode = 200
        var payload = data
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
        ]
        if let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes="), total > 0 {
            let spec = rangeHeader.dropFirst("bytes=".count).split(separator: ",").first ?? ""
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let start = Int(parts[0]) ?? 0
                let end = parts[1].isEmpty ? (total - 1) : min(Int(parts[1]) ?? (total - 1), total - 1)
                if start >= 0 && start <= end && end < total {
                    statusCode = 206
                    payload = data.subdata(in: start..<(end + 1))
                    headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                }
            }
        }
        headers["Content-Length"] = "\(payload.count)"

        guard consumeActiveTask(urlSchemeTask) else { return }
        if let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(payload)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        _ = consumeActiveTask(urlSchemeTask)
    }
}

private struct OfflineModelWebView: UIViewRepresentable {
    let rootURL: URL
    let modelRelPath: String
    let paintHex: String
    let finish: VehicleArtworkPreference.PaintFinish
    let isSpinActive: Bool
    @Binding var isLoaded: Bool

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var parent: OfflineModelWebView
        var loadedModelPath: String = ""
        var lastPaintHex: String = ""
        var lastFinish: VehicleArtworkPreference.PaintFinish = .original
        var lastSpinActive: Bool = true
        var pendingSpinWorkItem: DispatchWorkItem?
        weak var webView: WKWebView?

        init(parent: OfflineModelWebView) {
            self.parent = parent
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let status = message.body as? String else { return }
            DispatchQueue.main.async {
                if status == "loaded" {
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.parent.isLoaded = true
                    }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        if !WKWebView.handlesURLScheme(Vehicle3DAssetManager.customScheme) {
            cfg.setURLSchemeHandler(NativeSchemeHandler(rootURL: rootURL), forURLScheme: Vehicle3DAssetManager.customScheme)
        }
        cfg.userContentController.add(context.coordinator, name: Vehicle3DAssetManager.messageHandlerName)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        context.coordinator.webView = wv
        context.coordinator.loadedModelPath = modelRelPath
        context.coordinator.lastPaintHex = paintHex
        context.coordinator.lastFinish = finish
        context.coordinator.lastSpinActive = isSpinActive
        if let url = URL(string: "zeeho-model://local/viewer-host.html") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loadedModelPath != modelRelPath {
            context.coordinator.loadedModelPath = modelRelPath
            context.coordinator.lastPaintHex = paintHex
            context.coordinator.lastFinish = finish
            context.coordinator.lastSpinActive = isSpinActive
            if let url = URL(string: "zeeho-model://local/viewer-host.html") {
                webView.load(URLRequest(url: url))
            }
            return
        }
        // 仅在车漆颜色或质感真正变化时才注入 JS，杜绝父视图刷新时反复跨进程唤醒 WebContent 造成掉帧！
        if context.coordinator.lastPaintHex != paintHex || context.coordinator.lastFinish != finish {
            context.coordinator.lastPaintHex = paintHex
            context.coordinator.lastFinish = finish
            let js = "window.applyVehiclePaint && window.applyVehiclePaint('\(paintHex)', '\(finish.rawValue)');"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        if context.coordinator.lastSpinActive != isSpinActive {
            context.coordinator.lastSpinActive = isSpinActive
            context.coordinator.pendingSpinWorkItem?.cancel()
            let spinTarget = isSpinActive
            let work = DispatchWorkItem { [weak webView] in
                let js = "window.setVehicleSpinActive && window.setVehicleSpinActive(\(spinTarget ? "true" : "false"));"
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
            context.coordinator.pendingSpinWorkItem = work
            // 延后 320ms 再同步 WebGL 旋转状态，彻底避免推页/退页 120Hz 动画首帧触发 WebContent 跨进程 IPC 抢占主线程！
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Vehicle3DAssetManager.messageHandlerName)
    }
}

/// 首页与设置页共用的 3D/2D 车辆展台视图（3D 加载完成前平滑垫底展示 2D 高清车图，绝不白屏）
struct VehicleHeroStageView: View {
    let vehicle: Vehicle
    let preference: VehicleArtworkPreference
    var isSpinActive: Bool = true

    @State private var stagedRootURL: URL?
    @State private var stagedRelPath: String?
    @State private var is3DLoaded = false
    @State private var loadError: String?

    var body: some View {
        ZStack {
            // 2D 车模垫底（2D 模式常显，3D 模式在 GLB 首帧就绪后平滑淡出）
            vehicle2DLayer
                .opacity(preference.mode == .image2D || !is3DLoaded ? 1.0 : 0.0)

            if preference.mode == .model3D,
               let root = stagedRootURL,
               let rel = stagedRelPath {
                OfflineModelWebView(
                    rootURL: root,
                    modelRelPath: rel,
                    paintHex: preference.paintHex,
                    finish: preference.paintFinish,
                    isSpinActive: isSpinActive,
                    isLoaded: $is3DLoaded
                )
                .opacity(is3DLoaded ? 1.0 : 0.01)
            }

            if preference.mode == .model3D && !is3DLoaded && loadError == nil {
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在加载 3D 车模…")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 4)
                }
            }
        }
        .task(id: "\(vehicle.vinNo)|\(preference.mode.rawValue)|\(preference.custom3dUrlOrPreset)|\(preference.localGlbFilename)") {
            guard preference.mode == .model3D else { return }
            is3DLoaded = false
            loadError = nil
            do {
                let rel = try await Vehicle3DAssetManager.stageModelToViewerRoot(
                    preference: preference,
                    official3dURL: vehicle.vehiclePic3dUrl,
                    vehicleModelHint: vehicle.modelName
                )
                let root = try Vehicle3DAssetManager.writeHostHTML(
                    modelRelPath: rel,
                    paintHex: preference.paintHex,
                    finish: preference.paintFinish
                )
                stagedRelPath = rel
                stagedRootURL = root
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var vehicle2DLayer: some View {
        if !preference.localImageFilename.isEmpty,
           let dir = try? Vehicle3DAssetManager.customArtDirectory(),
           let uiImg = UIImage(contentsOfFile: dir.appendingPathComponent(preference.localImageFilename).path) {
            Image(uiImage: uiImg)
                .resizable()
                .scaledToFit()
                .padding(.horizontal, 20)
        } else if let picURL = vehicle.vehiclePicUrl, let url = URL(string: picURL) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit().padding(.horizontal, 20)
                default:
                    fallbackSilhouette
                }
            }
        } else {
            fallbackSilhouette
        }
    }

    private var fallbackSilhouette: some View {
        VStack(spacing: 8) {
            Image(systemName: "scooter")
                .font(.system(size: 68, weight: .light))
                .foregroundStyle(Color.accentColor.opacity(0.85))
            Text(vehicle.modelName)
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
    }
}

/// 3D 车模与车漆涂装个性化设置页（动态读取 zeeho-3d-models 真实官方全系 3D 库 pic3d.json）
struct VehicleArtworkSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var draft = VehicleArtworkPreference()
    @State private var repoCatalog: [Vehicle3DAssetManager.RepoModelEntry] = []
    @State private var isLoadingCatalog = false
    @State private var searchQuery = ""
    @State private var showGlbImporter = false
    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var stageMounted = false

    private var filteredCatalog: [Vehicle3DAssetManager.RepoModelEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return repoCatalog }
        return repoCatalog.filter { $0.name.lowercased().contains(q) || $0.file.lowercased().contains(q) }
    }

    private let paintSwatches: [(name: String, hex: String)] = [
        ("原厂默认", ""),
        ("极核星际灰", "#4B5158"),
        ("量子银白", "#DCE1E7"),
        ("熔岩竞技橙", "#FF5E1A"),
        ("赛博荧光绿", "#2EE59D"),
        ("深空极夜黑", "#1D2024"),
        ("冰川电光蓝", "#2B7FFF"),
        ("霓虹魅影紫", "#7E42FF"),
    ]

    var body: some View {
        List {
            if let vehicle = appState.selectedVehicle {
                Section {
                    Group {
                        if stageMounted {
                            VehicleHeroStageView(vehicle: vehicle, preference: draft)
                        } else {
                            ZStack {
                                Color(.secondarySystemGroupedBackground)
                                ProgressView()
                            }
                        }
                    }
                    .frame(height: 220)
                    .listRowInsets(EdgeInsets())
                    .background(Color(.secondarySystemGroupedBackground))
                }

                Section("展示模式") {
                    Picker("车模渲染方式", selection: $draft.mode) {
                        ForEach(VehicleArtworkPreference.DisplayMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if draft.mode == .model3D {
                    Section("极核 3D 车模库（zeeho-3d-models 实时同步）") {
                        Button {
                            draft.custom3dUrlOrPreset = ""
                            draft.localGlbFilename = ""
                            commit(for: vehicle.vinNo)
                        } label: {
                            HStack {
                                Label("自动跟随云端官方车模", systemImage: "icloud.and.arrow.down")
                                Spacer()
                                if draft.custom3dUrlOrPreset.isEmpty && draft.localGlbFilename.isEmpty {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                        }

                        Button {
                            showGlbImporter = true
                        } label: {
                            Label(
                                draft.localGlbFilename.isEmpty ? "从「文件」导入本地 .glb 车模" : "已导入本地模型：\(draft.localGlbFilename)",
                                systemImage: "cube.transparent.fill"
                            )
                        }

                        TextField("筛选车型（如 AE3 / AE4 / AE5 / AE8）…", text: $searchQuery)

                        if isLoadingCatalog && repoCatalog.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在从 zeeho-3d-models 加载官方车模目录…")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                        } else if filteredCatalog.isEmpty {
                            Text("暂未拉取到在线目录（可先自动使用云端官方车模或导入本地 .glb）")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        } else {
                            ForEach(filteredCatalog.prefix(40)) { entry in
                                Button {
                                    draft.custom3dUrlOrPreset = entry.id
                                    draft.localGlbFilename = ""
                                    commit(for: vehicle.vinNo)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.name).foregroundStyle(Color.primary)
                                            Text(entry.file).font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if draft.custom3dUrlOrPreset == entry.id && draft.localGlbFilename.isEmpty {
                                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Section("车身烤漆改色与材质") {
                        Picker("车漆质感", selection: $draft.paintFinish) {
                            ForEach(VehicleArtworkPreference.PaintFinish.allCases) { f in
                                Text(f.title).tag(f)
                            }
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 74))], spacing: 12) {
                            ForEach(paintSwatches, id: \.hex) { item in
                                let selected = draft.paintHex == item.hex
                                Button {
                                    draft.paintHex = item.hex
                                    if item.hex.isEmpty {
                                        draft.paintFinish = .original
                                    } else if draft.paintFinish == .original {
                                        draft.paintFinish = .metallic
                                    }
                                    commit(for: vehicle.vinNo)
                                } label: {
                                    VStack(spacing: 6) {
                                        Circle()
                                            .fill(item.hex.isEmpty ? AnyShapeStyle(AngularGradient(colors: [.gray, .white, .orange, .blue, .gray], center: .center)) : AnyShapeStyle(Color(hexString: item.hex)))
                                            .frame(width: 34, height: 34)
                                            .overlay(
                                                Circle().stroke(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 3 : 1)
                                            )
                                        Text(item.name)
                                            .font(.caption2)
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? Color.accentColor : Color.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    Section("自定义 2D 车辆立绘") {
                        PhotosPicker(selection: $pickedPhotoItem, matching: .images) {
                            Label("从相册选择透明 PNG / 车辆照片", systemImage: "photo.on.rectangle.angled")
                        }
                        if !draft.localImageFilename.isEmpty {
                            Button(role: .destructive) {
                                draft.localImageFilename = ""
                                commit(for: vehicle.vinNo)
                            } label: {
                                Label("恢复官方默认 2D 车图", systemImage: "arrow.counterclockwise")
                            }
                        }
                    }
                }
            } else {
                Text("请先登录并选择车辆").foregroundStyle(Color.secondary)
            }
        }
        .navigationTitle("3D 车模与车漆涂装")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let v = appState.selectedVehicle {
                draft = appState.artworkPreference(for: v.vinNo)
            }
        }
        .task {
            // 延后 240ms 再初始化 WKWebView 3D 展台，避免设置页 push 动画首帧掉帧
            try? await Task.sleep(nanoseconds: 240_000_000)
            stageMounted = true
            isLoadingCatalog = true
            repoCatalog = await Vehicle3DAssetManager.fetchRepoCatalog(is3D: true)
            isLoadingCatalog = false
        }
        .onChange(of: draft.mode) { _, _ in
            if let v = appState.selectedVehicle { commit(for: v.vinNo) }
        }
        .onChange(of: draft.paintFinish) { _, _ in
            if let v = appState.selectedVehicle { commit(for: v.vinNo) }
        }
        .onChange(of: pickedPhotoItem) { _, item in
            guard let item, let v = appState.selectedVehicle else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data),
                   let png = img.pngData(),
                   let dir = try? Vehicle3DAssetManager.customArtDirectory() {
                    let fname = "art-\(v.vinSuffix)-\(Int(Date().timeIntervalSince1970)).png"
                    try? png.write(to: dir.appendingPathComponent(fname), options: .atomic)
                    draft.localImageFilename = fname
                    commit(for: v.vinNo)
                }
            }
        }
        .fileImporter(
            isPresented: $showGlbImporter,
            allowedContentTypes: [UTType(filenameExtension: "glb") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first, let v = appState.selectedVehicle else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url),
               data.prefix(4) == Data([0x67, 0x6C, 0x54, 0x46]),
               let dir = try? Vehicle3DAssetManager.customArtDirectory() {
                let fname = "custom-\(v.vinSuffix).glb"
                try? data.write(to: dir.appendingPathComponent(fname), options: .atomic)
                draft.localGlbFilename = fname
                draft.mode = .model3D
                commit(for: v.vinNo)
                appState.showToast("本地 3D 车模已导入")
            } else {
                appState.showToast("所选文件不是有效的二进制 GLB 模型")
            }
        }
    }

    private func commit(for vin: String) {
        appState.saveArtworkPreference(draft, for: vin)
    }
}

extension Color {
    init(hexString: String) {
        let hex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
