# vMLX 引擎集成规格（SplashMLX）

> **状态：已完成归档（2026-12-11）**
>
> 本文是一次性实施规格，**不是待办**。vMLX 集成已落地并通过验收：
> `grep -c 'case \.vmlx' main.swift` = 23（规格要求 ≥23），vmlx 已是 Chat 页签
> 第 3 个可选引擎。保留此文档是为了留档当时的探测数据与实施路径。
>
> 文中提到的行号（如「7582 行」）与起点 `bd4bf1a` 均指实施当时的状态，
> 当前代码已远超该版本，**行号不可直接引用**。

**唯一源文件**：`/Users/mrt/Documents/workspace-codebuddy/SplashMLX/main.swift`（7582 行，单文件 App，AppKit + Foundation）
**起点**：HEAD = `bd4bf1a`，工作区干净。开工前 `git status --short` 应为空，不符停手报告。
**目标**：把 vMLX 作为 Chat 页签的第 3 个可选引擎（与 splash / mlx 并列），默认服务
`dealignai/Ornith-1.5-35B-A3B-UNCENSORED-JANG_4M`。

---

## 0. 已验证的 vMLX 事实（不要重新探测，直接用）

| 项目 | 实测值 |
|---|---|
| 二进制名 | `vmlx`（uv tool 安装，另有 vmlx-engine/vmlx-serve 等别名，用 `vmlx`） |
| 位置 | `/Users/mrt/.local/bin/vmlx` |
| 版本 | 1.6.87 |
| serve 命令 | `vmlx serve <model> --host 127.0.0.1 --port <N>` |
| 健康端点 | `GET /health`（返回 `{"status":"healthy","model_loaded":true,...}`） |
| `--version` | **不存在**，rc=2（argparse usage 错误） |
| 裸 `vmlx`（无参） | rc=1 |
| `vmlx --help` | rc=0 |
| 版本号唯一来源 | 目录名 `~/.local/share/uv/tools/vmlx/lib/python3.12/site-packages/vmlx-1.6.87.dist-info` |
| 默认端口选择 | **18000**（避开 splash 8000 / mlx 11234 / mfluxible 8420） |
| envOverride | `VMLX_BIN` |
| 实测速度 | 同规模 MoE 包 118.6 tok/s（端到端含 prefill） |

### 关键坑（必须按此实现，否则服务起不来）

1. **传 HF id 会失败**：`vmlx serve mlx-community/xxx` 即使本地缓存齐全也会先连 HuggingFace 校验 bundle，实测 502 → `BundleIntegrityError` 启动退出。**必须传本地快照绝对路径**（见 §5 的 `resolvedVmlxModelArg`）。
2. **refs/main 读取必须 trim**：历史上手工搭的 HF 缓存 `refs/main` 尾部带过换行，huggingface_hub 不 strip，会导致 revision 匹配不上快照目录。自己 trim 就免疫。
3. **首次 serve 会做 BUNDLE-ALIGNMENT 对齐修复**：在快照目录内重写约 20GB 副本（几分钟），原始实体文件不动（`original_preserved: true` 已实测）。**绝不能把 `~/Models/...` 这类实体目录直传 vmlx**，否则用户主文件被改写。解析到 HF 快照路径是正确做法。
4. **默认模型名不要抄 README**：包 README 的请求示例写 `dealignai/Ornith-1.5-35B-A3B-JANG_4M-UNCENSORED-CRACK`，**真实仓库名是 `dealignai/Ornith-1.5-35B-A3B-UNCENSORED-JANG_4M`**（下载已用真实名验证）。

---

## 1. 冻结合约（绝对不碰）

1. `splashServeArguments`（~2580 起）函数体 —— 一字不动
2. `MLXConfig.serveArguments`（~2041 起）函数体 —— 一字不动
3. `MfluxibleConfig.serveArguments`（~2290 起）函数体 —— 一字不动
4. `Config.serveArguments`（~2572）的 switch 分发 —— **只加 `.vmlx` 一行**，现有三行不动
5. `Config.init(from:)`（~2451 起）现有 engine/chatEngine/activeTab 迁移路径 —— 只在迁移 switch 里补 `.vmlx` case + 末尾追加 vmlx 字段解码
6. 现有三处指纹（MLXConfig `fa12e059` / MfluxibleConfig `81cc849c` / Config `37402a8b`）—— 不碰

行号为 bd4bf1a 的基准，改动后会漂移，**以内容匹配定位**。

