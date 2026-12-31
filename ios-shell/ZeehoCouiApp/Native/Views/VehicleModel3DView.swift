import CryptoKit
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - 1. GLB 冗余节点清洗器（1:1 复刻 Z-Link GLBNodeStripper：摘除悬浮充电口盖与灯点脏节点）

private enum GLBNodeStripper {
    static let stripNames = ["C-Plug", "C-Plug2", "C-LightPoint"]

    private static let magic: UInt32 = 0x46546C67 // "glTF"
    private static let jsonChunk: UInt32 = 0x4E4F534A // "JSON"
    private static let binChunk: UInt32 = 0x004E4942 // "BIN\0"

    static func strip(_ input: Data, names: [String] = stripNames) -> Data {
        guard input.count >= 20, !names.isEmpty else { return input }

        let bytes = [UInt8](input)
        func u32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }
        guard u32(0) == magic else { return input }

        var jsonData: Data?
        var binData = Data()
        var offset = 12
        while offset + 8 <= bytes.count {
            let len = Int(u32(offset))
            let type = u32(offset + 4)
            guard len > 0, offset + 8 + len <= bytes.count else { break }
            let chunk = Data(bytes[(offset + 8)..<(offset + 8 + len)])
            if type == jsonChunk { jsonData = chunk }
            if type == binChunk { binData = chunk }
            offset += 8 + len
        }
        guard let jsonData,
              var root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let nodes = root["nodes"] as? [[String: Any]],
              !nodes.isEmpty else {
            return input
        }

        let targets = Set(names)
        var remove = Set<Int>()
        for (i, node) in nodes.enumerated() {
            if let name = node["name"] as? String, targets.contains(name) {
                remove.insert(i)
            }
        }
        var changed = true
        while changed {
            changed = false
            for i in remove {
                if let kids = nodes[i]["children"] as? [Int] {
                    for k in kids where remove.insert(k).inserted {
                        changed = true
                    }
                }
            }
        }
        guard !remove.isEmpty else { return input }

        var oldToNew: [Int: Int] = [:]
        var kept: [[String: Any]] = []
        for (i, node) in nodes.enumerated() where !remove.contains(i) {
            oldToNew[i] = kept.count
            kept.append(node)
        }

        func remap(_ src: [Any]?) -> [Int] {
            guard let src else { return [] }
            var out: [Int] = []
            for value in src {
                guard let v = value as? Int, !remove.contains(v), let n = oldToNew[v] else { continue }
                out.append(n)
            }
            return out
        }

        for i in kept.indices {
            if kept[i]["children"] != nil {
                kept[i]["children"] = remap(kept[i]["children"] as? [Any])
            }
        }
        root["nodes"] = kept

        if var scenes = root["scenes"] as? [[String: Any]] {
            for i in scenes.indices {
                if scenes[i]["nodes"] != nil {
                    scenes[i]["nodes"] = remap(scenes[i]["nodes"] as? [Any])
                }
            }
            root["scenes"] = scenes
        }

        if let anims = root["animations"] as? [[String: Any]] {
            var newAnims: [[String: Any]] = []
            for anim in anims {
                var m = anim
                var channels: [[String: Any]] = []
                if let raw = m["channels"] as? [[String: Any]] {
                    for c in raw {
                        var cm = c
                        if var tgt = cm["target"] as? [String: Any], let node = tgt["node"] as? Int {
                            if remove.contains(node) { continue }
                            guard let nn = oldToNew[node] else { continue }
                            tgt["node"] = nn
                            cm["target"] = tgt
                        }
                        channels.append(cm)
                    }
                }
                if !channels.isEmpty {
                    m["channels"] = channels
                    newAnims.append(m)
                }
            }
            root["animations"] = newAnims
        }

        if let skins = root["skins"] as? [[String: Any]] {
            var newSkins: [[String: Any]] = []
            var dropped = Set<Int>()
            for (i, skin) in skins.enumerated() {
                var m = skin
                if m["joints"] != nil {
                    m["joints"] = remap(m["joints"] as? [Any])
                }
                if let skel = m["skeleton"] as? Int {
                    if remove.contains(skel) {
                        m.removeValue(forKey: "skeleton")
                    } else if let n = oldToNew[skel] {
                        m["skeleton"] = n
                    }
                }
                if let joints = m["joints"] as? [Int], joints.isEmpty {
                    dropped.insert(i)
                    continue
                }
                newSkins.append(m)
            }
            root["skins"] = newSkins
            if !dropped.isEmpty {
                for i in kept.indices {
                    if let s = kept[i]["skin"] as? Int, dropped.contains(s) {
                        kept[i].removeValue(forKey: "skin")
                    }
                }
                root["nodes"] = kept
            }
        }

        guard let newJSON = try? JSONSerialization.data(withJSONObject: root, options: []) else {
            return input
        }
        return pack(json: newJSON, bin: binData)
    }

    private static func pack(json: Data, bin: Data) -> Data {
        let jPad = (4 - (json.count % 4)) % 4
        var jChunk = json
        jChunk.append(contentsOf: Array(repeating: UInt8(0x20), count: jPad))

        let bPad = (4 - (bin.count % 4)) % 4
        var bChunk = bin
        bChunk.append(contentsOf: Array(repeating: UInt8(0), count: bPad))

        let total = 12 + 8 + jChunk.count + 8 + bChunk.count
        var out = Data(capacity: total)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        appendU32(magic)
        appendU32(2)
        appendU32(UInt32(total))
        appendU32(UInt32(jChunk.count))
        appendU32(jsonChunk)
        out.append(jChunk)
        appendU32(UInt32(bChunk.count))
        appendU32(binChunk)
        out.append(bChunk)
        return out
    }
}

// MARK: - 2. AE3 Pro 专属 3D 车模资源管理器（去除其余全部车型，仅保留 AE3 Pro 官方 GLB 与节点清洗缓存）

enum Vehicle3DAssetManager {
    static let customScheme = "jhmodel"
    static let messageHandlerName = "orbit"

    /// 唯一保留的 AE3 Pro 3D 车模条目
    struct RepoModelEntry: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let file: String
        let origin: String
        let note: String

