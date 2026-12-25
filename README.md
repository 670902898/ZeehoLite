# ZeehoLite — 极核精简原生 iOS 客户端（AE3 Pro 适配版）

`ZeehoLite` 是一款面向极核（ZEEHO）车主的轻量原生 SwiftUI iOS 客户端，整合了 **车况监控与 4G 远程控车、AE3 Pro 原车双蓝牙（ZEEHOK1/ZEEHOK2）、ANT 保护板只读监控、每日签到与积分中心、骑行轨迹与充放电台账、仪表 Wi-Fi 投屏（PXC / 0x70000010）、iOS 桌面小组件及充电灵动岛**，并通过 **GitHub Actions 云端自动构建未签名 `.ipa`**（无需本地 Mac）。

## 核心功能模块

1. **双模式登录与 4G 控车**
   - 支持 **手机号短信验证码登录**（直连 `tapi.zeehoev.com` 官方网关）及 **手动导入 Token**（支持裸 Token、`Bearer` 请求头或抓包 JSON，自动探测内部 `userId`）。
   - 实时查看电量 SOC、预估续航、电压/电流/功率、电池温度、前后胎压、锁态与坐垫状态。
   - 支持远程开锁/关锁、开坐垫、闪灯寻车、高声鸣笛寻车，以及完整的车辆参数设置（动能回收、eTCS、定速巡航、自动驻车、感应解锁距离、NFC、防盗灵敏度、离车关机、提示音量、低电量提醒、投屏开关等）。
2. **AE3 Pro 原车双蓝牙 & ANT 保护板（只读）**
   - 扫描并识别 `ZEEHOK1-*`（BLE1 · T-Box）、`ZEEHOK2-*`（BLE2 · HMI）与 `CFMOTO-*`，支持列表自由切换连接。
   - 完整实现 `AB CD` sum8 帧协议、`0x5A → 0x5B (AES-256-ECB+PKCS7) → 0x5C → 0x5D` 握手认证（已内置 **Proto3 零值省略兼容**）、`0x77 → 0xF7` 钥匙登记、`0x78` AE3 Pro 超时自动放行、云端 `3.0` 白名单备案及 `0x7C → 0xFD/0xF3` 实时遥测。
   - 内置 **蚂蚁保护板（ANT BMS）只读监控**（适配 `ANT~BLE24EKCB-3A8L` 等 20S 保护板，使用 `7E A1 01` 只读协议 + Modbus CRC-16），实时展示总压、电流、功率、SOC/SOH、单体最高/最低电压与压差（mV）及逐串电芯矩阵。
3. **每日签到与积分中心（合规个人接口）**
   - 支持一键每日签到（`H5/signin`）、30 天连签盲盒开盒（`H5/signin/lottery?boxType=0`）、本月签到日历、总积分与近期积分流水明细，以及每日任务进度只读展示（不含任何社区自动发帖/点赞/评论/转发脚本）。
4. **骑行轨迹与充放电台账**
   - 按月浏览骑行汇总与单次骑行记录（`ridetrack_v2`），点击行程可在苹果地图查看 GPS 轨迹折线与起终点。
   - 内置本地充放电台账与电池标称规格配置（如 72V 32Ah），自动记录采样并估算实测每公里电耗（Wh/km）、折算满电续航与充满剩余时间。
5. **仪表 Wi-Fi 投屏（PXC / MotoPlay）**
   - 引导连接车机热点（`ZEEHO-xxxx` / `192.168.0.1`），通过 `ZeehoLiteBroadcast` ReplayKit 屏幕广播扩展使用硬件 VideoToolbox H.264 编码器，经由 `10930 / 10922 / 10711 / 10710` 端口将手机屏幕（如高德地图、苹果地图导航画面）实时投上仪表。
6. **iOS 桌面小组件 & 充电实时活动（灵动岛）**
   - 桌面小组件（小/中/大三种尺寸）与充电实时活动（锁屏卡片 + 灵动岛）拆分为独立扩展目标，规避系统合并展示异常。
   - 内置 `AppGroupResolver` 动态解析机制，自动兼容 TrollStore、AltStore、SideStore、全能签等重签工具修改后的 App Group。

---

## 工程结构

```text
ZeehoLite/
├── project.yml                         # XcodeGen 工程描述（含 4 个 Target）
├── .github/workflows/build-ipa.yml     # GitHub Actions macOS 云端构建未签名 IPA
├── scripts/validate_project.py         # 本地/CI 静态契约校验脚本
├── App/                                # 主 App 入口、Info.plist、权限与图标资源
├── Shared/                             # 主 App 与扩展共享模型（AppGroup、快照、灵动岛属性）
├── Core/
│   ├── Network/                        # Keychain、网关签名、云端 API 客户端
│   ├── Models/                         # 车辆、签到积分、骑行与充放电台账模型
│   ├── BLE/                            # AE3 Pro 双蓝牙协议栈 & ANT BMS 只读客户端
│   ├── Cast/                           # PXC 仪表投屏协议与主 App 会话管理
│   ├── LiveActivity/                   # 灵动岛充电实时活动生命周期控制
│   └── Diagnostics/                    # 诊断日志缓冲与导出
├── Features/                           # SwiftUI 五大功能页面与主题组件
├── Widgets/                            # 独立桌面小组件扩展（ZeehoLiteWidgets）
├── LiveActivity/                       # 独立灵动岛实时活动扩展（ZeehoLiteLiveActivity）
└── Broadcast/                          # ReplayKit 屏幕广播 H.264 推流扩展（ZeehoLiteBroadcast）
```

---

## Windows 用户云端打包 IPA 指南（无需 Mac）

1. 在 GitHub 新建一个仓库（公开仓库可免费使用 GitHub Actions `macos-15` Runner）。
2. 将整个 `ZeehoLite` 目录推送到仓库的 `main` 分支：
   ```powershell
   cd f:\zlink\ZeehoLite
   git init
   git add .
   git commit -m "feat: 初始化 ZeehoLite 原生 iOS 客户端"
   git branch -M main
   git remote add origin https://github.com/<你的用户名>/<仓库名>.git
   git push -u origin main
   ```
3. 打开 GitHub 仓库的 **Actions** 标签页，等待 `Build ZeehoLite Unsigned IPA` 工作流完成（约 3~5 分钟）。
4. 在工作流页面底部的 **Artifacts** 区域下载 `ZeehoLite-unsigned-ipa`，解压即可获得 `ZeehoLite-unsigned.ipa`。
   - 如需自定义 Bundle ID 或 App Group，也可在 Actions 页面点击 **Run workflow** 手动输入后触发构建。
5. 安装到 iPhone：
   - **巨魔商店（TrollStore）**：直接导入 `ZeehoLite-unsigned.ipa` 安装即可（工作流已做嵌套 `.appex` Plist 校验与 Ad-hoc 签名）。
   - **自签工具（AltStore / SideStore / Sideloadly / 全能签）**：用个人或企业证书重签安装，`AppGroupResolver` 会自动适配重签后的应用组。

---

## 免责声明与注意事项

- 本项目仅供个人学习与自有车辆日常伴侣使用，所有云端请求均直接发往极核官方网关，不经过任何第三方中转服务器。
- AE3 Pro 的 **3.0 靠近无感解锁** 依赖苹果系统级 HID 绑定与车机出厂激活流程，若从未启用过无感解锁，请先在极核官方 App 完成一次激活后再使用本客户端日常连接与遥测。
- 仪表 Wi-Fi 投屏前，请先确保仪表已开启「投屏 / MotoPlay」页面，手机已连上车机热点且关闭代理/VPN。