---

## 2. Engine enum（~430-476）

`case mfluxible` 之后加 `case vmlx`，并补全各 computed property：

| property | vmlx 分支 |
|---|---|
| `displayName` | `"vMLX"` |
| `defaultPort` | `"18000"` |
| `healthPath` | `"/health"` |
| `helpArguments` | `["serve", "--help"]` |
| `versionArguments` | `[]` |

`versionArguments` 现在是**统一实现**（`{ ["--version"] }`，~475 行），必须改成 per-engine switch：

```swift
var versionArguments: [String] {
    switch self {
    case .splash, .mlx, .mfluxible: return ["--version"]
    case .vmlx: return []   // vmlx 无 --version（rc=2）；installedVersion 对它走 dist-info 解析
    }
}
```

改完三个现有引擎行为不变。

---

## 3. 二进制探测（在 kMfluxibleBin 定义之后，~121 行后追加）

```swift
/// vmlx 的位置：uv tool 标准安装位 ~/.local/bin，也探测 pipx 位。
/// 注意 vmlx 无 --version，resolveEngineBinary 的验证循环会全失败，
/// 但它的 hits.first 回退仍返回正确路径 —— 这是预期行为，不需要改 resolveEngineBinary。
private let kVmlxBinResolved: String? = resolveEngineBinary("vmlx", envOverride: "VMLX_BIN",
    extraDirs: [homeURL().path + "/.local/bin", homeURL().path + "/.local/pipx/venvs/vmlx/bin"])
private var kVmlxBin: String { kVmlxBinResolved ?? (homeURL().path + "/.local/bin/vmlx") }
```

---

## 4. VmlxConfig（在 MfluxibleConfig 之后、Config 之前插入）