        var candidateURLs: [String] {
            let encodedFile = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file
            var list: [String] = []
            if origin.lowercased().hasPrefix("https://") { list.append(origin) }
            list.append("https://cdn.jsdelivr.net/gh/lswlc33/zeeho-3d-models@main/models/pic3d/\(encodedFile)")
            list.append("https://lswlc33.github.io/zeeho-3d-models/models/pic3d/\(encodedFile)")
            list.append("https://raw.githubusercontent.com/lswlc33/zeeho-3d-models/main/models/pic3d/\(encodedFile)")
            return list
        }
    }

    static let ae3ProOfficialEntry = RepoModelEntry(
        id: "ae3pro-zh1300dt-6",
        name: "AE3 Pro 官方 3D 车模",
        file: "AE3-Pro-ZH1300DT-6.glb",
        origin: "https://oss-cfmoto.zeehoev.com/uploads/zeeho-client-pc/model3d/1787569458862.glb",
        note: "ZH1300DT-6 · Z-Link 同款影棚光效"
    )

    static let ae3ProOfficial2DURL = "https://oss-cfmoto.zeehoev.com/uploads/zeeho-client-pc/media/1776758716914.png"

    static func customArtDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = appSupport.appendingPathComponent("native-vehicle-art-v1", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func strippedModelsDirectory() throws -> URL {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = caches.appendingPathComponent("zlink-ae3pro-glb-v3", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 严格只返回 AE3 Pro 车模（所有其他车型与第三方玩偶已彻底移除）
    static func ae3ProOnlyCatalog() -> [RepoModelEntry] {
        [ae3ProOfficialEntry]
    }

    /// 准备经 GLBNodeStripper 清洗后的 AE3 Pro 本地 GLB 文件 URL（优先命中缓存，秒开不重下）
    static func resolveCleanedAe3ProGLB(
        preference: VehicleArtworkPreference,
        official3dURL: String?
    ) async throws -> URL {
        let dir = try strippedModelsDirectory()

        // 1. 用户自行导入的本地 .glb（同样自动做节点清洗）
        if !preference.localGlbFilename.isEmpty,
           let artDir = try? customArtDirectory() {
            let src = artDir.appendingPathComponent(preference.localGlbFilename)
            if FileManager.default.fileExists(atPath: src.path),
               let raw = try? Data(contentsOf: src),
               raw.count > 512,
               raw.prefix(4) == Data([0x67, 0x6C, 0x54, 0x46]) {
                let dst = dir.appendingPathComponent("local-\(preference.localGlbFilename)-s2.glb")
                if !FileManager.default.fileExists(atPath: dst.path) {
                    let cleaned = GLBNodeStripper.strip(raw)
                    try cleaned.write(to: dst, options: .atomic)
                }
                return dst
            }
        }

        // 2. 仅保留 AE3 Pro 官方 GLB 候选链路（优先云端下发官方 3D，其次直连极核 OSS 与三路镜像）
        var urlsToTry: [String] = []
        if let official = official3dURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           official.lowercased().hasPrefix("https://"),
           official.lowercased().contains(".glb") {
            urlsToTry.append(official)
        }
        for u in ae3ProOfficialEntry.candidateURLs where !urlsToTry.contains(u) {
            urlsToTry.append(u)
        }

        // 先检查是否已有任一地址对应的已清洗本地缓存（秒出模型，零等待）
        for rawURL in urlsToTry {
            let hash = SHA256.hash(data: Data(rawURL.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            let dst = dir.appendingPathComponent("ae3pro-\(hash)-s2.glb")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: dst.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 1024 {
                return dst
            }
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 120
        let session = URLSession(configuration: cfg)

        for rawURL in urlsToTry {
            let hash = SHA256.hash(data: Data(rawURL.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            let dst = dir.appendingPathComponent("ae3pro-\(hash)-s2.glb")
            guard let url = URL(string: rawURL) else { continue }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count > 1024,
                      data.prefix(4) == Data([0x67, 0x6C, 0x54, 0x46]) else {
                    continue
                }
                let cleaned = GLBNodeStripper.strip(data)
                try cleaned.write(to: dst, options: .atomic)
                DiagnosticsStore.log("3D", "AE3 Pro 3D 车模清洗并缓存完成（\(cleaned.count / 1024) KB）", level: .ok)
                return dst
            } catch {
                continue
            }
        }
        throw NSError(domain: "Vehicle3D", code: -1, userInfo: [NSLocalizedDescriptionKey: "AE3 Pro 3D 车模下载暂不可用"])
    }
}

// MARK: - 3. Z-Link 同款 Three.js 离线引擎资源库与内存 Scheme 服务（零磁盘临时文件、零跨域）

private final class ZLinkThreeBundleStore {
    static let shared = ZLinkThreeBundleStore()

    let threeData: Data?
    let gltfLoaderData: Data?
    let orbitControlsData: Data?
    let roomEnvironmentData: Data?
    let bufferUtilsData: Data?

    var isReady: Bool {
        threeData != nil && gltfLoaderData != nil && orbitControlsData != nil && roomEnvironmentData != nil
    }

    private init() {
        func load(_ filename: String) -> Data? {
            let candidates: [URL?] = [
                Bundle.main.resourceURL?.appendingPathComponent("vehicle-viewer/three/\(filename)"),
                Bundle.main.resourceURL?.appendingPathComponent("Resources/vehicle-viewer/three/\(filename)"),
                Bundle.main.url(
                    forResource: (filename as NSString).deletingPathExtension,
                    withExtension: (filename as NSString).pathExtension,
                    subdirectory: "vehicle-viewer/three"
                ),
            ]
            for url in candidates.compactMap({ $0 }) {
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    return data
                }
            }
            return nil
        }

        threeData = load("three.module.min.js")
        gltfLoaderData = load("GLTFLoader.js")
        orbitControlsData = load("OrbitControls.js")
        roomEnvironmentData = load("RoomEnvironment.js")
        bufferUtilsData = load("BufferGeometryUtils.js")
    }

    /// 1:1 复刻 Z-Link (ZEENO-1.0.33) Three.js 影棚渲染器：
    /// ACESFilmic 电影级色调映射 + RoomEnvironment 金属漆反射 + 26° 黄金长焦镜头 + 3x 视网膜高清 + 按需渲染 0% 空闲耗电
    /// 支持实时座垫开合动画 (jhSetSeat)、深色大灯/尾灯/光锥联动 (jhSetLights)、车身改色 (jhApplyPaint)、双击平滑复位 (jhResetOrbit)
    static func studioHTML(
        interactive: Bool,
        autoRotate: Bool,
        initPaintHex: String,
        initPaintFinish: String
    ) -> String {
        let escapedHex = jsEscape(initPaintHex)
        let escapedFin = jsEscape(initPaintFinish.isEmpty ? "original" : initPaintFinish)
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <script type="importmap">
        {"imports": {"three": "./three.module.min.js"}}
        </script>
        <style>
          html, body {
            margin: 0; padding: 0; width: 100%; height: 100%;
            background: transparent; overflow: hidden;
            touch-action: none; -webkit-user-select: none;
          }
          #viewer { width: 100%; height: 100%; }
          #viewer canvas { display: block; touch-action: none; }
        </style>
        </head>
        <body>
        <div id="viewer"></div>
        <script type="module">
        import * as THREE from 'three';
        import { GLTFLoader } from './GLTFLoader.js';
        import { OrbitControls } from './OrbitControls.js';
        import { RoomEnvironment } from './RoomEnvironment.js';

        const INTERACTIVE = \(interactive ? "true" : "false");
        const AUTO_ROTATE = \(autoRotate ? "true" : "false");
        const host = document.getElementById('viewer');
        const scene = new THREE.Scene();
        scene.background = null;

        const renderer = new THREE.WebGLRenderer({ antialias: true, alpha: true, powerPreference: 'high-performance' });
        renderer.setClearColor(0x000000, 0);
        renderer.toneMapping = THREE.ACESFilmicToneMapping;
        renderer.toneMappingExposure = 1.06;
        renderer.outputColorSpace = THREE.SRGBColorSpace;
        host.appendChild(renderer.domElement);

        // Z-Link 影棚环境反射（RoomEnvironment）+ 双主灯，金属车漆高光细腻通透
        const pmrem = new THREE.PMREMGenerator(renderer);
        scene.environment = pmrem.fromScene(new RoomEnvironment(), 0.04).texture;
        pmrem.dispose();
        const hemi = new THREE.HemisphereLight(0xffffff, 0x555555, 1.6);
        scene.add(hemi);
        const sun = new THREE.DirectionalLight(0xffffff, 1.6);
        sun.position.set(5, 8, 5);
        scene.add(sun);

        // Z-Link 黄金 26° 影棚长焦视角（消除广角畸变，整车比例修长挺拔）
        const DEFAULT_POS = new THREE.Vector3(-1.35, 0.96, 4.10);
        const DEFAULT_TARGET = new THREE.Vector3(0.02, 0.80, 0);
        const camera = new THREE.PerspectiveCamera(26, 1, 0.1, 100);
        camera.position.copy(DEFAULT_POS);

        const controls = new OrbitControls(camera, renderer.domElement);
        controls.target.copy(DEFAULT_TARGET);
        controls.enableDamping = true;
        controls.dampingFactor = 0.08;
        controls.enablePan = false;
        controls.enableRotate = INTERACTIVE;
        controls.enableZoom = INTERACTIVE;
        const D2R = Math.PI / 180;
        controls.minPolarAngle = 66 * D2R;
        controls.maxPolarAngle = 96 * D2R;
        controls.minDistance = INTERACTIVE ? 2.5 : 3.9;
        controls.maxDistance = INTERACTIVE ? 6.4 : 4.7;
        controls.autoRotate = AUTO_ROTATE;
        controls.autoRotateSpeed = 2.0;

        function post(msg) {
          try {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Vehicle3DAssetManager.messageHandlerName)) {
              window.webkit.messageHandlers.\(Vehicle3DAssetManager.messageHandlerName).postMessage(msg);
            }
          } catch (e) {}
        }

        let needsRender = true;
        controls.addEventListener('change', () => { needsRender = true; });
        controls.addEventListener('start', () => { if (INTERACTIVE) post({ rotated: true }); });

        function resize() {
          const w = host.clientWidth || window.innerWidth || 1;
          const h = host.clientHeight || window.innerHeight || 1;
          renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 3));
          renderer.setSize(w, h);
          camera.aspect = w / h;
          camera.updateProjectionMatrix();
          needsRender = true;
        }
        window.addEventListener('resize', resize);
        if (window.ResizeObserver) new ResizeObserver(resize).observe(host);
        resize();

        // ---------- 座垫铰链动画（0.6s 缓动开合 55°） ----------
        const OPEN_ANGLE = 55 * D2R;
        let pivot = null;
        let seatAnim = null;
        let seatTarget = false;

        function findSeatNode(root) {
          const exact = root.getObjectByName('FR-Seat-T') || root.getObjectByName('SEAT-Seat-T');
          if (exact) return exact;
          let best = null, bestVol = 0;
          root.traverse((o) => {
            const n = String(o.name || '');
            if (!/seat/i.test(n)) return;
            if (/tex|texture|material|mat$|light/i.test(n)) return;
            const box = new THREE.Box3().setFromObject(o);
            if (box.isEmpty()) return;
            const sz = box.getSize(new THREE.Vector3());
            const vol = sz.x * sz.y * sz.z;
            if (vol > bestVol) { bestVol = vol; best = o; }
          });
          return best;
        }

        function extractSubGeometry(srcGeom, triIndices) {
          const out = new THREE.BufferGeometry();
          const oldToNew = new Map();
          const newIndices = [];
          const keptOld = [];
          for (let i = 0; i < triIndices.length; i++) {
            const oldIdx = triIndices[i];
            let mapped = oldToNew.get(oldIdx);
            if (mapped === undefined) {
              mapped = keptOld.length;
              oldToNew.set(oldIdx, mapped);
              keptOld.push(oldIdx);
            }
            newIndices.push(mapped);
          }
          const attrNames = Object.keys(srcGeom.attributes || {});
          for (const key of attrNames) {
            const attr = srcGeom.attributes[key];
            if (!attr || !attr.array) continue;
            const itemSize = attr.itemSize || 3;
            const TypedArr = attr.array.constructor;
            const buf = new TypedArr(keptOld.length * itemSize);
            for (let i = 0; i < keptOld.length; i++) {
              const srcBase = keptOld[i] * itemSize;
              const dstBase = i * itemSize;
              for (let k = 0; k < itemSize; k++) {
                buf[dstBase + k] = attr.array[srcBase + k];
              }
            }
            out.setAttribute(key, new THREE.BufferAttribute(buf, itemSize, attr.normalized));
          }
          out.setIndex(newIndices);
          out.computeBoundingBox();
          out.computeBoundingSphere();
          return out;
        }

        function splitAe3ProSeatFromPlate(root) {
          const plate = root.getObjectByName('FR-Plate-T');
          if (!plate || !plate.isMesh || !plate.geometry || !plate.parent) return null;
          const geom = plate.geometry;
          const pos = geom.attributes && geom.attributes.position;
          const idx = geom.getIndex();
          if (!pos || !idx) return null;
          const seatIdx = [];
          const restIdx = [];
          for (let i = 0; i < idx.count; i += 3) {
            const a = idx.getX(i), b = idx.getX(i + 1), c = idx.getX(i + 2);
            const cx = (pos.getX(a) + pos.getX(b) + pos.getX(c)) / 3;
            const cy = (pos.getY(a) + pos.getY(b) + pos.getY(c)) / 3;
            if (cy > 0.45 && cx < 0.85) {
              seatIdx.push(a, b, c);
            } else {
              restIdx.push(a, b, c);
            }
          }
          if (seatIdx.length < 30 || restIdx.length === 0) return null;
          const seatGeom = extractSubGeometry(geom, seatIdx);
          const restGeom = extractSubGeometry(geom, restIdx);
          plate.geometry = restGeom;
          const seatMesh = new THREE.Mesh(seatGeom, plate.material);
          seatMesh.name = 'AE3Pro-Seat-Split';
          seatMesh.position.copy(plate.position);
          seatMesh.quaternion.copy(plate.quaternion);
          seatMesh.scale.copy(plate.scale);
          plate.parent.add(seatMesh);
          return seatMesh;
        }

        function setupSeat(root) {
          let node = findSeatNode(root);
          if (!node) {
            node = splitAe3ProSeatFromPlate(root);
          }
          if (!node) return;
          const seat = (node.name === 'SEAT-Seat-T' && node.parent) ? node.parent : node;
          seat.updateWorldMatrix(true, false);
          const box = new THREE.Box3().setFromObject(seat);
          const hingeWorld = new THREE.Vector3(box.min.x, box.min.y, (box.min.z + box.max.z) / 2);
          pivot = new THREE.Object3D();
          pivot.name = 'SeatPivot';
          const parent = seat.parent;
          if (!parent) return;
          pivot.position.copy(parent.worldToLocal(hingeWorld.clone()));
          parent.add(pivot);
          parent.remove(seat);
          pivot.add(seat);
          seat.position.sub(pivot.position);
        }

        function applySeat(progress) {
          if (!pivot) return;
          const t = Math.min(Math.max(progress, 0), 1);
          const e = t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
          pivot.rotation.z = OPEN_ANGLE * e;
          needsRender = true;
        }

        function driveSeat(want) {
          if (!pivot) return;
          const from = pivot.rotation.z / OPEN_ANGLE;
          if ((from > 0.05) === want && !seatAnim) return;
          seatAnim = { from: from, target: want ? 1 : 0, t: 0 };
          needsRender = true;
        }

        window.jhSetSeat = (open) => {
          seatTarget = !!open;
          if (!pivot) return;
          driveSeat(seatTarget);
          if (pausedBox.value) {
            applySeat(seatTarget ? 1 : 0);
            seatAnim = null;
            renderer.render(scene, camera);
          }
        };

        // ---------- 全车灯 + 柔和近远光锥（仅匹配真实灯节点，绝不误染刹车盘） ----------
        function lampSpec(nodeName) {
          const n = String(nodeName || '').toLowerCase().replace(/[^a-z0-9]/g, '');
          if (!n) return null;
          if (n.charAt(0) !== 'l' && n.charAt(0) !== 'k') return null;
          if (n.indexOf('flange') >= 0 || n.indexOf('turn') >= 0) return null;
          if (n.indexOf('lightbar') >= 0) return [0xfff2d0, 10];
          if (n.indexOf('brakelight') >= 0) return [0xff1a00, 14];
          if (n.indexOf('taillight') >= 0 || n === 'klight') return [0xff1a00, 8];
          if (n.indexOf('highbeam') >= 0) return [0xffffff, 14];
          if (n.indexOf('lowbeam') >= 0) return [0xfff2d0, 10];
          return null;
        }

        const NEAR_DIR = new THREE.Vector3(-1, -0.22, 0);
        const FAR_DIR  = new THREE.Vector3(-1, -0.08, 0);
        let beamGroup = null;
        let beamOrigin = null;
        const beams = {};
        let beamSpot = null;

        function makeBeamCone() {
          const g = new THREE.ConeGeometry(1, 1, 32, 1, true);
          g.translate(0, -0.5, 0);
          const m = new THREE.MeshBasicMaterial({
            color: 0xfff2d0, transparent: true, opacity: 0.18,
            blending: THREE.NormalBlending, side: THREE.DoubleSide, depthWrite: false
          });
          return new THREE.Mesh(g, m);
        }

        function aimBeam(cone, from, dir, len, radius) {
          cone.scale.set(radius, len, radius);
          cone.position.copy(from);
          cone.quaternion.setFromUnitVectors(new THREE.Vector3(0, -1, 0), dir.clone().normalize());
        }

        function buildBeam(root) {
          const lampNode = root.getObjectByName('L-HighBeam') || root.getObjectByName('L-LowBeam');
          if (!lampNode) return;
          root.updateMatrixWorld(true);
          beamOrigin = new THREE.Box3().setFromObject(lampNode).getCenter(new THREE.Vector3());
          if (beamGroup) {
            applyBeam();
            return;
          }
          beamGroup = new THREE.Group();
          beamGroup.name = 'HeadBeamFX';
          beams.near = makeBeamCone();
          beams.far = makeBeamCone();
          beamGroup.add(beams.near, beams.far);
          beamSpot = new THREE.SpotLight(0xfff2d0, 0, 12, 0.4, 0.5, 1.4);
          beamSpot.visible = false;
          beamGroup.add(beamSpot, beamSpot.target);
          beamGroup.visible = false;
          scene.add(beamGroup);
        }

        const lampMats = [];
        let lightsState = false;

        function applyBeam() {
          needsRender = true;
          if (!beamGroup || !beamOrigin) return;
          beamGroup.visible = lightsState;
          if (!lightsState) return;
          aimBeam(beams.near, beamOrigin, NEAR_DIR, 2.8, 0.52);
          beams.near.visible = true;
          aimBeam(beams.far, beamOrigin, FAR_DIR, 5.5, 0.70);
          beams.far.visible = true;
          beamSpot.color.setHex(0xffffff);
          beamSpot.angle = 0.32;
          beamSpot.distance = 14;
          beamSpot.intensity = 240;
          beamSpot.visible = true;
          beamSpot.position.copy(beamOrigin);
          beamSpot.target.position.copy(beamOrigin.clone().add(FAR_DIR.clone().multiplyScalar(12)));
          beamSpot.target.updateMatrixWorld();
        }

        function applyLights(on) {
          for (const m of lampMats) {
            if (on) {
              m.emissive.setHex(m.userData.onColor);
              m.emissiveIntensity = m.userData.onInt;
            } else {
              m.emissive.setHex(0x000000);
              m.emissiveIntensity = 0;
            }
          }
          applyBeam();
        }

        window.jhSetLights = (on) => {
          lightsState = !!on;
          applyLights(lightsState);
          if (pausedBox.value) {
            renderer.render(scene, camera);
          }
        };

        // ---------- 车身烤漆改色（严格锁定 K-Paint / A-Paint 车身烤漆材质，绝不误染座垫/装饰条，并在暂停态立刻补渲一帧） ----------
        let pendingPaint = { color: '\(escapedHex)', finish: '\(escapedFin)' };
        let bodyMaterials = [];

        function isExplicitPaintMaterial(mat, nodeName) {
          const n = (((mat && mat.name) || '') + ' ' + (nodeName || '')).toLowerCase();
          return /(^|[-_\\s])(k-?paint|a-?paint|carpaint|bodypaint|paint)([-_\\s]|$)/.test(n);
        }

        function isFallbackBodyMaterial(mat, nodeName) {
          const n = (((mat && mat.name) || '') + ' ' + (nodeName || '')).toLowerCase();
          if (/tire|tyre|wheel|rim|glass|window|lamp|light|led|chrome|seat|saddle|plate|trim|reflector|shadow|hole|tex|metal|abs|rubber|brake|flange|disc|screen|dash|meter|logo|badge|bolt|screw|spring|shock|mirror|chain|belt|cable|hose|wire|stand|pedal|grip|handle|black|dark|carbon|caliper|fork/.test(n)) {
            return false;
          }
          if (/body|paint|shell|fairing|carpaint|panel|cover|fender|hood|tank|side|front|rear|main|color|coat|white/.test(n)) {
            return true;
          }
          if (mat.transparent && mat.opacity < 0.95) return false;
          if (mat.color) {
            const c = mat.color;
            if (c.r < 0.08 && c.g < 0.08 && c.b < 0.08) return false;
          }
          return true;
        }

        window.jhApplyPaint = (hex, fin) => {
          pendingPaint = { color: (hex || '').trim(), finish: (fin || 'original').trim() };
          if (bodyMaterials.length === 0) return;
          const clean = pendingPaint.color.replace(/^#/, '');
          const validHex = /^[0-9a-fA-F]{6}$/.test(clean);
          const finMode = pendingPaint.finish;
          for (const rec of bodyMaterials) {
            const m = rec.mat;
            if (!validHex) {
              m.color.copy(rec.origColor);
              if (typeof m.metalness === 'number') m.metalness = rec.origMetalness;
              if (typeof m.roughness === 'number') m.roughness = rec.origRoughness;
            } else {
              m.color.set('#' + clean);
              if (finMode === 'original') {
                if (typeof m.metalness === 'number') m.metalness = rec.origMetalness;
                if (typeof m.roughness === 'number') m.roughness = rec.origRoughness;
              } else {
                if (typeof m.metalness === 'number') {
                  m.metalness = finMode === 'metallic' ? 0.72 : (finMode === 'matte' ? 0.14 : 0.30);
                }
                if (typeof m.roughness === 'number') {
                  m.roughness = finMode === 'matte' ? 0.66 : (finMode === 'metallic' ? 0.22 : 0.16);
                }
              }
            }
            m.needsUpdate = true;
          }
          needsRender = true;
          if (pausedBox.value) {
            renderer.render(scene, camera);
          }
        };

        // ---------- 加载清洗后的 AE3 Pro GLB ----------
        new GLTFLoader().load('model.glb', (gltf) => {
          scene.add(gltf.scene);
          setupSeat(gltf.scene);
          if (pivot && ((pivot.rotation.z / OPEN_ANGLE) > 0.05) !== seatTarget) {
            driveSeat(seatTarget);
          }

          const explicitBody = [];
          const fallbackBody = [];
          const seenExplicit = new Set();
          const seenFallback = new Set();
          gltf.scene.traverse((o) => {
            if (!o.isMesh) return;
            const isArray = Array.isArray(o.material);
            const list = isArray ? o.material : [o.material];
            let replaced = false;
            const processed = [];
            for (const mat of list) {
              if (!mat) { processed.push(mat); continue; }
              const spec = lampSpec(o.name);
              if (spec) {
                let m = mat;
                if (!m.emissive) {
                  const std = new THREE.MeshStandardMaterial({
                    color: m.color ? m.color.getHex() : 0xffffff,
                    map: m.map || null,
                    transparent: !!m.transparent,
                    opacity: m.opacity != null ? m.opacity : 1,
                    side: m.side
                  });
                  std.name = m.name || '';
                  m = std;
                  replaced = true;
                }
                if (lampMats.indexOf(m) < 0) {
                  m.toneMapped = false;
                  m.userData.onColor = spec[0];
                  m.userData.onInt = spec[1];
                  m.emissive.setHex(0x000000);
                  m.emissiveIntensity = 0;
                  lampMats.push(m);
                }
                processed.push(m);
              } else {
                if (mat.color) {
                  if (isExplicitPaintMaterial(mat, o.name) && !seenExplicit.has(mat)) {
                    seenExplicit.add(mat);
                    explicitBody.push({
                      mat: mat,
                      origColor: mat.color.clone(),
                      origMetalness: typeof mat.metalness === 'number' ? mat.metalness : 0.25,
                      origRoughness: typeof mat.roughness === 'number' ? mat.roughness : 0.35
                    });
                  } else if (isFallbackBodyMaterial(mat, o.name) && !seenFallback.has(mat)) {
                    seenFallback.add(mat);
                    fallbackBody.push({
                      mat: mat,
                      origColor: mat.color.clone(),
                      origMetalness: typeof mat.metalness === 'number' ? mat.metalness : 0.25,
                      origRoughness: typeof mat.roughness === 'number' ? mat.roughness : 0.35
                    });
                  }
                }
                processed.push(mat);
              }
            }
            if (replaced) o.material = isArray ? processed : processed[0];
          });

          bodyMaterials = explicitBody.length > 0 ? explicitBody : fallbackBody;
          if (lampMats.length > 0) applyLights(lightsState);
          if (pendingPaint.color) window.jhApplyPaint(pendingPaint.color, pendingPaint.finish);

          // 居中包围盒至 (0.02, 0.74, 0)（Z-Link 原版黄金落位，保证后视镜与轮胎均不贴边裁剪）
          const box = new THREE.Box3().setFromObject(gltf.scene);
          const center = box.getCenter(new THREE.Vector3());
          gltf.scene.position.x += 0.02 - center.x;
          gltf.scene.position.z += 0 - center.z;
          gltf.scene.position.y += 0.74 - center.y;

          buildBeam(gltf.scene);
          needsRender = true;
          readyPending = true;
        }, undefined, () => {
          post({ error: true });
        });

        // ---------- 按需主循环（静止时 0 帧渲染，零 GPU/电量浪费，推页滑入零卡顿） ----------
        const pausedBox = { value: false };
        let readyPending = false;
        window.jhSetPaused = (p) => {
          pausedBox.value = !!p;
          if (!pausedBox.value) needsRender = true;
        };
        const clock = new THREE.Clock();
        function loop() {
          requestAnimationFrame(loop);
          const dt = clock.getDelta();
          if (pausedBox.value) return;
          controls.update();
          if (seatAnim) {
            seatAnim.t += dt / 0.6;
            const done = seatAnim.t >= 1;
            const raw = done ? seatAnim.target : seatAnim.from + (seatAnim.target - seatAnim.from) * seatAnim.t;
            applySeat(raw);
            if (done) seatAnim = null;
          }
          if (needsRender) {
            renderer.render(scene, camera);
            if (readyPending) { readyPending = false; post({ ready: true }); }
            needsRender = controls.autoRotate;
          }
        }
        loop();

        // ---------- 平滑 680ms 相机复位 ----------
        let resetFrame = 0;
        window.jhResetOrbit = () => {
          if (resetFrame) cancelAnimationFrame(resetFrame);
          const startPos = camera.position.clone();
          const startTarget = controls.target.clone();
          const t0 = performance.now();
          const dur = 680;
          const tick = (now) => {
            const t = Math.min(1, (now - t0) / dur);
            const e = 1 - Math.pow(1 - t, 3);
            camera.position.lerpVectors(startPos, DEFAULT_POS, e);
            controls.target.lerpVectors(startTarget, DEFAULT_TARGET, e);
            needsRender = true;
            if (t < 1) { resetFrame = requestAnimationFrame(tick); return; }
            resetFrame = 0;
            camera.position.copy(DEFAULT_POS);
            controls.target.copy(DEFAULT_TARGET);
            post({ rotated: false });
          };
          resetFrame = requestAnimationFrame(tick);
        };
        </script>
        </body>
        </html>
        """
    }

    private static func jsEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
    }
}

private final class ZLinkModelSchemeHandler: NSObject, WKURLSchemeHandler {
    private let lock = NSLock()
    private var files: [String: (data: Data, mime: String)] = [:]
    private var activeTaskIDs = Set<ObjectIdentifier>()

    func replace(glb: Data) {
        let store = ZLinkThreeBundleStore.shared
        lock.lock()
        files["/model.glb"] = (glb, "model/gltf-binary")
        files["/index.html"] = (Data(), "text/html")
        if let d = store.threeData { files["/three.module.min.js"] = (d, "text/javascript; charset=utf-8") }
        if let d = store.gltfLoaderData { files["/GLTFLoader.js"] = (d, "text/javascript; charset=utf-8") }
        if let d = store.orbitControlsData { files["/OrbitControls.js"] = (d, "text/javascript; charset=utf-8") }
        if let d = store.roomEnvironmentData { files["/RoomEnvironment.js"] = (d, "text/javascript; charset=utf-8") }
        if let d = store.bufferUtilsData { files["/BufferGeometryUtils.js"] = (d, "text/javascript; charset=utf-8") }
        lock.unlock()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let tid = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        activeTaskIDs.insert(tid)
        let path = urlSchemeTask.request.url?.path ?? ""
        let entry = files[path]
        lock.unlock()

        func consumeActive() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return activeTaskIDs.remove(tid) != nil
        }

        guard let url = urlSchemeTask.request.url, let entry else {
            if consumeActive() {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            }
            return
        }
        let headers = [
            "Content-Type": entry.mime,
            "Content-Length": "\(entry.data.count)",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache",
        ]
        guard consumeActive() else { return }
        if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(entry.data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(URLError(.badServerResponse))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        lock.lock()
        activeTaskIDs.remove(ObjectIdentifier(urlSchemeTask))
        lock.unlock()
    }
}

/// 同 VIN 复用 Three.js WKWebView 池（切页/返回瞬间保留已渲染好的 AE3 Pro 3D 画面，不重解析 GLB）
@MainActor
private enum ZLinkThreeViewerPool {
    struct Entry {
        let webView: WKWebView
        let scheme: ZLinkModelSchemeHandler
        var file: URL?
        var stale: Bool = false
    }

    private static var entries: [String: Entry] = [:]

    static func get(_ key: String) -> Entry? {
        guard !key.isEmpty else { return nil }
        return entries[key]
    }

    static func store(key: String, webView: WKWebView, scheme: ZLinkModelSchemeHandler, file: URL?) {
        guard !key.isEmpty else { return }
        entries[key] = Entry(webView: webView, scheme: scheme, file: file, stale: false)
    }

    static func markStale(_ key: String) {
        guard !key.isEmpty, var e = entries[key] else { return }
        e.stale = true
        entries[key] = e
    }
}

// MARK: - 4. Z-Link Three.js WKWebView 桥接视图

private struct ZLinkThreeModelWebView: UIViewRepresentable {
    let glbFile: URL
    let reuseKey: String
    let paintHex: String
    let paintFinish: VehicleArtworkPreference.PaintFinish
    let active: Bool
    let lightsOn: Bool
    let seatOpen: Bool
    let resetToken: Int
    @Binding var isLoaded: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let coord = context.coordinator
        coord.parent = self
        coord.reuseKey = reuseKey
        coord.desiredLightsOn = lightsOn
        coord.desiredSeatOpen = seatOpen
        coord.desiredPaintHex = paintHex
        coord.desiredPaintFinish = paintFinish
        coord.lastResetToken = resetToken
        coord.lastActive = active

        if let pooled = ZLinkThreeViewerPool.get(reuseKey) {
            pooled.webView.removeFromSuperview()
            coord.scheme = pooled.scheme
            bindHandlers(on: pooled.webView, coordinator: coord)
            if !pooled.stale, pooled.webView.url != nil, pooled.file == glbFile {
                coord.loadedFile = glbFile
                // 复用池化 WebView 时必须主动同步暂停态与当前涂装/座垫/灯光，避免沿用切离前的 paused=true 导致改色不刷新
                pooled.webView.evaluateJavaScript(
                    "window.jhSetPaused && window.jhSetPaused(\(active ? "false" : "true"))",
                    completionHandler: nil
                )
                coord.applyDesiredState(on: pooled.webView, force: true)
                DispatchQueue.main.async {
                    self.isLoaded = true
                }
            } else {
                coord.loadGLB(glbFile, into: pooled.webView, force: true)
            }
            return pooled.webView
        }

        let scheme = ZLinkModelSchemeHandler()
        coord.scheme = scheme
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(coord, name: Vehicle3DAssetManager.messageHandlerName)
        cfg.setURLSchemeHandler(scheme, forURLScheme: Vehicle3DAssetManager.customScheme)

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.clipsToBounds = false
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.clipsToBounds = false
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.delaysContentTouches = false
        wv.scrollView.canCancelContentTouches = false
        wv.navigationDelegate = coord
        installDoubleTap(on: wv, coordinator: coord)

        coord.loadGLB(glbFile, into: wv, force: true)
        ZLinkThreeViewerPool.store(key: reuseKey, webView: wv, scheme: scheme, file: glbFile)
        return wv
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        coord.desiredLightsOn = lightsOn
        coord.desiredSeatOpen = seatOpen
        coord.desiredPaintHex = paintHex
        coord.desiredPaintFinish = paintFinish

        if coord.processDied || coord.loadedFile != glbFile {
            coord.processDied = false
            coord.loadGLB(glbFile, into: webView, force: true)
            return
        }

        coord.applyDesiredState(on: webView, force: false)

        if coord.lastResetToken != resetToken {
            coord.lastResetToken = resetToken
            webView.evaluateJavaScript("window.jhResetOrbit && window.jhResetOrbit()", completionHandler: nil)
        }

        if coord.lastActive != active {
            coord.lastActive = active
            coord.pendingPauseWork?.cancel()
            let targetActive = active
            let work = DispatchWorkItem { [weak webView] in
                webView?.evaluateJavaScript(
                    "window.jhSetPaused && window.jhSetPaused(\(targetActive ? "false" : "true"))",
                    completionHandler: nil
                )
            }
            coord.pendingPauseWork = work
            // 延后 300ms 通知 WebGL 暂停/恢复，避免 120Hz 推页动画首帧触发 WebContent 跨进程通信卡顿
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.pendingPauseWork?.cancel()
        uiView.removeFromSuperview()
        if let scheme = coordinator.scheme {
            ZLinkThreeViewerPool.store(key: coordinator.reuseKey, webView: uiView, scheme: scheme, file: coordinator.loadedFile)
        }
    }

    private func bindHandlers(on view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: Vehicle3DAssetManager.messageHandlerName)
        view.configuration.userContentController.add(coordinator, name: Vehicle3DAssetManager.messageHandlerName)
        view.navigationDelegate = coordinator
        installDoubleTap(on: view, coordinator: coordinator)
    }

    private func installDoubleTap(on view: WKWebView, coordinator: Coordinator) {
        view.gestureRecognizers?.forEach { rec in
            if let tap = rec as? UITapGestureRecognizer, tap.numberOfTapsRequired == 2 {
                view.removeGestureRecognizer(tap)
            }
        }
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        tap.numberOfTapsRequired = 2
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        view.addGestureRecognizer(tap)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, UIGestureRecognizerDelegate, WKScriptMessageHandler {
        var parent: ZLinkThreeModelWebView
        var scheme: ZLinkModelSchemeHandler?
        var reuseKey = ""
        var loadedFile: URL?
        var processDied = false
        var desiredLightsOn = false
        var desiredSeatOpen = false
        var desiredPaintHex = ""
        var desiredPaintFinish: VehicleArtworkPreference.PaintFinish = .original
        var lastResetToken = 0
        var lastActive = true
        var pendingPauseWork: DispatchWorkItem?

        private var appliedLights: Bool?
        private var appliedSeat: Bool?
        private var appliedPaintHex: String?
        private var appliedPaintFinish: VehicleArtworkPreference.PaintFinish?

        init(parent: ZLinkThreeModelWebView) {
            self.parent = parent
        }

        func loadGLB(_ file: URL, into view: WKWebView, force: Bool) {
            guard force || loadedFile != file else { return }
            guard let glbData = try? Data(contentsOf: file), glbData.count > 1024 else { return }
            loadedFile = file
            appliedLights = nil
            appliedSeat = nil
            appliedPaintHex = nil
            appliedPaintFinish = nil
            scheme?.replace(glb: glbData)
            if let scheme {
                ZLinkThreeViewerPool.store(key: reuseKey, webView: view, scheme: scheme, file: file)
            }
            let html = ZLinkThreeBundleStore.studioHTML(
                interactive: true,
                autoRotate: false,
                initPaintHex: desiredPaintHex,
                initPaintFinish: desiredPaintFinish.rawValue
            )
            if let base = URL(string: "\(Vehicle3DAssetManager.customScheme)://local/index.html") {
                view.loadHTMLString(html, baseURL: base)
            }
        }

        func applyDesiredState(on view: WKWebView, force: Bool) {
            if force || appliedLights != desiredLightsOn {
                appliedLights = desiredLightsOn
                view.evaluateJavaScript("window.jhSetLights && window.jhSetLights(\(desiredLightsOn ? "true" : "false"))", completionHandler: nil)
            }
            if force || appliedSeat != desiredSeatOpen {
                appliedSeat = desiredSeatOpen
                view.evaluateJavaScript("window.jhSetSeat && window.jhSetSeat(\(desiredSeatOpen ? "true" : "false"))", completionHandler: nil)
            }
            if force || appliedPaintHex != desiredPaintHex || appliedPaintFinish != desiredPaintFinish {
                appliedPaintHex = desiredPaintHex
                appliedPaintFinish = desiredPaintFinish
                let hex = desiredPaintHex.replacingOccurrences(of: "'", with: "")
                let fin = desiredPaintFinish.rawValue
                view.evaluateJavaScript("window.jhApplyPaint && window.jhApplyPaint('\(hex)', '\(fin)')", completionHandler: nil)
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view as? WKWebView else { return }
            view.evaluateJavaScript("window.jhResetOrbit && window.jhResetOrbit()", completionHandler: nil)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            processDied = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.applyDesiredState(on: webView, force: true)
                if !self.lastActive {
                    webView.evaluateJavaScript("window.jhSetPaused && window.jhSetPaused(true)", completionHandler: nil)
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            processDied = true
            ZLinkThreeViewerPool.markStale(reuseKey)
            if let file = loadedFile {
                // 使用最新的 desiredPaintHex / desiredPaintFinish 重建页面，杜绝 webView.reload() 回退到初始白车 HTML
                loadGLB(file, into: webView, force: true)
            } else {
                webView.reload()
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == Vehicle3DAssetManager.messageHandlerName,
                  let map = message.body as? [String: Any] else { return }
            if map["ready"] as? Bool == true {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        self.parent.isLoaded = true
                    }
                    if let wv = message.webView {
                        self.applyDesiredState(on: wv, force: true)
                    }
                }
            }
        }
    }
}

// MARK: - 5. 首页与设置页共用的 Z-Link 影棚风 AE3 Pro 3D/2D 展台

struct VehicleHeroStageView: View {
    @Environment(\.colorScheme) private var colorScheme
    let vehicle: Vehicle
    let preference: VehicleArtworkPreference
    var isSpinActive: Bool = true
    var seatOpen: Bool = false
    var lightsOverride: Bool? = nil
    var resetToken: Int = 0
    var reuseScope: String = "hero"
    var showHintBadge: Bool = false

    @State private var cleanedGlbURL: URL?
    @State private var is3DLoaded = false
    @State private var loadError: String?

    private var effectiveLightsOn: Bool {
        lightsOverride ?? (colorScheme == .dark)
    }

    var body: some View {
        ZStack {
            // Z-Link 同款影棚径向柔和聚光氛围（深色呈冷调蓝黑影棚光晕，浅色呈柔和浅蓝雾面光斑）
            RadialGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.14, green: 0.26, blue: 0.44).opacity(0.45), Color.clear]
                    : [Color(red: 0.22, green: 0.50, blue: 0.88).opacity(0.14), Color.clear],
                center: .center,
                startRadius: 8,
                endRadius: 155
            )
            .allowsHitTesting(false)

            // 2D 车模垫底（2D 模式常显；3D 模式仅在首帧就绪前柔和过渡，就绪后完全透明）
            vehicle2DLayer
                .opacity(preference.mode == .image2D || !is3DLoaded ? 1.0 : 0.0)

            if preference.mode == .model3D,
               ZLinkThreeBundleStore.shared.isReady,
               let glbFile = cleanedGlbURL {
                ZLinkThreeModelWebView(
                    glbFile: glbFile,
                    reuseKey: "\(reuseScope)-\(vehicle.vinNo)-ae3pro",
                    paintHex: preference.paintHex,
                    paintFinish: preference.paintFinish,
                    active: isSpinActive,
                    lightsOn: effectiveLightsOn,
                    seatOpen: seatOpen,
                    resetToken: resetToken,
                    isLoaded: $is3DLoaded
                )
                .opacity(is3DLoaded ? 1.0 : 0.01)
            }

            if preference.mode == .model3D && !is3DLoaded && loadError == nil {
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在载入 AE3 Pro 3D 车模…")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 6)
                }
            } else if showHintBadge && preference.mode == .model3D && is3DLoaded {
                VStack {
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "hand.draw.fill")
                            .font(.system(size: 10))
                        Text("拖动旋转 · 双指缩放 · 双击复位")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 6)
                }
                .allowsHitTesting(false)
            }
        }
        .task(id: "\(vehicle.vinNo)|\(preference.mode.rawValue)|\(preference.localGlbFilename)|\(vehicle.vehiclePic3dUrl ?? "")") {
            guard preference.mode == .model3D else { return }
            loadError = nil
            do {
                let file = try await Vehicle3DAssetManager.resolveCleanedAe3ProGLB(
                    preference: preference,
                    official3dURL: vehicle.vehiclePic3dUrl
                )
                cleanedGlbURL = file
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
                .padding(.horizontal, 18)
        } else if let picURL = (vehicle.vehiclePicUrl?.isEmpty == false ? vehicle.vehiclePicUrl : Vehicle3DAssetManager.ae3ProOfficial2DURL),
                  let url = URL(string: picURL) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit().padding(.horizontal, 18)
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
            Text("AE3 Pro")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
    }
}

// MARK: - 6. AE3 Pro 专属 3D 车模与车身涂装设置页（已移除所有其余车型，仅保留 AE3 Pro）

struct VehicleArtworkSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var draft = VehicleArtworkPreference()
    @State private var hasLoadedDraft = false
    @State private var showGlbImporter = false
    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var stageMounted = false
    @State private var previewLightsOn = false
    @State private var previewSeatOpen = false
    @State private var resetToken = 0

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
                            VehicleHeroStageView(
                                vehicle: vehicle,
                                preference: draft,
                                isSpinActive: true,
                                seatOpen: previewSeatOpen,
                                lightsOverride: previewLightsOn,
                                resetToken: resetToken,
                                reuseScope: "settings-preview",
                                showHintBadge: true
                            )
                        } else {
                            ZStack {
                                Color(.secondarySystemGroupedBackground)
                                ProgressView()
                            }
                        }
                    }
                    .frame(height: 250)
                    .listRowInsets(EdgeInsets())
                    .background(Color(.secondarySystemGroupedBackground))
                }

                if draft.mode == .model3D {
                    Section("Z-Link 实时交互试玩") {
                        Toggle("点亮全车 LED 灯光与近远光束", isOn: $previewLightsOn)
                        Toggle("展开 3D 座垫动画（55° 缓动开合）", isOn: $previewSeatOpen)
                        Button {
                            resetToken += 1
                        } label: {
                            Label("平滑复位 3D 相机视角", systemImage: "arrow.counterclockwise")
                        }
                    }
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
                    Section("专属车模（仅保留 AE3 Pro）") {
                        let entry = Vehicle3DAssetManager.ae3ProOfficialEntry
                        Button {
                            draft.custom3dUrlOrPreset = entry.id
                            draft.localGlbFilename = ""
                            commit(for: vehicle.vinNo)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "scooter")
                                    .font(.title3)
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.primary)
                                    Text(entry.note)
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                if draft.localGlbFilename.isEmpty {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }

                        Button {
                            showGlbImporter = true
                        } label: {
                            Label(
                                draft.localGlbFilename.isEmpty ? "导入自定义本地 AE3 Pro .glb 车模" : "已使用本地车模：\(draft.localGlbFilename)",
                                systemImage: "cube.transparent.fill"
                            )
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
                                            .fill(
                                                item.hex.isEmpty
                                                    ? AnyShapeStyle(AngularGradient(colors: [.gray, .white, .orange, .blue, .gray], center: .center))
                                                    : AnyShapeStyle(Color(hexString: item.hex))
                                            )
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
                            Label("从相册选择透明 PNG / AE3 Pro 实拍图", systemImage: "photo.on.rectangle.angled")
                        }
                        if !draft.localImageFilename.isEmpty {
                            Button(role: .destructive) {
                                draft.localImageFilename = ""
                                commit(for: vehicle.vinNo)
                            } label: {
                                Label("恢复 AE3 Pro 官方默认 2D 车图", systemImage: "arrow.counterclockwise")
                            }
                        }
                    }
                }
            } else {
                Text("请先登录并选择车辆").foregroundStyle(Color.secondary)
            }
        }
        .navigationTitle("AE3 Pro 3D 车模")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            previewLightsOn = (colorScheme == .dark)
            if let v = appState.selectedVehicle {
                hasLoadedDraft = false
                draft = appState.artworkPreference(for: v.vinNo)
                previewSeatOpen = appState.isSeatVisuallyOpen(for: v)
                // 自动清理历史遗留的非 AE3 Pro 预设 ID
                if !draft.custom3dUrlOrPreset.isEmpty && draft.custom3dUrlOrPreset != Vehicle3DAssetManager.ae3ProOfficialEntry.id {
                    draft.custom3dUrlOrPreset = Vehicle3DAssetManager.ae3ProOfficialEntry.id
                    commit(for: v.vinNo)
                }
                DispatchQueue.main.async {
                    hasLoadedDraft = true
                }
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            stageMounted = true
        }
        .onChange(of: draft.mode) { _, _ in
            guard hasLoadedDraft, let v = appState.selectedVehicle else { return }
            commit(for: v.vinNo)
        }
        .onChange(of: draft.paintFinish) { _, _ in
            guard hasLoadedDraft, let v = appState.selectedVehicle else { return }
            commit(for: v.vinNo)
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
                appState.showToast("本地 AE3 Pro 3D 车模已导入")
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