```swift
/// vMLX（Python/MLX server，PyPI 包 vmlx）的专属设置。engine == .vmlx 时生效。
///
/// 与 splash/mlx 的关键差异：
/// - 无 --version，版本号从 uv tool 的 dist-info 目录名解析（见 Service.vmlxInstalledVersion）
/// - serve 传 HF id 会先连 Hub 校验 bundle（网络不通即 BundleIntegrityError 退出），
///   所以 serveArguments 里把 org/repo 解析成本地快照路径再传（resolvedVmlxModelArg）
/// - 首次 serve 会在快照目录内做一次性 BUNDLE-ALIGNMENT 对齐修复（重写 ~20GB，几分钟），
///   原始实体文件不动 —— 因此绝不能把用户实体目录直传，只传 HF 快照路径
struct VmlxConfig: Codable {
    /// 服务的模型。**存 HF id 形式**（菜单显示/用户选择都是 org/repo），
    /// 拼命令行时由 resolvedVmlxModelArg 解析成本地快照路径。
    /// 默认包是 dealignai 为 vMLX 定制的 JANG 4-bit MoE VLM bundle（~21.5GB，
    /// 原生 MTP + vision/video + 262K context，编码/agent 基准优于同规模 Qwen3.6-35B）。
    /// 注意：该包 README 的请求示例里的仓库名是错的，以下面这个真实名为准。
    var model: String = "dealignai/Ornith-1.5-35B-A3B-UNCENSORED-JANG_4M"
    var port: String = "18000"
    var host: String = "127.0.0.1"
    var apiKey: String = ""
    /// --max-num-seqs：并发请求数。留空 = 引擎默认
    var maxNumSeqs: String = ""
    /// --continuous-batching：vMLX 的核心优势（实测同规模包 118.6 tok/s）。默认开
    var continuousBatching: Bool = true
    /// --enable-prefix-cache：SSD/内存前缀缓存（block disk cache 默认已开）
    var enablePrefixCache: Bool = false
    /// --speculative-model：外部草稿模型路径。留空 = 不传
    /// （本默认包自带原生 MTP 头，不需要外部草稿模型）
    var speculativeModel: String = ""
    /// --num-draft-tokens。留空 = 引擎默认
    var numDraftTokens: String = ""
    /// --disable-native-mtp：关掉原生 MTP（逃生门）
    var disableNativeMtp: Bool = false
    /// --tool-call-parser（auto/qwen3/inkling/...）。留空 = 引擎 auto
    var toolCallParser: String = ""
    /// --reasoning-parser（auto/qwen3/...）。留空 = 引擎 auto
    var reasoningParser: String = ""
    /// --default-enable-thinking（"true"/"false"）。留空 = 引擎/模型默认。
    /// 本默认包 reasoning 默认开。
    var defaultEnableThinking: String = ""
    /// --default-temperature。留空 = 不传，用包内 jang_config.json 的预设
    /// （coding 0.6 / general 1.0）
    var defaultTemperature: String = ""
    /// --log-level（DEBUG/INFO/WARNING/ERROR）。留空 = 引擎默认
    var logLevel: String = ""
    /// --default-top-p / --default-top-k：**隐藏项**，不进菜单，手改 config.json 生效
    /// （与 Splash 隐藏项同一纪律：隐藏 ≠ 删字段，init(from:) 逐字段回退必须保住）
    var defaultTopP: String = ""
    var defaultTopK: String = ""

    init() {}

    /// 逐字段回退：任一字段缺失（老配置）都退回默认值，不整体丢弃配置
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model                 = (try? c.decode(String.self, forKey: .model))                 ?? model
        port                  = (try? c.decode(String.self, forKey: .port))                  ?? port
        host                  = (try? c.decode(String.self, forKey: .host))                  ?? host
        apiKey                = (try? c.decode(String.self, forKey: .apiKey))                ?? apiKey
        maxNumSeqs            = (try? c.decode(String.self, forKey: .maxNumSeqs))            ?? maxNumSeqs
        continuousBatching    = (try? c.decode(Bool.self,   forKey: .continuousBatching))    ?? continuousBatching
        enablePrefixCache     = (try? c.decode(Bool.self,   forKey: .enablePrefixCache))     ?? enablePrefixCache
        speculativeModel      = (try? c.decode(String.self, forKey: .speculativeModel))      ?? speculativeModel
        numDraftTokens        = (try? c.decode(String.self, forKey: .numDraftTokens))        ?? numDraftTokens
        disableNativeMtp      = (try? c.decode(Bool.self,   forKey: .disableNativeMtp))      ?? disableNativeMtp
        toolCallParser        = (try? c.decode(String.self, forKey: .toolCallParser))        ?? toolCallParser
        reasoningParser       = (try? c.decode(String.self, forKey: .reasoningParser))       ?? reasoningParser
        defaultEnableThinking = (try? c.decode(String.self, forKey: .defaultEnableThinking)) ?? defaultEnableThinking
        defaultTemperature    = (try? c.decode(String.self, forKey: .defaultTemperature))    ?? defaultTemperature
        logLevel              = (try? c.decode(String.self, forKey: .logLevel))              ?? logLevel
        defaultTopP           = (try? c.decode(String.self, forKey: .defaultTopP))           ?? defaultTopP
        defaultTopK           = (try? c.decode(String.self, forKey: .defaultTopK))           ?? defaultTopK
    }

    /// 把 org/repo 解析成 HF 缓存快照的本地路径。
    /// - 绝对路径：原样返回（用户显式指定本地 bundle）
    /// - org/repo：读 `models--<org>--<repo>/refs/main` 取 commit（**必须 trim**），
    ///   拼 `snapshots/<commit>`；目录存在才返回该路径
    /// - 解析不到（未下载/下载中/无 refs）：原样返回 id，让引擎自己去 Hub 拿
    ///   —— fail-open，与 flagAvailable 的纪律一致，绝不因为解析失败就丢掉用户配置
    ///
    /// 为什么必须解析：vmlx serve 传 HF id 时会先连 HuggingFace 校验 bundle
    /// （实测 502 即 BundleIntegrityError 退出），传本地快照路径则完全离线加载。
    private func resolvedModelArg() -> String {
        if model.isEmpty || model.hasPrefix("/") { return model }
        let repo = hfHubDir.appendingPathComponent(
            "models--" + model.replacingOccurrences(of: "/", with: "--"))
        let refsMain = repo.appendingPathComponent("refs/main").path
        guard let commit = (try? String(contentsOfFile: refsMain))?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !commit.isEmpty else { return model }
        let snap = repo.appendingPathComponent("snapshots").appendingPathComponent(commit)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: snap.path, isDirectory: &isDir),
              isDir.boolValue else { return model }
        return snap.path
    }

    var serveArguments: [String] {
        var a = ["serve", resolvedModelArg()]
        if !host.isEmpty                  { a += ["--host", host] }
        if !port.isEmpty                  { a += ["--port", port] }
        if !apiKey.isEmpty                { a += ["--api-key", apiKey] }
        if !maxNumSeqs.isEmpty            { a += ["--max-num-seqs", maxNumSeqs] }
        if continuousBatching             { a += ["--continuous-batching"] }
        if enablePrefixCache              { a += ["--enable-prefix-cache"] }
        if !speculativeModel.isEmpty      { a += ["--speculative-model", speculativeModel] }
        if !numDraftTokens.isEmpty        { a += ["--num-draft-tokens", numDraftTokens] }
        if disableNativeMtp               { a += ["--disable-native-mtp"] }
        if !toolCallParser.isEmpty        { a += ["--tool-call-parser", toolCallParser] }
        if !reasoningParser.isEmpty       { a += ["--reasoning-parser", reasoningParser] }
        if !defaultEnableThinking.isEmpty { a += ["--default-enable-thinking", defaultEnableThinking] }
        if !defaultTemperature.isEmpty    { a += ["--default-temperature", defaultTemperature] }
        if !defaultTopP.isEmpty           { a += ["--default-top-p", defaultTopP] }
        if !defaultTopK.isEmpty           { a += ["--default-top-k", defaultTopK] }
        if !logLevel.isEmpty              { a += ["--log-level", logLevel] }
        return a
    }
}
```

> `hfHubDir` 是文件里已有的全局（splash/mfluxible 的模型扫描都在用），直接引用。

---

## 5. 全部 24 处必改点（含 23 处穷尽 switch + engineItems）

Swift 加 enum case 后所有 `switch Engine` 必须穷尽，否则编译失败。我用
`grep -n 'case \.splash'` 反向核对过全文件，下表**完整无遗漏**。

| # | 位置（bd4bf1a 行号） | vmlx 分支 |
|---|---|---|
| 1 | `Engine.displayName` ~435 | `return "vMLX"` |
| 2 | `Engine.defaultPort` ~443 | `return "18000"` |
| 3 | `Engine.healthPath` ~452 | `return "/health"` |
| 4 | `Engine.helpArguments` ~464 | `return ["serve", "--help"]` |
| 5 | `Engine.versionArguments` ~475 | 改 per-engine switch，vmlx → `[]`（见 §2） |
| 6 | `EngineSlot.bin` ~511 | `return kVmlxBin` |
| 7 | `EngineSlot.model(in cfg:)` ~530 | `return cfg.vmlx.model` |
| 8 | `engineBin` ~558 | `return kVmlxBin` |
| 9 | `applyTab` 的 `switch e` ~598 | `syncPort(cfg.vmlx.port); activeModelDirOverride = ""` |
| 10 | `slot()` 的 `switch e` ~632 | 单独 case（现有代码把 `.mlx, .mfluxible` 合并了）：`return EngineSlot(tab: .chat, engine: .vmlx, port: cfg.vmlx.port.isEmpty ? Engine.vmlx.defaultPort : cfg.vmlx.port, modelDirOverride: "")` |
| 11 | `engineModelsDir` ~1303 | `return hfHubDir`（vMLX 从 HF 缓存解析模型，与 mfluxible 同理；Open models folder 指向这里最有意义） |
| 12 | `Config.init(from:)` 迁移 `switch engine` ~2467 | `case .vmlx: chatEngine = .vmlx; activeTab = .chat`（老配置不可能有 vmlx，但 switch 必须穷尽） |
| 13 | `Config.serveArguments` ~2573 | `case .vmlx: return vmlx.serveArguments` |
| 14 | `Service.installedVersion` ~3083-3118 | early-return + 下面的 switch 补 `case .vmlx: break`（见 §6） |
| 15 | `engineFingerprint` ~3131 | `case .vmlx: bin = kVmlxBin` |
| 16 | `Service.start` 的 bin 选择 ~3134 | `case .vmlx: bin = kVmlxBin` |
| 17 | `stopGraceSeconds` ~3431 | `case .vmlx: return 12.0`（uvicorn/FastAPI，SIGTERM 优雅退出；比 mfluxible 的 8s 稍长，vMLX 有 SSD block cache 落盘） |
| 18 | Settings 子菜单 `switch cfg.chatEngine` ~4512 | `case .vmlx: settingsItems += vmlxSettingsItems()`（见 §7） |
| 19 | `currentModelPackPath` ~5100 | `case .vmlx: return ""`（fail-open，同 mfluxible；v1 不做 HF 快照路径解析，modelCaps 会按文本模型 fail-open） |
| 20 | `currentModel` ~5112 | `case .vmlx: return cfg.vmlx.model` |
| 21 | `setCurrentModel` ~5120 | `case .vmlx: cfg.vmlx.model = m` |
| 22 | Custom model 菜单 label `switch activeEngine` ~5194 | `case .vmlx: label = "Custom model (org/repo or path)…"` |
| 23 | 模型列表 `switch activeEngine` ~5964 | `case .vmlx: list = splashInstalledModels().map { ModelEntry(name: $0, kind: .chat) }`（复用 HF 缓存扫描：vMLX 与 splash 同样从 HF 缓存解析 org/repo，语义正确） |
| 24 | Custom model 输入提示 `switch activeEngine` ~6424 | `case .vmlx: m = "Hugging Face repository in owner/repo form, or a local directory path"` |

### 额外必改：engineItems()（~5877-5885）

**引擎选择菜单是硬编码清单，不读 `Engine.allCases`**，不加就选不到 vMLX：

```swift
[Engine.splash, Engine.mlx, Engine.vmlx].map { e in ...
```

同时更新它上方的文档注释（~5871-5876），原文写「Chat 页签的引擎清单：**只列 Splash 与 MLX Serve**」
—— 改成反映三个 chat 引擎，并保留「mfluxible 归 Image 页签独占、不在这里出现」的说明。

`pickEngine` 的守卫（~5897-5903）**不需要改**：它只排除 `.mfluxible`，`.vmlx` 能正常通过。

---

## 6. installedVersion 特殊处理（#14 详解）

现有结构是 `run(s.bin, engine.versionArguments)` → `if r.status == 0 { switch engine {...} }`。
vmlx 的 versionArguments 是 `[]`，跑裸 `vmlx` 得 rc=1，**永远进不了那个 switch**。
所以必须在 run 之前 early-return。

在 `installedVersion(_ s: EngineSlot)` 函数体开头（`invalidateCachesIfEngineChanged` /
`installedQueried` 缓存判断之后、`run(...)` 之前）插入：

```swift
// vmlx 没有 --version（rc=2）：版本号只能从 uv tool 的 dist-info 目录名解析。
// 必须在 run 之前 early-return —— 跑裸 vmlx 得 rc=1，进不了下面按 status==0 分发的 switch。
if engine == .vmlx {
    if installedCache[engine] == nil { installedCache[engine] = vmlxInstalledVersion() }
    return installedCache[engine]
}
```

（注意 `installedQueried[engine] = true` 要在这之前已经设好，保持缓存语义一致；
如果 early-return 位置在 `installedQueried` 赋值之后，就直接 return，不必再判缓存。）

新增私有静态方法：

```swift
/// vmlx 的版本号：uv tool / pipx 都把包元数据放在
/// `<venv>/lib/python3.X/site-packages/vmlx-<version>.dist-info`，
/// 从目录名截取即可，不 spawn 进程（vmlx 没有 --version）。
/// 找不到返回 nil → 上层按「未安装」处理，与既有引擎一致。
private static func vmlxInstalledVersion() -> String? {
    let roots = [homeURL().path + "/.local/share/uv/tools/vmlx/lib",
                 homeURL().path + "/.local/pipx/venvs/vmlx/lib"]
    let fm = FileManager.default
    for root in roots {
        guard let pyDirs = try? fm.contentsOfDirectory(atPath: root) else { continue }
        for pyDir in pyDirs {
            let sp = (root as NSString)
                .appendingPathComponent((pyDir as NSString).appendingPathComponent("site-packages"))
            guard let entries = try? fm.contentsOfDirectory(atPath: sp) else { continue }
            for e in entries where e.hasPrefix("vmlx-") && e.hasSuffix(".dist-info") {
                let v = e.dropFirst("vmlx-".count).dropLast(".dist-info".count)
                if !v.isEmpty { return String(v) }
            }
        }
    }
    return nil
}
```

然后在 ~3091 那个 `switch engine` 里补 `case .vmlx: break`（穷尽性需要，实际不可达）。

---

## 7. vmlxSettingsItems()（#18）

以 `mfluxibleSettingsItems()`（~5620）为模板（三个引擎里最小的那个），
照它用的 helper 风格实现。暴露：

| 菜单项 | 绑定字段 | 对应 flag |
|---|---|---|
| Port | `cfg.vmlx.port` | `--port` |
| Host | `cfg.vmlx.host` | `--host` |
| API Key | `cfg.vmlx.apiKey` | `--api-key` |
| Max concurrent requests | `cfg.vmlx.maxNumSeqs` | `--max-num-seqs` |
| Continuous batching（勾选） | `cfg.vmlx.continuousBatching` | `--continuous-batching` |
| Prefix cache（勾选） | `cfg.vmlx.enablePrefixCache` | `--enable-prefix-cache` |
| Speculative model | `cfg.vmlx.speculativeModel` | `--speculative-model` |
| Thinking（on/off/default） | `cfg.vmlx.defaultEnableThinking` | `--default-enable-thinking` |
| Temperature | `cfg.vmlx.defaultTemperature` | `--default-temperature` |
| Log level | `cfg.vmlx.logLevel` | `--log-level` |

**纪律**：如果现有 helper（textFieldItem / toggleItem / 三态选择之类）的签名让某一项很别扭，
就跳过那一项并在代码里留注释说明原因，**不要为此改动 helper 本身**（会波及其他两个引擎）。
`defaultTopP` / `defaultTopK` 是隐藏项，**不进菜单**。

---

## 8. Config 类字段

在 `var mfluxible = MfluxibleConfig()`（~2313）后加：

```swift
/// vMLX 的专属设置（engine == .vmlx 时生效）
var vmlx = VmlxConfig()
```

在 `Config.init(from:)` 末尾（现有 mfluxible 解码之后）追加：

```swift
// 老配置没有 vmlx 键：退回默认值，不影响其他字段（逐字段回退纪律）
vmlx = (try? c.decode(VmlxConfig.self, forKey: .vmlx)) ?? vmlx
```

---

## 9. 不需要改的地方（已核实，别白改）

- `resolveEngineBinary`（~89-102）：vmlx 的 `--version` 验证全失败，但 `hits.first` 回退返回正确路径。预期行为。
- `flagAvailable` / `serveFlags()`（~3169-3201）：是 `if` 分支不是穷尽 switch，vmlx 会走通用路径（spawn `vmlx serve --help` 抓 flag 集合），实测可用。且 fail-open，探测失败也放行。
- `MemoryPreflight.estimatePeakGiB`（~3885）：`if` 分支，vmlx 落到 splash 路径（同样从 HF 缓存加载、无本地包体积可测），语义正确。
- `MemoryPreflight.osReserveArgs`（~3957）：`guard engine == .mlx else { return [] }`，vmlx 不注入 —— 正确，vmlx 无 `--os-reserve-gib`。
- `engineLogOutPath` / `engineLogErrPath`（~1239-1240）：`activeEngine == .mfluxible ? ... : logOutPath`，vmlx 走默认日志路径，正确。
- `Service.start` 的 env 注入块（~3343-3380）：三个 `if activeEngine == .xxx` 都不匹配 vmlx，只注入 PATH/HOME —— 正确，vmlx 不需要额外 env（**不要注入 HF_ENDPOINT**，模型走本地快照路径解析）。
- `chatEngine` 合法性守卫（~596、~631）：`(cfg.chatEngine == .mfluxible) ? .mlx : cfg.chatEngine` —— vmlx 是合法 chatEngine，不受影响。

---

## 10. 验证要求

1. **编译（必须 0 error）**：
```bash
cd /Users/mrt/Documents/workspace-codebuddy/SplashMLX && \
xcrun swiftc -O -swift-version 5 -sdk $(xcrun --show-sdk-path) \
  -target arm64-apple-macosx13.0 -o /tmp/splashmlx-vmlx-test main.swift 2>&1 | tail -40
```
warning 可接受，error 必须为 0。

2. **绝对不要跑 `./build.sh`** —— 它会 pkill 正在运行的 splash@8000 与 mfluxible@8420
   （qwen-image-2.1 常驻中），并重签名安装 App。打包由主理人在验收后统一安排。

3. **穷尽性自检**：编译通过后跑
```bash
grep -c 'case \.vmlx' main.swift
```
应 ≥ 23（23 处 switch + serveArguments 分发；versionArguments 用了合并 case 不计）。

4. **git commit**，报告 hash。

5. **报告内容**：
   - 编译输出（error/warning 数量）
   - git hash
   - 每处改动的实际行号范围（对照 §5 的表逐条列出「计划行号 → 实际行号」）
   - 若有任何一项跳过或偏离规格，明确说明原因（不要静默偏离）
