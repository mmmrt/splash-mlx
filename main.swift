//  Splash-MLX — macOS 菜单栏常驻控制器，可择一管理 Splash / mlx-serve / mfluxible（图像）推理引擎：
//  选中哪个引擎，就显示哪个引擎的菜单，并把启停/参数作用于它。
//  纯 AppKit 实现（无窗口、无 Dock 图标）。
//  服务以独立会话（setsid）子进程方式拉起，菜单栏 App 退出后服务继续运行。
//  登录自启通过 SMAppService 注册本 App 实现（不走 launchd，避开本机 bootstrap 被拒的问题）。

import AppKit
import Foundation
import ServiceManagement

// MARK: - 常量与路径

// MARK: - 引擎二进制探测（不写死位置）

// ==== ENGINE-PATH-RESOLVE-BEGIN ====
/// 探测可执行文件在磁盘上的真实位置，**不假设任何包管理器或固定前缀**。
///
/// 为什么不能写死：brew 可能是 /opt/homebrew（Apple Silicon）或 /usr/local（Intel），
/// 也可能是自定义 prefix（~/homebrew 之类）；mlx-serve 既可能 brew 装，也可能是官方
/// 脚本自解压到 ~/.local；Splash 也可能从源码或 release 包直接跑。
///
/// 还有个隐蔽陷阱：本 App 作为登录项启动时，进程里的 PATH 通常只有
/// `/usr/bin:/bin:/usr/sbin`，**不含 /opt/homebrew/bin**，
/// 所以光扫 PATH 不够，必须额外补一组常见前缀，否则会「明明装了却显示未安装」。
///
/// 查找顺序：环境变量显式指定 → PATH 逐目录扫描 → 常见包管理器前缀（含 brew --prefix 实测值）→ 调用方补充目录。
/// 找不到返回 nil，由调用方决定降级行为。

/// 去重后的候选目录集合（惰性求值，整个进程生命周期只算一次）。
private let kSearchDirs: [String] = {
    var dirs: [String] = []
    func add(_ d: String) { if !d.isEmpty && !dirs.contains(d) { dirs.append(d) } }

    // 1) App 自身环境的 PATH（交互启动时带 shell 的完整 PATH，是最权威的信号）
    for p in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") { add(String(p)) }
    // 2) 常见包管理器前缀兜底（登录项场景的 PATH 很短，必须补）
    for p in ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
              "/opt/pkg/bin", "/sw/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] { add(p) }
    // 3) 自定义 Homebrew prefix：直接问一次 brew，拿它自己承认的位置
    if let hp = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] { add(hp + "/bin") }
    for brew in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] where FileManager.default.isExecutableFile(atPath: brew) {
        let r = run(brew, ["--prefix"])
        if r.status == 0 {
            let p = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.fileExists(atPath: p + "/bin") { add(p + "/bin") }
        }
        break
    }
    return dirs
}()

/// 路径是否指向「可执行的**普通文件**」。
/// 加固点一：目录带执行位是合法的，若只用 isExecutableFile 判断，
/// PATH 里一个同名的目录就会把真正的引擎顶掉，所以必须排除目录。
/// 加固点二：软链还要核实它指向的本体确实存在且可执行（半卸载留下的悬空软链会骗过 existance 检查）。
private func isRegularExecutable(_ path: String) -> Bool {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
    guard fm.isExecutableFile(atPath: path) else { return false }
    let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return fm.fileExists(atPath: real) && fm.isExecutableFile(atPath: real)
}

/// 在给定目录里收集**全部**同名可执行候选（按软链解析后的真实路径去重）。
private func candidateBinaries(_ name: String, in dirs: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for d in dirs {
        let p = (d as NSString).appendingPathComponent(name)
        guard isRegularExecutable(p) else { continue }
        let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        if seen.insert(real).inserted { out.append(p) }
    }
    return out
}

/// 探测引擎二进制：**不假设任何安装位置**，并且优先挑真正跑得起来的那个。
///
/// 顺序：环境变量显式指定 → 逐目录扫描收集全部候选 → 逐个跑 `--version` 验证（最多 3 个）。
/// 加固点三：PATH 里可能躺着同名残骸（半卸载的软链、别的项目放的同名脚本），
/// 只取第一个命中会挑到不能用的那个，所以多验证一步。
/// 验证全部失败时退回第一个命中，仍由上层按「未安装」处理，不改变既有行为。
///
/// - Parameters:
///   - name: 可执行文件名，如 `mlx-serve`
///   - envOverride: 允许用户强制指定的环境变量名，如 `MLX_SERVE_BIN`（可给绝对路径或裸命令名）
///   - extraDirs: 调用方补充的目录（如 mlx-serve 的自解压位置）
private func resolveEngineBinary(_ name: String, envOverride: String, extraDirs: [String] = []) -> String? {
    if let v = ProcessInfo.processInfo.environment[envOverride], !v.isEmpty {
        if v.contains("/") {
            if isRegularExecutable(v) { return v }
        } else if let hit = candidateBinaries(v, in: kSearchDirs).first {
            return hit
        }
    }
    var hits = candidateBinaries(name, in: kSearchDirs)
    hits.append(contentsOf: candidateBinaries(name, in: extraDirs))
    guard !hits.isEmpty else { return nil }
    for h in hits.prefix(3) where run(h, ["--version"]).status == 0 { return h }
    return hits.first
}

/// Splash 的位置：**任意位置**探测。结果按进程缓存，避免每次访问都重复 spawn 校验。
/// 实在找不到时仍退回旧常量，让上层按「未安装」处理，不改变既有行为。
private let kSplashBinResolved: String? = resolveEngineBinary("splash", envOverride: "SPLASH_BIN")
private var kSplashBin: String { kSplashBinResolved ?? "/opt/homebrew/bin/splash" }

/// mlx-serve 的位置：**任意位置**探测（brew 任意 prefix / 官方脚本自解压 / 用户自定义目录）。
/// extraDirs 保留自解压的历史位置，结果按进程缓存。
/// 找不到时退回一个不存在的路径，让上层按「未安装」处理，不改变既有行为。
private let kMlxBinResolved: String? = resolveEngineBinary("mlx-serve", envOverride: "MLX_SERVE_BIN",
    extraDirs: [homeURL().path + "/.local/lib/mlx-serve", homeURL().path + "/.local/bin"])
private var kMlxBin: String { kMlxBinResolved ?? (homeURL().path + "/.local/lib/mlx-serve/mlx-serve") }

/// mfluxible-server 的位置：复用同一套「任意位置探测」，extraDirs 补官方 venv 安装位
/// ~/.mfluxible/venv/bin（用 homeURL() 拼，不写死用户目录）。找不到时退回该 venv 路径，
/// 让上层按「未安装」处理并给出安装指引。
private let kMfluxibleBinResolved: String? = resolveEngineBinary("mfluxible-server", envOverride: "MFLUXIBLE_BIN",
    extraDirs: [homeURL().path + "/.mfluxible/venv/bin"])
private var kMfluxibleBin: String { kMfluxibleBinResolved ?? (homeURL().path + "/.mfluxible/venv/bin/mfluxible-server") }

/// sd-server（stable-diffusion.cpp）的位置：/Applications/sd.cpp 是推荐位置，
/// 也探测 Homebrew 前缀与 PATH。sd-server 的 `--version` 输出
/// "stable-diffusion.cpp version unknown, commit 6f3aac6" 且退出码 0，所以
/// resolveEngineBinary 的版本校验会通过。
/// **注意**：sd-cli 与 sd-server 是两个不同的可执行文件，这里要的是常驻服务的那个。
private let kSdCppBinResolved: String? = resolveEngineBinary("sd-server", envOverride: "SDCPP_BIN",
    extraDirs: ["/Applications/sd.cpp", "/opt/homebrew/bin", "/usr/local/bin"])
private var kSdCppBin: String { kSdCppBinResolved ?? "/Applications/sd.cpp/sd-server" }

/// vmlx 的位置：uv tool 标准安装位 ~/.local/bin，也探测 pipx 位。
/// 注意 vmlx 没有 --version，resolveEngineBinary 的验证循环会全失败，
/// 但它 `hits.first` 的回退仍返回正确路径 —— 这是预期行为，不改 resolveEngineBinary。
private let kVmlxBinResolved: String? = resolveEngineBinary("vmlx", envOverride: "VMLX_BIN",
    extraDirs: [homeURL().path + "/.local/bin", homeURL().path + "/.local/pipx/venvs/vmlx/bin"])
private var kVmlxBin: String { kVmlxBinResolved ?? (homeURL().path + "/.local/bin/vmlx") }

/// 引擎进程的 PATH：把它自己所在目录放最前，再接全部探测目录。
/// 这样无论引擎装在哪个 prefix，它自己拉起的子进程都能找到同伴（splash 的 python 尤其依赖这个）。
private var engineLaunchPath: String {
    let binDir = (engineBin as NSString).deletingLastPathComponent
    return ([binDir] + kSearchDirs).joined(separator: ":")
}
// ==== ENGINE-PATH-RESOLVE-END ====

// ==== THERMAL-BEGIN ====
/// 机器热状态（真实摄氏度）。
///
/// **为什么不用 `pmset -g therm`**：在 Apple Silicon 上它不报告任何数值，
/// 只有三行 "No thermal/performance warning level has been recorded"，
/// 仅在真的触发过热告警时才有内容。所以它被用作**告警行**（有内容才显示），
/// 常规温度另走别的路。
///
/// **为什么不用 `powermetrics`**：macOS 27.0 的采样器全集里没有 `smc`
/// （只有 `thermal`，官方描述是 "thermal pressure notifications"，同样不给 °C），
/// 而且非 root 直接拒绝 —— 菜单栏 App 要静默调用就得配免密 sudo，代价太大。
///
/// 实际取数走 **macmon**（brew，MIT，"Sudoless performance monitoring for Apple
/// Silicon"）：它用 IOHIDEventSystemClient 私有 API 按 PrimaryUsagePage=0xff00 /
/// PrimaryUsage=0x0005 匹配温度传感器，读 kIOHIDEventTypeTemperature 事件，**免 sudo**。
/// 实测本机 CPU/GPU 各一个平均值，随负载实时变化（18.5W→12.9W 时 49.0→47.8°C）。
///
/// 单次采样实测 251–352 ms，**绝不能在主线程调**（会卡住菜单），
/// 所以走后台采样 + 缓存 + 5 秒节流（温度变化很慢，没必要跟着 1 秒轮询跑）。
struct ThermalSample {
    var cpuTemp: Double = 0
    var gpuTemp: Double = 0
    var sysPower: Double = 0
    /// `pmset -g therm` 的告警内容（无告警时为 nil）。与 macmon 独立采样：
    /// 没装 macmon 也要能报告热告警。
    var pmset: String? = nil
    var at: Date = Date()
    /// 是否真拿到了温度（macmon 不可用或传感器读不到时全为 0，不能当成 0°C 显示）
    var hasTemps: Bool { cpuTemp > 0 || gpuTemp > 0 }
}

/// macmon 的位置：复用引擎那套「任意位置探测」，因为登录项启动的 App
/// PATH 里没有 /opt/homebrew/bin，写死会「明明装了却说没有」。找不到则为 nil，上层降级。
private let kMacmonBinResolved: String? = resolveEngineBinary("macmon", envOverride: "MACMON_BIN")

/// 温度分档与配色。阈值按本机实测基线校准：空闲 42–45°C、加载 100 GB 模型时 50°C，
/// 所以 60°C 起算"偏高"、80°C 起算"过热"（Apple Silicon 的降频阈值在 100°C 上下，
/// 到 80°C 已经值得提醒用户）。
///
/// 用 systemGreen/Orange/Red 这类**动态语义色**而非写死十六进制：
/// 它们在深色/浅色模式下各自保证对比度，写死的绿色在深色菜单上会看不清。
enum ThermalLevel {
    case cool, warm, hot
    static func of(_ t: Double) -> ThermalLevel {
        if t >= 80 { return .hot }
        if t >= 60 { return .warm }
        return .cool
    }
    var color: NSColor {
        switch self {
        case .cool: return .systemGreen
        case .warm: return .systemOrange
        case .hot:  return .systemRed
        }
    }
}

enum Thermal {
    /// 采样节流：温度变化很慢（实测 3 秒才动 1°C），5 秒足够，
    /// 也避免每 5 秒白 spawn 一个 250ms 的进程。
    static let minInterval: TimeInterval = 5.0

    private static var cache: ThermalSample?
    private static var lastSampleAt = Date.distantPast
    private static var inflight = false
    private static let lock = NSLock()
    /// macmon 路径解析结果的缓存：`nil` = 还没在后台解析过，`.some(nil)` = 解析过但确实没装。
    ///
    /// **为什么必须有这层缓存**：`kMacmonBinResolved` 的首次惰性初始化会 spawn
    /// `brew --prefix` + `macmon --version`（实测约 180ms）。菜单渲染在主线程，
    /// 直接访问它会让菜单第一秒明显卡顿 —— 所以解析只在后台 tick() 里做，主线程只读缓存。
    /// 解析完成前 `macmonResolved` 为 false，面板先显示中性文案，1 秒内自动补上真实状态。
    private static var resolvedBin: String?? = nil

    /// 是否已完成 macmon 探测。用它区分"还没探测"与"探测过、确实没装"，
    /// 否则装了 macmon 的机器会在第一秒被误判成"未安装"而闪出安装指引。
    static var macmonResolved: Bool {
        lock.lock(); defer { lock.unlock() }
        return resolvedBin != nil
    }

    /// macmon 是否可用（主线程安全，只读缓存）
    static var macmonAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let r = resolvedBin else { return false }
        return r != nil
    }

    /// 最近一次成功的采样（可能为 nil：还没采到 / macmon 不可用）
    static var current: ThermalSample? {
        lock.lock(); defer { lock.unlock() }
        return cache
    }

    /// 采样年龄（秒），用于判断缓存是否过旧
    static var age: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard let c = cache else { return nil }
        return Date().timeIntervalSince(c.at)
    }

    /// 后台触发一次采样。已在飞或未到节流窗口就直接返回，避免堆叠子进程。
    /// pmset（9ms）与 macmon（250-350ms）都在后台跑：pmset 总是采，
    /// 没装 macmon 时面板至少还能报告热告警与原生档位。
    static func tick() {
        lock.lock()
        if inflight || Date().timeIntervalSince(lastSampleAt) < minInterval {
            lock.unlock(); return
        }
        inflight = true
        lastSampleAt = Date()
        lock.unlock()

        // 二进制解析放进后台：kMacmonBinResolved 首次惰性初始化会 spawn
        // `brew --prefix` + `macmon --version`（实测约 180ms），若在主线程取，
        // 菜单第一秒会明显卡一下。放进来后主线程只做节流判断，立即返回。
        DispatchQueue.global(qos: .utility).async {
            var s = ThermalSample()
            s.pmset = pmsetWarning()
            let bin = kMacmonBinResolved          // 首次访问的 ~180ms 开销发生在这里（后台）
            if let bin {
                // -i 100 是最短采样窗口（实测 251ms），-s 1 表示只出一行就退出
                let r = run(bin, ["pipe", "-i", "100", "-s", "1"])
                if r.status == 0, let t = parse(r.out) {
                    s.cpuTemp = t.cpuTemp; s.gpuTemp = t.gpuTemp; s.sysPower = t.sysPower
                }
            }
            s.at = Date()
            lock.lock()
            resolvedBin = .some(bin)              // 记录探测结果，主线程据此决定是否提示安装
            cache = s
            inflight = false
            lock.unlock()
        }
    }

    /// macmon 的 JSON 是一整行，但 stdout 里可能混有进度输出，
    /// 所以从后往前找第一个能解析成对象、且含 temp 段的行。
    static func parse(_ text: String) -> ThermalSample? {
        for line in text.split(separator: "\n").reversed() {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("{"), t.hasSuffix("}"),
                  let data = t.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let temp = obj["temp"] as? [String: Any] else { continue }
            let cpu = (temp["cpu_temp_avg"] as? NSNumber)?.doubleValue ?? 0
            let gpu = (temp["gpu_temp_avg"] as? NSNumber)?.doubleValue ?? 0
            // 全 0 视为无效（传感器不可用时 macmon 就是给 0）
            guard cpu > 0 || gpu > 0 else { continue }
            var s = ThermalSample()
            s.cpuTemp = cpu
            s.gpuTemp = gpu
            s.sysPower = (obj["sys_power"] as? NSNumber)?.doubleValue ?? 0
            s.at = Date()
            return s
        }
        return nil
    }

    /// 原生热压力档位（零成本，无子进程）。四档：nominal/fair/serious/critical。
    static var thermalStateName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:  return "nominal"
        case .fair:     return "fair"
        case .serious:  return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// `pmset -g therm` 的**告警**内容。Apple Silicon 上它平时只有三行
    /// "No ... has been recorded"，那种情况返回 nil（不占菜单位置）；
    /// 真的记录过热告警时，把非 Note 行原样返回。实测约 9ms。
    static func pmsetWarning() -> String? {
        let r = run("/usr/bin/pmset", ["-g", "therm"])
        guard r.status == 0 else { return nil }
        let real = r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Note:") }
        return real.isEmpty ? nil : real.joined(separator: " · ")
    }

    /// **同步**采样一次并写入缓存，返回结果。仅供 CLI 诊断（--thermal）使用：
    /// 命令行里 tick() 的异步结果等不到，必须阻塞拿一次真实数据。
    /// 面板路径不走这里 —— 菜单渲染绝不能等 250ms。
    static func sampleSync() -> ThermalSample? {
        var s = ThermalSample()
        s.pmset = pmsetWarning()
        let bin = kMacmonBinResolved
        if let bin {
            let r = run(bin, ["pipe", "-i", "100", "-s", "1"])
            if r.status == 0, let t = parse(r.out) {
                s.cpuTemp = t.cpuTemp; s.gpuTemp = t.gpuTemp; s.sysPower = t.sysPower
            }
        }
        s.at = Date()
        lock.lock(); resolvedBin = .some(bin); cache = s; lock.unlock()
        return s
    }

    /// 面板上的那一行。三种降级层次，永远有内容可读：
    ///   1. 有 macmon 且拿到温度 → `CPU 46.6°C · GPU 46.8°C · 12.3 W · nominal`
    ///   2. 没拿到温度（macmon 未装/传感器读不到）→ `thermal: nominal`（原生档位，零成本）
    ///   3. pmset 记录过热告警 → 追加告警内容（正常情况下它没有内容，不占位）
    /// 采样年龄超过 3 倍节流窗口时标注 (stale Ns)：宁可标明数据旧了，
    /// 也不要让用户把一个陈旧读数当实时值看。
    static func menuLine() -> String {
        let state = thermalStateName
        guard let s = current else { return "thermal: \(state)" }

        var parts: [String] = []
        if s.hasTemps {
            if s.cpuTemp > 0 { parts.append(String(format: "CPU %.1f°C", s.cpuTemp)) }
            if s.gpuTemp > 0 { parts.append(String(format: "GPU %.1f°C", s.gpuTemp)) }
            if s.sysPower > 0 { parts.append(String(format: "%.1f W", s.sysPower)) }
        } else {
            parts.append("thermal: \(state)")
        }
        if s.hasTemps, state != "nominal" { parts.append("⚠️ \(state)") }

        var line = parts.joined(separator: " · ")
        let a = Date().timeIntervalSince(s.at)
        if a > minInterval * 3 { line += String(format: " (stale %.0fs)", a) }
        if let w = s.pmset { line += " · pmset: \(w)" }
        return line
    }

    /// 面板上的**富文本**版本：温度按分档上色，功耗/分隔符用次级色，形成视觉层次。
    ///
    /// 遵守 WCAG 1.4.1（不得仅用颜色传达信息）：颜色永远伴随 °C 数值本身，
    /// 热压力档位也始终以 nominal/serious 等**文字**出现，色觉障碍用户读数字即可。
    static func menuAttributedLine() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let mono = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let dim: [NSAttributedString.Key: Any] = [
            .font: mono, .foregroundColor: NSColor.tertiaryLabelColor]
        let normal: [NSAttributedString.Key: Any] = [
            .font: mono, .foregroundColor: NSColor.labelColor]

        func seg(_ t: String, _ attrs: [NSAttributedString.Key: Any]) {
            out.append(NSAttributedString(string: t, attributes: attrs))
        }

        let state = thermalStateName
        guard let s = current else {
            // 还没采到：原生档位是零成本的，先给中性可读的一行
            seg("thermal: ", dim)
            seg(state, normal)
            return out
        }

        if s.hasTemps {
            if s.cpuTemp > 0 {
                seg("CPU ", dim)
                seg(String(format: "%.1f°C", s.cpuTemp),
                    [.font: mono, .foregroundColor: ThermalLevel.of(s.cpuTemp).color])
            }
            if s.gpuTemp > 0 {
                if s.cpuTemp > 0 { seg(" · ", dim) }
                seg("GPU ", dim)
                seg(String(format: "%.1f°C", s.gpuTemp),
                    [.font: mono, .foregroundColor: ThermalLevel.of(s.gpuTemp).color])
            }
            if s.sysPower > 0 {
                seg(" · ", dim)
                seg(String(format: "%.1f W", s.sysPower), normal)
            }
            // 档位异常时才追加告警（nominal 是常态，不必占位）
            if state != "nominal" {
                seg("  ", dim)
                seg("⚠ \(state)", [.font: mono, .foregroundColor: NSColor.systemOrange,
                                    .underlineStyle: NSUnderlineStyle.single.rawValue])
            }
        } else {
            seg("thermal: ", dim)
            seg(state, [.font: mono, .foregroundColor: NSColor.secondaryLabelColor])
        }

        let a = Date().timeIntervalSince(s.at)
        if a > minInterval * 3 { seg(String(format: " (stale %.0fs)", a), dim) }
        if let w = s.pmset {
            seg(" · ", dim)
            seg("pmset: \(w)", [.font: mono, .foregroundColor: NSColor.systemRed])
        }
        return out
    }

    /// 未装 macmon 时的引导文案。区分"还没探测完"与"探测过确实没装"：
    /// 前者给中性提示（1 秒内会被真实状态替换），后者明确给出安装命令。
    static var installHintLine: String? {
        guard macmonResolved else { return nil }      // 探测未完成 → 不提示，避免误报
        guard !macmonAvailable else { return nil }    // 已装 → 不提示
        return "brew install macmon"
    }
}
// ==== THERMAL-END ====

/// 当前选中的推理引擎。和 activePort 一样是运行期状态：
/// App 启动和 CLI 入口统一先 syncEngine(cfg.engine)，让下面所有静态方法
/// （二进制路径 / 参数探测 / 健康检查端点）都作用于正确的引擎。
enum Engine: String, Codable, CaseIterable {
    case splash
    case mlx
    case mfluxible
    case vmlx
    /// stable-diffusion.cpp 的常驻服务（sd-server）。与 mfluxible 同为图像引擎，
    /// 两者在 Image 页签上二选一（见 `Config.imageEngine`）。
    /// 补做这个 case 时**必须**把 `Engine` 的全部穷举 switch 一起补齐；
    /// 故意不用 `default:` 掩盖，漏改会变成编译错误而不是运行期静默走错分支。
    case sdcpp

    var displayName: String {
        switch self {
        case .splash:    return "Splash"
        case .mlx:       return "MLX Serve"
        case .mfluxible: return "Mfluxible (Image)"
        case .vmlx:      return "vMLX"
        case .sdcpp:     return "sd.cpp (Image)"
        }
    }

    var defaultPort: String {
        switch self {
        case .splash:    return "8000"
        case .mlx:       return "11234"
        case .mfluxible: return "8420"
        case .vmlx:      return "18000"
        // sd-server 的 `--listen-port` 默认值（help 原文 "default: 1234"）
        case .sdcpp:     return "1234"
        }
    }

    /// 健康检查端点。Splash 是 `/status`，mlx-serve 与 mfluxible 是 `/health`。
    /// **sd.cpp 没有 `/health`**（实测 404）：它最轻的 200 响应是 `/v1/models`，
    /// 所以 sd-server 的存活探测走那个（见 Engine.sdHealthPath 说明）。
    var healthPath: String {
        switch self {
        case .splash:    return "/status"
        case .mlx:       return "/health"
        case .mfluxible: return "/health"
        case .vmlx:      return "/health"
        case .sdcpp:     return "/v1/models"
        }
    }

    /// 能力探测要跑的命令。Splash 的 serve 参数在 `serve --help` 里；
    /// mlx-serve 的 flag 全在顶层 `--help` 里（`serve` 只是子命令）。
    /// mfluxible 没有 serve-flag 语义（配置全走 env），serveFlags() 对它直接返回
    /// 固定小集合、不会真跑这里，保留 ["--help"] 只为语义完整。
    /// sd-server 的 flag 全在顶层 `--help` 里（无子命令），与 mlx 同类。
    var helpArguments: [String] {
        switch self {
        case .splash:    return ["serve", "--help"]
        case .mlx:       return ["--help"]
        case .mfluxible: return ["--help"]
        case .vmlx:      return ["serve", "--help"]
        case .sdcpp:     return ["--help"]
        }
    }

    /// 已安装版本查询的参数。splash/mlx/mfluxible 都接受 --version（输出格式各异），
    /// vMLX 没有 --version（实测 rc=2），版本号改走 dist-info 目录名解析
    /// （见 Service.vmlxInstalledVersion）。
    /// sd-server 的 `--version` 退出码 0，输出
    /// "stable-diffusion.cpp version unknown, commit <hash>" —— 版本号字段是 unknown，
    /// 真正可辨识的是那条 commit hash（见 Service.sdcppInstalledVersion）。
    var versionArguments: [String] {
        switch self {
        case .splash, .mlx, .mfluxible: return ["--version"]
        case .vmlx:                      return []
        case .sdcpp:                     return ["--version"]
        }
    }
}

/// 两个可并行运行的功能页签。
///
/// 双引擎并行的用户可见单位就是它：Chat 与 Image 各自独立启停、互不抢占。
/// Image 页签只有 mfluxible 一个引擎（生图必须走它），所以 `Config` 里
/// 只需要一个 `chatEngine` 字段，不需要对称的 `imageEngine`。
enum Tab: String, Codable, CaseIterable {
    case chat
    case image

    var displayName: String { self == .chat ? "Chat" : "Image" }
}

/// 一个可独立启停的引擎实例 = 页签 + 该页签的引擎 / 端口 / 模型目录覆盖。
///
/// 为什么需要它：Chat 与 Image 是两个**并存**的进程，而全文件的引擎判断读的
/// 都是 `activeEngine`/`activePort`/`activeModelDirOverride` 这三个全局量 ——
/// 全局量只有一个值，装不下两个进程。`Service` 的探测与启停因此全部按 slot 参数化；
/// 需要同时知道两侧状态的地方（CLI `--status`、后续的状态行与内存预检）
/// 就分别构造两个 slot 各查一次。
///
/// slot 是**值语义的快照**：构造出来之后不受配置改动影响，所以可以放心
/// 跨线程传给后台队列（App 的启停就是在后台队列上跑的）。
struct EngineSlot {
    let tab: Tab
    /// chat: `.splash` 或 `.mlx`；image: 恒为 `.mfluxible`
    let engine: Engine
    /// 已归一化的端口（空值在 `slot(_:_:)` 里就替换成该引擎的默认端口）
    let port: String
    let modelDirOverride: String

    /// 该 slot 的可执行文件。与全局 `engineBin` 同一套映射，
    /// 区别是它按 **slot 自己的** engine 取、不读全局量 —— 跨 slot 查询必须如此。
    var bin: String {
        switch engine {
        case .splash:    return kSplashBin
        case .mlx:       return kMlxBin
        case .mfluxible: return kMfluxibleBin
        case .vmlx:      return kVmlxBin
        case .sdcpp:     return kSdCppBin
        }
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    /// 健康检查端点（复用 `Engine.healthPath`：splash 是 `/status`，其余是 `/health`）
    var healthPath: String { engine.healthPath }

    /// 该 slot **独占**的 pidfile —— 双进程隔离的关键：两个页签各记各的 pid，
    /// 停一个绝不会误伤另一个。
    var pidURL: URL { pidFileURL(for: tab) }

    /// 该 slot 在当前配置下要服务的模型名（CLI `--status` 报告用）。
    /// 三个引擎的模型名分别存在三套互不相干的子配置里，只能按引擎取。
    func model(in cfg: Config) -> String {
        switch engine {
        case .splash:    return cfg.model
        case .mlx:       return cfg.mlx.model
        case .mfluxible: return cfg.mfluxible.model
        case .vmlx:      return cfg.vmlx.model
        // sd.cpp 的「模型名」就是扩散模型文件名 —— 它的身份由 .gguf 决定，
        // 不像 mfluxible 那样有一个抽象的 model key
        case .sdcpp:     return cfg.sdcpp.modelPath.isEmpty
                                ? ""
                                : URL(fileURLWithPath: cfg.sdcpp.modelPath).lastPathComponent
        }
    }
}

/// 当前激活页签的引擎。和 activePort 一样是运行期状态：
/// App 启动和 CLI 入口统一先 `applyTab(cfg, tab)`，让下面所有静态方法
/// （二进制路径 / 参数探测 / 健康检查端点）都作用于正确的引擎。
///
/// **双引擎语义**：它表示「**当前激活页签**的引擎」，不再是「全局唯一引擎」。
/// 全文件 60 处 `activeEngine` 引用读的都是它，所以绝大多数位置在切页签后
/// 自动指向正确引擎、无需逐处改动；真正需要跨 slot 的查询走 `EngineSlot`。
var activeEngine: Engine = .splash

/// 当前激活的页签。决定无参 `Service.*` 重载作用到哪一侧、以及 `EngineSlot.pidURL`
/// 落在哪个文件 —— 双进程隔离就靠它。
var activeTab: Tab = .chat

/// 当前生效的配置对象。`applyTab` 同步写入，`Service.activeSlot` 靠它构造 slot。
/// 用引用类型（`Config` 是 class）是有意的：菜单里的各处改动是就地修改同一个对象，
/// 这里始终能看到最新值，不需要每次改完再回灌一遍。
var activeConfig: Config = Config()

/// 当前引擎的可执行文件
var engineBin: String {
    switch activeEngine {
    case .splash:    return kSplashBin
    case .mlx:       return kMlxBin
    case .mfluxible: return kMfluxibleBin
    case .vmlx:      return kVmlxBin
    case .sdcpp:     return kSdCppBin
    }
}

func syncEngine(_ e: Engine) { activeEngine = e }

// Splash 1.0.1 起支持 `--port`，可以有多个实例跑在不同端口上，
// 所以端口不能再是编译期常量。App 启动和 CLI 入口统一先 syncPort(cfg.port)，
// 让下面这些静态方法（lsof / curl / 拼 URL）探到正确的端口。
var activePort: String = "8000"
private var baseURL: String { "http://127.0.0.1:\(activePort)" }

func syncPort(_ p: String) { activePort = p.isEmpty ? activeEngine.defaultPort : p }

/// 按配置里的**当前激活页签**把「引擎 + 端口 + 模型目录覆盖」同步到运行期状态。
/// **任何 Service 探测之前都必须调用** —— 否则会用错二进制、探错端口。
///
/// 等价于 `applyTab(cfg, cfg.activeTab)`：语义是「按激活页签重新同步全局量」，
/// 而不是「切到 Chat」。区别很要紧 —— 改完 mfluxible 端口之类的字段后各调用点
/// 都会调它刷新，若无条件切回 Chat，用户停在 Image 页签时改个端口就会被
/// 打回 Chat、菜单栏立刻显示错的引擎。真正切页签请用 `applyTab`。
func applyConfig(_ cfg: Config) { applyTab(cfg, cfg.activeTab) }

/// 切到指定页签：重设全部运行期全局量，并把老字段 `cfg.engine` 同步成镜像。
///
/// - Parameters:
///   - cfg: 配置对象（会被就地写入 `engine` 镜像，不落盘）
///   - tab: 目标页签
func applyTab(_ cfg: Config, _ tab: Tab) {
    activeConfig = cfg
    let effective: Engine
    switch tab {
    case .chat:
        // Chat 页签不支持图像引擎：老配置若在 `chatEngine` 里留下 .mfluxible / .sdcpp
        // （手改 config.json 或未来字段扩展），按 mlx 兜底而不是崩在 switch 里
        let e: Engine = (cfg.chatEngine == .mfluxible || cfg.chatEngine == .sdcpp)
                         ? .mlx : cfg.chatEngine
        syncEngine(e)
        switch e {
        case .splash:
            syncPort(cfg.port)
            activeModelDirOverride = cfg.modelDirSplash
        case .mlx:
            syncPort(cfg.mlx.port)
            activeModelDirOverride = cfg.mlx.modelDir
        case .mfluxible:
            syncPort(cfg.mfluxible.port)
            activeModelDirOverride = ""
        case .vmlx:
            syncPort(cfg.vmlx.port)
            activeModelDirOverride = ""
        case .sdcpp:
            // 非法 chatEngine 已在上面被兜底成 .mlx，走到这里只为 switch 穷举；
            // 与两个图像引擎同立场：没有「本地模型目录覆盖」语义
            syncPort(cfg.sdcpp.port)
            activeModelDirOverride = ""
        }
        effective = e
    case .image:
        // Image 页签的引擎由 `cfg.imageEngine` 决定：mfluxible 与 sd.cpp 二选一。
        // 两者是**互斥**的 —— 同时跑会把两套 16GB 级权重叠在一起，
        // 加上 Chat 侧就是三份大模型，128GB 也扛不住。
        let ie: Engine = (cfg.imageEngine == .sdcpp) ? .sdcpp : .mfluxible
        syncEngine(ie)
        switch ie {
        case .sdcpp:
            syncPort(cfg.sdcpp.port)
            activeModelDirOverride = ""
        case .mfluxible:
            syncPort(cfg.mfluxible.port)
            activeModelDirOverride = ""
        case .splash, .mlx, .vmlx:
            // 不可能到达（ie 已被上面夹成二元），显式列出以满足穷举、不给 default 留口子
            syncPort(cfg.mfluxible.port)
            activeModelDirOverride = ""
        }
        effective = ie
    }
    activeTab = tab
    // `Config.serveArguments` 的函数体是 `switch engine`（读老字段）。双页签下
    // 真值已经移到 `chatEngine` + `activeTab`，必须把镜像同步回去，否则它会拼出
    // **另一个引擎**的启动参数 —— 那不是显示错，是服务直接起不来。
    cfg.syncLegacyEngine(effective)
}

/// 构造任意页签的 slot，用于跨页签查询（**不改动**任何全局量）。
///
/// 端口在这里就归一化：配置里留空等于「用引擎默认」，而 `EngineSlot.port`
/// 承诺非空，这样 `baseURL` / `pidsOnPort` 不必再各自兜一次空值。
func slot(_ cfg: Config, _ tab: Tab) -> EngineSlot {
    switch tab {
    case .chat:
        let e: Engine = (cfg.chatEngine == .mfluxible || cfg.chatEngine == .sdcpp)
                         ? .mlx : cfg.chatEngine
        switch e {
        case .splash:
            return EngineSlot(tab: .chat, engine: .splash,
                              port: cfg.port.isEmpty ? Engine.splash.defaultPort : cfg.port,
                              modelDirOverride: cfg.modelDirSplash)
        case .mlx, .mfluxible:
            return EngineSlot(tab: .chat, engine: e,
                              port: cfg.mlx.port.isEmpty ? Engine.mlx.defaultPort : cfg.mlx.port,
                              modelDirOverride: cfg.mlx.modelDir)
        case .vmlx:
            return EngineSlot(tab: .chat, engine: .vmlx,
                              port: cfg.vmlx.port.isEmpty ? Engine.vmlx.defaultPort : cfg.vmlx.port,
                              modelDirOverride: "")
        case .sdcpp:
            // 同 applyTab：chatEngine 里的图像引擎值已在上方兜底成 .mlx
            return EngineSlot(tab: .chat, engine: .mlx,
                              port: cfg.mlx.port.isEmpty ? Engine.mlx.defaultPort : cfg.mlx.port,
                              modelDirOverride: cfg.mlx.modelDir)
        }
    case .image:
        let ie: Engine = (cfg.imageEngine == .sdcpp) ? .sdcpp : .mfluxible
        switch ie {
        case .sdcpp:
            // sd.cpp 的"模型目录"语义与其他引擎不同：它吃的是单个 .gguf 文件的绝对路径，
            // 而非模型目录。这里把该路径放进 modelDirOverride，两个消费方都要用：
            //   ① status() 的 sdcpp 分支取 lastPathComponent 当模型名显示
            //      —— /v1/models 恒返回硬编码的 "sd-cpp-local"，显示它等于没说
            //   ② 菜单/CLI 显示"当前模型"时与 splash 的 modelDir 走同一套取值逻辑
            // 以前这里是空串，导致状态行模型名恒为空。
            return EngineSlot(tab: .image, engine: .sdcpp,
                              port: cfg.sdcpp.port.isEmpty ? Engine.sdcpp.defaultPort : cfg.sdcpp.port,
                              modelDirOverride: cfg.sdcpp.modelPath)
        default:
            return EngineSlot(tab: .image, engine: .mfluxible,
                              port: cfg.mfluxible.port.isEmpty ? Engine.mfluxible.defaultPort : cfg.mfluxible.port,
                              modelDirOverride: "")
        }
    }
}

// libproc 常量（直接给字面量，避免依赖 C 宏是否被 Swift 桥接）
private let kProcPidTBSDInfo: Int32 = 3   // PROC_PIDTBSDINFO（实测返回 136 = sizeof(proc_bsdinfo)）
// 纯信息行（不可点）的标记，--dump-menu 靠它区分"信息行"和"置灰的功能项"
private let kInfoTag = 99
// 参数子菜单用的 tag。全部具名，并且统一走 AppDelegate.flagForTag 这张
// tag → flag 映射表 —— "菜单置灰 / 拼命令行时过滤 / validateMenuItem 兜底"三处共用一份真相。
// 以前只硬编码了 kTagCacheDisk，因为当时只有它会因"引擎不认识"而置灰；
// 结果是 Max request size / Max image pixels 的值会被静默丢弃、菜单却仍显示可选。
private let kTagMaxMemory      = 1
private let kTagMaxContext     = 2
private let kTagPort           = 3
private let kTagMaxRequestSize = 4
private let kTagMaxImagePixels = 5
private let kTagCacheDisk      = 6
private let kTagAllowedHost    = 7
private let kTagWebUI          = 8
/// Splash 1.0.2 新增：服务级默认思考强度
private let kTagReasoningEffort = 9
/// Splash 1.1.0 新增四项
private let kTagKvFormat       = 31
private let kTagDraftModel     = 32
private let kTagRevision       = 33
private let kTagLanguageOnly   = 34
/// Splash 1.2.0/1.2.1 新增十项（tag 从 35 起，与既有编号全局唯一）
private let kTagSplashHost     = 35
private let kTagIdleRelease    = 36
private let kTagDecodeShare    = 37
private let kTagRequestTimeout = 38
private let kTagQueueSize      = 39
private let kTagAllowedOrigin  = 40
private let kTagPersistentCache = 41
private let kTagCacheDir       = 42
private let kTagOffline        = 43
private let kTagAllowIdleSleep = 44
/// Splash 1.3.x–1.7.1 新增（tag 从 65 起 —— 既有最大 59，60–64 预留，全局不重号；
/// 99 已被 kInfoTag 占用，分配时跳过）。外露仅 3 项（原则 D），其余为"隐藏"项：
/// 不进菜单，但 tag/门控/字段/拼装全保留，手改 config.json 仍生效（原则 A）。
private let kTagSplashDisableAne       = 65   // --disable-ane（外露，ANE 反向开关）
private let kTagSplashMaxConcurrent    = 66   // --max-concurrent-requests（外露）
private let kTagSplashThinkingBudget   = 67   // --thinking-token-budget（外露）
private let kTagSplashRecalibrateAne   = 69   // --recalibrate-ane（隐藏，与 --disable-ane 互斥）
private let kTagSplashActivations      = 70   // --activations（隐藏，M5 上 auto 即最优）
private let kTagSplashVerifyRows       = 71   // --verify-rows（隐藏）
private let kTagSplashExpertMemory     = 72   // --expert-memory（隐藏，1.6.0 起 auto 为弹性）
private let kTagSplashPleMemory        = 73   // --ple-memory（隐藏）
private let kTagSplashSparseKvMemory   = 74   // --sparse-kv-memory（隐藏）
private let kTagSplashStateFormat      = 75   // --state-format（隐藏）
private let kTagSplashCachedStates     = 76   // --cached-states（隐藏）
private let kTagSplashMaxCacheWrites   = 77   // --max-cache-disk-writes（隐藏）
private let kTagSplashForcedEffort     = 78   // --reasoning-effort（隐藏，与 --default-reasoning-effort 互斥）
private let kTagSplashThinkingEndText  = 79   // --thinking-end-text（隐藏）
private let kTagSplashSamplingDefault  = 80   // --sampling-default（隐藏）
private let kTagSplashChatTemplateFile = 81   // --chat-template-file（隐藏）
private let kTagSplashMmproj           = 82   // --mmproj（隐藏，依赖 --model-dir）
private let kTagSplashServeModelDir    = 104  // --model-dir（隐藏，P2 不外露；与"模型发现目录"modelDirSplash 语义不同）

/// 受引擎能力约束的参数：tag → 引擎上对应的长选项。
///
/// **这是唯一真相来源** —— 菜单置灰（`gatedSubmenu`）、拼命令行时过滤（`Config.serveArguments`）、
/// `validateMenuItem` 兜底、`--engine-flags` 诊断，四处都查这张表。
/// 以前只有 cache-disk 一项做了全链路门控，导致 Max request size / Max image pixels 的配置值
/// 会被静默丢弃而菜单照旧可选；改参数时只改这里就不会再漏。
///
/// 不在表里的两项：
///   - Model：位置参数，永远要传
///   - API Key：通过环境变量 `SPLASH_API_KEY` 注入（`--api-key` 的 default 就是它），
///     环境变量不可能触发 argparse 退出，无需探测
private let kGatedParams: [(tag: Int, flag: String)] = [
    (kTagMaxMemory,      "--max-memory"),
    (kTagMaxContext,     "--max-context"),
    (kTagPort,           "--port"),
    (kTagMaxRequestSize, "--max-request-size"),
    (kTagMaxImagePixels, "--max-image-pixels"),
    (kTagCacheDisk,      "--max-cache-disk"),
    (kTagAllowedHost,    "--allowed-host"),
    (kTagWebUI,          "--no-webui"),
    (kTagReasoningEffort, "--default-reasoning-effort"),
    // Splash 1.1.0 新增：老版本引擎不认识，整组置灰而非传了起不来
    (kTagKvFormat,       "--kv-format"),
    (kTagDraftModel,     "--draft-model"),
    (kTagRevision,       "--revision"),
    (kTagLanguageOnly,   "--language-only"),
    // Splash 1.2.0/1.2.1 新增：同样整组受引擎能力门控。
    // --idle-release 尤其重要：1.2.x 起引擎**默认 10 分钟空闲就卸载权重**，
    // 老引擎没有这个行为 —— 菜单必须让用户能看见并控制这个新默认。
    (kTagSplashHost,      "--host"),
    (kTagIdleRelease,     "--idle-release"),
    (kTagDecodeShare,     "--decode-share"),
    (kTagRequestTimeout,  "--request-timeout"),
    (kTagQueueSize,       "--queue-size"),
    (kTagAllowedOrigin,   "--allowed-origin"),
    (kTagPersistentCache, "--persistent-cache"),
    (kTagCacheDir,        "--cache-dir"),
    (kTagOffline,         "--offline"),
    (kTagAllowIdleSleep,  "--allow-idle-sleep"),
    // Splash 1.3.x–1.7.1 新增：外露 3 项 + 隐藏项全部登记（隐藏 ≠ 删门控，
    // 手改 config.json 的值仍要走同一套 flagAvailable 过滤）。
    (kTagSplashDisableAne,       "--disable-ane"),
    (kTagSplashMaxConcurrent,    "--max-concurrent-requests"),
    (kTagSplashThinkingBudget,   "--thinking-token-budget"),
    (kTagSplashRecalibrateAne,   "--recalibrate-ane"),
    (kTagSplashActivations,      "--activations"),
    (kTagSplashVerifyRows,       "--verify-rows"),
    (kTagSplashExpertMemory,     "--expert-memory"),
    (kTagSplashPleMemory,        "--ple-memory"),
    (kTagSplashSparseKvMemory,   "--sparse-kv-memory"),
    (kTagSplashStateFormat,      "--state-format"),
    (kTagSplashCachedStates,     "--cached-states"),
    (kTagSplashMaxCacheWrites,   "--max-cache-disk-writes"),
    (kTagSplashForcedEffort,     "--reasoning-effort"),
    (kTagSplashThinkingEndText,  "--thinking-end-text"),
    (kTagSplashSamplingDefault,  "--sampling-default"),
    (kTagSplashChatTemplateFile, "--chat-template-file"),
    (kTagSplashMmproj,           "--mmproj"),
    (kTagSplashServeModelDir,    "--model-dir"),
    // Splash 1.7.4 / 1.7.5 新增 4 项。登记在这里 = 同时拿到三件事：
    // gatedSubmenu 的置灰判定、validateMenuItem 的兜底、serveArguments 的 flagAvailable 过滤。
    // 三处共用这张表，不会出现「菜单灰了但照样拼进命令行」那种起不来的组合。
    (kTagSplashShutdownTimeout,  "--shutdown-timeout"),
    (kTagSplashDraftRevision,    "--draft-revision"),
    (kTagSplashWeights,          "--weights"),
    (kTagSplashCacheHistSpacing, "--cache-history-spacing"),
]

/// mlx-serve 专属参数。tag 从 11 起编号，和 Splash 的 1–8 严格分开，
/// 这样同一个 tag 不会在两个引擎下含义不同。
private let kTagMlxPort       = 11
private let kTagMlxHost       = 12
private let kTagMlxCtx        = 13
private let kTagMlxKvQuant    = 14
private let kTagMlxPrefixDisk = 15
private let kTagMlxResident   = 16
private let kTagMlxIdle       = 17
private let kTagMlxPrefixMem  = 21
private let kTagMlxPrefixEnt  = 22
private let kTagMlxResidentMem = 23
private let kTagMlxDrafter    = 18
private let kTagMlxVision     = 19
private let kTagMlxMetrics    = 20
private let kTagMlxMTP        = 24
private let kTagMlxPLD        = 25
/// mlx-serve 26.10.1 新增（tag 从 45 起 —— 35-44 已给 Splash 1.2.x，全局不重号）
private let kTagMlxPleGpu          = 45
private let kTagMlxMtpGreedyTail   = 46
private let kTagMlxMtpDepth        = 47
private let kTagMlxMaxMtpCtx       = 48
private let kTagMlxDecodeAttnQuant = 49
private let kTagMlxEngine          = 50
private let kTagMlxMlxGguf         = 51
private let kTagMlxLanShare        = 52
private let kTagMlxLanDiscover     = 53
private let kTagMlxReasoningBudget = 54
private let kTagMlxNoPreventSleep  = 55
private let kTagMlxSkipMemPreflight = 56
private let kTagMlxOsReserveGib    = 57
private let kTagMlxDspark          = 58
/// API Key 项在能力表里的投影：菜单是否给出"env 注入"这一档，取决于引擎认不认识 --api-key-env
private let kTagMlxApiKeyEnv       = 59
/// mlx-serve 26.11.x 新增（tag 接 Splash 新块从 68 起；99 已被 kInfoTag 占用，跳过）。
/// 外露仅 --no-plugins（插件排障开关），其余为"隐藏"项：不进菜单，
/// 但 tag/门控/字段/拼装全保留，手改 config.json 仍生效（原则 A）。
private let kTagMlxNoPlugins         = 68   // --no-plugins（外露，26.11.3 插件排障）
private let kTagMlxShutdownPersist   = 83   // --shutdown-persist-secs（隐藏；Service.stop 等待窗口跟随它）
private let kTagMlxAne               = 84   // --ane（隐藏，整模型搬 ANE —— 与 Splash 的 FFN 拆分不是一回事）
private let kTagMlxAneSlots          = 85   // --ane-slots（隐藏，依赖 --ane）
private let kTagMlxInt8Qk            = 86   // --int8-qk（隐藏，有损；Flash-Next >2K 不走该路径）
private let kTagMlxW8a8              = 87   // --w8a8 / --no-w8a8（隐藏，仅媒体模型，与文本 LLM 无关）
private let kTagMlxLmHeadMxfp8       = 88   // --lm-head-mxfp8 / --no-…（隐藏，Mac 需显式 opt-in 且有损）
private let kTagMlxMtpMinDepth       = 89   // --mtp-min-depth（隐藏，自适应下界）
private let kTagMlxMtpMaxDepth       = 90   // --mtp-max-depth（隐藏，承接旧 --mtp-depth 的新拼写）
private let kTagMlxDist              = 91   // --dist（隐藏，双机 Thunderbolt RDMA）
private let kTagMlxDistModel         = 92   // --dist-model（隐藏）
private let kTagMlxDistCoordinator   = 93   // --dist-coordinator（隐藏）
private let kTagMlxDistDevice        = 94   // --dist-device（隐藏）
private let kTagMlxDistSplit         = 95   // --dist-split（隐藏）
private let kTagMlxNoPrefixCacheRam  = 96   // --no-prefix-cache-ram（隐藏）
private let kTagMlxWarmupFull        = 97   // --warmup-full（隐藏，基准测试用）
private let kTagMlxLlamaMtpDrafts    = 98   // --llama-mtp-drafts（隐藏，GGUF MTP 路径）
// 99 = kInfoTag，跳过
private let kTagMlxLlamaUbatch       = 100  // --llama-ubatch（隐藏，GGUF 精细调参）
private let kTagMlxAblationProfiles  = 101  // --ablation-profiles（隐藏，须与 key-file 成对）
private let kTagMlxAblationKeyFile   = 102  // --ablation-key-file（隐藏）
private let kTagMlxWiredMarginGib    = 103  // --wired-margin-gib（隐藏，源码隐藏旋钮，非公开契约）

/// mfluxible（图像引擎）专属参数。tag 从 105 起（既有最大 104，99 = kInfoTag，全局不重号）。
/// **不进 kGatedParams / kMlxGatedParams**：那两张表是 LLM serve-flag 门控专属，
/// mfluxible 的配置全走环境变量，没有 flag 可探测，菜单也不走 gatedSubmenu。
private let kTagMfluxModel      = 105  // MFLUXIBLE_MODEL
private let kTagMfluxQuantize   = 106  // MFLUXIBLE_QUANTIZE
private let kTagMfluxLoraPaths  = 107  // MFLUXIBLE_LORA_PATHS
private let kTagMfluxLoraScales = 108  // MFLUXIBLE_LORA_SCALES
private let kTagMfluxPort       = 109  // MFLUXIBLE_PORT
private let kTagMfluxOutputDir  = 110  // MFLUXIBLE_OUTPUT_DIR
private let kTagMfluxCacheLimit = 111  // MFLUXIBLE_MLX_CACHE_LIMIT_MB（MLX 计算结果缓存上限）
private let kTagMfluxWiredLimit = 112  // MFLUXIBLE_MLX_WIRED_LIMIT_MB（MLX wired 锁定内存上限）

/// mlx-serve **图像模型**专属参数（26.11.3 --help 实测）。tag 接既有最大 112 起，全局不重号。
/// 这些 flag 引擎层面是认识的，但只对图像（媒体 DiT）模型有意义，所以除 flagAvailable 外
/// 还要过 ModelCapGate.imageOnly 这道模型分区门；反之 chat 专属项过 .chatOnly。
private let kTagMlxAneImage      = 113  // --ane-image（图像 DiT 的 MLP 份额搬 ANE；实测仅 Krea 族生效，对 minimax_h3_image 无效）
private let kTagMlxAneSplit      = 114  // --ane-split（强制媒体 offload 的 ANE 份额 0..1，不按模型校准）
private let kTagMlxMaxConcurrent = 115  // --max-concurrent（请求队列规模；引擎默认 1）

/// vMLX 引擎专属参数（tag 接既有最大 115 起，全局不重号）。
/// 与 mfluxible 同一纪律：不进 kGatedParams / kMlxGatedParams（那是 LLM serve-flag 门控），
/// 菜单直接列固定档位；defaultTopP / defaultTopK 是隐藏项，不进菜单（手改 config.json 生效）。
private let kTagVmlxPort             = 116  // --port
private let kTagVmlxHost             = 117  // --host
private let kTagVmlxMaxNumSeqs       = 118  // --max-num-seqs
private let kTagVmlxContinuousBatch  = 119  // --continuous-batching
private let kTagVmlxPrefixCache      = 120  // --enable-prefix-cache
private let kTagVmlxEnableThinking   = 121  // --default-enable-thinking
private let kTagVmlxTemperature      = 122  // --default-temperature
private let kTagVmlxLogLevel         = 123  // --log-level
private let kTagVmlxApiKey           = 124  // --api-key（自由文本，经 setVmlxAPIKey 写入）
private let kTagVmlxSpecModel        = 125  // --speculative-model（自由文本，经 setVmlxSpecModel 写入；已摘出菜单）
// 以下 9 项为「实测最优默认值」旋钮。默认值全部来自对 Ornith JANG_4M 的真机冒烟
// （12s 就绪 / 400tok 生成 102.2 tok/s / ssm_companion_l2=true），不是照抄引擎文档。
private let kTagVmlxTextOnly         = 126  // --text-only（默认开，见下方组合说明）
private let kTagVmlxDisableNativeMtp = 127  // --disable-native-mtp（默认开，见下方组合说明）
private let kTagVmlxCacheMemoryMb    = 128  // --cache-memory-mb
private let kTagVmlxSsmStateCacheSize = 129 // --ssm-state-cache-size
private let kTagVmlxKvQuant          = 130  // --kv-cache-quantization
private let kTagVmlxUsePagedCache    = 131  // --use-paged-cache
private let kTagVmlxBlockDiskMaxGb   = 132  // --block-disk-cache-max-gb
private let kTagVmlxMaxTokens        = 133  // --max-tokens
private let kTagVmlxMaxPromptTokens  = 134  // --max-prompt-tokens
private let kTagVmlxNoJit            = 135  // --no-jit
private let kTagVmlxNoBundledDflash2 = 136  // --no-bundled-dflash2（默认开：草稿头会强制关闭 continuous batching）

/// Splash 1.7.4 / 1.7.5 新增的 4 个 serve 参数（tag 接既有最大 136 起，全局不重号）。
/// 全部**外露**：每一项都对应一个用户可感知的行为（停止收尾时长 / 草稿头版本 /
/// 权重加载模式 / SSD 缓存历史点间隔），不是纯排障旋钮。
private let kTagSplashShutdownTimeout  = 137  // --shutdown-timeout（1.7.4；停止时给在跑请求的收尾时间，默认 5s、上限 15s、0/off=立即停）
private let kTagSplashDraftRevision    = 138  // --draft-revision（1.7.4；把 DFlash2 草稿头钉到 branch/tag/commit）
private let kTagSplashWeights          = 139  // --weights（1.7.4；original=按文件存储精度，auto=引擎挑形态，Q8_0 约占一半内存）
private let kTagSplashCacheHistSpacing = 140  // --cache-history-spacing（1.7.5；SSD 缓存历史点间隔，默认 8K、最小 4K；需 --persistent-cache）

/// sd.cpp 引擎专属参数（tag 接既有最大 140 起，全局不重号）。
/// 与 mfluxible/vmlx 同一纪律：**不进 kGatedParams / kMlxGatedParams**（那是 LLM serve-flag
/// 门控表），菜单直接列固定档位；sd-server 的参数集合与 splash/mlx 几乎无交集，
/// 混进通用门控只会让 flagAvailable 探测一个不存在的 flag。
private let kTagSdCppPort           = 141  // --listen-port
private let kTagSdCppHost           = 142  // --listen-ip
private let kTagSdCppModelPath      = 143  // --diffusion-model
private let kTagSdCppLlmPath        = 144  // --llm（text encoder）
private let kTagSdCppVaePath        = 145  // --vae
private let kTagSdCppLoraDir        = 146  // --lora-model-dir
private let kTagSdCppCfgScale       = 147  // --cfg-scale
private let kTagSdCppSteps          = 148  // --steps
private let kTagSdCppSampling       = 149  // --sampling-method
private let kTagSdCppScheduler      = 150  // --scheduler
private let kTagSdCppBackend        = 151  // --backend（默认 te=cpu，崩溃规避）
private let kTagSdCppOutputDir      = 152  // --output-dir
private let kTagSdCppApiKey         = 153  // --api-key
private let kTagSdCppSigmas         = 154  // --sigmas（默认 turbo 预设，实测快 8.2 倍）
private let kTagSdCppMmap           = 155  // --mmap（默认开，与 Qwen4 共存的关键）
private let kTagSdCppMaxPending     = 156  // --max-pending-jobs

/// sd.cpp commit 1f84309 新增的 4 项（tag 紧接着 156 往下排：157…160）。
///
/// ⚠ **这 4 个 tag 必须继续留在「sd.cpp 连续区间」里**：`tabForTag` 靠
/// `kTagSdCppPort...kTagSdCppVaeTiling` 这个区间把它们判成 Image 页签。上界已同步
/// 从 kTagSdCppMaxPending 抬到 kTagSdCppVaeTiling —— 漏改的后果不是编译错误，
/// 而是改一项 sd.cpp 参数后 askRestart 去重启 67 GB 的 Chat 引擎（见那段注释）。
private let kTagSdCppAttnType       = 157  // --attn-type（P0：flash 现在强制开，这里是唯一退路）
private let kTagSdCppResidencyTTL   = 158  // --weight-residency-ttl（空闲多久卸载权重）
private let kTagSdCppMaxRam         = 159  // --max-ram（权重缓冲区宿主内存上限，GiB）
private let kTagSdCppVaeTiling      = 160  // --vae-tiling（VAE 空间分块，降内存峰值）

/// **图像引擎切换**（mfluxible ↔ sd.cpp）。这是 Image 页签唯一的引擎选择入口，
/// 与 Chat 侧的 `chatEngine` 对称。tag 193 / 194 与上面一段拉开距离，
/// 是要表明它们不属于「某个引擎的参数」，而是「选哪个引擎」本身的动作。
private let kTagImageEngineMflux   = 193
private let kTagImageEngineSdcpp   = 194

/// mfluxible 的模型清单探测脚本（Python，跑在引擎自带 venv 里）。
///
/// **为什么不在 Swift 里硬编码 28 条 repo 映射**：那份表会随引擎升级漂移，
/// 变成第二份需要人工同步的真相。这里让引擎自己回答：`mfluxible.models.MODELS`
/// 给出 key→repo，`ModelRevisions` 给出每个 repo 钉死的 commit，
/// `PathResolution` 给出「快照算不算完整」的判据 —— 全部取自引擎源码，零重复维护。
///
/// **为什么不 import 各家族的模型类**：那会拉进 transformers/torch（实测 3–12s/家族）。
/// 改为只把 `get_download_patterns` 这一个 staticmethod 连同它读的类常量抽出来编译执行
/// （AST 取源码片段），拿到与引擎逐字一致的 allow_patterns，全程不 import 模型、不联网、
/// 不加载权重。变体分支（Krea-2 Turbo 的根文件 vs Raw 的 transformer/、
/// Iris Turbo vs Base）也按引擎自己的选择函数判定。
///
/// 完整性判定直接调 `PathResolution._is_snapshot_complete`，与引擎加载时的判据同一份代码：
/// 缺组件、只有 .incomplete、分片索引指向的分片不在盘上、非 pinned commit —— 都不算已下载。
/// Anima / Iris 这类上游 ComfyUI 单文件布局另按其 *_DIR / *_FILE(S) / *_PATTERN 常量判定。
///
/// 输出：每行 `key<TAB>repo`，只含**本机已完整下载**的模型。没有就什么都不输出。
/// 任何异常（venv 缺失 / 引擎升级改了内部结构）都以非 0 退出，调用方退回空列表。
private let kMfluxibleProbeScript = """
import ast, importlib.util, pathlib, sys
TAB = chr(9)
try:
    from mfluxible.models import MODELS
    from mflux.models.common.resolution.model_revisions import ModelRevisions
    from mflux.models.common.resolution.path_resolution import PathResolution
    MR = pathlib.Path(importlib.util.find_spec("mflux").submodule_search_locations[0])
    SR = pathlib.Path(importlib.util.find_spec("mfluxible").submodule_search_locations[0])
except Exception:
    sys.exit(1)
HUB = pathlib.Path(sys.argv[1])

def tree_of(p):
    try:
        return ast.parse(p.read_text(encoding="utf-8"))
    except Exception:
        return None

def modfile(dotted):
    rel = dotted.replace(".", "/")
    for c in (MR.parent / (rel + ".py"), MR.parent / rel / "__init__.py"):
        if c.is_file():
            return c
    return None

CLASSES, CHOOSERS, INDEXED = {}, {}, set()

def index_family(fam):
    if fam in INDEXED:
        return
    INDEXED.add(fam)
    for f in (MR / "models" / fam).glob("**/*.py"):
        t = tree_of(f)
        if t is None:
            continue
        for c in ast.walk(t):
            if not isinstance(c, ast.ClassDef):
                continue
            if c.name.endswith("WeightDefinition"):
                CLASSES.setdefault(c.name, (c, f))
            for fn in c.body:
                if isinstance(fn, ast.FunctionDef) and fn.name == "weight_definition":
                    CHOOSERS.setdefault(c.name, (fn, f))

def const_ns(cdef):
    ns = {}
    for st in cdef.body:
        tgt = st.targets if isinstance(st, ast.Assign) else ([st.target] if isinstance(st, ast.AnnAssign) else [])
        for t in tgt:
            if isinstance(t, ast.Name):
                try:
                    ns[t.id] = ast.literal_eval(st.value)
                except Exception:
                    pass
    return ns

def run_fn(fn, f, ns, **kw):
    body = ast.Module(body=[ast.FunctionDef(name="f", args=fn.args, body=fn.body,
                                            decorator_list=[], returns=None, type_comment=None)],
                      type_ignores=[])
    ast.fix_missing_locations(body)
    g = dict(ns)
    try:
        exec(compile(body, str(f), "exec"), g)
        return g["f"](**kw)
    except Exception:
        return None

class Stub:
    def __init__(self, spec, cfgname):
        self.supports_guidance = spec.supports_guidance
        self.model_name = cfgname
        self.base_model = None
        self.transformer_overrides = {}
        self.text_encoder_overrides = {}

def patterns_for(cname, cfgname, seen=None):
    seen = seen if seen is not None else set()
    if cname in seen or cname not in CLASSES:
        return None
    seen.add(cname)
    cdef, f = CLASSES[cname]
    ns = const_ns(cdef)
    ns[cname] = type(cname, (), dict(ns))
    fn = next((n for n in cdef.body if isinstance(n, ast.FunctionDef) and n.name == "get_download_patterns"), None)
    if fn is None:
        for b in cdef.bases:
            bn = b.id if isinstance(b, ast.Name) else getattr(b, "attr", None)
            if bn:
                r = patterns_for(bn, cfgname, seen)
                if r:
                    return r
        return None
    kw = {"model_name": cfgname} if any(a.arg == "model_name" for a in fn.args.args) else {}
    out = run_fn(fn, f, ns, **kw)
    return [p for p in out if isinstance(p, str)] if out else None

def pick_class(spec, cfgname, dotted):
    mod = dotted.split(":")[0]
    parts = mod.split(".")
    fam = parts[2] if len(parts) > 2 else ""
    index_family(fam)
    famroot = ".".join(parts[:3])
    direct, imported, mods, seen_mods = [], [], [mod], set()
    while mods:
        m = mods.pop(0)
        if m in seen_mods:
            continue
        seen_mods.add(m)
        f = modfile(m)
        t = tree_of(f) if f else None
        if t is None:
            continue
        for n in ast.walk(t):
            if isinstance(n, ast.keyword) and n.arg == "weight_definition":
                v = n.value
                if isinstance(v, ast.Call):
                    v = v.func
                if isinstance(v, ast.Attribute):
                    owner = v.value.id if isinstance(v.value, ast.Name) else None
                    if owner and owner in CHOOSERS:
                        cfn, cf = CHOOSERS[owner]
                        got = run_fn(cfn, cf, {"model_config": Stub(spec, cfgname)})
                        if got is not None:
                            direct.append(getattr(got, "__name__", str(got)))
                    v = v.value
                if isinstance(v, ast.Name) and v.id.endswith("WeightDefinition"):
                    direct.append(v.id)
            if isinstance(n, ast.ImportFrom) and n.module:
                for al in n.names:
                    if al.name.endswith("WeightDefinition"):
                        imported.append(al.name)
                    elif al.name.endswith("Initializer"):
                        mods.append(n.module + "." + al.name)
                if n.module.startswith(famroot):
                    mods.append(n.module)
                    for al in n.names:
                        mods.append(n.module + "." + al.name)
    for n in direct + imported:
        if n in CLASSES:
            return n
    return None

def source_patterns(cname):
    if cname not in CLASSES:
        return []
    cdef, _ = CLASSES[cname]
    ns = const_ns(cdef)
    out = []
    for k, v in ns.items():
        if k.endswith("_PATTERN") and isinstance(v, str):
            out.append(v)
    for k, v in ns.items():
        if not k.endswith("_FILES") or not isinstance(v, dict):
            continue
        d = ns.get(k[:-len("_FILES")] + "_DIR", "")
        for fn in v.values():
            if isinstance(fn, str):
                out.append((d + "/" + fn).lstrip("/"))
    for k, v in ns.items():
        if not k.endswith("_FILE") or not isinstance(v, str):
            continue
        d = ns.get(k[:-len("_FILE")] + "_DIR", "")
        out.append((d + "/" + v).lstrip("/"))
    return out

src = tree_of(SR / "models.py")
if src is None:
    sys.exit(1)
loaders, spec_loader, spec_cfg = {}, {}, {}
for n in ast.walk(src):
    if isinstance(n, ast.Assign) and isinstance(n.value, ast.Call) and getattr(n.value.func, "id", "") == "_loader":
        a = n.value.args[0] if n.value.args else None
        if isinstance(a, ast.Constant) and isinstance(a.value, str):
            for t2 in n.targets:
                if isinstance(t2, ast.Name):
                    loaders[t2.id] = a.value
    if isinstance(n, ast.FunctionDef) and n.name.startswith("_load_"):
        for c in ast.walk(n):
            if isinstance(c, ast.ImportFrom) and c.module and ".variants." in c.module:
                for al in c.names:
                    loaders[n.name] = c.module + ":" + al.name
                break
    if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "ModelSpec":
        kw = {k.arg: k.value for k in n.keywords}
        k, lv = kw.get("key"), kw.get("load")
        cfgname = ""
        if isinstance(lv, ast.Call):
            if lv.args and isinstance(lv.args[0], ast.Constant):
                cfgname = lv.args[0].value
            lv = lv.func
        if isinstance(k, ast.Constant):
            if isinstance(lv, ast.Name):
                spec_loader[k.value] = lv.id
            spec_cfg[k.value] = cfgname

for s in MODELS:
    pin = ModelRevisions.get(s.repo) or ""
    d = HUB / ("models--" + s.repo.replace("/", "--")) / "snapshots"
    snaps = [d / pin] if pin else (sorted(d.iterdir()) if d.is_dir() else [])
    snaps = [p for p in snaps if p.is_dir()]
    if not snaps:
        continue
    cfgname = spec_cfg.get(s.key, "")
    dotted = loaders.get(spec_loader.get(s.key, ""), "")
    cname = pick_class(s, cfgname, dotted) if dotted else None
    pats = patterns_for(cname, cfgname) if cname else None
    if not pats:
        continue
    subs = PathResolution._get_required_subdirs_with_safetensors(pats)
    ok = any(PathResolution._is_snapshot_complete(p, subs, pats) for p in snaps)
    if not ok:
        sp = source_patterns(cname)
        if sp:
            ok = any(PathResolution._patterns_satisfied(p, sp) for p in snaps)
    if ok:
        print(TAB.join([s.key, s.repo]))
"""

/// mlx-serve 26.10.1 起支持 `--api-key-env <VAR>`：密钥从环境变量读，
/// 不再出现在 argv 里（进程表全机可读，`--api-key` 传明文密钥等于挂在橱窗里）。
/// serveArguments 里传的名字和 Service.start 注入的必须一致 —— 单一真相放这里。
private let kMlxApiKeyEnvVar = "MLX_SERVE_API_KEY"

/// MLX 版的能力约束表。语义和 kGatedParams 完全一致：
/// 引擎 `--help` 里没有这个 flag，整组就置灰、且不拼进命令行。
private let kMlxGatedParams: [(tag: Int, flag: String)] = [
    (kTagMlxPort,       "--port"),
    (kTagMlxHost,       "--host"),
    (kTagMlxCtx,        "--ctx-size"),
    (kTagMlxKvQuant,    "--kv-quant"),
    (kTagMlxPrefixDisk, "--prefix-cache-disk"),
    (kTagMlxPrefixMem,  "--prefix-cache-mem"),
    (kTagMlxPrefixEnt,  "--prefix-cache-entries"),
    (kTagMlxResident,   "--max-resident-models"),
    (kTagMlxResidentMem, "--max-resident-mem"),
    (kTagMlxIdle,       "--idle-evict-secs"),
    (kTagMlxDrafter,    "--drafter"),
    (kTagMlxVision,     "--no-vision"),
    (kTagMlxMetrics,    "--metrics"),
    (kTagMlxMTP,        "--mtp"),
    (kTagMlxPLD,        "--no-pld"),
    // 实测 26.9.6 → 26.10.1 的 flag 差集只有 4 项：--ple-gpu / --mlx-gguf /
    // --mtp-greedy-tail / --prefill-decode-share（最后一项本版本不暴露）。
    // 要点两条：
    //   --ple-gpu 是当前在跑的 Qwen3.8-Flash-Next 专属优化（n-gram 表上 GPU）；
    //   --no-decode-attn-quant 是"逃生门"：有损 decode 注意力权重量化（INT8/NVFP4 侧副本）
    //   **自 26.9.6 起就默认 ON**（两版帮助原文逐字相同），这里只补一个显式关断口。
    (kTagMlxPleGpu,          "--ple-gpu"),
    (kTagMlxMtpGreedyTail,   "--mtp-greedy-tail"),
    (kTagMlxMtpDepth,        "--mtp-depth"),
    (kTagMlxMaxMtpCtx,       "--max-mtp-ctx"),
    (kTagMlxDecodeAttnQuant, "--no-decode-attn-quant"),
    (kTagMlxEngine,          "--engine"),
    (kTagMlxMlxGguf,         "--mlx-gguf"),
    (kTagMlxLanShare,        "--lan-share"),
    (kTagMlxLanDiscover,     "--lan-discover"),
    (kTagMlxReasoningBudget, "--reasoning-budget"),
    (kTagMlxNoPreventSleep,  "--no-prevent-sleep"),
    (kTagMlxSkipMemPreflight, "--skip-mem-preflight"),
    (kTagMlxOsReserveGib,    "--os-reserve-gib"),
    (kTagMlxDspark,          "--dspark"),
    (kTagMlxApiKeyEnv,       "--api-key-env"),
    // mlx-serve 26.11.x 新增：外露 1 项 + 隐藏项全部登记（隐藏 ≠ 删门控）。
    // --w8a8 / --lm-head-mxfp8 的负向拼写（--no-…）在 serveArguments 里单独 flagAvailable。
    (kTagMlxNoPlugins,        "--no-plugins"),
    (kTagMlxShutdownPersist,  "--shutdown-persist-secs"),
    (kTagMlxAne,              "--ane"),
    (kTagMlxAneSlots,         "--ane-slots"),
    (kTagMlxInt8Qk,           "--int8-qk"),
    (kTagMlxW8a8,             "--w8a8"),
    (kTagMlxLmHeadMxfp8,      "--lm-head-mxfp8"),
    (kTagMlxMtpMinDepth,      "--mtp-min-depth"),
    (kTagMlxMtpMaxDepth,      "--mtp-max-depth"),
    (kTagMlxDist,             "--dist"),
    (kTagMlxDistModel,        "--dist-model"),
    (kTagMlxDistCoordinator,  "--dist-coordinator"),
    (kTagMlxDistDevice,       "--dist-device"),
    (kTagMlxDistSplit,        "--dist-split"),
    (kTagMlxNoPrefixCacheRam, "--no-prefix-cache-ram"),
    (kTagMlxWarmupFull,       "--warmup-full"),
    (kTagMlxLlamaMtpDrafts,   "--llama-mtp-drafts"),
    (kTagMlxLlamaUbatch,      "--llama-ubatch"),
    (kTagMlxAblationProfiles, "--ablation-profiles"),
    (kTagMlxAblationKeyFile,  "--ablation-key-file"),
    (kTagMlxWiredMarginGib,   "--wired-margin-gib"),
    // 图像（媒体 DiT）专属 flag：引擎认识它们，但是否适用由 ModelCapGate.imageOnly 判
    (kTagMlxAneImage,         "--ane-image"),
    (kTagMlxAneSplit,         "--ane-split"),
    (kTagMlxMaxConcurrent,    "--max-concurrent"),
]

private func flagForTag(_ tag: Int) -> String? {
    (kGatedParams + kMlxGatedParams).first { $0.tag == tag }?.flag
}

/// tag → 该参数依赖的**模型包自带部件/分区**。和 flagForTag 同构，供 validateMenuItem 兜底。
/// 返回数组：一项可能同时受多道模型门约束（如 --mtp 既要包里有 MTP 头，又必须是文本模型），
/// 数组内是 AND —— 全部满足才可用。没登记 = 不依赖模型（只受引擎能力门控）。
///
/// **分区门（.chatOnly / .imageOnly）这张表是 `MLXConfig.serveArguments` 分区守卫的精确镜像**：
/// serveArguments 里凡是带 `!isImage` 守卫的 flag 都在下面登记 .chatOnly，凡是带 `isImage`
/// 守卫的登记 .imageOnly。两处必须同步改 —— 否则会出现"菜单能点、命令行却不拼"
/// （用户以为生效了）或"菜单置灰、命令行还在拼"（白占内存）的缝隙。
/// 隐藏项（不进菜单）也一并登记：validateMenuItem 虽查不到它们的 tag，但这张表
/// 同时充当"哪些 flag 属于哪个分区"的单一真相文档，未来把隐藏项提到菜单时不会遗漏。
private func capGatesForTag(_ tag: Int) -> [AppDelegate.ModelCapGate] {
    switch tag {
    // --mtp 是投机解码：模型包里得真带头，且只对文本生成模型有意义（两道门 AND）
    case kTagMlxMTP:           return [.mtp, .chatOnly]
    // --no-vision 关掉视觉塔：包里得有视觉塔才有意义，且图像包的视觉塔是它的文本编码器，
    // 关掉模型就跑不起来 —— 所以图像模型下同样禁用
    case kTagMlxVision:        return [.vision, .chatOnly]
    // Splash --disable-ane 的 needs="dense_ffn"：ANE FFN 拆分只对 dense 模型生效，
    // MoE 包（专家权重）上整组置灰。探测不到包时 fail open（见 ModelCaps.denseFfn）。
    case kTagSplashDisableAne: return [.denseFfn]
    // ── 文本生成（chat/completion）专属：与 serveArguments 的 !isImage 守卫一一对应。
    // 上下文/KV/前缀缓存/解码注意力量化是 KV-cache 解码器语义，图像 DiT 没有 token 序列；
    // MTP/PLD/drafter/dspark/llama-* 是投机解码路径；.gguf 是文本模型的分发格式。
    case kTagMlxCtx, kTagMlxKvQuant, kTagMlxPrefixMem, kTagMlxPrefixDisk,
         kTagMlxPrefixEnt, kTagMlxNoPrefixCacheRam, kTagMlxPLD, kTagMlxReasoningBudget,
         kTagMlxPleGpu, kTagMlxDrafter, kTagMlxMtpGreedyTail, kTagMlxMtpDepth,
         kTagMlxMtpMaxDepth, kTagMlxMaxMtpCtx, kTagMlxMtpMinDepth, kTagMlxDecodeAttnQuant,
         kTagMlxEngine, kTagMlxMlxGguf, kTagMlxDspark, kTagMlxAne, kTagMlxAneSlots,
         kTagMlxInt8Qk, kTagMlxLmHeadMxfp8, kTagMlxLlamaMtpDrafts, kTagMlxLlamaUbatch:
        return [.chatOnly]
    // ── 图像（媒体 DiT）专属：与 serveArguments 的 isImage 守卫一一对应。
    case kTagMlxAneImage, kTagMlxAneSplit, kTagMlxW8a8, kTagMlxMaxConcurrent:
        return [.imageOnly]
    default:                   return []
    }
}
// sys/proc.h: SIDL=1 SRUN=2 SSLEEP=3 SSTOP=4 SZOMB=5
// 注意 SSTOP 是 4，写成 3(SSLEEP) 会导致暂停永远检测不到
private let kSSTOP: UInt32 = 4
private let kSZOMB: UInt32 = 5

/// 标记两个页签子菜单（见 tabForMenu）。用带前缀的哨兵串而非 "Chat"/"Image"，
/// 避免与任何未来可能出现的同名子菜单撞上。子菜单的 NSMenu.title 不在 UI 显示
/// （显示的是包着它的 NSMenuItem.title），所以拿它做识别对用户不可见。
private let kMenuTabChat  = "tab:chat"
private let kMenuTabImage = "tab:image"

/// 标记需要原地更新的菜单行（见 updateOpenMenuValues）
private let kKpiSpeed = "kpi:speed"
private let kKpiTtft  = "kpi:ttft"
private let kKpiThermal = "kpi:thermal"

private func homeURL() -> URL { FileManager.default.homeDirectoryForCurrentUser }

private var appSupportDir: URL { homeURL().appendingPathComponent("Library/Application Support/SplashMLX") }
private var configURL:     URL { appSupportDir.appendingPathComponent("config.json") }
/// 单页签时代的 pidfile 名。新代码一律走 `pidFileURL(for:)`；这个名字只剩两个用途：
/// ① 升级时把老文件迁到对应页签（见 `migrateLegacyPidFile`）；② `build.sh` 兜底清理。
private let kLegacyPidFileName = "splash-mlx.pid"
/// 指定页签的 pidfile。Chat 与 Image 各占一个文件，两个进程互不覆盖 ——
/// 停 Chat 时若还写同一个文件，Image 的 pid 就被抹掉了（反之亦然）。
///
/// **故意不提供「当前激活页签」的无参便捷版**：pidfile 的读写删全部走
/// `EngineSlot.pidURL`（值语义快照，跨线程安全）。若留一个跟随 `activeTab` 的全局版，
/// 后台启停线程与主线程切页签之间就可能读写到对方的文件，正是双进程隔离要防的错。
private func pidFileURL(for tab: Tab) -> URL {
    appSupportDir.appendingPathComponent("splash-mlx-\(tab.rawValue).pid")
}
private var logOutPath: String { homeURL().appendingPathComponent("Library/Logs/splashmlx.out.log").path }
private var logErrPath: String { homeURL().appendingPathComponent("Library/Logs/splashmlx.err.log").path }

/// mfluxible 的日志按端口落到它自己的安装目录（~/.mfluxible/logs/），与 LLM 引擎的
/// ~/Library/Logs 分开。stdout/stderr 合并写同一文件：uvicorn 访问日志与模型下载/量化
/// 进度交错出现，拆两个文件反而难排查。
private var mfluxibleLogPath: String {
    homeURL().appendingPathComponent(".mfluxible/logs/mfluxible-\(activePort).log").path
}
/// 当前引擎的日志路径（启动重定向 / View runtime log / About 共用这一份真相）
private var engineLogOutPath: String { activeEngine == .mfluxible ? mfluxibleLogPath : logOutPath }
private var engineLogErrPath: String { activeEngine == .mfluxible ? mfluxibleLogPath : logErrPath }

/// 往当前引擎的日志追加一行 App 自己的话（带时间戳）。
///
/// 为什么需要它：引擎的 stdout/stderr 由 posix_spawn 直接重定向进这个文件，
/// 但"我们决定不注入某个非法 env"这类判断只发生在 App 侧 —— 不写进去的话，
/// 用户只会看到服务用默认值起来了，永远不知道自己填的数被忽略了。
/// 追加而非重写：start() 里 createFile 已经先做过一次截断，这里必须用
/// FileHandle 定位到末尾，否则会把引擎刚写的启动输出抹掉。
private func appendEngineLog(_ line: String) {
    let path = engineLogErrPath
    let fm = FileManager.default
    try? fm.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                            withIntermediateDirectories: true)
    if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let text = "[\(fmt.string(from: Date()))] \(line)\n"
    guard let h = FileHandle(forWritingAtPath: path) else { return }
    defer { try? h.close() }
    do { try h.seekToEnd(); h.write(Data(text.utf8)) } catch { /* 日志写不进去不该拖垮启动 */ }
}

/// 用户手动指定的模型目录（空 = 自动发现）。
/// 下面的路径变量和 Service 一样是全局的、拿不到 AppDelegate 的 cfg，
/// 所以由 applyConfig 统一同步进来。每个引擎各存一个。
var activeModelDirOverride: String = ""

/// 从 splash 二进制反推出它的「程序根」——也就是 install/paths.py 里的 ROOT。
/// 布局是 `<X>/bin/splash` + `<X>/libexec/install/paths.py`，
/// 而 `ROOT = parents[1]` 正好是 `<X>/libexec`。
private func splashRootFromBinary() -> String? {
    let resolved = URL(fileURLWithPath: kSplashBin).resolvingSymlinksInPath().path
    var p = resolved
    for _ in 0..<2 { p = (p as NSString).deletingLastPathComponent }   // <X>/bin/splash → <X>
    for cand in [p + "/libexec", p] where
        FileManager.default.fileExists(atPath: cand + "/release.json") { return cand }
    return nil
}

/// Splash 的模型目录 —— **照抄 install/paths.py 的判定**，不写死：
///     PACKAGED = (ROOT)/release.json 存在？
///     MODELS   = ~/Library/Application Support/Splash/models   if PACKAGED（brew 装）
///              = <ROOT>/install/models                          else（源码/解包跑）
/// brew 安装是 PACKAGED；从源码或 release 包解压运行则完全不同，
/// 所以"每台电脑路径不一样"是真实存在的，必须按引擎自己的规则算。
private var splashModelsDir: URL {
    let userData = homeURL().appendingPathComponent("Library/Application Support/Splash/models")
    guard let root = splashRootFromBinary() else { return userData }   // 问不到就退回 brew 默认
    if FileManager.default.fileExists(atPath: root + "/release.json") { return userData }
    return URL(fileURLWithPath: root).appendingPathComponent("install/models")
}

/// mlx-serve 的模型库。默认 `~/.mlx-serve/models`，但它是 `--model-dir` 可改的，
/// 所以用户能手动覆盖（本机默认目录已软链到 /Users/mrt/Models）。
private var mlxModelsDir: URL {
    if !activeModelDirOverride.isEmpty { return URL(fileURLWithPath: activeModelDirOverride) }
    return homeURL().appendingPathComponent(".mlx-serve/models")
}

/// 当前引擎的模型目录（扫描 + Open models folder 用）
private var engineModelsDir: URL {
    if !activeModelDirOverride.isEmpty { return URL(fileURLWithPath: activeModelDirOverride) }
    switch activeEngine {
    case .splash: return splashModelsDir
    case .mlx:    return mlxModelsDir
    // 图像引擎的模型权重由引擎按需下载到 HF 缓存（量化副本另在 ~/.cache/mfluxible），
    // 没有自己的模型库目录 —— Open models folder 指向 HF 缓存最有意义
    case .mfluxible: return hfHubDir
    // vMLX 解析模型时读 HF 缓存（见 VmlxConfig.resolvedModelArg），但「打开模型文件夹」
    // 要展示的是**整个模型库**：用户要求这里就是 ~/Models 根，与 mlx 页签同一处。
    // 两件事分离：hfHubDir 是缓存布局根（含 models--*），Models 根是统一模型库
    //（含 ddalcu/Qwen/incoai 实体包 + hf-hub 缓存子目录）。
    case .vmlx: return unifiedModelsRoot
    // sd.cpp 的模型是用户自己摆好的 .gguf / .safetensors（不分 org/repo 布局），
    // 默认都放在 ~/Models 下的 Kasugai 全家桶里 —— 与 vmlx 同立场，指统一模型库根
    case .sdcpp: return unifiedModelsRoot
    }
}

/// 统一模型库根。用户要求所有模型（实体包与 HF 缓存布局）都在这里统一管理。
/// 与 mlxModelsDir 的区别：mlxModelsDir 默认 `~/.mlx-serve/models`（那是**引擎自己**
/// 的默认目录，本机已软链到 Models，但别处可能不是），这里直接给 Models 根，
/// 不依赖任何引擎的目录约定。
private var unifiedModelsRoot: URL {
    if !activeModelDirOverride.isEmpty { return URL(fileURLWithPath: activeModelDirOverride) }
    return homeURL().appendingPathComponent("Models")
}

// ==== MODEL-CAPS-BEGIN ====
/// 模型包**自带**的能力（MTP 投机头 / 视觉塔）。和 `Service.flagAvailable` 是两条独立门控：
/// 引擎认不认某个 flag 问的是引擎 `--help`；模型有没有某个部件问的是**磁盘上的包**。
/// 两者都满足，菜单项才可用 —— 例如 `--mtp` 引擎认识、但模型没带头，开了也白开。
///
/// 探测依据（均在真机上对两种打包风格实测过）：
///   - MTP：① `mtp/weights.safetensors` sidecar（ddalcu 的 Qwen3.6 包）
///           ② 主分片里带 `.mtp.` 的张量（Qwen3.8-Flash-Next 把 MTP 并进主 shard，
///              形如 `language_model.mtp.*`，无 sidecar、config 里也没有 num_nextn_predict_layers）
///   - Vision：① `model-vision.safetensors` 独立文件 ② 主分片里的视觉张量
///              （`model.visual.*` 或 `vision_tower.*` 两种前缀都见过）③ config.json 的 `vision_config`
///   - Image：图像（媒体）模型分区，判定见 `isImageModelPackage`。mlx-serve 既能跑
///            文本 LLM 也能跑图像扩散包，两类模型的可用参数集合**几乎不重叠**
///            （--ctx-size / 前缀缓存 / MTP 对图像模型毫无意义，反过来 --ane-image /
///            --w8a8 只对媒体 DiT 生效），所以按包类型做菜单门控与启动参数拼装。
struct ModelCaps {
    var mtp: Bool = false
    var vision: Bool = false
    /// dense FFN（非 MoE）。Splash --disable-ane 的 needs="dense_ffn" 门控用。
    /// 默认 true = fail open：包不在盘上/读不到 config 时不误置灰（与 flagAvailable
    /// 的 fail-open 纪律一致）；只有**探测到 MoE 证据**（config 的专家数键 /
    /// *.experts.* 张量）才判 false。GGUF 单文件无目录结构可探，同样 fail open。
    var denseFfn: Bool = true
    /// 图像（媒体）模型包。默认 false = fail open：探不到包 / 读不到 config 时
    /// **按文本模型处理**，保持既有 chat 行为分毫不变 —— 只有读到正向图像证据
    /// （diffusers 管线 / config 的 image 分区）才判 true。
    var isImage: Bool = false
}
/// 按路径缓存：菜单每次展开都重建，不能每次重读几十 MB 的 index.json。
private var modelCapsCache: [String: ModelCaps] = [:]
/// 包「量化身份」badge 缓存（见 packBadge）。与 modelCapsCache 同一理由、同一失效点：
/// 菜单每次展开都会重建整份清单，不能每行都重读 config.json。
private var packBadgeCache: [String: String] = [:]

private func modelCaps(_ path: String) -> ModelCaps {
    if path.isEmpty { return ModelCaps() }
    if let hit = modelCapsCache[path] { return hit }
    let fm = FileManager.default
    var caps = ModelCaps()

    caps.mtp = fm.fileExists(atPath: (path as NSString).appendingPathComponent("mtp/weights.safetensors"))
    caps.vision = fm.fileExists(atPath: (path as NSString).appendingPathComponent("model-vision.safetensors"))

    // 主分片张量名：只读 index.json 的 key（不碰权重本体），失败就保持已有结论。
    let indexPath = (path as NSString).appendingPathComponent("model.safetensors.index.json")
    if let data = try? Data(contentsOf: URL(fileURLWithPath: indexPath)),
       let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let wm = root["weight_map"] as? [String: Any] {
        for k in wm.keys {
            if !caps.mtp, k.hasPrefix("mtp.") || k.contains(".mtp.") { caps.mtp = true }
            if !caps.vision, k.contains(".visual.") || k.hasPrefix("vision_tower.") || k.contains(".vision_tower.") { caps.vision = true }
            // MoE 专家张量是 "非 dense" 的直接证据（各家族打包都带 .experts. 段）
            if caps.denseFfn, k.contains(".experts.") || k.hasPrefix("experts.") { caps.denseFfn = false }
            if caps.mtp && caps.vision && !caps.denseFfn { break }
        }
    }
    // 图像分区：两种打包风格（mlx-serve 自有 config.json 分区 / diffusers 管线）共用一份判定
    caps.isImage = isImageModelPackage(at: URL(fileURLWithPath: path))

    // config.json：vision_config 是视觉的最后一道保险（纯文本模型不会有它）；
    // 专家数键（num_experts / num_local_experts / n_routed_experts）是 MoE 的另一路证据。
    if let data = try? Data(contentsOf: URL(fileURLWithPath: (path as NSString).appendingPathComponent("config.json"))),
       let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if !caps.vision, cfg["vision_config"] != nil { caps.vision = true }
        if caps.denseFfn {
            for key in ["num_experts", "num_local_experts", "n_routed_experts"] {
                if let n = num(cfg[key]), n > 0 { caps.denseFfn = false; break }
            }
        }
    }

    modelCapsCache[path] = caps
    return caps
}

/// 换模型/换引擎/改模型目录后调用，避免拿到上一个包的探测结果。
/// packBadgeCache 一并清：它和 modelCapsCache 同为「按包路径缓存的盘上探测结果」，
/// 失效点完全一致（换模型目录后旧路径的结论必然作废），分开清只会漏。
func invalidateModelCapsCache() {
    modelCapsCache.removeAll()
    packBadgeCache.removeAll()
}
// ==== MODEL-CAPS-END ====

/// Splash 真正把模型包落盘的地方（HF 缓存约定）。
/// 顺序：HF_HUB_CACHE → $HF_HOME/hub → ~/Models/hf-hub → ~/.cache/huggingface/hub
///
/// 为什么插一层 ~/Models/hf-hub：用户要求所有模型都在 ~/Models 下统一管理。
/// 该目录是本机把 HF 缓存**整体迁入** Models 后的真实位置（旧路径
/// ~/.cache/huggingface/hub 保留为指向它的软链，仅作兼容）。
/// 判定用「存在且是目录」而不是硬编码返回：换机/未迁移的机器上该目录不存在，
/// 只有兜底分支才是必然可用的路径，直接返回它会拿到一个必然失败的地址。
private var hfHubDir: URL {
    let env = ProcessInfo.processInfo.environment
    if let h = env["HF_HUB_CACHE"], !h.isEmpty { return URL(fileURLWithPath: h) }
    if let h = env["HF_HOME"], !h.isEmpty {
        return URL(fileURLWithPath: h).appendingPathComponent("hub")
    }
    // 统一模型根：HF 缓存布局（models--<owner>--<name>/）放在 Models/hf-hub 下
    let unified = homeURL().appendingPathComponent("Models/hf-hub")
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: unified.path, isDirectory: &isDir), isDir.boolValue {
        return unified
    }
    return homeURL().appendingPathComponent(".cache/huggingface/hub")
}

// ==== MODEL-KIND-BEGIN ====
/// 目录是否为**图像扩散管线包**（diffusers 布局）。
///
/// 判定依据（真机包实测）：图像包根目录必有 model_index.json，JSON 含 `_class_name`
/// （如 "QwenImage21Pipeline"）及 transformer/vae/scheduler 等组件键；LLM chat 包只有
/// config.json（model_type / architectures），不会有 model_index.json。
/// LLM 侧四处扫描（mlx list 兜底 / splash 托管目录 / 统一模型库根 / HF 缓存）共用这一份真相，
/// 防止图像权重（如 Qwen/Qwen-Image-2.1）泄漏进 chat 模型菜单。
/// mfluxible 图像引擎自己的探测**不走这里**——它列图像包是正确行为。
///
/// fail-open 纪律（与 modelCaps 一致）：读不到 / 解析失败 / 无 `_class_name` → false，
/// 只有「看到管线证据」才正向排除，绝不把正常 chat 模型误杀。
private func isDiffusionPipelinePackage(at dir: URL) -> Bool {
    let indexURL = dir.appendingPathComponent("model_index.json")
    guard let data = try? Data(contentsOf: indexURL),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cls = root["_class_name"] as? String, !cls.isEmpty else { return false }
    return true
}

/// 目录是否为 **splash 引擎可独立服务的模型包** —— Model 菜单收录的唯一判据。
///
/// 为什么需要它：既有的 `isDiffusionPipelinePackage` 只拦图像扩散包，而用户把统一模型根
/// （`~/Models`，布局是 `<org>/<name>/`）设成模型目录时，扫盘会把四类**不是模型**的东西
/// 一并列进菜单，用户选中它们只会起不来服务：
///   ① 图像扩散包（`Qwen/Qwen-Image-2.1`）：归 mfluxible 图像引擎，不该进 splash 菜单；
///   ② HF 缓存容器（`hf-hub/models--Qwen--Qwen-Image-2.1`，只有 refs/ + snapshots/）：
///      真实权重在快照子目录里，容器自身没有可加载载荷；且 HF 缓存布局由第 2 步
///      （`models--<owner>--<name>`）专门解析（还要进快照判 `isVmlxNativePackage`），
///      在这里再收一次只会得到一条加载不了的条目；
///   ③ 草稿头 / 投机解码头（`RadixArk/Qwen4-35B-A3B-Dflash2`）：由引擎自动搭配目标模型
///      使用，本身不是可独立服务的目标模型，正经入口是 `cfg.draftModel`（Custom draft model）；
///   ④ 组件目录 / 空目录（`KasugaiSakura/text_encoders` 只有一份 .safetensors 且无
///      config.json、`hf-hub/blobs` 空目录）：拿不到完整模型载荷。
///
/// **草稿头按名过滤、不限定 owner**：旧逻辑只处理 `incoai/*-DFlash2`，但草稿头在任何 owner
/// 下都不是可服务目标 —— `RadixArk/Qwen4-35B-A3B-Dflash2` 就是实测反例。
/// 只匹配条目**名**、绝不递归内容：`dealignai/...-GGUF` 里带一个 `dflash2` **子目录**
/// （引擎自己搭配的草稿头就放在那儿），递归判定会把真模型误杀。
/// 三种写法都认：家族名里的 `dflash2`、`-draft` 后缀、`draft-` / `draft_` 前缀 ——
/// 前缀**必须带分隔符**，否则 `draftsman-model` / `drafting` / `drafter-x` 这类合法模型
/// 会被误杀（`draft-qwen-1b` 仍拦住）。判定集中在 `isDraftHeadEntryName`。
///
/// **HF 缓存的调用纪律**：对 `models--<owner>--<name>` **容器目录**不要整体调本函数 ——
/// 容器名会命中规则②的 `models--` 前缀判定（整份缓存列表被清空，QA 已实证），容器自身
/// 也没有载荷。调用方必须传快照目录（`hfCacheSnapshot`）并传**剥离前缀后的真实名**；
/// 名字类规则可以直接用 `isDraftHeadEntryName` 判容器名（容器名就是真实模型名，
/// 且不依赖 `refs/main` —— 只落了 snapshots、没写 refs/main 的条目也要拦住）。
///
/// **fail-open 纪律**（与 `packBadge` / `modelCaps` 一致）：目录读不到 / IO 失败一律返回 true
/// （保留列出）。读不到不等于「确认没有模型文件」，不能因为一次权限失败就把模型从菜单里
/// 抹掉 —— 让用户彻底选不到自己下好的包，比多列一个垃圾条目严重得多。
private func isServableSplashPackage(at dir: URL, entryName: String) -> Bool {
    let fm = FileManager.default

    // ① 图像扩散包：复用 isDiffusionPipelinePackage，本文件对「是不是 diffusers 包」
    //    只有一份真相（isImageModelPackage / packBadge 也走它），绝不另造第二份判定。
    if isDiffusionPipelinePackage(at: dir) { return false }

    let lowerName = entryName.lowercased()

    // ② HF 缓存容器：真实权重在 snapshots/<rev>/ 里，容器目录自身无载荷。
    //    名字前缀是结构性证据（huggingface_hub 的固定命名），snapshots/refs 是内容证据，
    //    两者任一成立即排除。refs 存在但 snapshots 缺失也排除：那说明条目没下完。
    if lowerName.hasPrefix("models--") { return false }
    var isDir: ObjCBool = false
    for sub in ["snapshots", "refs"] {
        let subURL = dir.appendingPathComponent(sub)
        if fm.fileExists(atPath: subURL.path, isDirectory: &isDir), isDir.boolValue { return false }
    }

    // ③ 草稿头 / 投机解码头：按条目名判定（任意 owner，不比 owner）。判定集中在
    //    isDraftHeadEntryName —— HF 缓存路径也复用它，单一真相。
    if isDraftHeadEntryName(entryName) { return false }

    // ④ 无模型载荷：要枚举根目录内容，读不到就 fail-open 保留（见函数头纪律）。
    //    这里返回 true 而非 false：一次 IO 失败不等于「确认空目录」。
    guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return true }
    let lowered = entries.map { $0.lowercased() }
    // GGUF 必须是**常规文件**、且不是 mmproj：投影器（`mmproj-BF16.gguf`）不是模型，
    // 只放投影器的目录过去会被当成模型列出来；而名叫 `fake.gguf` 的**目录**只看后缀
    // 也会命中 —— 两条都是 QA 实测出来的漏网。
    let hasGGUF = entries.contains { raw in
        let l = raw.lowercased()
        guard l.hasSuffix(".gguf"), !l.hasPrefix("mmproj") else { return false }
        return isRegularFile(at: dir.appendingPathComponent(raw))
    }
    let hasConfig      = lowered.contains { $0 == "config.json" }
    let hasSafetensors = lowered.contains { $0.hasSuffix(".safetensors") }
    // 部分 mlx 量化包用 .npz 权重（无 safetensors）：与 safetensors 同等地位，
    // 否则会被当空包隐藏。
    let hasNPZ         = lowered.contains { $0.hasSuffix(".npz") }
    // Splash 自有布局（*-Splash 包）用 layout.json / manifest.json 声明分片，
    // 根目录既无 GGUF 也无 config.json —— 不认这一条会把它们当空包误杀。
    let hasSplashLayout = lowered.contains { $0 == "layout.json" || $0 == "manifest.json" }

    // 三种可独立服务的形态任一成立即保留：
    //   GGUF 单文件 / 分片、mlx-serve 原生包（config.json + 权重）、Splash 自有布局。
    // 「只有权重没有 config.json」是组件目录（text_encoder / vae）的特征，
    // 单独一份权重文件不构成可加载的模型包。
    return hasGGUF || (hasConfig && (hasSafetensors || hasNPZ)) || hasSplashLayout
}

/// 草稿头 / 投机解码头**按条目名**的判定（任意 owner，不比 owner）。
///
/// 抽成独立函数是因为它有两类调用者：`isServableSplashPackage` 的规则③，以及 HF 缓存
/// 路径 —— 后者的容器目录名是 `models--<owner>--<name>`，不能整体喂给
/// `isServableSplashPackage`（会命中 `models--` 前缀规则误杀），但**名字**恰恰是容器
/// 目录唯一能提供的可靠证据，所以单独复用它。
///
/// 三种写法都要认：家族名里的 `dflash2`、`-draft` 精确后缀、`draft-` / `draft_` 前缀。
/// 前缀必须带分隔符：`draftsman-model` / `drafting` / `drafter-x` 都是合法模型名，裸
/// `hasPrefix("draft")` 会把它们误杀（`draft-qwen-1b` 仍被拦住）。反向也一样 ——
/// `-draft` 用精确后缀匹配，`something-drafter` 不受影响。
private func isDraftHeadEntryName(_ entryName: String) -> Bool {
    let lowerName = entryName.lowercased()
    if lowerName.contains("dflash2") { return true }
    if lowerName.hasSuffix("-draft") { return true }
    if lowerName.hasPrefix("draft-") || lowerName.hasPrefix("draft_") { return true }
    return false
}

/// 是否为 **常规文件**（跟随软链：HF 快照里的权重是指向 blobs 的软链，必须算文件）。
/// 用途：`hasGGUF` 不能只看后缀 —— 名叫 `fake.gguf` 的**目录**会命中。
///
/// **为什么不用 `resourceValues(.isRegularFileKey)`**：它是 `lstat` 语义、**不解析软链**，
/// 对指向真文件的软链返回 false。而 HF 仓库（`snapshots/<rev>/` 里全是 `lrwxr-xr-x`
/// 指向 `blobs/`）和用户手工搭的软链布局（`~/Models/<owner>/<pkg>/model.gguf -> ../../.blobs/x`）
/// 里权重都是软链 —— 用它会让「只有 GGUF 载荷的包」被整包判成不可服务而静默丢弃。
/// 这个函数存在的唯一理由就是处理这种布局，注释这行防止后人把它"优化"回 lstat 语义。
///
/// **为什么不用 `resolvingSymlinksInPath()`**：多一次路径解析；且它会把 `/tmp`
/// 改写成 `/private/tmp` 之类的真实路径，将来若有人拿返回值做路径比较会踩坑。
/// `fileExists` 本身已是 `stat` 语义（跟随软链），一次调用就够，不必再解析一次。
///
/// 行为矩阵（实测 7 个用例，含 QA 夹具与 `/tmp` 独立工装双向验证）：
///   软链 → 真文件 = true；悬空软链 = false（跟随失败）；真目录 = false；
///   软链 → 目录 = false（`isDirectory` 出参同样跟随软链）；
///   名为 `fake.gguf` 的**目录** = false（`hasGGUF` 的既有陷阱，不能被后缀骗过）；
///   悬空软链 → 目录 = false。
/// 读不到属性返回 false（此时条目已被枚举出来，属性读取失败属异常，宁可不认它）。
private func isRegularFile(at url: URL) -> Bool {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
    return !isDir.boolValue
}

/// 是否为 **vMLX 原生包**（JANG 量化包 / vMLX 定制包）。
///
/// 判据：包根带 `jang_config.json`（JANG 的采样/思考/上下文预设）
/// 或 `vmlx_mtp_tuning.json`（原生 MTP 调参档）。这两个文件属 vMLX / JANG
/// 生态专有，通用 mlx-community 包与 splash 包都没有 —— 真机实测
/// `~/Models` 下 6 个实体包 + 5 个 HF 缓存包里**只有 Ornith 命中**。
///
/// **为什么放在文件作用域**：它有两个调用面 —— vMLX 菜单（AppDelegate 方法体）与
/// 顶层的 `--models` 诊断分支。后者在 AppDelegate 之外，够不到 `private` 成员
/// （`isServableSplashPackage` / `isDiffusionHFCacheEntry` 本来就是自由函数，正是这个原因）；
/// 而「诊断与菜单必须是同一份真相」是这条判定存在的意义，所以两侧共用同一份实现。
private func isVmlxNativePackageDir(_ dir: URL) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: dir.appendingPathComponent("jang_config.json").path) { return true }
    if fm.fileExists(atPath: dir.appendingPathComponent("vmlx_mtp_tuning.json").path) { return true }
    return false
}

/// HF 缓存条目 → 当前快照目录（`refs/main` 指向的那份）。读不到返回 nil。
/// 与 `VmlxConfig.resolvedModelArg` 同一套解析规则（refs/main 必须 trim）。
/// 文件作用域的理由同上（菜单与 `--models` 诊断共用）。
private func hfCacheSnapshotDir(_ entryDir: URL) -> URL? {
    let refs = entryDir.appendingPathComponent("refs/main")
    guard let commit = (try? String(contentsOfFile: refs.path))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !commit.isEmpty else { return nil }
    let snap = entryDir.appendingPathComponent("snapshots").appendingPathComponent(commit)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: snap.path, isDirectory: &isDir),
          isDir.boolValue else { return nil }
    return snap
}

/// HF 缓存条目目录（models--<owner>--<name>）是否为图像扩散包。
/// HF 缓存的真实文件在 snapshots/<rev>/ 下（blobs 只是内容寻址存储），
/// 必须进到快照目录才能用 isDiffusionPipelinePackage 判定。
/// 任一快照命中即判图像包；快照读不到（未下载完 / 只有 blobs）→ false，
/// 保持既有「有条目就列出」的 fail-open 行为，不误杀。
private func isDiffusionHFCacheEntry(_ entryDir: URL) -> Bool {
    let fm = FileManager.default
    let snapsDir = entryDir.appendingPathComponent("snapshots")
    guard let revs = try? fm.contentsOfDirectory(atPath: snapsDir.path) else { return false }
    for rev in revs where !rev.hasPrefix(".") {
        let snap = snapsDir.appendingPathComponent(rev)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: snap.path, isDirectory: &isDir), isDir.boolValue else { continue }
        if isDiffusionPipelinePackage(at: snap) { return true }
    }
    return false
}

/// 目录是否为 **mlx-serve 的图像（媒体）模型包**。真机两种打包风格都要认：
///   ① mlx-serve 自有分区包（ddalcu/MiniMax-H3-Image-MLX-Serve-8bit）：config.json 里
///      `"partition": "image"`，或 `"tasks": ["t2i", "edit"]`；
///   ② diffusers 布局（Qwen/Qwen-Image-2.1）：根有 model_index.json 含 `_class_name`
///      —— 直接复用 `isDiffusionPipelinePackage`，绝不另造第二份判定（单一真相）。
///
/// fail-open 纪律（与 modelCaps 其余项一致）：读不到 / 解析失败 / 无图像证据 → false，
/// 即「按文本模型处理」。这样图像门控永远不会误伤 chat 模型的既有行为。
private func isImageModelPackage(at dir: URL) -> Bool {
    if isDiffusionPipelinePackage(at: dir) { return true }
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
          let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    if let partition = cfg["partition"] as? String, partition.lowercased() == "image" { return true }
    // tasks 是 mlx-serve 图像包声明的用途集合（t2i = text-to-image，edit = 图像编辑）。
    // 只认这几个明确的图像用途字面量，避免把别的分区（audio/video）误判成图像。
    if let tasks = cfg["tasks"] as? [Any] {
        let imageTasks: Set<String> = ["t2i", "text-to-image", "edit", "image-edit"]
        for t in tasks {
            if let s = t as? String, imageTasks.contains(s.lowercased()) { return true }
        }
    }
    return false
}

/// 模型清单条目名 → 包目录。
/// `mlx-serve list` 给的是 `org/repo` 短名，盘上落在 `<模型目录>/<org>/<repo>`；
/// Custom 入口也允许直接填绝对路径，所以带 "/" 的原样用（与
/// `MLXConfig.resolvedModelPath` 同一口径，只是那边多了「不存在就退回按需加载」的语义，
/// 这里只负责拼路径、存在性交给调用方判）。
private func mlxPackageDir(_ name: String) -> URL {
    if name.hasPrefix("/") { return URL(fileURLWithPath: name) }
    return mlxModelsDir.appendingPathComponent(name)
}

/// 给菜单条目用的**量化身份 badge**（简短英文串，空串 = 不加 badge）。
///
/// 为什么需要它：mlx-serve 的立场是 "any MLX model with a supported architecture"，
/// 官方 registry 里既收自家转换包、也收上游原始包 —— 所以**不做白名单过滤**
/// （过滤会与官方立场冲突，也违反 @4670 的纪律「只列 `list` 实际输出的包」）。
/// 但两者的内存代价差一倍（Qwen-Image-2.1：上游 BF16 实测峰值 30.35 GB vs
/// 官方 8bit 转换包 README 声明 12.95 GB），用户在菜单里看不出区别就会踩坑。
/// badge 就是这个「一眼可辨」：
///   有量化 + 有位宽    → "MLX 4-bit" / "MLX 8-bit"（位宽为整数不带小数，浮点按 %.1f）
///   有 quantization 无位宽键 → "MLX quantized"
///   无根 config.json **且有 model_index.json** → "upstream BF16"（上游 diffusers 原始包，
///                                              引擎能加载但未量化）
///   其它一切情形        → ""（不加 badge）
///
/// 位宽键有两种写法，必须都认：自家 iQ/8bit 包用 `bits`，而官方
/// `ddalcu/Qwen-Image-2.1-MLX-Serve-8bit` 用 `dit_bits` / `te_bits`（DiT 与 text
/// encoder 分别量化）。只认 `bits` 会让那个官方包漏判成 upstream BF16 —— 恰好是最不该误标的一个。
///
/// **fail-open 纪律**（与 `ModelCaps.isImage` / `flagAvailable` 一致）：探测失败一律返回空串。
/// "upstream BF16" 是个带贬义的判断（= 没量化、吃双倍内存），误标比不标更糟，
/// 所以判它需要**两个条件同时成立**：包目录存在、根目录没有 config.json，
/// **且**根目录确有 `model_index.json`（diffusers 管线的标志文件，正向证据）。
/// 「没有 config.json」只是必要条件而非充分条件 —— Splash 专属布局
/// （`incoai/*-Splash`：layout.json / manifest.json / target/ / draft/）、GGUF 单文件、
/// 以及任何未知布局同样没有根 config.json，它们**不是** diffusers 上游包，
/// 绝不能被扣上这个帽子。没有正向证据就返回空串。
/// 同理：目录读不到 / JSON 解析失败 / 有 config.json 但无 quantization，全部不标。
private func packBadge(_ dir: URL) -> String {
    let path = dir.path
    if path.isEmpty { return "" }
    if let hit = packBadgeCache[path] { return hit }

    let fm = FileManager.default
    var isDir: ObjCBool = false
    // 第一道 fail-open：包目录本身探不到（未下载 / GGUF 单文件 / 权限问题）→ 不标。
    // 注意这里绝不能顺手判成 upstream BF16：读不到不等于「确认没有 config.json」。
    guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
        packBadgeCache[path] = ""
        return ""
    }

    let cfgURL = dir.appendingPathComponent("config.json")
    // 第二道：根 config.json 不在。但「不在」**不足以**判 upstream BF16 —— 还需要
    // 正向证据 model_index.json（diffusers 管线的标志文件，含 `_class_name`）。
    // 复用 isDiffusionPipelinePackage 而不是自己再 fileExists 一次：本文件对
    // 「是不是 diffusers 包」只有一份真相（isImageModelPackage 也走它），
    // 另造第二份判定迟早会与它分叉。它比裸 fileExists 更严（还要求 JSON 可解析、
    // _class_name 非空），解析失败即 fail-open 不标，与本函数的纪律一致。
    // 反例：incoai/*-Splash（layout.json / manifest.json / target/ / draft/）同样没有
    // 根 config.json，但它不是 diffusers 上游包 —— 没有 model_index.json，必须不标。
    if !fm.fileExists(atPath: cfgURL.path) {
        let badge = isDiffusionPipelinePackage(at: dir) ? "upstream BF16" : ""
        packBadgeCache[path] = badge
        return badge
    }

    // 第三道：config.json 在但读不出/解析不了 → 不标（不能因为一次 IO 失败就扣帽子）。
    guard let data = try? Data(contentsOf: cfgURL),
          let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        packBadgeCache[path] = ""
        return ""
    }
    // 第四道：没有 quantization 字典（未量化的 mlx-serve 自有包）→ 判据不适用，不标。
    guard let q = cfg["quantization"] as? [String: Any] else {
        packBadgeCache[path] = ""
        return ""
    }

    let badge: String
    // bits（iQ-MLX / 8bit 包）优先，缺失退回 dit_bits（官方 Qwen-Image-2.1 转换包）。
    if let bits = num(q["bits"]) ?? num(q["dit_bits"]), bits > 0 {
        // 整数位宽不带小数点（4 → "4-bit"）；非整数按一位小数（4.7 → "4.7-bit"）。
        let width = (bits == bits.rounded()) ? String(Int(bits.rounded())) : String(format: "%.1f", bits)
        badge = "MLX \(width)-bit"
    } else {
        badge = "MLX quantized"
    }
    packBadgeCache[path] = badge
    return badge
}

/// 目录是否「看起来是模型包」：根有 config.json / model_index.json，或任一 *.safetensors。
/// 供目录扫描兜底（mlx-serve list 失败时）排除**非模型目录**——用户可能把无关目录
/// 放进模型库（如 WorkBuddy/files），旧逻辑只因它在 <models>/<owner>/ 下就当成幻影
/// 模型混进菜单。注意这是「正向证据」判定而非完整性判定：incoai 死包（manifest.json
/// 布局）三种 marker 都没有，同样不收——它本来就无法被 LLM 引擎加载。
private func looksLikeModelPackage(at dir: URL) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: dir.appendingPathComponent("config.json").path) { return true }
    if fm.fileExists(atPath: dir.appendingPathComponent("model_index.json").path) { return true }
    if let entries = try? fm.contentsOfDirectory(atPath: dir.path),
       entries.contains(where: { $0.hasSuffix(".safetensors") }) { return true }
    return false
}
/// 模型清单里的一个条目：名字 + 它属于哪个**服务分区**。
///
/// 为什么需要 kind：mlx-serve 一个引擎同时服务文本模型和图像模型，两者的可用参数
/// 集合几乎不重叠（见 ModelCapGate.chatOnly / .imageOnly）。菜单必须**分组显示**：
/// 上一版的做法是把 image 直接过滤掉（防止图像权重泄漏进 LLM 菜单），
/// 但那样用户就**根本选不到**图像模型了。分组是两边都要的解：既不混排
/// （分组隔离，不会把图像包当成 chat 模型误选），又能选到。
///
/// splash / mfluxible 两个引擎的清单不分类型（splash 只服务文本，mfluxible 只服务图像），
/// 统一标 `.chat` / `.image` 但渲染时不分组 —— 分组只对 mlx 生效。
struct ModelEntry {
    /// 清单上的名字（org/repo，或 mfluxible 的模型 key）
    var name: String
    /// 服务分区（判定依据：`mlx-serve list` 的 TYPE 列，兼容无 TYPE 的老输出时退回包 marker）
    var kind: ModelKind
}

/// 模型的服务分区。只用三个值 —— 引擎 TYPE 列里 embedding/vision/audio/text
/// 对 LLM 菜单而言全部归入 `other`（不进任何一组）：那些类型两个 LLM 引擎都跑不了，
/// 列出来只会让用户选到一个起不来的服务。
enum ModelKind {
    /// 文本生成（TYPE = chat / completion）
    case chat
    /// 图像生成（TYPE = image）
    case image
    /// 其它类型（embedding / vision / audio / text）：不进 LLM 菜单
    case other

    /// `mlx-serve list` 的 TYPE 列 → 分区。未知类型归 other（宁缺毋滥，
    /// 引擎以后新增的类型不会默默混进 chat 组 —— 与上一版白名单纪律一致）。
    init(listType raw: String) {
        switch raw.lowercased() {
        case "chat", "completion": self = .chat
        case "image":              self = .image
        default:                   self = .other
        }
    }
}
// ==== MODEL-KIND-END ====
// ==== MFLUXIBLE-MODELS-BEGIN ====
/// mfluxible 的「本机已下载模型」探测。**与两个 LLM 引擎同一原则：只列本机真有的，
/// 绝不列引擎支持的幻影清单。**
///
/// 与 LLM 侧的差异在于 mfluxible 没有 `list` 子命令，且它的模型 key（qwen-image-2.1）
/// 与 HF repo（Qwen/Qwen-Image-2.1）不是一回事，所以必须：
///   ① 扫 hfHubDir 的 models--<owner>--<name>/snapshots/<pinned-commit>/；
///   ② 判完整性（缺组件 / .incomplete / 分片缺失都不算）；
///   ③ 把 repo 反查成 key。
/// ②③ 全部交给引擎自己的源码回答（见 kMfluxibleProbeScript），Swift 侧不留第二份映射表。
///
/// **线程纪律照抄 Thermal**：探测要 spawn 一个 Python 进程（空缓存实测 ~0.15s，
/// 命中缓存 ~0.5s），菜单渲染在主线程，绝不能在那里等 —— 所以探测只在后台 tick() 里做，
/// 主线程只读缓存。缓存未就绪时返回空列表，由 modelItems 显示 "(no downloaded models)"，
/// 一秒内自动补上真实清单。
enum MfluxibleModels {
    /// 清单缓存复用 installedModels 的 60 秒口径（模型库很少变）。
    static let minInterval: TimeInterval = 60.0

    private static var cache: [String] = []
    private static var lastProbeAt = Date.distantPast
    private static var inflight = false
    /// 是否已完成过至少一次探测。用它区分"还没探测"与"探测过、本机确实没有"。
    private static var resolved = false
    private static let lock = NSLock()

    /// 主线程安全：只读缓存，永不 spawn。
    static var current: [String] {
        lock.lock(); defer { lock.unlock() }
        return cache
    }

    /// 是否已探测过（CLI 用它决定要不要同步等一次结果）
    static var isResolved: Bool {
        lock.lock(); defer { lock.unlock() }
        return resolved
    }

    /// 换引擎 / 换模型目录 / 改 HF 缓存位置后调用，强制下次重新探测。
    static func invalidate() {
        lock.lock(); defer { lock.unlock() }
        lastProbeAt = .distantPast
        resolved = false
    }

    /// CLI 专用：把同步探测的结果记进缓存，让同一进程内的后续调用直接复用
    /// （--dump-menu 会构建两遍菜单）。App 路径不走这里 —— 它由 tick 写缓存。
    static func storeForCLI(_ list: [String]) {
        lock.lock(); defer { lock.unlock() }
        cache = list
        resolved = true
        lastProbeAt = Date()
    }

    /// 后台触发一次探测。已在飞或未到节流窗口就直接返回，避免堆叠子进程。
    static func tick() {
        lock.lock()
        if inflight || Date().timeIntervalSince(lastProbeAt) < minInterval {
            lock.unlock(); return
        }
        inflight = true
        lastProbeAt = Date()
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let list = probeSync()
            lock.lock()
            cache = list
            resolved = true
            inflight = false
            lock.unlock()
        }
    }

    /// 同步探测（CLI 与后台 tick 共用）。任何失败都退回空列表 —— 不报错、不列幻影。
    static func probeSync() -> [String] {
        // 必须用 **venv 里的** python：它靠 pyvenv.cfg 自己定位 site-packages。
        // 不能解析软链后直接跑 uv 托管解释器再靠 PYTHONPATH 补 —— 实测 `-I`/`-E`
        // 都会连 PYTHONPATH 一起忽略（隔离模式的语义），那样必然 ModuleNotFoundError。
        guard let python = mfluxiblePython() else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // -s：跳过用户 site-packages（~/.local/lib/...），只认 venv 自己的包，
        // 避免用户全局装的另一个 mflux 版本干扰判定。
        p.arguments = ["-s", "-c", kMfluxibleProbeScript, hfHubDir.path]
        var env = ProcessInfo.processInfo.environment
        // 只读探测，绝不触发网络：HF/transformers 全离线，且钉在我们要扫的那个缓存上
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_CACHE"] = hfHubDir.path
        env["HOME"] = homeURL().path
        // 清掉可能把包解析引到别处的外部变量（venv 自身路径不受影响）
        env.removeValue(forKey: "PYTHONPATH")
        env.removeValue(forKey: "PYTHONHOME")
        p.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try p.run() } catch { return [] }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return [] }
        let text = String(data: outData, encoding: .utf8) ?? ""
        var out = Set<String>()
        for line in text.split(separator: "\n") {
            // 每行 key<TAB>repo；只取 key。同 repo 多 key（Anima 三个变体共用
            // circlestone-labs/Anima、iris 两个共用 speridlabs/iris-3b）时**全部列出** ——
            // 它们是同一个 repo 里的不同权重文件，本机既然有整包，就都能跑，
            // 藏起来反而让用户以为要另外下载。
            let key = line.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? ""
            let trimmed = key.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { out.insert(trimmed) }
        }
        return out.sorted()
    }

    /// venv 里的 python 解释器：与 mfluxible-server 同目录（MFLUXIBLE_BIN 覆盖时也跟随）。
    /// **保留 venv 内的软链路径本身**，不解析成 uv 托管解释器 —— venv 的包定位靠
    /// 可执行文件所在位置旁边的 pyvenv.cfg，解析软链会丢掉这个上下文。
    ///
    /// 非 private：`MfluxibleCompat` 的体检也要用同一个解释器。两处各自拼路径迟早会漂移
    /// （一个跟随 MFLUXIBLE_BIN、另一个写死 ~/.mfluxible），所以只留这一份解析。
    static func mfluxiblePython() -> String? {
        let binDir = (kMfluxibleBin as NSString).deletingLastPathComponent
        for name in ["python3", "python"] {
            let p = (binDir as NSString).appendingPathComponent(name)
            // isExecutableFile 跟随软链：软链断了就是 false，正好当"venv 不可用"处理
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}
// ==== MFLUXIBLE-MODELS-END ====
// ==== MFLUXIBLE-COMPAT-BEGIN ====
/// mfluxible 的**模型兼容性体检**：回答「这个模型能不能被这个引擎加载，不能的话为什么」。
///
/// ## 为什么需要它（与 `MfluxibleModels` 是两件事，不能合并）
///
/// `MfluxibleModels` 回答的是「**引擎菜单里该列哪些 key**」，它的判据是
/// 「在引擎 `MODELS` 表里 && HF 缓存里已完整下载」—— 这是个**过滤**逻辑，
/// 结果就是「不在表里的模型直接看不见」。而用户把任意扩散包放进 `~/Models` 之后，
/// 看不见 ≠ 知道原因：服务起不来时引擎只在 stderr 里丢一句
/// `ValueError: Unknown model '...'`，用户只能翻日志猜。
///
/// 这里的定位完全不同：**只判定、不过滤**。任何选中的模型都给出
/// `status + 原因 + 怎么办`，让「不兼容」变成一句可读的话，而不是一次静默失败。
///
/// ## 三条判据（全部只读，绝不加载权重、绝不联网）
///
/// 1. **`key` 在不在引擎的 `MODELS` 表里** —— 这是硬门槛。`mfluxible/models.py`
///    的 `resolve()` 只查 `_BY_NAME`（由 `MODELS` 构建），**完全不接受路径**；
///    `runtime.py` 在 import 期就 `MfluxEngine(model=MODEL)`，所以
///    `MFLUXIBLE_MODEL=/abs/path` 必然在 import 期抛 `Unknown model`。
///    实测（mfluxible 0.9.3）：`resolve('/abs/path')` 与 `resolve('org/repo')` 均被拒。
/// 2. **它是路径时，盘上那个包完不完整** —— 少 `model_index.json` / 缺组件目录时，
///    即便 key 对了也会在权重加载阶段炸，提前说清能省一轮重启。
/// 3. **HF 缓存里有没有对应快照** —— 没有则首次启动会触发下载（不是错误，但要告知）。
///
/// ## 为什么用 python 子进程而不是纯 Swift
///
/// `MODELS` 表、`ModelRevisions` 的 pinned commit、`resolve()` 的别名规则全部住在
/// venv 的 site-packages 里，且**随引擎升级漂移**。在 Swift 里抄一份表就是第二份真相，
/// 迟早与引擎分叉（这正是 `kMfluxibleProbeScript` 顶部注释拒绝硬编码 28 条映射的同一理由）。
/// 子进程只 import `mfluxible.models`，不碰 mflux（不加载权重，实测 <0.3s）。
enum MfluxibleCompat {
    /// 体检结论。`ok` 之外每种都对应一句**可操作**的话，而不只是「失败」。
    enum Status {
        /// key 在 MODELS 表里，且 HF 缓存有完整快照 —— 直接能跑
        case ready
        /// key 在 MODELS 表里，但本机没下载 —— 首次启动会下载
        case needsDownload
        /// 是个本地路径，但引擎只认 MODELS 表的 key/alias，路径传进去必炸
        case localPathNotAccepted
        /// venv / 引擎不可用，无法判定（不能据此拦用户）
        case unknown
    }

    struct Verdict {
        var status: Status
        /// 一句话结论（英文，进日志与 `--status`）
        var summary: String
        /// 详细说明（多行，给弹窗用）。`ready` / `unknown` 时为空
        var detail: String = ""
        /// 引擎接受这个模型时该用的 key（`status == .ready/.needsDownload` 时有值）
        var engineKey: String?
        /// 是否应当拦下启动并弹窗
        var shouldWarn: Bool { status == .localPathNotAccepted }
    }

    /// 已知 key 清单缓存：60 秒口径，与 `MfluxibleModels.minInterval` 一致。
    /// 单独存一份而不是复用 `MfluxibleModels.current` —— 那个只含**已下载**的，
    /// 体检需要的是**全部已知 key**（含未下载），两者集合不同。
    private static var knownKeys: [String] = []
    private static var knownKeysAt = Date.distantPast
    private static let lock = NSLock()

    /// 引擎 `MODELS` 表里的全部 key（含未下载）。失败返回空数组。
    /// 空数组的语义是「不知道」，调用方必须按 `unknown` 处理而不是「不兼容」。
    static func engineKnownKeys() -> [String] {
        lock.lock()
        let fresh = Date().timeIntervalSince(knownKeysAt) < MfluxibleModels.minInterval
        let cached = knownKeys
        lock.unlock()
        if fresh { return cached }

        guard let python = MfluxibleModels.mfluxiblePython() else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // 只 import mfluxible.models：该模块的 import 全是惰性的（见其模块 docstring
        // 「Every mflux import here is deferred into the loader functions on purpose」），
        // 所以这一句不会拉进 torch/mflux，也不会下载任何权重。
        //
        // **key 与 alias 都收**：引擎的 `resolve()` 是查
        // `_BY_NAME = {name: spec for spec in MODELS for name in (spec.key, *spec.aliases)}`，
        // 即 alias 同样能被 MFLUXIBLE_MODEL 接受。只收 key 会让「用 alias 选择」被
        // 体检误判成 unknown/key-not-in-table —— 而我们自己的本地 spec 就把短名
        // `step90k-turbo8` 留成了 alias（旧配置里存的正是它）。
        p.arguments = ["-s", "-c",
            "import mfluxible.models as m;print(chr(10).join(n for s in m.MODELS for n in (s.key, *s.aliases)))"]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HOME"] = homeURL().path
        env.removeValue(forKey: "PYTHONPATH")
        env.removeValue(forKey: "PYTHONHOME")
        p.environment = env
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = Pipe()
        do { try p.run() } catch { return [] }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return [] }
        let keys = (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !keys.isEmpty else { return [] }

        lock.lock()
        knownKeys = keys
        knownKeysAt = Date()
        lock.unlock()
        return keys
    }

    /// 换引擎 / 换模型目录后强制重新探测（与 `MfluxibleModels.invalidate` 同一失效点）。
    static func invalidate() {
        lock.lock()
        knownKeysAt = .distantPast
        lock.unlock()
    }

    /// 对一个模型选择做体检。`selection` 可以是引擎 key、`org/repo`、或绝对/`~` 路径。
    ///
    /// **绝不能因为 `unknown` 拦下用户** —— venv 坏掉时 `engineKnownKeys()` 返回空，
    /// 若把空当「什么都不兼容」，用户会被永久挡住启动。这与本文件其余探测
    /// （`flagAvailable` / `modelCaps`）的 fail-open 纪律一致。
    static func check(_ selection: String, hfHub: URL) -> Verdict {
        let sel = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if sel.isEmpty {
            return Verdict(status: .unknown, summary: "no model selected")
        }

        // 本地路径的识别：绝对路径、~ 开头、或 ./ ../ 开头。
        // 注意不把 `org/repo` 当路径 —— 它有且仅有一个 "/"，正是引擎 HF id 的形状。
        let expanded = (sel as NSString).expandingTildeInPath
        let looksLikePath = sel.hasPrefix("/") || sel.hasPrefix("~")
            || sel.hasPrefix("./") || sel.hasPrefix("../")

        let keys = engineKnownKeys()
        if keys.isEmpty {
            return Verdict(status: .unknown,
                           summary: "engine unreachable: cannot list its model table")
        }

        // ① 路径分支：直说「路径不被接受」，并给出它本来该对应哪个 key（如果能猜）
        if looksLikePath {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                return Verdict(status: .localPathNotAccepted,
                               summary: "local path does not exist: \(expanded)",
                               detail: "路径不存在。检查模型目录是否被移动或删除。")
            }
            let dir = URL(fileURLWithPath: expanded)
            // 包完整性：diffusers 布局必须有 model_index.json + 三个组件目录之一。
            // 缺失时**仍然**判 localPathNotAccepted（主因还是路径不被接受），
            // 但把缺件写进 detail —— 否则用户以为「只要改成 key 就好了」，改完再炸一次。
            var notes: [String] = []
            if !fm.fileExists(atPath: dir.appendingPathComponent("model_index.json").path) {
                notes.append("缺少 model_index.json（不是 diffusers 管线包）")
            }
            for comp in ["transformer", "vae", "text_encoder"] {
                var d: ObjCBool = false
                let cp = dir.appendingPathComponent(comp).path
                if !fm.fileExists(atPath: cp, isDirectory: &d) || !d.boolValue {
                    notes.append("缺少组件目录 \(comp)/")
                }
            }
            var detail = """
            mfluxible 的 MFLUXIBLE_MODEL 只接受它 models.py 里 MODELS 表的 key 或别名，\
            不接受文件系统路径 —— resolve() 只查 _BY_NAME，因此路径必然在 import 期抛
            「Unknown model」。这不是配置写法问题，是引擎的硬限制。

            该目录：\(expanded)
            \(notes.isEmpty ? "包结构完整（diffusers 布局）" : notes.joined(separator: "；"))
            """
            // 猜它对应哪个已知 repo：目录名与 repo 名高度相关（Qwen-Image-2.1-* → qwen-image-2.1）
            if let guess = guessEngineKey(for: dir.lastPathComponent, known: keys) {
                detail += "\n\n最接近的引擎 key：\(guess)（需在 HF 缓存里另有一份权重）"
            }
            return Verdict(status: .localPathNotAccepted,
                           summary: "mfluxible does not accept file-system paths as a model",
                           detail: detail)
        }

        // ② key 分支：必须精确命中（引擎的 resolve 就是精确匹配小写 key/alias）
        //
        // **必须大小写不敏感地比对**：`engineKnownKeys()` 返回的是 `spec.key` 原样
        // 大小写，而 `sel.lowercased()` 是全小写。引擎内置 key 全小写时两者一致，
        // 所以以前没人踩到；本地注入的 key 叫
        // `chatrlabs/Qwen-Image-2.1-step90k-UNCENSORED-BF16-Turbo8`，含大写的
        // Qwen/UNCENSORED/BF16/Turbo8 —— 直接 `keys.contains(lower)` 永远为 false，
        // 会把一个完全能跑的模型误判成 `localPathNotAccepted` 并**在启动时拦下**。
        // 命中的那条（原样大小写）才是要回填给 Verdict.engineKey 的值。
        let selLower = sel.lowercased()
        let matched = keys.first { $0.lowercased() == selLower }
        if let engineKey = matched {
            // 有 key，再判它**到底会不会触发下载**。
            //
            // 不能只看 HF 缓存：本地 spec（注入进来的 key）的 repo 是个本机目录名，
            // 根本不在 HF 上、也不会去下载 —— 它的权重就在 model_name 指向的目录里。
            // 早期实现只查 `models--<repo>` 是否存在，于是把这种本地包误判成
            // needsDownload（「首次启动会联网下载数 GB」），与实际行为完全相反。
            // 所以顺序是：先问引擎这一条 spec 指向哪儿，再按「目录 / HF repo」分别判。
            let probe = specProbe(engineKey, hfHub: hfHub)
            if let localDir = probe.localPath {
                // model_name 是绝对路径：只要目录在、且不是空壳，就是就绪。
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: localDir, isDirectory: &isDir)
                if exists, isDir.boolValue {
                    return Verdict(status: .ready,
                                   summary: "ready: \(engineKey) (local package \(localDir))",
                                   engineKey: engineKey)
                }
                return Verdict(status: .localPathNotAccepted,
                               summary: "spec points at a missing directory: \(localDir)",
                               detail: "引擎的 key `\(engineKey)` 指向 \(localDir)，但该目录不存在。"
                                     + "模型包可能被移动或删除，改 hook 里的 path 或恢复目录。")
            }
            // model_name 是 HF repo id：看本机有没有快照 —— 决定 ready 还是 needsDownload
            if let repo = probe.repo, hfSnapshotExists(repo: repo, hfHub: hfHub) {
                return Verdict(status: .ready, summary: "ready: \(engineKey) (\(repo) cached)",
                               engineKey: engineKey)
            }
            return Verdict(status: .needsDownload,
                           summary: "known key, not downloaded: \(engineKey)",
                           detail: "该 key 在引擎的 MODELS 表里，但本机 HF 缓存没有完整快照；"
                                 + "首次启动会联网下载权重（可能数 GB）。",
                           engineKey: engineKey)
        }

        // ③ 既不是路径也不在表里：可能是 `org/repo` 形式的本地实体包，也可能是拼错的 key。
        //    两者要分开说 —— 对本地包建议「换成某个相近的 key」是**误导**：
        //    90k checkpoint 与基座是不同权重，照抄了会得到另一组图，而不是修好这个包。
        let localPkg = unifiedModelsRoot.appendingPathComponent(sel)
        let fm = FileManager.default
        var pkgIsDir: ObjCBool = false
        if fm.fileExists(atPath: localPkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue {
            var notes: [String] = []
            if !fm.fileExists(atPath: localPkg.appendingPathComponent("model_index.json").path) {
                notes.append("缺少 model_index.json")
            }
            for comp in ["transformer", "vae", "text_encoder"] {
                var d: ObjCBool = false
                let cp = localPkg.appendingPathComponent(comp).path
                if !fm.fileExists(atPath: cp, isDirectory: &d) || !d.boolValue {
                    notes.append("缺少组件 \(comp)/")
                }
            }
            let inCache = fm.fileExists(atPath: hfHubDir.appendingPathComponent(
                "models--" + sel.replacingOccurrences(of: "/", with: "--")).path)
            var detail = """
            「\(sel)」是本机的一个实体扩散包（\(unifiedModelsRoot.path)/\(sel)），\
            但它的 repo 不在引擎的 MODELS 表里，也没有 \(("HF 缓存目录" + (inCache ? "（有目录）" : "（无对应目录）")))。

            mfluxible 加载模型的唯一入口是 MODELS 表的 key：resolve() 只查 _BY_NAME，\
            既不接受文件系统路径，也不接受任意的 org/repo。

            包结构：\(notes.isEmpty ? "完整（diffusers 布局）" : notes.joined(separator: "；"))

            想让它跑起来，只有两条路（都要改引擎侧，不是本 App 能替它决定的事）：
            · 给引擎注入一个指向该目录的本地 spec（key → 该路径），走 sidecar/.pth；
            · 或用 mflux 把权重 + LoRA 烤成 mflux-save 布局，再放进
              ~/.cache/mfluxible/<key>-q<量化>/，让引擎按已知 key 命中本地缓存。
            """
            if inCache {
                detail += "\n\nHF 缓存里已有同名目录，可能只是 repo 名与引擎 key 不同；"
                       + "可先在 Settings → Model 里试同名 key。"
            }
            return Verdict(status: .localPathNotAccepted,
                           summary: "not in engine MODELS table: \(sel)", detail: detail)
        }

        var detail = """
        「\(sel)」不在引擎的 MODELS 表里，且不是文件系统路径。\
        resolve() 是精确匹配（大小写不敏感），不做模糊查找，所以服务启动时会在
        import 期抛「Unknown model」并退出。
        """
        if let guess = guessEngineKey(for: sel, known: keys) {
            detail += "\n\n是否是 \(guess) ？（注意：那是另一个模型，不是同一个权重）"
        } else {
            detail += "\n\n引擎已知的 key 共 \(keys.count) 个，可在 Settings → Model 菜单查看。"
        }
        return Verdict(status: .localPathNotAccepted, summary: "unknown model key: \(sel)",
                       detail: detail)
    }

    /// 目录名 / 用户输入 → 最接近的引擎 key。纯启发式，只为把话说得更有用，
    /// 命中不了就返回 nil（绝不硬猜一个可能错的 key 让用户照抄）。
    private static func guessEngineKey(for raw: String, known: [String]) -> String? {
        let needle = raw.lowercased()
        // 长 key 优先：`qwen-image-2.1-turbo` 应排在 `qwen-image-2.1` 之前命中，
        // 否则 `...-turbo` 的包会被建议成非 turbo 的 key（语义完全不同）。
        let sorted = known.sorted { $0.count > $1.count }
        for k in sorted where needle.contains(k) { return k }
        return nil
    }

    /// 一条 spec 的落盘方式：本地目录（model_name 是绝对路径）还是 HF repo。
    ///
    /// 为什么必须区分：`ModelSpec.repo` 只是给 `/health` 和文档看的**标签**，它
    /// 不决定权重从哪读 —— 真正的来源是 `load()` 里那个 ModelConfig 的 `model_name`。
    /// 本地注入的 spec（见 ~/.mfluxible/hooks/mrt_local_models.py）就把 model_name
    /// 指向了本机目录，而 repo 填的是同一个目录名。只看 repo 会把它当成 HF repo，
    /// 于是错判成「未下载、首次启动要联网」。
    ///
    /// 探测方式是调 spec.load() —— 注意它只 import 模型类并构造 ModelConfig，
    /// **不加载权重**（权重在 Qwen21Initializer.init 里才读，那是构造 QwenImage21 时）。
    /// 实测这一步 <1s，且全程离线。
    private static func specProbe(_ key: String, hfHub: URL) -> (localPath: String?, repo: String?) {
        guard let python = MfluxibleModels.mfluxiblePython() else { return (nil, nil) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // load() 返回 (variant_cls, model_config, latent_creator)；只要 model_name 与 repo。
        // model_name 是绝对路径 → 本地包；否则当作 HF repo id。
        let script = """
        import sys
        from mfluxible.models import resolve
        s = resolve(sys.argv[1])
        _, mc, _ = s.load()
        mn = mc.model_name or ""
        print(mn if mn.startswith("/") else "")
        print("" if mn.startswith("/") else (s.repo or ""))
        """
        p.arguments = ["-s", "-c", script, key]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HOME"] = homeURL().path
        env.removeValue(forKey: "PYTHONPATH")
        env.removeValue(forKey: "PYTHONHOME")
        p.environment = env
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = Pipe()
        do { try p.run() } catch { return (nil, nil) }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return (nil, nil) }
        let lines = (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let localPath = lines.first.flatMap { $0.isEmpty ? nil : $0 }
        let repo = lines.count > 1 ? (lines[1].isEmpty ? nil : lines[1]) : nil
        return (localPath, repo)
    }

    /// HF 缓存里该 repo 是否存在任一快照目录。**只判存在**，不判完整性 ——
    /// 完整性判定要逐组件核对分片索引，与下载进度无关，这里只要「会不会触发下载」。
    private static func hfSnapshotExists(repo: String, hfHub: URL) -> Bool {
        let entry = hfHub.appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
        let snaps = entry.appendingPathComponent("snapshots")
        guard let revs = try? FileManager.default.contentsOfDirectory(atPath: snaps.path) else { return false }
        return revs.contains { !$0.hasPrefix(".") }
    }
}
// ==== MFLUXIBLE-COMPAT-END ====

// MARK: - 配置

/// mlx-serve 的专属设置。
///
/// 和 Splash 的参数几乎不重叠（MLX 有 --kv-quant / --prefix-cache-disk / --drafter，
/// 没有 --max-cache-disk / --max-image-pixels 等），所以按"每引擎一套"分开存，
/// 切引擎时各自带出上次的配置，互不干扰。
struct MLXConfig: Codable {
    /// 模型路径或 `org/repo`。留空 = 不传 --model，走按需加载整个模型库
    var model: String = ""
    var port: String = "11234"
    /// 监听地址。默认只绑本机。
    ///
    /// **不能用引擎默认值**：mlx-serve 的默认是 `0.0.0.0`，它自己的启动日志就会警告
    /// "reachable by every device on the network this Mac is on"。Splash 那边默认是
    /// 127.0.0.1，两个引擎必须一致 —— 否则一换引擎，服务就悄悄暴露到局域网上去了。
    /// 想局域网共享就显式选 0.0.0.0（此时务必同时设 API Key）。
    var host: String = "127.0.0.1"
    var ctxSize: String = ""
    /// KV 缓存量化：off / 4 / 8
    var kvQuant: String = "off"
    /// 前缀缓存落 SSD，如 "10GB"。留空=关闭（引擎默认 off）。
    /// 本机默认 32GB：75GB 级模型频繁重启，SSD 层让前缀跨重启存活
    /// （官方实测 11K-token 重启 TTFT 5.9s → 0.7s），是本次升级最大的单点收益之一。
    var prefixCacheDisk: String = "32GB"
    /// 前缀缓存的**内存层**字节预算。引擎默认只有 2GB（hybrid/sliding-ring/qwen4_exp
    /// 会自动抬到会话工作上下文若更大）—— 大内存机器显式加大能显著提高命中率。
    /// 本机默认 16GB（用户实跑验证过的值）。
    var prefixCacheMem: String = "16GB"
    /// 前缀缓存的 LRU 条数上限（26.11.3 文档写 auto，具体算法待确认）。
    /// 和上面那个是同一缓存的两个维度；字节预算已是主控，此项隐藏。
    var prefixCacheEntries: String = ""
    /// 常驻模型数上限（引擎默认 3）。本机默认 1：单个 Flash-Next 就 ~75GB，
    /// 128GB 装不下第二个大模型，设 1 避免 LRU 反复驱逐/重载（每次重载数十秒）。
    var maxResidentModels: String = "1"
    /// 所有常驻模型的**总**内存上限。留空用引擎默认
    /// （26.11.3 起 auto = GPU working-set limit；旧版是 wired limit 的 80%，语义已放宽）
    var maxResidentMem: String = ""
    var idleEvictSecs: String = ""
    var noVision: Bool = false
    /// 已废弃：--metrics 现在强制打开（运行信息栏依赖它），菜单里不再暴露。
    /// 保留字段只是为了不破坏老配置文件的解码。
    var metrics: Bool = false
    var apiKey: String = ""
    /// Prompt Lookup Decoding（引擎默认开）
    var enablePLD: Bool = true
    /// MTP 投机解码，三态：
    ///   "auto" = 不传 flag，完全交给引擎默认
    ///   "on"   = 显式 `--mtp`
    ///   "off"  = 显式 `--no-mtp`
    /// 默认 "on"：菜单里既然给了这一项，用户的合理预期就是"我选了开，它就开"；
    /// 旧配置的 noMTP=true 会迁移成 "off"，noMTP=false 迁移成 "on"（见 init(from:)）。
    /// **26.10.1 起的语义变化**：`--mtp` 成了显式 no-op（帮助原文 "No-op: a loaded
    /// MTP head drafts by default, dense or MoE"）—— MoE 模型现在也默认开 MTP，
    /// "auto" 与 "on" 在新引擎上实际等价；关掉仍然只有 `--no-mtp` 一条路。
    /// 继续显式传 `--mtp` 是为了兼容 26.9.x 及更早（那里 MoE 默认关、必须显式开）。
    var mtpMode: String = "on"
    /// --drafter：Gemma 4 assistant 或 DFlash block-drafter 的目录
    var drafter: String = ""
    /// 手动指定模型目录（空 = 自动发现）。兜住 --model-dir 指到别处的情况
    var modelDir: String = ""

    // ── 以下字段并非都是 26.10.1 新增：实测 26.9.6 已支持 mtpDepth / maxMtpCtx /
    // noDecodeAttnQuant / ggufEngine / lanShare / lanDiscover / reasoningBudget /
    // noPreventSleep / skipMemPreflight / osReserveGib / dspark，真正随 26.10.1 才有的
    // 只有 pleGpu / mtpGreedyTail / mlxGguf 三项。统一走 flagAvailable 门控，
    // 所以老引擎会自动降级为不传，不必区分版本号 ──
    /// --ple-gpu：Qwen3.8-Flash-Next 专属 —— 把 ~30GB 的 n-gram PLE 表常驻 GPU，
    /// 换几个百分点的 prefill/decode 提速；关 = 按需从 mmap 文件读行。
    /// 128GB 机器也未必"无痛"：实测本模型包的表就是 29.80 GiB，会算进 resident，
    /// 叠加当前权重后可超出引擎默认 resident cap —— 勾之前要有心理准备。
    var pleGpu: Bool = false
    /// --mtp-greedy-tail：采样请求只有第一个草稿 token 走采样，其余 argmax。
    /// 引擎默认关（exact 语义）；和 --mtp-typical 配对才划算，这里只给显式开入口。
    var mtpGreedyTail: Bool = false
    /// --mtp-depth <n>：每轮 MTP 最多草稿多少 token。留空 = 引擎自适应
    /// （M5 NAX 上 EV 控制器最多 8，其余 6）；传值 = 硬上限。
    var mtpDepth: String = ""
    /// --max-mtp-ctx <n>：上下文超过 n 个 token 后关闭 MTP 投机（长上下文下
    /// verify 的字节成本可能超过它省下的串行步数）。留空 = 无上限（引擎默认）。
    var maxMtpCtx: String = ""
    /// --no-decode-attn-quant：稠密注意力权重的有损 decode 量化（INT8 group-32 +
    /// 末 20% 层 NVFP4）**自 26.9.6 起就默认 ON**（26.9.6 与 26.10.1 帮助原文逐字相同：
    /// "Default ON; --no-… restores exact dense decode"）。这里只是给它留一个显式
    /// 关断口 —— 并不是 26.10.1 引入的默认行为变化。
    /// true = 显式传 --no-decode-attn-quant 回到精确稠密解码。
    /// prefill 始终用稠密权重，此项只影响 decode/verify。
    var noDecodeAttnQuant: Bool = false
    /// --engine {auto|ds4|llama}：**仅对 .gguf 输入**的引擎选择器。
    /// 留空 = auto（读文件元数据路由）；safetensors 模型永远走原生 MLX、忽略此项。
    var ggufEngine: String = ""
    /// --mlx-gguf：EXPERIMENTAL，用 MLX 本体（lib/mlx-serve-gguf）而非 llama.cpp 服务 .gguf
    var mlxGguf: Bool = false
    /// --lan-share <all|id,...>：Bonjour 广播 + 局域网按需推理。留空 = 不传（关）。
    /// 注意帮助原文的隐私提示：共享模型的 prompt 对本机可见。
    var lanShare: String = ""
    /// --lan-discover：发现局域网里其它 mlx-serve 共享的模型（显示为 <id>@<peer> 并代理）
    var lanDiscover: Bool = false
    /// --reasoning-budget <n>：每请求思考 token 上限。留空 = 不限量（引擎默认）。
    var reasoningBudget: String = ""
    /// --no-prevent-sleep：允许 Mac 在推理/加载期间空闲休眠（默认会阻止空闲睡眠；
    /// 显示器睡眠本来就一直允许）。与 Amphetamine 的电源策略是叠加关系。
    var noPreventSleep: Bool = false
    /// --skip-mem-preflight：绕过"剩余内存放不下就拒绝加载"的保守预检。
    /// 128GB 机器装 100G 级模型被误拒时的出口；真超卖会硬崩，只给手动入口。
    var skipMemPreflight: Bool = false
    /// --os-reserve-gib <n>：内存规划永远留给 macOS 的空闲余量。
    /// 引擎默认 = RAM 的 1/8（限 2-8GB）；0 关闭预留。留空 = 不传，用引擎默认。
    var osReserveGib: String = ""
    /// --dspark：DeepSeek-V4 的 DSpark 草稿级（默认关，常驻约 11GB）。
    /// 只对服务 DeepSeek-V4（含 ds4 引擎的 GGUF）有意义。
    /// 26.11.3 起自带 stage 的包（如 Pruned192）默认就跑 DSpark，此 flag 主要面向旧包。
    var dspark: Bool = false

    // ── mlx-serve 26.11.x 新增。仅 noPlugins 外露（插件排障开关）；
    // 其余为"隐藏"项：不进菜单，但字段/门控/拼装保留，手改 config.json 仍生效
    // （与 Splash 隐藏项同一纪律：隐藏 ≠ 删字段，init(from:) 逐字段回退必须保住）──
    /// --no-plugins：本次运行不加载 ~/.mlx-serve/plugins/ 的外部插件（排障开关）。
    /// 26.11.3 把 EXL3 等移为独立插件，插件问题需要显式关断口。
    var noPlugins: Bool = false
    /// --shutdown-persist-secs <n>：SIGTERM 后最多 n 秒写完 SSD 层未落盘 slice
    /// （引擎默认 45；0=关闭）。留空=不传。Service.stop 的等待窗口跟随此值（单一真相）。
    var shutdownPersistSecs: String = ""
    /// --ane：整模型搬 ANE（仅 dense qwen3_5/Qwen3，≤64K，首次编译数分钟）。
    /// 与 Splash 的 ANE FFN **拆分**是两种机制；本机 40 核 GPU 是强项，隐藏。
    var ane: Bool = false
    /// --ane-slots <n>：每个 ANE 模型的并发槽（1..4，共享权重、各自 KV）。依赖 --ane。
    var aneSlots: String = ""
    /// --int8-qk：有损 prefill 注意力量化（仅 NAX GPU；Flash-Next >2K 走稀疏注意力不经此路径）。
    var int8Qk: Bool = false
    /// --w8a8 / --no-w8a8 三态（""/"on"/"off"）：仅媒体模型（Image/video/music/3D），
    /// 与文本 LLM 无关，隐藏。
    var w8a8: String = ""
    /// --lm-head-mxfp8 / --no-… 三态：有损 MXFP8 LM head；Mac 需显式 opt-in 且本机未实测。
    var lmHeadMxfp8: String = ""
    /// --mtp-min-depth <n>：自适应控制器下界（默认 1，抬高只会强迫无效草稿）。
    var mtpMinDepth: String = ""
    /// --mtp-max-depth <n>：旧 --mtp-depth 的新拼写（26.11.3，旧拼写降为 deprecated 别名）。
    /// 老配置的 mtpDepth 在解码层迁移到这里；留空 = 引擎自适应（M5 NAX 上最多 8）。
    var mtpMaxDepth: String = ""
    /// --dist {pipeline|tensor}：双机 Thunderbolt 5 RDMA（需第二台 Mac，本机单台，隐藏）。
    var dist: String = ""
    /// --dist-model <path>：双机共同服务的模型（留空 = --model）。
    var distModel: String = ""
    /// --dist-coordinator <IP:PORT>：worker 拨入的本机地址。
    var distCoordinator: String = ""
    /// --dist-device <rdma_enX>：RDMA 端口。
    var distDevice: String = ""
    /// --dist-split <n>：pipeline 模式下本机保留的层数。
    var distSplit: String = ""
    /// --no-prefix-cache-ram：即使配了 SSD 也关掉前缀缓存 RAM 层（与本机大内存高命中策略相反）。
    var noPrefixCacheRam: Bool = false
    /// --warmup-full：就绪前编译全部 Metal kernel（基准测试用，首次加载变慢）。
    var warmupFull: Bool = false
    /// --llama-mtp-drafts <n>：GGUF 带 MTP 头时每轮草稿数（默认 2；0=off）。
    var llamaMtpDrafts: String = ""
    /// --llama-ubatch <n>：libllama ubatch（默认 512；1024–2048 prefill 更快但更吃 scratch）。
    var llamaUbatch: String = ""
    /// --ablation-profiles <dir> / --ablation-key-file <path>：定向消融（研究用，二者必须成对）。
    var ablationProfiles: String = ""
    var ablationKeyFile: String = ""
    /// --wired-margin-gib <n>：wired 内存余量（2..32，源码隐藏旋钮，非公开契约）。
    var wiredMarginGib: String = ""

    // ── 图像（媒体 DiT）模型专属参数。mlx-serve 同一引擎既能跑 chat 也能跑图像，
    // 但图像模型的可用旋钮与文本模型几乎不重叠。三项都只在**当前选中的包是图像模型**
    // 时才拼进命令行（见 serveArguments 的 isImage 分支），chat 模型下即使手改了
    // config.json 也不会被传 —— 避免把媒体路径的开关白塞给文本模型。──
    /// --ane-image：把图像 DiT 每个 block 的 MLP 拿一份到神经引擎（ANE）与 GPU 并行跑。
    /// int8/fp16 **有损**，默认关；帮助原文点名支持 Krea / MiniMax-H3 / ACE-Step。
    /// 首次请求校准一次 share（约 1s）并复用；放不下那份副本的模型引擎会按名拒绝。
    var aneImage: Bool = false
    /// --ane-split <f>：强制媒体 offload 的 ANE 份额（0..1），不按模型校准。
    /// 留空 = 不传，用引擎校准出来的份额（校准值通常更贴合本机）。
    var aneSplit: String = ""
    /// --max-concurrent <n>：请求队列规模（n + 32 个等待后新请求阻塞），引擎默认 1。
    /// 留空 = 不传 = 默认 1。图像生成是单次秒级的重活，并发拉高只会抢同一块显存。
    var maxConcurrent: String = ""

    init() {}

    /// 同 Config：任一字段缺失都退回默认，不整体丢弃
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model             = (try? c.decode(String.self, forKey: .model)) ?? model
        port              = (try? c.decode(String.self, forKey: .port)) ?? port
        // 空串是早期版本留下的"用引擎默认"，那等于 0.0.0.0 —— 迁移成只绑本机。
        // 光改字段默认值救不了已有配置（它们存的是显式的空串）。
        let rawHost = (try? c.decode(String.self, forKey: .host)) ?? host
        host = rawHost.isEmpty ? "127.0.0.1" : rawHost
        ctxSize           = (try? c.decode(String.self, forKey: .ctxSize)) ?? ctxSize
        kvQuant           = (try? c.decode(String.self, forKey: .kvQuant)) ?? kvQuant
        prefixCacheDisk   = (try? c.decode(String.self, forKey: .prefixCacheDisk)) ?? prefixCacheDisk
        prefixCacheMem    = (try? c.decode(String.self, forKey: .prefixCacheMem)) ?? prefixCacheMem
        prefixCacheEntries = (try? c.decode(String.self, forKey: .prefixCacheEntries)) ?? prefixCacheEntries
        maxResidentModels = (try? c.decode(String.self, forKey: .maxResidentModels)) ?? maxResidentModels
        maxResidentMem    = (try? c.decode(String.self, forKey: .maxResidentMem)) ?? maxResidentMem
        idleEvictSecs     = (try? c.decode(String.self, forKey: .idleEvictSecs)) ?? idleEvictSecs
        noVision          = (try? c.decode(Bool.self, forKey: .noVision)) ?? noVision
        metrics           = (try? c.decode(Bool.self, forKey: .metrics)) ?? metrics
        apiKey            = (try? c.decode(String.self, forKey: .apiKey)) ?? apiKey
        enablePLD         = (try? c.decode(Bool.self, forKey: .enablePLD)) ?? enablePLD
        // 老配置迁移：noMTP（旧版只有负向开关）→ mtpMode 三态。
        // 老配置显式存了 noMTP=true 就尊重它（"off"）；否则一律 "on" ——
        // 因为旧版根本没有"开 MTP"的能力，noMTP=false 只表示"没去关"，不代表用户想关。
        // 用独立的 LegacyKeys 容器读旧键：noMTP 已不是字段，不能进合成 CodingKeys，
        // 否则保存时会把废弃键写回配置文件。
        let lc = try decoder.container(keyedBy: LegacyKeys.self)
        if let legacy = try? lc.decode(Bool.self, forKey: .noMTP) {
            mtpMode = legacy ? "off" : "on"
        }
        mtpMode           = (try? c.decode(String.self, forKey: .mtpMode)) ?? mtpMode
        drafter           = (try? c.decode(String.self, forKey: .drafter)) ?? drafter
        modelDir          = (try? c.decode(String.self, forKey: .modelDir)) ?? modelDir
        // 26.10.1 新增字段：老配置没有这些键，一律退回默认（等价于"不传新 flag"）
        pleGpu            = (try? c.decode(Bool.self, forKey: .pleGpu)) ?? pleGpu
        mtpGreedyTail     = (try? c.decode(Bool.self, forKey: .mtpGreedyTail)) ?? mtpGreedyTail
        mtpDepth          = (try? c.decode(String.self, forKey: .mtpDepth)) ?? mtpDepth
        maxMtpCtx         = (try? c.decode(String.self, forKey: .maxMtpCtx)) ?? maxMtpCtx
        noDecodeAttnQuant = (try? c.decode(Bool.self, forKey: .noDecodeAttnQuant)) ?? noDecodeAttnQuant
        ggufEngine        = (try? c.decode(String.self, forKey: .ggufEngine)) ?? ggufEngine
        mlxGguf           = (try? c.decode(Bool.self, forKey: .mlxGguf)) ?? mlxGguf
        lanShare          = (try? c.decode(String.self, forKey: .lanShare)) ?? lanShare
        lanDiscover       = (try? c.decode(Bool.self, forKey: .lanDiscover)) ?? lanDiscover
        reasoningBudget   = (try? c.decode(String.self, forKey: .reasoningBudget)) ?? reasoningBudget
        noPreventSleep    = (try? c.decode(Bool.self, forKey: .noPreventSleep)) ?? noPreventSleep
        skipMemPreflight  = (try? c.decode(Bool.self, forKey: .skipMemPreflight)) ?? skipMemPreflight
        osReserveGib      = (try? c.decode(String.self, forKey: .osReserveGib)) ?? osReserveGib
        dspark            = (try? c.decode(Bool.self, forKey: .dspark)) ?? dspark
        // 26.11.x 新增字段：老配置缺键一律退回默认（= 不传新 flag，行为与升级前一致）
        noPlugins         = (try? c.decode(Bool.self, forKey: .noPlugins)) ?? noPlugins
        shutdownPersistSecs = (try? c.decode(String.self, forKey: .shutdownPersistSecs)) ?? shutdownPersistSecs
        ane               = (try? c.decode(Bool.self, forKey: .ane)) ?? ane
        aneSlots          = (try? c.decode(String.self, forKey: .aneSlots)) ?? aneSlots
        int8Qk            = (try? c.decode(Bool.self, forKey: .int8Qk)) ?? int8Qk
        w8a8              = (try? c.decode(String.self, forKey: .w8a8)) ?? w8a8
        lmHeadMxfp8       = (try? c.decode(String.self, forKey: .lmHeadMxfp8)) ?? lmHeadMxfp8
        mtpMinDepth       = (try? c.decode(String.self, forKey: .mtpMinDepth)) ?? mtpMinDepth
        mtpMaxDepth       = (try? c.decode(String.self, forKey: .mtpMaxDepth)) ?? mtpMaxDepth
        dist              = (try? c.decode(String.self, forKey: .dist)) ?? dist
        distModel         = (try? c.decode(String.self, forKey: .distModel)) ?? distModel
        distCoordinator   = (try? c.decode(String.self, forKey: .distCoordinator)) ?? distCoordinator
        distDevice        = (try? c.decode(String.self, forKey: .distDevice)) ?? distDevice
        distSplit         = (try? c.decode(String.self, forKey: .distSplit)) ?? distSplit
        noPrefixCacheRam  = (try? c.decode(Bool.self, forKey: .noPrefixCacheRam)) ?? noPrefixCacheRam
        warmupFull        = (try? c.decode(Bool.self, forKey: .warmupFull)) ?? warmupFull
        llamaMtpDrafts    = (try? c.decode(String.self, forKey: .llamaMtpDrafts)) ?? llamaMtpDrafts
        llamaUbatch       = (try? c.decode(String.self, forKey: .llamaUbatch)) ?? llamaUbatch
        ablationProfiles  = (try? c.decode(String.self, forKey: .ablationProfiles)) ?? ablationProfiles
        ablationKeyFile   = (try? c.decode(String.self, forKey: .ablationKeyFile)) ?? ablationKeyFile
        wiredMarginGib    = (try? c.decode(String.self, forKey: .wiredMarginGib)) ?? wiredMarginGib
        // 图像模型专属字段：老配置里根本没有这些键，逐字段回退默认值
        // （= 不传图像 flag），与升级前行为一致；其它字段一个也不能丢。
        aneImage          = (try? c.decode(Bool.self, forKey: .aneImage)) ?? aneImage
        aneSplit          = (try? c.decode(String.self, forKey: .aneSplit)) ?? aneSplit
        maxConcurrent     = (try? c.decode(String.self, forKey: .maxConcurrent)) ?? maxConcurrent
        // 旧拼写迁移：--mtp-depth 在 26.11.3 改名 --mtp-max-depth（旧拼写仍收但告警）。
        // 老配置只存了 mtpDepth：把值迁到新字段，拼装时优先新拼写、老引擎回退旧拼写。
        if mtpMaxDepth.isEmpty, !mtpDepth.isEmpty { mtpMaxDepth = mtpDepth }
    }

    /// 已废弃、但老配置文件里仍可能出现的键。只用于**读**，绝不写回。
    private enum LegacyKeys: String, CodingKey {
        case noMTP
    }

    /// 拼出 mlx-serve 的启动参数。
    /// 和 Splash 一样：**每个可选 flag 都先问引擎认不认识**，
    /// 传了不认识的选项会 argparse 直接退出、服务起不来。
    /// 模型为空时用 `serve` 子命令（按需加载整个库），否则用 `--serve` 标志形式。
    /// mlx-serve 的 `--model` 收的是**目录路径**，不是库里的 `org/repo` 短名 ——
    /// 而模型清单给的恰恰是短名（`mlx-serve list` 的输出就是 `org/repo`）。
    /// 直接把短名喂给 `--model`，引擎会当成相对路径去找，启动即 `error: FileNotFound`。
    ///
    /// 所以：绝对路径原样用；短名解析成 `<模型目录>/<org>/<repo>`；
    /// 解析出来的目录不存在就退化成不带 --model 的 `serve`（按需加载），
    /// 这样至少服务能起来，而不是死在启动阶段。
    var resolvedModelPath: String {
        if model.isEmpty { return "" }
        if model.hasPrefix("/") { return model }
        let p = mlxModelsDir.appendingPathComponent(model).path
        return FileManager.default.fileExists(atPath: p) ? p : ""
    }

    /// 当前选中的包是否**图像模型**。
    ///
    /// 为什么放在 MLXConfig 上：`serveArguments` 是配置结构体的方法，拿不到 AppDelegate
    /// 的 `currentModelPackPath`，但它自己就能算出包路径（`resolvedModelPath`）。
    /// 菜单门控与拼装必须用**同一份判定**，所以两边都读 `modelCaps(path).isImage`
    /// （内部复用 `isImageModelPackage`，带路径缓存）—— 绝不在菜单侧另写一套。
    ///
    /// fail-open：模型为空（按需加载整库）或路径探不到时 isImage = false，
    /// 按文本模型处理，保持 chat 现状零差异。
    var resolvedIsImage: Bool {
        let path = resolvedModelPath
        return !path.isEmpty && modelCaps(path).isImage
    }

    var serveArguments: [String] {
        var a: [String] = []
        let path = resolvedModelPath
        // 图像模型的启动参数按**分区**拼：下面每一个 chat 专属 flag 都先问 isImage。
        // 这不是风格问题而是内存问题 —— 给一个 30GB 的图像扩散包配 16GB 前缀缓存
        // + 32GB SSD 层 + 64K 上下文，是几十 GB 的纯浪费，甚至直接触发内存预检失败。
        let isImage = resolvedIsImage
        if path.isEmpty {
            // 不带 --model：走 `serve` 的按需加载，请求里点名 org/repo 即可
            a = ["serve"]
        } else {
            a = ["--model", path, "--serve"]
        }
        if !port.isEmpty, port != Engine.mlx.defaultPort, Service.flagAvailable("--port") {
            a += ["--port", port]
        }
        if !host.isEmpty, Service.flagAvailable("--host") { a += ["--host", host] }
        // ── 以下为**文本生成（chat/completion）专属**参数，图像模型一律不拼。
        // 判据与菜单门控同源（ModelCapGate.chatOnly 读的就是同一个 isImage），
        // 所以不存在"菜单置灰但命令行还在传"或反之的缝隙。
        if !isImage, !ctxSize.isEmpty, Service.flagAvailable("--ctx-size") { a += ["--ctx-size", ctxSize] }
        if !isImage, kvQuant != "off", Service.flagAvailable("--kv-quant") { a += ["--kv-quant", kvQuant] }
        if !isImage, !prefixCacheDisk.isEmpty, Service.flagAvailable("--prefix-cache-disk") {
            a += ["--prefix-cache-disk", prefixCacheDisk]
        }
        if !isImage, !prefixCacheMem.isEmpty, Service.flagAvailable("--prefix-cache-mem") {
            a += ["--prefix-cache-mem", prefixCacheMem]
        }
        if !isImage, !prefixCacheEntries.isEmpty, Service.flagAvailable("--prefix-cache-entries") {
            a += ["--prefix-cache-entries", prefixCacheEntries]
        }
        if !maxResidentModels.isEmpty, Service.flagAvailable("--max-resident-models") {
            a += ["--max-resident-models", maxResidentModels]
        }
        if !maxResidentMem.isEmpty, Service.flagAvailable("--max-resident-mem") {
            a += ["--max-resident-mem", maxResidentMem]
        }
        if !idleEvictSecs.isEmpty, Service.flagAvailable("--idle-evict-secs") {
            a += ["--idle-evict-secs", idleEvictSecs]
        }
        // --drafter（投机解码助手）与 --no-vision（关掉视觉编码器）同样只对文本模型有意义：
        // 图像包里的 Qwen3VL 恰恰是它的**文本编码器**，关掉直接让模型跑不起来。
        if !isImage, !drafter.isEmpty, Service.flagAvailable("--drafter") { a += ["--drafter", drafter] }
        if !isImage, noVision, Service.flagAvailable("--no-vision") { a += ["--no-vision"] }
        // --metrics 强制打开，不出现在菜单里。
        // 原因：菜单的运行信息栏（tok/s、TTFT、内存）全部依赖 metrics 端点，
        // 让用户关掉它只会得到一排 0 —— 那就不是"可选项"，是必需品。
        if Service.flagAvailable("--metrics") { a += ["--metrics"] }
        // PLD 靠 prompt/已生成 token 的 n-gram 命中做投机，图像模型没有 token 序列可言
        if !isImage, !enablePLD, Service.flagAvailable("--no-pld") { a += ["--no-pld"] }
        // MTP 三态：
        //   "on"   显式传 --mtp —— MoE 模型引擎**默认关** MTP，不显式传就永远开不上（旧版缺 --mtp 的根因）
        //   "off"  显式传 --no-mtp
        //   "auto" 不传，完全交给引擎默认（dense 默认开、MoE 默认关）
        // 双重门控：引擎要认识该 flag，且模型包里**真有 MTP 头**，否则静默丢弃 ——
        // 和菜单置灰同一语义，避免传了没用的 flag 或让不认识的 flag 把启动打挂。
        if !isImage, mtpMode == "on", Service.flagAvailable("--mtp"), modelCaps(path).mtp { a += ["--mtp"] }
        if !isImage, mtpMode == "off", Service.flagAvailable("--no-mtp") { a += ["--no-mtp"] }
        // API Key：26.10.1 起优先 `--api-key-env` —— argv 是进程表全机可读的，
        // 明文密钥不该出现在命令行；密钥改由 Service.start 注入环境变量（名字必须
        // 与 kMlxApiKeyEnvVar 一致，两处引用同一个常量）。老引擎不认识 --api-key-env
        // 时退回 `--api-key` 直传，行为与旧版完全一致。
        if !apiKey.isEmpty {
            if Service.flagAvailable("--api-key-env") { a += ["--api-key-env", kMlxApiKeyEnvVar] }
            else if Service.flagAvailable("--api-key") { a += ["--api-key", apiKey] }
        }
        // ── mlx-serve 26.10.1 新增项。全部逐项 flagAvailable 过滤：
        // 老引擎不认识时静默降级为不传，服务照常起（与 Splash 1.1.0 四项同一套纪律）。
        // --ple-gpu 是 Qwen3.8-Flash-Next 专属（~30GB n-gram 表常驻 GPU），
        // MTP 全家桶同理 —— 全部属于文本投机解码路径，图像模型一律不拼。
        if !isImage, pleGpu, Service.flagAvailable("--ple-gpu") { a += ["--ple-gpu"] }
        if !isImage, mtpGreedyTail, Service.flagAvailable("--mtp-greedy-tail") { a += ["--mtp-greedy-tail"] }
        // 26.11.3：--mtp-depth 改名 --mtp-max-depth（旧拼写降为 deprecated 别名，传了会告警）。
        // 老配置的 mtpDepth 已在解码层迁到 mtpMaxDepth；优先新拼写，
        // 老引擎不认识新 flag 时回退旧拼写（行为一致）。两者只传其一，绝不双传。
        // MTP 草稿深度同样只对文本生成有意义，图像模型不拼。
        if !isImage, !mtpMaxDepth.isEmpty {
            if Service.flagAvailable("--mtp-max-depth") { a += ["--mtp-max-depth", mtpMaxDepth] }
            else if Service.flagAvailable("--mtp-depth") { a += ["--mtp-depth", mtpMaxDepth] }
        } else if !isImage, !mtpDepth.isEmpty, Service.flagAvailable("--mtp-depth") {
            a += ["--mtp-depth", mtpDepth]
        }
        if !isImage, !maxMtpCtx.isEmpty, Service.flagAvailable("--max-mtp-ctx") { a += ["--max-mtp-ctx", maxMtpCtx] }
        // --no-decode-attn-quant / --int8-qk / --lm-head-mxfp8 都是**解码阶段**的权重量化，
        // 图像 DiT 没有 decode 循环也没有 LM head。
        if !isImage, noDecodeAttnQuant, Service.flagAvailable("--no-decode-attn-quant") { a += ["--no-decode-attn-quant"] }
        // .gguf 只用于文本模型（llama.cpp / ds4 路由），图像包永远是 safetensors 布局
        if !isImage, !ggufEngine.isEmpty, Service.flagAvailable("--engine") { a += ["--engine", ggufEngine] }
        if !isImage, mlxGguf, Service.flagAvailable("--mlx-gguf") { a += ["--mlx-gguf"] }
        if !lanShare.isEmpty, Service.flagAvailable("--lan-share") { a += ["--lan-share", lanShare] }
        if lanDiscover, Service.flagAvailable("--lan-discover") { a += ["--lan-discover"] }
        // --reasoning-budget 是每请求的 thinking token 上限：图像模型不产 token
        if !isImage, !reasoningBudget.isEmpty, Service.flagAvailable("--reasoning-budget") { a += ["--reasoning-budget", reasoningBudget] }
        if noPreventSleep, Service.flagAvailable("--no-prevent-sleep") { a += ["--no-prevent-sleep"] }
        if skipMemPreflight, Service.flagAvailable("--skip-mem-preflight") { a += ["--skip-mem-preflight"] }
        if !osReserveGib.isEmpty, Service.flagAvailable("--os-reserve-gib") { a += ["--os-reserve-gib", osReserveGib] }
        if !isImage, dspark, Service.flagAvailable("--dspark") { a += ["--dspark"] }
        // ── mlx-serve 26.11.x 新增。同样逐项 flagAvailable 过滤，老引擎静默降级。
        // 外露项：--no-plugins（插件排障）；其余为隐藏项，手改 config.json 仍生效。
        if noPlugins, Service.flagAvailable("--no-plugins") { a += ["--no-plugins"] }
        if !shutdownPersistSecs.isEmpty, Service.flagAvailable("--shutdown-persist-secs") {
            a += ["--shutdown-persist-secs", shutdownPersistSecs]
        }
        if !isImage, ane, Service.flagAvailable("--ane") { a += ["--ane"] }
        // --ane-slots 依赖 --ane：没开 ANE 时不传，避免无效/报错组合。
        // （--ane 是把 dense qwen3_5/Qwen3 **文本**包整个搬上 ANE，与下面的
        //   --ane-image 是两种机制，互不相干。）
        if !isImage, ane, !aneSlots.isEmpty, Service.flagAvailable("--ane-slots") { a += ["--ane-slots", aneSlots] }
        if !isImage, int8Qk, Service.flagAvailable("--int8-qk") { a += ["--int8-qk"] }
        // ── 图像（媒体 DiT）专属参数：只在当前包确实是图像模型时才拼，
        // chat 模型下即使手改了 config.json 也不传（与菜单的 .imageOnly 门同源）。
        // --w8a8 三态："on"/"off" 分别对应正/负向拼写，留空不传（用引擎默认 ——
        // M5 级 GPU + 64GiB RAM 上引擎已默认开，本机就属于这一档）。
        if isImage, w8a8 == "on", Service.flagAvailable("--w8a8") { a += ["--w8a8"] }
        if isImage, w8a8 == "off", Service.flagAvailable("--no-w8a8") { a += ["--no-w8a8"] }
        // --ane-image：把图像 DiT 每个 block 的 MLP 拿一份到 ANE 与 GPU 并行（有损）。
        if isImage, aneImage, Service.flagAvailable("--ane-image") { a += ["--ane-image"] }
        // --ane-split：强制媒体 offload 的 ANE 份额（0..1），不按模型校准。
        if isImage, !aneSplit.isEmpty, Service.flagAvailable("--ane-split") { a += ["--ane-split", aneSplit] }
        // --max-concurrent：请求队列规模（引擎默认 1）
        if isImage, !maxConcurrent.isEmpty, Service.flagAvailable("--max-concurrent") {
            a += ["--max-concurrent", maxConcurrent]
        }
        if !isImage, lmHeadMxfp8 == "on", Service.flagAvailable("--lm-head-mxfp8") { a += ["--lm-head-mxfp8"] }
        if !isImage, lmHeadMxfp8 == "off", Service.flagAvailable("--no-lm-head-mxfp8") { a += ["--no-lm-head-mxfp8"] }
        if !isImage, !mtpMinDepth.isEmpty, Service.flagAvailable("--mtp-min-depth") { a += ["--mtp-min-depth", mtpMinDepth] }
        if !isImage, noPrefixCacheRam, Service.flagAvailable("--no-prefix-cache-ram") { a += ["--no-prefix-cache-ram"] }
        if warmupFull, Service.flagAvailable("--warmup-full") { a += ["--warmup-full"] }
        if !isImage, !llamaMtpDrafts.isEmpty, Service.flagAvailable("--llama-mtp-drafts") { a += ["--llama-mtp-drafts", llamaMtpDrafts] }
        if !isImage, !llamaUbatch.isEmpty, Service.flagAvailable("--llama-ubatch") { a += ["--llama-ubatch", llamaUbatch] }
        // 消融二项必须成对（引擎要求同时给，key 文件需 0600、≥32 字节），缺一只好不传
        if !ablationProfiles.isEmpty, !ablationKeyFile.isEmpty,
           Service.flagAvailable("--ablation-profiles"), Service.flagAvailable("--ablation-key-file") {
            a += ["--ablation-profiles", ablationProfiles, "--ablation-key-file", ablationKeyFile]
        }
        if !wiredMarginGib.isEmpty, Service.flagAvailable("--wired-margin-gib") { a += ["--wired-margin-gib", wiredMarginGib] }
        // --dist 五件套：依赖项只在 --dist 已给时才拼，避免无效组合
        if !dist.isEmpty, Service.flagAvailable("--dist") {
            a += ["--dist", dist]
            if !distModel.isEmpty, Service.flagAvailable("--dist-model") { a += ["--dist-model", distModel] }
            if !distCoordinator.isEmpty, Service.flagAvailable("--dist-coordinator") { a += ["--dist-coordinator", distCoordinator] }
            if !distDevice.isEmpty, Service.flagAvailable("--dist-device") { a += ["--dist-device", distDevice] }
            if !distSplit.isEmpty, Service.flagAvailable("--dist-split") { a += ["--dist-split", distSplit] }
        }
        return a
    }
}

/// mfluxible（图像生成引擎）的专属设置。仿 MLXConfig 模式：每引擎一套、切引擎各自带出。
///
/// 与 LLM 引擎的根本差异：**配置全走环境变量，没有 serve flag**。
/// LoRA 是启动时 bake 进模型的，换模型/LoRA/量化 = 重启进程（每个组合独立量化缓存），
/// 所以改这些字段后必须重启才生效（菜单复用 askRestart 语义）。
struct MfluxibleConfig: Codable {
    /// 模型 key（MFLUXIBLE_MODEL 合法值）。默认 qwen-image-2.1（用户选定）。
    /// 菜单只列本机已下载的 key（见 mfluxibleInstalledModels）；未下载的只能手填。
    /// 首次加载要把权重量化进 ~/.cache/mfluxible（分钟级），/health 的 model_loaded
    /// 变 true 前都不能生成。
    var model: String = "qwen-image-2.1"
    /// 量化位数："8"（默认）/ "4" / "none"（不量化，全精度）。
    var quantize: String = "8"
    /// 本地 LoRA .safetensors 路径，逗号分隔多个。留空 = 不注入。启动时 bake 进模型。
    var loraPaths: String = ""
    /// 与 loraPaths 一一对应的缩放系数（逗号分隔）。留空 = 引擎默认。条数不匹配会启动报错。
    var loraScales: String = ""
    var port: String = "8420"
    /// 监听地址。与两个 LLM 引擎同一立场：默认只绑本机。
    var host: String = "127.0.0.1"
    /// 生成图片落盘目录。留空 = 不注入，用引擎默认 ~/Pictures/mfluxible。
    var outputDir: String = ""
    /// MFLUXIBLE_MLX_CACHE_LIMIT_MB —— MLX **计算结果缓存**上限（MB）。
    /// 留空 = 不注入 = 引擎自己的内置默认 **1024**（所以留空≠无上限，前端也不要硬填 1024，
    /// 那会剥夺用户"用引擎默认"的选择权）。字面量 "none" = 改用 MLX 自己的（近乎无上限）默认。
    /// 引擎源码实测（mfluxible 0.9.3 engine.py:105-120）：不设上限时缓存会长到 8.6GB 叠在
    /// 10.1GB 权重之上，机器开始颠簸后生成从 6.9s 劣化到 104.6s；封顶 1GB 后同三次生成
    /// 5.2/5.3/4.9s —— 单次生成内的缓冲复用，1GB 绰绰有余，这个上限几乎零代价。
    var mlxCacheLimitMB: String = ""
    /// MFLUXIBLE_MLX_WIRED_LIMIT_MB —— MLX **wired（锁定、不可换出）内存**上限（MB）。
    /// 留空 = 不注入 = 引擎不设 wired 上限（保持 OS 默认）。**不接受 "none"**：
    /// 引擎对这个变量走 as_int（engine.py:128-131），填 none 会在 import 期抛 ConfigError
    /// 让服务直接起不来 —— 与 cache 那侧显式认 "none" 的写法不对称，校验必须分开。
    /// 语义（engine.py:122-127）：wired 告诉 OS 这些权重缓冲不可被换出，防止两次生成之间
    /// 被**其它进程**的内存压力挤出去；应设在模型常驻大小之上、但远低于 GPU 推荐工作集
    /// （mx.device_info()["max_recommended_working_set_size"]，本机实测 107.5GB）。
    /// wired 太多会饿死系统其余部分 —— 所以这是"有余量才调"的旋钮，默认留空最安全。
    var mlxWiredLimitMB: String = ""

    init() {}

    /// 同 Config / MLXConfig：任一字段缺失都退回默认，不整体丢弃
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model      = (try? c.decode(String.self, forKey: .model)) ?? model
        quantize   = (try? c.decode(String.self, forKey: .quantize)) ?? quantize
        loraPaths  = (try? c.decode(String.self, forKey: .loraPaths)) ?? loraPaths
        loraScales = (try? c.decode(String.self, forKey: .loraScales)) ?? loraScales
        port       = (try? c.decode(String.self, forKey: .port)) ?? port
        // 空串等于引擎默认 0.0.0.0 的风险不存在（mfluxible 默认就是 127.0.0.1），
        // 但为与 mlx 侧同一纪律，空串仍迁移成只绑本机
        let rawHost = (try? c.decode(String.self, forKey: .host)) ?? host
        host = rawHost.isEmpty ? "127.0.0.1" : rawHost
        outputDir  = (try? c.decode(String.self, forKey: .outputDir)) ?? outputDir
        // 这两个键是后加的：老 config.json 里没有，缺键必须回退成空串（= 不注入 = 引擎默认），
        // 而不是让整个 mfluxible 段解码失败丢掉其它 7 个字段
        mlxCacheLimitMB = (try? c.decode(String.self, forKey: .mlxCacheLimitMB)) ?? mlxCacheLimitMB
        mlxWiredLimitMB = (try? c.decode(String.self, forKey: .mlxWiredLimitMB)) ?? mlxWiredLimitMB
    }

    // MARK: MLX 内存调优字段的校验（唯一真相：菜单入口、env 注入、--engine-flags 都用它）

    /// 校验后的 cache limit（要注入的字符串）。**nil = 不注入**，引擎用内置默认 1024MB。
    /// 合法：留空 / "none"（大小写不敏感，规范化成小写）/ 正整数。
    var resolvedMlxCacheLimit: String? { normalizeLimit(mlxCacheLimitMB, allowNone: true) }

    /// 校验后的 wired limit。**nil = 不注入**，引擎保持 OS 默认（不设 wired 上限）。
    /// 合法：留空 / 正整数（**不含 "none"**，见 mlxWiredLimitMB 的说明）。
    var resolvedMlxWiredLimit: String? { normalizeLimit(mlxWiredLimitMB, allowNone: false) }

    /// 去空白后判定："none" 仅 allowNone 为真时认；其余必须是正整数（> 0）。
    /// 0 一律拒绝：cache 侧关缓存的正规做法是 "none"（用 MLX 默认）或填一个明确的上限，
    /// wired 侧 0 更是无意义值。返回规范化后的字符串，非法返回 nil。
    private func normalizeLimit(_ raw: String, allowNone: Bool) -> String? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return nil }
        if allowNone && v.lowercased() == "none" { return "none" }
        guard let n = Int(v), n > 0 else { return nil }
        return String(n)
    }

    /// 存了值但校验不通过的字段（供 Service.start 写日志、菜单标注用）。
    /// 手改 config.json 塞进坏值时，绝不把它传给引擎：mfluxible 的 as_int 在 import 期
    /// 就抛 ConfigError，服务会直接起不来 —— 宁可降级成引擎默认 + 明确说明原因。
    var rejectedMlxLimits: [(field: String, value: String, expect: String)] {
        var bad: [(field: String, value: String, expect: String)] = []
        let cache = mlxCacheLimitMB.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cache.isEmpty, resolvedMlxCacheLimit == nil {
            bad.append(("MFLUXIBLE_MLX_CACHE_LIMIT_MB", cache, "a positive integer in MB, or none"))
        }
        let wired = mlxWiredLimitMB.trimmingCharacters(in: .whitespacesAndNewlines)
        if !wired.isEmpty, resolvedMlxWiredLimit == nil {
            bad.append(("MFLUXIBLE_MLX_WIRED_LIMIT_MB", wired, "a positive integer in MB"))
        }
        return bad
    }

    /// 启动参数：mfluxible-server 只认 --host/--port/--config/--reload/--version，
    /// 其余配置全走环境变量（见 Service.start 的 mfluxible 分支）。
    /// host/port 用显式 flag 而非 env：argv 可见可排查，且 flag 优先于 env/TOML，
    /// 避免残留环境里的旧值悄悄改掉监听地址。
    var serveArguments: [String] {
        var a: [String] = []
        if !host.isEmpty { a += ["--host", host] }
        if !port.isEmpty { a += ["--port", port] }
        return a
    }
}

/// stable-diffusion.cpp（sd-server）的专属设置。`imageEngine == .sdcpp` 时生效。
///
/// 与 mfluxible 的根本差异：**配置走 argv、不走 env**。mfluxible-server 是个 Python
/// 服务，配置全靠环境变量；sd-server 是 ggml 生态的 C++ 程序，与 llama.cpp 同源，
/// 一切参数都是命令行 flag。所以 `serveArguments` 才是有实质内容的地方。
///
/// 三个组件必须**分别指定**（缺一不可）：
/// - `--diffusion-model`：主扩散模型（.gguf）
/// - `--llm`：文本编码器（Qwen-Image-2.1 用 Qwen3-VL-8B，Kasugai 全家桶给的是 int8_convrot）
/// - `--vae`：VAE
///
/// **关于 `backendSpec = "te=cpu"`（默认值，别改）**：text encoder 的 `int8_convrot`
/// 权重在 M5 Max + macOS 27 上触发 Metal 内核缺陷 —— 加载成功（13.0 GiB）但构图时
/// `ggml_metal_buffer_get_id: tensor buffer is nil`，进程 EXIT=139 段错误。
/// 实测 `--disable-segmented-compute` 与 `--offload-to-cpu` 都无效，
/// 只有把 text encoder 单独赶到 CPU（`--backend te=cpu`）能正常出图。
/// 代价是 encode_prompt 慢到 4.2s（GPU 版约 1.4s），换来的是能用。
struct SdCppConfig: Codable {
    // ── 三件套路径（必填）────────────────────────────────────────────────
    /// `--diffusion-model`：主扩散模型 .gguf 的绝对路径。
    /// 默认 Q5_K_M：实测 LoRA 生效幅度（MAD 16.12 / 6.32%）是 Q4_K_M（3.16 / 1.24%）的 5.1 倍，
    /// 而两者内存占用完全相同（7.79 GB RSS）—— Q4 那点体积优势换不来 LoRA 效果，不值得。
    var modelPath: String = homeURL().path + "/Models/KasugaiSakura/qwen-image-2.1-UC-Q5_K_M.gguf"
    /// `--vae`：VAE .safetensors 路径。
    var vaePath: String = homeURL().path + "/Models/KasugaiSakura/vae/qwen_image_2.1_vae_bf16.safetensors"
    /// `--llm`：文本编码器路径（Qwen-Image 系列走这个 flag，不是 --t5xxl）。
    var llmPath: String = homeURL().path + "/Models/KasugaiSakura/text_encoders/qwen3vl_8b_int8_convrot.safetensors"
    /// `--lora-model-dir`：LoRA 目录。sd-server 的三套 HTTP API **都不支持** prompt 内联
    /// `<lora:name:weight>` 语法（那是 sd-cli 专有的），服务端要靠结构化 `lora[]` 字段传，
    /// 而 `lora[]` 里只给名称、真实路径由这个目录解析 —— 所以目录必须对。
    var loraDir: String = homeURL().path + "/Models/KasugaiSakura"

    // ── 服务 ────────────────────────────────────────────────────────────
    /// `--listen-port`。注意 sd-server 的 flag 名是 `--listen-port`，**不是** `--port`。
    var port: String = "1234"
    /// `--listen-ip`。同样与别家不同：**不是** `--host`。
    var host: String = "127.0.0.1"
    /// `--output-dir`：生成结果落盘目录。留空 = 不传 = 引擎默认 `<cwd>/output`。
    var outputDir: String = ""
    /// `--api-key`：客户端须带的密钥（Authorization: Bearer / X-Api-Key）。
    /// 留空 = 不鉴权。绑 0.0.0.0 上局域网时务必设置。
    var apiKey: String = ""
    /// `--max-pending-jobs`：异步队列上限。留空 = 不传 = 引擎默认 64。
    /// 单机单人使用没必要改；暴露它只是为了让"队列满了被拒"这种排查有入口。
    var maxPendingJobs: String = ""

    // ── 采样（真机实测选定，见下方实测表）────────────────────────────────
    /// `--sigmas`：自定义 sigma 序列或预设名。
    ///
    /// 🔴 **默认留空（走引擎自己的 flux 调度），2026-12-06 画质复检后改的**。
    /// 之前默认 turbo 预设，理由是"8.6 s 最快、缩略图看着不错"——那个结论是错的，
    /// 因为当时只看了缩略图，没放大看像素。放大 3.5 倍后 turbo 预设出图有一层
    /// **均匀细密的棋盘状网点**，苹果/猫这类普通题材同样有，与 uncensored 无关。
    ///
    /// 真机实测（M5 Max / Q5_K_M / 512×512 / seed 42 / 同一 prompt）：
    /// 指标 `lap` = 中心区拉普拉斯二阶导绝对均值（高频能量），
    /// `翻转率` = 水平相邻差分符号翻转比例（**棋盘噪声的判别指标，越接近 0.5 越像噪声**）：
    ///
    /// | 配置                        | 步 | 耗时   | lap    | 翻转率 | 判定       |
    /// |-----------------------------|----|--------|--------|--------|------------|
    /// | turbo 预设 + cfg 1.0        |  8 |  8.6 s | 0.035  | 0.724  | 网格明显   |
    /// | turbo 预设 + cfg 3.5        |  8 | 20.7 s | 0.018  | 0.712  | 网格明显   |
    /// | turbo 预设 + cfg 7.0        |  8 | 20.2 s | 0.011  | 0.628  | 网格仍在   |
    /// | hyperflow-flash-4           |  4 | 17.6 s | 0.012  | 0.589  | 网格       |
    /// | hyperflow-flash-6           |  6 | 15.0 s | 0.018  | 0.636  | 网格       |
    /// | hyperflow-flash-8           |  8 | 40.8 s | 0.016  | 0.618  | 网格，慢 4 倍 |
    /// | minimax-h3-image            |  6 | 15.1 s | 0.011  | 0.580  | 网格       |
    /// | p-h3-image                  |  8 | 23.7 s | 0.012  | 0.622  | 网格       |
    /// | **留空 + cfg 7.0**          |  8 | 12.3 s | 0.035  | 0.724  | 网格       |
    /// | **留空 + cfg 1.0**          | 12 | 15.9 s | 0.041  | 0.655  | **更差**   |
    /// | **留空 + cfg 7.0**          | 12 | 24.4 s | 0.0079 | 0.317  | 干净，偏软 |
    /// | **留空 + cfg 7.0**          | 15 | 32.3 s | 0.0086 | 0.352  | **默认：干净+细节** |
    /// | **留空 + cfg 7.0**          | 20 | 61.2 s | 0.0125 | 0.448  | 最锐，微颗粒 |
    /// | **留空 + cfg 3.5**          | 12 | 28.8 s | 0.013  | 0.592  | 对比度更松 |
    ///
    /// 结论三条：
    ///  1. **所有蒸馏预设都解不掉网格**（翻转率 0.58–0.71，无一干净）。
    ///     hyperflow-flash-8 尤其坑：慢 4 倍，画质还不如 turbo。
    ///  2. **真正的分水岭是 cfg 是否真的在起作用，不是步数**。
    ///     留空 + 12 步：cfg 7.0 → 翻转率 0.317（干净）；cfg 1.0 → 0.655 且 lap 反涨到 0.041。
    ///     cfg 1.0 = 关闭引导，模型失去纠正高频漂移的能力，步数加上去也没用。
    ///  3. 所以默认必须是「留空 + 足够步数 + cfg 在 3.5–7.0」。
    ///     `--steps` 在留空时才真正生效，`--scheduler` 同理。
    ///     当前默认取 15 步 + cfg 7.0（用户选的档）：干净且细节最足。
    var sigmas: String = ""
    /// `--steps`：采样步数。
    ///
    /// 🔴 **重要实测结论：本项在 `--sigmas` 给了预设时被完全忽略**。
    /// turbo 预设自带 9 个 sigma（即 8 步），引擎按 sigma 个数决定步数 ——
    /// 实测 `--steps 4` / `10` / `20` 的日志都是 `sampling started: steps=8`，
    /// `generation_info` 里也都是 `steps = 8`。想改步数必须先清空 sigmas。
    ///
    /// 默认 15 是用户拍板的档（见上表）：12 步 lap 最低（0.0079）但细节偏软，
    /// 15 步 lap 0.0086 几乎同样干净，而细节明显回补（中心梯度 0.0040 → 0.0043，
    /// 全图梯度 0.0123 → 0.0141）。20 步要多花一倍时间（61 s）只为一点点锐度。
    /// 15 步 + cfg 7.0 = 32 s，是"干净"与"细节"的平衡点。
    var steps: String = "15"
    /// `--cfg-scale`：无分类器引导强度。
    ///
    /// 🔴 **默认 3.5，之前默认 1.0 是画质 bug 的直接原因**。
    /// 1.0 = 关闭 CFG，当时是为了省掉每步的 uncond 前向（8.16 s vs 16.18 s）。
    /// 但实测证明：**1.0 会让图像带均匀棋盘噪声，且步数加得再多也压不住**
    /// （12 步 + cfg 1.0 的 lap=0.041，比 8 步还差）。这是拿画质换时间的错误取舍。
    ///
    /// 成本是阶跃而非线性的：cfg 1.0 → 1.5 就从 8.2 s 跳到 16.2 s，
    /// 之后 2.0/3.5/6.0/7.0 都在 17 s 附近（1.5 与 7.0 同价）。所以既然已经付了这道墙，
    /// 取 7.0 就对了 —— 它是引擎自身默认值，也是本次实测里 detail 最丰富的档
    /// （15 步 cfg 7.0 全图梯度 0.0141，cfg 3.5 一档没有同参数对照但同区间）。
    /// 代价是暗部压得比较狠（cfg 6.0 实测死黑 0.46%，果梗糊成黄块），
    /// 如果想要更松弛的对比度可降到 3.5。
    var cfgScale: String = "7.0"
    /// `--sampling-method`：euler 在 turbo 预设下最稳（heun 需要双倍步数、dpm 系在 4 步下易糊）。
    var samplingMethod: String = "euler"
    /// `--scheduler`：sigma 调度器。**给了 `--sigmas` 预设时本项被忽略**
    /// （实测：两者同传，日志不再打印 `get_sigmas with Flux scheduler`，走的是预设序列）。
    ///
    /// 默认 smoothstep，**不是** flux。旧注释写「Qwen-Image 系就是 flux 调度」，实测证伪：
    /// 不传 `--scheduler` 时引擎确实自动选 flux（日志 `get_sigmas with Flux scheduler`），
    /// 但那个默认对 Qwen-Image 是差的 —— 它把 45% 的像素压进死白区（中间调只剩 54%）。
    /// 同参数实测（Q5_K_M / 512² / 15 步 / cfg 7.0 / seed 777）：
    ///   smoothstep 中间调 84.35% 锐度 14.38 ｜ beta 82.73% / 13.29 ｜ discrete 79.93% / 10.89
    ///   flux 54.16% / 9.24 ｜ karras 48.75% / 9.28 ｜ exponential 43.44% / 6.46
    var scheduler: String = "smoothstep"

    // ── 内存 / 后端 ─────────────────────────────────────────────────────
    /// `--backend`：后端分配。**默认 "te=cpu" 是崩溃规避的硬需求**，见结构体顶部说明。
    /// 留空 = 不传该 flag = 全走 Metal（在 M5 Max + macOS 27 上会段错误 EXIT=139）。
    var backendSpec: String = "te=cpu"
    /// `--attn-type`：注意力类型选择。**默认留空 = 不传 = 引擎默认 `auto`**。
    ///
    /// 🔴 **这是 sd.cpp commit 1f84309 之后唯一没有退路的地方，必须露出。**
    /// 新版把 `--fa` / `--diffusion-fa` 标成 deprecated，统一走 `--attn-type`；
    /// 而在 Metal 上 `auto` 已经**强制开 flash**（实测启动日志
    /// `flash attention auto: MTL0 -> on (Metal)`），也就是说旧注释里
    /// 「`--diffusion-fa` 探测结果是 off、本机无收益」那条经验不再可达 ——
    /// 用户没有任何办法关掉 flash。这里给一个 `off` 的出口。
    ///
    /// 取值（`--help` 原文 + 逐个实测过）：
    /// - `auto`（引擎默认）/ `flash` / `off`
    /// - `sage` / `int8`（别名 `i8`）/ `sol`：**仅 diffusion 模块**，
    ///   不支持的层自动退回 flash。注意这三个在 Metal 上实测无收益，
    ///   留着是因为在 CUDA 机器上才有意义（同一份 config.json 会被拷走）。
    /// - 模块赋值：`auto,diffusion=sol,te=off`。合法模块名实测为
    ///   `diffusion` / `dit` / `te` / `llm` / `text_encoder` / `text` /
    ///   `vae` / `first_stage` / `controlnet` / `control_net` / `t5xxl` /
    ///   `clip` / `t5` / `unet` / `vision` / `*` / `all`（写错模块名引擎
    ///   会直接拒绝启动，所以 pickCustom 里做了白名单校验）。
    /// - `on` **不是**合法值（那是 `--flash-attn` 的别名取值，不是 `--attn-type` 的）。
    ///
    /// 留空而不是写死 "auto"：引擎将来改默认值时能跟着走，且 config.json
    /// 里"没设"与"设成 auto"这两种状态可区分。
    ///
    /// ⚠ **手改 config.json 时必须写成 JSON 字符串**：`"attnType": "off"`。
    /// 写数字会被 Codable 静默回落到默认值（这里恰好也是空串，症状是"改了没生效"）。
    /// 三个 String 字段同此纪律，见 `init(from decoder:)` 的 `try?` 兜底模式。
    var attnType: String = ""

    /// `--weight-residency-ttl <int>`：空闲多少秒后把模型组件从 RAM/VRAM 卸载。
    /// `-1` = 禁用（引擎默认）、`0` = 立即卸载、正数 = 空闲秒数。
    ///
    /// 🔴 **默认给 300，而不是留空走引擎默认的 -1 —— 这是刻意的行为变更。**
    /// 引擎默认 -1 意味着出完图权重一直占着内存不还。实测（M5 Max / Q5_K_M / 1024²）：
    ///   出图峰值 2006 MB → 出图后 60 s 1313 MB → 闲置 260 s 后 1203 MB
    /// 也就是闲置几分钟能还回约 500 MB。这与本 App「sd.cpp 与 67 GB 的 Qwen4
    /// 并存」的核心诉求一致（见 `mmap` 字段），所以默认开 300 s。
    /// 代价：闲置超过 5 分钟后第一次出图要多付一次权重重载（实测数秒）。
    /// 觉得慢就在这里填 `-1` 退回旧行为，或填 `0` 让它出图即卸。
    ///
    /// 🔴 **手改 config.json 时必须写成 JSON 字符串**：`"weightResidencyTTL": "-1"`。
    /// 写成数字 `-1`（不带引号）会让 `try? c.decode(String.self…)` 抛错并被静默
    /// 吞掉，回落到默认值 300 —— 用户看到的症状是"我明明填了 -1，怎么还在卸载"，
    /// 而没有任何报错提示。这是 Codable 的既有行为，不是本字段特有：
    /// 整个 `SdCppConfig` 的 16 个老字段同样如此（`port: "1234"` 写 `1234` 也不生效）。
    /// 菜单写入永远走字符串，所以正常使用不会踩到；只有手改 config 时要注意。
    var weightResidencyTTL: String = "300"

    /// `--max-ram <string>`：managed 权重缓冲区的宿主内存上限，单位 GiB。
    /// `0` = 显式取消上限；**留空 = 不传 = 引擎自己决定**（这两者不等价）。
    ///
    /// 为什么默认留空：这是个"上限"，不是"配额"。填一个比模型小的值只会
    /// 让权重放不进 RAM 缓冲区、退回更慢的路径；填大了又等于没设。
    /// 它真正的用途是"跑多引擎时给 sd.cpp 一个硬顶"，属于按需调的手动旋钮。
    ///
    /// 引擎对非法值的报错时机很差：实测 `--max-ram abc` 能过 argparse，
    /// 一路走到 `sd_ctx_create` 才报 `max_ram expects a nonnegative number of GiB`
    /// 并退出 —— 那时 pidfile 已写好、菜单显示"启动中"。所以 pickCustom 里
    /// 前置校验非负数字，不让非法值进 config.json。
    ///
    /// ⚠ **手改 config.json 时必须写成 JSON 字符串**：`"maxRam": "32.5"`。
    /// 写数字 `32.5` 会被 Codable 静默回落到默认值（空串 = 不传），
    /// 症状是"设了上限却没生效"。小数要保留，别写成整数。
    var maxRam: String = ""

    /// `--vae-tiling`：VAE 编解码走空间分块（默认 256×256 像素一块），降内存峰值。
    ///
    /// **默认 false（关闭）**，与 `mmap = true` 的方向刻意相反 —— 理由不同：
    /// tiling 是画质有代价的省内存手段，不是免费的。实测 1024×1024 开着 tiling：
    /// VAE decode 35.75 s、峰值 2006 MB。它降的是峰值，但 tile 边界会有轻微接缝，
    /// 靠 `--vae-tile-overlap`（默认 0.5）缓解而无法完全消除。
    ///
    /// 所以定位是「大图 / 爆内存时的手动开关」，不是默认路径：
    /// 出 2048² 以上、或与 Qwen4 同时跑被预检拦下时，再来这里打开。
    /// 布尔 flag 与 `--mmap` 同一纪律：**true 才传，false 时什么都不传**
    /// （引擎没有 `--no-vae-tiling`，传了 argparse 直接退出）。
    ///
    /// ⚠ **手改 config.json 时必须写成 JSON 布尔**：`"vaeTiling": true`。
    /// 注意与上面三个 String 字段**方向相反** —— 这里写字符串 `"on"` / `"true"`
    /// 会被 Codable 静默回落到默认值 false（症状是"开了却没生效"）。
    /// 菜单侧存的是 "on"/"off" 两个 representedObject，那只是菜单的内部表示，
    /// 落到 config.json 时由 Codable 编码成真正的 true/false。
    var vaeTiling: Bool = false
    /// `--mmap`：用文件映射加载权重，不计入 GPU wired。
    ///
    /// 🔴 **默认 true，这是与 Qwen4 共存的第二个关键**。实测：
    ///   · 开启 → RSS 7.17 GB，本机 wired 仅 +0.3 GB（70.1 → 70.4 GB）
    ///   · 关闭 → RSS 7.79 GB，且权重被真实占用而非惰性映射
    /// 因为开着 mmap，67 GB 的 Qwen4 在跑的时候 sd.cpp 依然能正常工作
    /// （实测 20 步 64.7 s、swap 零增长）。关掉它就等于要求一整份独立内存。
    /// 引擎自身默认也是开，这里显式下发是为了让 config.json 里看得见这个选择。
    var mmap: Bool = true

    // ── 刻意不暴露、也不下发的高危项（写在代码里挡住，不让它们被误加）──────
    // --offload-to-cpu   ：实测内存 7.79 → 9.98 GB（+28%），权重被复制而非映射，纯亏。
    // --fa / --diffusion-fa：1f84309 起 deprecated（help 原文 "deprecated; use
    //                      --attn-type flash" / "use --attn-type off,diffusion=flash"），
    //                      新代码一律走 --attn-type，不再单独下发这两个拼写。
    // --disable-segmented-compute：段错误仍存在，不解决问题。
    // --t5xxl/--clip_l/--clip_g  ：SD1.5/SDXL 的编码器，Qwen-Image 走 --llm，传了会冲突。
    // --taesd/--control-net/--hires-*：另一套工作流，与文生图基础路径无关。
    // 这些都不设字段 —— 没有字段就没有"手改 config.json 误开启"的入口。

    init() {}

    /// 同 Config / MLXConfig / MfluxibleConfig：任一字段缺失都退回默认，不整体丢弃。
    /// 这条纪律对 sdcpp 尤其要紧 —— 它的字段全是新增的，老 config.json 里一个都没有，
    /// 只要有一处 `try` 而不是 `try?`，整个 sdcpp 段就会解码失败、连带丢掉用户手填的路径。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelPath      = (try? c.decode(String.self, forKey: .modelPath)) ?? modelPath
        vaePath        = (try? c.decode(String.self, forKey: .vaePath)) ?? vaePath
        llmPath        = (try? c.decode(String.self, forKey: .llmPath)) ?? llmPath
        loraDir        = (try? c.decode(String.self, forKey: .loraDir)) ?? loraDir
        port           = (try? c.decode(String.self, forKey: .port)) ?? port
        // 空串等于「绑 0.0.0.0」的风险不存在（引擎默认就是 127.0.0.1），
        // 但为与 mlx / mfluxible 同一纪律，空串仍迁移成只绑本机
        let rawHost = (try? c.decode(String.self, forKey: .host)) ?? host
        host = rawHost.isEmpty ? "127.0.0.1" : rawHost
        outputDir      = (try? c.decode(String.self, forKey: .outputDir)) ?? outputDir
        apiKey         = (try? c.decode(String.self, forKey: .apiKey)) ?? apiKey
        maxPendingJobs = (try? c.decode(String.self, forKey: .maxPendingJobs)) ?? maxPendingJobs
        sigmas         = (try? c.decode(String.self, forKey: .sigmas)) ?? sigmas
        steps          = (try? c.decode(String.self, forKey: .steps)) ?? steps
        cfgScale       = (try? c.decode(String.self, forKey: .cfgScale)) ?? cfgScale
        samplingMethod = (try? c.decode(String.self, forKey: .samplingMethod)) ?? samplingMethod
        scheduler      = (try? c.decode(String.self, forKey: .scheduler)) ?? scheduler
        backendSpec    = (try? c.decode(String.self, forKey: .backendSpec)) ?? backendSpec
        mmap           = (try? c.decode(Bool.self, forKey: .mmap)) ?? mmap
        attnType           = (try? c.decode(String.self, forKey: .attnType)) ?? attnType
        weightResidencyTTL = (try? c.decode(String.self, forKey: .weightResidencyTTL)) ?? weightResidencyTTL
        maxRam             = (try? c.decode(String.self, forKey: .maxRam)) ?? maxRam
        vaeTiling          = (try? c.decode(Bool.self, forKey: .vaeTiling)) ?? vaeTiling
    }

    /// 三个组件是否都填了。缺任一则服务起不来（sd-server 会在加载阶段报错退出），
    /// 所以菜单里要能提前提示，而不是等用户点了 Start 才失败。
    var missingComponents: [String] {
        var miss: [String] = []
        if modelPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { miss.append("diffusion model") }
        if llmPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty   { miss.append("text encoder (--llm)") }
        if vaePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty   { miss.append("VAE") }
        return miss
    }

    /// 当前是否有 sigma 预设生效（任一预设名，或手填的逗号分隔序列）。
    /// 用来在菜单里判断 `--steps` 此刻是否被忽略：**只要 sigmas 非空，steps 就是废的**
    /// （实测预设自带 sigma 个数决定步数，`--steps 4` 与 `--steps 10` 都跑 8 步）。
    /// 注意不能只判断 "turbo" —— 其余预设（hyperflow / minimax / p-h3）同理。
    var hasSigmaOverride: Bool {
        !sigmas.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 当前是否是 turbo 预设（仅用于菜单上的措辞，判定逻辑走 hasSigmaOverride）。
    var usesTurboPreset: Bool { sigmas.lowercased().contains("turbo") }

    /// `--sigmas` 的合法预设名（来自 `sd-server --help` 原文枚举，逐字核对过）。
    /// 空串 = 不传 = 引擎按 scheduler 自己推。
    ///
    /// 档位文案里的步数是**实测日志值**，不是猜的：turbo 预设 = 9 个 sigma = 8 步，
    /// 且它会无视 `--steps`（见字段注释）。
    ///
    /// ⚠ 2026-12-06 复检：**这些预设全部会带棋盘状网格**（翻转率 0.58–0.71，
    /// 无一干净），所以文案只标"省时间"，不再说"best quality"。默认已改为留空。
    static let sigmaPresets: [(String, String)] = [
        ("", "engine default — sigmas from --scheduler (steps actually applies)"),
        ("qwen-image-2.1-turbo", "qwen-image-2.1-turbo — 8 steps, fast (8.6 s) but grid noise"),
        ("hyperflow-h3-flash-4", "hyperflow-h3-flash-4 — 4 steps (17.6 s), grid noise"),
        ("hyperflow-h3-flash-6", "hyperflow-h3-flash-6 — 6 steps (15.0 s), grid noise"),
        ("hyperflow-h3-flash-8", "hyperflow-h3-flash-8 — 8 steps (40.8 s!), grid noise — avoid"),
        ("minimax-h3-image", "minimax-h3-image — 6 steps (15.1 s), grid noise"),
        ("p-h3-image", "p-h3-image — 8 steps (23.7 s), grid noise"),
    ]

    /// sd-server 的启动参数。
    ///
    /// flag 名全部来自 `sd-server --help` 实测，几个容易踩的点：
    /// - 监听参数是 `--listen-ip` / `--listen-port`，不是 `--host` / `--port`
    /// - 文本编码器是 `--llm`（Qwen 系），不是 SD1.5/SDXL 的 `--t5xxl`
    /// - 采样调度器是 `--scheduler`（值 `smoothstep`），不是旧版的 `--schedule`
    var serveArguments: [String] {
        var a: [String] = []
        // 三个组件：路径为空就不传（让引擎自己报缺参，比传空串的错误信息清楚）
        if !modelPath.isEmpty { a += ["--diffusion-model", modelPath] }
        if !vaePath.isEmpty   { a += ["--vae", vaePath] }
        if !llmPath.isEmpty   { a += ["--llm", llmPath] }
        if !loraDir.isEmpty   { a += ["--lora-model-dir", loraDir] }
        if !host.isEmpty      { a += ["--listen-ip", host] }
        if !port.isEmpty      { a += ["--listen-port", port] }
        if !outputDir.isEmpty { a += ["--output-dir", outputDir] }
        if !maxPendingJobs.isEmpty { a += ["--max-pending-jobs", maxPendingJobs] }
        // --backend 放在这里（而不是 Service.start 的注入层）：它是**引擎行为参数**，
        // 与 mfluxible 的 MLX 内存旋钮同类，属于引擎自己的语义，不该混进通用的内存预检逻辑。
        // 留空 = 不传 = 全 Metal（在 M5 Max + macOS 27 上会段错误）
        if !backendSpec.isEmpty { a += ["--backend", backendSpec] }
        // --mmap 是布尔 flag（无值）。false 时**不传**，而不是传 --no-mmap：
        // 引擎没有 --no-mmap，传了会让 argparse 直接退出、服务起不来。
        if mmap { a += ["--mmap"] }
        if !apiKey.isEmpty      { a += ["--api-key", apiKey] }
        // ── commit 1f84309 新增的 4 项 ────────────────────────────────────
        // 顺序有意排在 --backend 之后：--attn-type 与 --backend 是同一层的
        // 「模块分配」语义，放在一起读 argv 时能一眼看出各模块落在哪里。
        //
        // --attn-type 留空 = 不传 = 引擎默认 auto（Metal 上 auto 实测=flash）。
        // **不在这里替用户填 "auto"**：填了会让 config.json 里"没设"这个状态消失，
        // 而且引擎将来改默认值时我们会变成钉死旧行为。
        if !attnType.isEmpty { a += ["--attn-type", attnType] }
        // --weight-residency-ttl 接受 -1 / 0 / 正整数；"0" 与 "-1" 都是**有效值**，
        // 不能用 isEmpty 之外的条件再筛（曾有人把 "0" 当"未设"处理，后果是
        // 用户选了"立即卸载"却什么都不传，退回默认 -1 = 永不卸载，正好相反）。
        if !weightResidencyTTL.isEmpty { a += ["--weight-residency-ttl", weightResidencyTTL] }
        // --max-ram 是**值型** flag（`--max-ram <string>`），不是布尔。
        // 空不传 ≠ 传 0：0 是"显式取消上限"，空是"让引擎自己决定"。两者都要能表达。
        if !maxRam.isEmpty { a += ["--max-ram", maxRam] }
        // --vae-tiling 是布尔 flag（无值）。与 --mmap 同一纪律：false 时不传，
        // **不要传 --no-vae-tiling** —— 引擎没有这个负向拼写，argparse 会直接退出。
        if vaeTiling { a += ["--vae-tiling"] }
        return a
    }

    /// 生成时的采样默认值。
    ///
    /// **为什么不并进 `serveArguments`**：语义上采样参数是**每个请求**的，
    /// sd-server 的 HTTP API 里 cfg/steps/sigmas 都在请求体里。启动时给一份只是把
    /// 默认值钉住，让"前端不传任何采样参数"也有确定行为 —— 否则客户端漏传就会掉回
    /// 20 步慢路径，用户会以为"接进 App 就变慢了"。
    var samplingArguments: [String] {
        var a: [String] = []
        // --sigmas 必须排在 --scheduler 之前下发：引擎按 argv 顺序处理，
        // 给了预设序列后 scheduler 就被忽略（实测日志无 get_sigmas 行）。
        if !sigmas.isEmpty         { a += ["--sigmas", sigmas] }
        if !scheduler.isEmpty      { a += ["--scheduler", scheduler] }
        if !samplingMethod.isEmpty { a += ["--sampling-method", samplingMethod] }
        if !cfgScale.isEmpty       { a += ["--cfg-scale", cfgScale] }
        if !steps.isEmpty          { a += ["--steps", steps] }
        return a
    }

    /// 完整的启动参数 = 加载参数 + 采样默认值。Service.start 用它拼 argv。
    var fullServeArguments: [String] { serveArguments + samplingArguments }
}

/// vMLX（Python/MLX server，PyPI 包 vmlx）的专属设置。engine == .vmlx 时生效。
///
/// 与 splash/mlx 的关键差异：
/// - 无 --version，版本号从 uv tool 的 dist-info 目录名解析（见 Service.vmlxInstalledVersion）
/// - serve 传 HF id 会先连 Hub 校验 bundle（网络不通即 BundleIntegrityError 退出），
///   所以 serveArguments 里把 org/repo 解析成本地快照路径再传（resolvedModelArg）
/// - 首次 serve 会在快照目录内做一次性 BUNDLE-ALIGNMENT 对齐修复（重写 ~20GB，几分钟），
///   原始实体文件不动 —— 因此绝不能把用户实体目录直传，只传 HF 快照路径
struct VmlxConfig: Codable {
    /// 服务的模型。**存 HF id 形式**（菜单显示/用户选择都是 org/repo），
    /// 拼命令行时由 resolvedModelArg 解析成本地快照路径。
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
    /// --enable-prefix-cache：提示前缀的 KV 复用。**引擎默认就是开的**
    /// （help 原文 "default: enabled"），所以这里默认 true，且关闭时必须显式下发
    /// `--disable-prefix-cache` —— 早期实现只在 true 时加 `--enable-prefix-cache`、
    /// false 时什么都不加，结果两个档位都是「开」，菜单形同虚设（health 实测
    /// `native_cache.prefix: true` 而配置里是 false）。
    var enablePrefixCache: Bool = true
    /// --speculative-model：外部草稿模型路径。留空 = 不传
    /// （本默认包自带原生 MTP 头，不需要外部草稿模型）
    /// **已摘出菜单**：与包内置 MTP 抢通道，字段保留（手改 config.json 仍生效）。
    var speculativeModel: String = ""
    /// --num-draft-tokens。留空 = 引擎默认
    var numDraftTokens: String = ""
    /// --disable-native-mtp：关掉原生 MTP。
    ///
    /// 🔴 **默认 true 是刻意的，不要改回 false**。真机实测本默认包在 vmlx 1.6.87 下：
    ///   - 默认（MTP on + 自动识别 MLLM）→ `ValueError: Received 2304 parameters not in model`，exit=3
    ///   - 只加 --text-only（MTP 仍 on）  → `ValueError: Received 1536 parameters not in model`，exit=3
    ///   - 只加本项（MTP off，MLLM 保留） → ✅ 12s 就绪，**视觉可用**
    ///   - 本项 + --text-only            → ✅ 就绪，纯文本
    /// 根因在 vmlx 内部 `patches/mlx_vlm_mtp/qwen35_vl.py` 的 drop_mtp_weights 判定：
    /// MTP 一开就不丢 MTP 权重，但模型没建出 mtp head，strict load_weights 直接抛。
    /// 包自身也声明 `jang_config.mtp.runtime_available = false`，即这个 MTP 头在
    /// vmlx 侧本来就不可用 —— 代价是拿不到厂商标称的 1.239x（31.15→38.58 tok/s）。
    var disableNativeMtp: Bool = true
    /// --text-only：强制按纯文本加载，绕开 MLLM 路径。
    ///
    /// **默认 false（保留视觉）**。早期曾误判为「必须与 disableNativeMtp 成对」，
    /// 实测推翻：单独的 `--text-only` 才是崩的那个组合（MTP 仍开时 1536 params），
    /// 而只关 MTP 就能同时拿到「能启动 + 视觉可用」。
    /// 打开本项换来的是省掉视觉塔（实测 media prefill 峰值约 3.5 GB），
    /// 代价是**彻底失去图片/视频输入能力** —— 除非明确只做纯文本，否则别开。
    var textOnly: Bool = false
    /// --no-bundled-dflash2：忽略 bundle 内自带的 DFlash2 草稿头（<bundle>/dflash2）。
    ///
    /// 🔴 默认 true。理由不是「草稿头不准」，而是 vmlx 的结构性代价 ——
    /// 启动日志原文："NOTE: DFlash2 drafter requested — using the non-batched
    /// engine it runs on (continuous batching off for this launch)"。
    /// 即草稿头一开，引擎从 BatchedEngine 降级为 SimpleEngine，随后：
    ///   · --use-paged-cache / --enable-prefix-cache / --kv-cache-quantization /
    ///     --ssm-state-cache-size 全部不实例化（/health.instantiated 全 false、
    ///     kv_cache_quantization 报 None）
    ///   · 50,029 token 提示实测 prefill(ttft) 162.3s vs 关闭后 42.0s（3.87×）
    ///   · 短提示 28 token：关闭 91.7 vs 开启 105.0（开启 +14.5%）
    /// 真实 agent 负载是长上下文，因此默认关；短任务可在菜单里开回来。
    var noBundledDflash2: Bool = true
    /// --tool-call-parser（auto/qwen3/inkling/...）。留空 = 引擎 auto
    var toolCallParser: String = ""
    /// --reasoning-parser（auto/qwen3/...）。留空 = 引擎 auto
    var reasoningParser: String = ""
    /// --default-enable-thinking（"true"/"false"）。留空 = 引擎/模型默认。
    /// **已摘出菜单**：包内 jang_config.json 已定死 reasoning.default="on"，
    /// 菜单再暴露就是第二个真值来源。字段保留，手改 config.json 仍生效。
    var defaultEnableThinking: String = ""
    /// --default-temperature。留空 = 不传，用包内 jang_config.json 的预设
    /// （coding 0.6 / general 1.0）
    /// **已摘出菜单**，理由同上（jang_config.json 已定死，双重真值来源）。
    var defaultTemperature: String = ""
    /// --log-level（DEBUG/INFO/WARNING/ERROR）。留空 = 引擎默认
    var logLevel: String = ""
    /// --default-top-p / --default-top-k：**隐藏项**，不进菜单，手改 config.json 生效
    /// （与 Splash 隐藏项同一纪律：隐藏 ≠ 删字段，init(from:) 逐字段回退必须保住）
    var defaultTopP: String = ""
    var defaultTopK: String = ""

    // ==== 以下 7 项为「实测最优默认值」，全部来自真机冒烟而非文档照抄 ====

    /// --cache-memory-mb：KV 缓存预算（MB）。**最大杠杆**——引擎默认只按 15% 给，
    /// 实测 16384 时显存约 19.6 GB（metal 20.56 GB），400tok 生成 102.2 tok/s。
    var cacheMemoryMb: String = "16384"
    /// --ssm-state-cache-size：hybrid 模型（30 层 GatedDeltaNet）的 SSM companion
    /// 缓存条目数。默认 0 = 纯 SSD 模式，prefix cache 命中会白费（KV 命中但 SSM
    /// 状态缺失，必须全量 re-prefill）。实测 8 条仅约 0.27 GB，`ssm_companion_l2:true`。
    var ssmStateCacheSize: String = "8"
    /// --kv-cache-quantization：KV 量化档位（none/q4/q8）。实测 q8 下
    /// `{enabled:true, mode:"live", bits:8, group_size:64}`，约省一半 KV 内存且无减速。
    var kvCacheQuantization: String = "q8"
    /// --use-paged-cache：把分页（block）KV 条目留在 Apple 统一内存里。
    /// 默认 true —— 本机 128 GB、模型仅 ~20 GB，实测开着 idle 只多 0.4 GB
    /// （19.6 → 20.0 GB），换来 prefix 复用不必从 SSD 回读。
    /// 关掉则进入 `block_disk_only` 模式（`ram_mirror_policy: disk_only`），
    /// KV 载荷按需从 SSD 临时恢复，省内存但多一次磁盘往返。
    var usePagedCache: Bool = true
    /// --block-disk-cache-max-gb：块级磁盘缓存上限（GB）
    var blockDiskCacheMaxGb: String = "64"
    /// --max-tokens：单次回复上限。留空 = 引擎默认（4096 base / 16384 reasoning）
    var maxTokens: String = ""
    /// --max-prompt-tokens：上下文上限。262144 = 包内 context_length.native，实测生效
    var maxPromptTokens: String = "262144"
    /// --no-jit：JANG affine 包在未传 --enable-jit 时会**自行开启** JIT，
    /// 这是唯一的逃生门（JIT 编译在部分 macOS 版本上会崩）
    var noJit: Bool = false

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
        noBundledDflash2      = (try? c.decode(Bool.self,   forKey: .noBundledDflash2))      ?? noBundledDflash2
        speculativeModel      = (try? c.decode(String.self, forKey: .speculativeModel))      ?? speculativeModel
        numDraftTokens        = (try? c.decode(String.self, forKey: .numDraftTokens))        ?? numDraftTokens
        disableNativeMtp      = (try? c.decode(Bool.self,   forKey: .disableNativeMtp))      ?? disableNativeMtp
        textOnly              = (try? c.decode(Bool.self,   forKey: .textOnly))              ?? textOnly
        toolCallParser        = (try? c.decode(String.self, forKey: .toolCallParser))        ?? toolCallParser
        reasoningParser       = (try? c.decode(String.self, forKey: .reasoningParser))       ?? reasoningParser
        defaultEnableThinking = (try? c.decode(String.self, forKey: .defaultEnableThinking)) ?? defaultEnableThinking
        defaultTemperature    = (try? c.decode(String.self, forKey: .defaultTemperature))    ?? defaultTemperature
        logLevel              = (try? c.decode(String.self, forKey: .logLevel))              ?? logLevel
        defaultTopP           = (try? c.decode(String.self, forKey: .defaultTopP))           ?? defaultTopP
        defaultTopK           = (try? c.decode(String.self, forKey: .defaultTopK))           ?? defaultTopK
        cacheMemoryMb         = (try? c.decode(String.self, forKey: .cacheMemoryMb))         ?? cacheMemoryMb
        ssmStateCacheSize     = (try? c.decode(String.self, forKey: .ssmStateCacheSize))     ?? ssmStateCacheSize
        kvCacheQuantization   = (try? c.decode(String.self, forKey: .kvCacheQuantization))   ?? kvCacheQuantization
        usePagedCache         = (try? c.decode(Bool.self,   forKey: .usePagedCache))         ?? usePagedCache
        blockDiskCacheMaxGb   = (try? c.decode(String.self, forKey: .blockDiskCacheMaxGb))   ?? blockDiskCacheMaxGb
        maxTokens             = (try? c.decode(String.self, forKey: .maxTokens))             ?? maxTokens
        maxPromptTokens       = (try? c.decode(String.self, forKey: .maxPromptTokens))       ?? maxPromptTokens
        noJit                 = (try? c.decode(Bool.self,   forKey: .noJit))                 ?? noJit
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
        // 引擎默认已开，所以「关」必须显式下发 --disable-prefix-cache，
        // 否则 false 档位不传任何 flag，实际仍是开着的（早期 bug）
        a += [enablePrefixCache ? "--enable-prefix-cache" : "--disable-prefix-cache"]
        if !speculativeModel.isEmpty      { a += ["--speculative-model", speculativeModel] }
        if !numDraftTokens.isEmpty        { a += ["--num-draft-tokens", numDraftTokens] }
        // --disable-native-mtp 是本包的生死项（MTP on 时加载即崩，见字段注释）。
        // --text-only 是可选的内存开关，会把视觉一起关掉，默认不下发。
        if disableNativeMtp               { a += ["--disable-native-mtp"] }
        if textOnly                       { a += ["--text-only"] }
        // 关掉 bundle 内置 DFlash2 草稿头。默认下发：草稿头会把引擎从
        // BatchedEngine 降级成 SimpleEngine，paged/prefix/kv-q8/ssm 四个 cache 全变空转
        // （见 VmlxConfig.noBundledDflash2 的实测数据）。false 时不下发任何 flag
        // —— 引擎侧本来就是「不传即启用草稿头」，没有对应的正向开关。
        if noBundledDflash2               { a += ["--no-bundled-dflash2"] }
        // 实测最优默认值（内存/缓存/上下文）
        if !cacheMemoryMb.isEmpty         { a += ["--cache-memory-mb", cacheMemoryMb] }
        if !ssmStateCacheSize.isEmpty     { a += ["--ssm-state-cache-size", ssmStateCacheSize] }
        if !kvCacheQuantization.isEmpty   { a += ["--kv-cache-quantization", kvCacheQuantization] }
        // 显式两态下发，不依赖引擎默认值（默认是关，但别把语义押在默认上）
        a += [usePagedCache ? "--use-paged-cache" : "--no-paged-cache"]
        if !blockDiskCacheMaxGb.isEmpty   { a += ["--block-disk-cache-max-gb", blockDiskCacheMaxGb] }
        if !maxTokens.isEmpty             { a += ["--max-tokens", maxTokens] }
        if !maxPromptTokens.isEmpty       { a += ["--max-prompt-tokens", maxPromptTokens] }
        if noJit                          { a += ["--no-jit"] }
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

/// 单个模型的「启动参数档」（profile）。
///
/// **为什么需要它**：`splash serve --help` 原文 —— `--model` 与 `--model-dir` 同用时，
/// ID 只是 API 报告的名字，**真正加载什么由 `--model-dir` 决定**。于是「切模型只改
/// `model`、不动 `--model-dir`」会得到一个**没有任何报错**的错配：服务启动成功、
/// 接口报的是新模型名、实际跑的是旧模型。所以模型绑定型参数必须整组跟着模型走，
/// 本结构就是这组参数的快照。
///
/// **只收模型绑定型字段**（换模型必须跟着换的 9 项）。端口 / host / apiKey /
/// 并发与队列 / 采样默认 / UI 偏好属于服务级或全局，跟模型无关，一律不进 profile ——
/// 把它们也快照下来只会让「换个模型」意外改掉用户的端口和鉴权。
struct ModelProfile: Codable {
    /// `--model-dir`：真正传给引擎的本地模型目录（空 = 不传，走 Hub / 已装包）
    var serveModelDir: String = ""
    /// `--mmproj`：本地 GGUF 的独立视觉投影器文件（引擎侧依赖 `--model-dir`，缺它不生效）
    var mmproj: String = ""
    /// `--draft-model`：投机解码草稿模型
    var draftModel: String = ""
    /// `--revision`：模型分支 / tag / commit
    var revision: String = ""
    /// `--language-only`：跳过视觉准备与加载
    var languageOnly: Bool = false
    /// `--max-context`：上下文长度（auto = 模型原生窗口）
    var maxContext: String = "auto"
    /// `--ple-memory`：PLE 表缓存上限
    var pleMemory: String = ""
    /// `--expert-memory`：专家存储上限
    var expertMemory: String = ""
    /// `--max-memory`：总内存预算
    var maxMemory: String = "auto"

    init() {}

    /// 逐字段容错解码：任一键缺失/非法只退回该字段默认值，**绝不丢弃整个 profile**。
    /// 与 `Config` / `MLXConfig` 同一纪律 —— 手改 config.json 时写错一个键，
    /// 不该把整份参数档变成空档（那会让下一次切换清掉用户存好的路径）。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serveModelDir = (try? c.decode(String.self, forKey: .serveModelDir)) ?? serveModelDir
        mmproj        = (try? c.decode(String.self, forKey: .mmproj)) ?? mmproj
        draftModel    = (try? c.decode(String.self, forKey: .draftModel)) ?? draftModel
        revision      = (try? c.decode(String.self, forKey: .revision)) ?? revision
        languageOnly  = (try? c.decode(Bool.self, forKey: .languageOnly)) ?? languageOnly
        maxContext    = (try? c.decode(String.self, forKey: .maxContext)) ?? maxContext
        pleMemory     = (try? c.decode(String.self, forKey: .pleMemory)) ?? pleMemory
        expertMemory  = (try? c.decode(String.self, forKey: .expertMemory)) ?? expertMemory
        maxMemory     = (try? c.decode(String.self, forKey: .maxMemory)) ?? maxMemory
    }
}

final class Config: Codable {
    /// 当前激活的页签（Chat / Image）。双引擎并行的开关就在这里 ——
    /// 两个页签的引擎**可以同时运行**，它只决定菜单栏和全局探测上下文对准哪一侧。
    var activeTab: Tab = .chat
    /// Chat 页签的引擎（`.splash` 或 `.mlx`）。Image 页签由 `imageEngine` 决定。
    var chatEngine: Engine = .splash
    /// Image 页签的引擎：`.mfluxible` 或 `.sdcpp`，两者**互斥**（同时跑会叠两份
    /// 16GB 级权重，再加上 Chat 侧就是三份大模型，128GB 也扛不住）。
    /// 老配置没有这个键 → 回退 `.mfluxible`，行为与升级前完全一致。
    var imageEngine: Engine = .mfluxible
    /// **老字段，保留不删**：① `Codable` 向后兼容（回滚到老版 App 仍能读）；
    /// ② `serveArguments` 的分发按它走（那是冻结区，函数体一字不动）。
    /// 双页签下它降级为「当前激活页签引擎」的**派生镜像** —— 真值是
    /// `chatEngine` + `activeTab`，镜像由 `syncLegacyEngine` 在 `applyTab` 与 `save`
    /// 两处 choke point 同步写入，任何地方都不该再直接赋它。
    var engine: Engine = .splash
    /// mlx-serve 的专属设置（engine == .mlx 时生效）
    var mlx = MLXConfig()
    /// mfluxible（图像引擎）的专属设置（engine == .mfluxible 时生效）
    var mfluxible = MfluxibleConfig()
    /// sd.cpp（图像引擎，与 mfluxible 二选一）的专属设置（imageEngine == .sdcpp 时生效）
    var sdcpp = SdCppConfig()
    /// vMLX 的专属设置（engine == .vmlx 时生效）
    var vmlx = VmlxConfig()
    /// Splash 默认模型。**1.3.1 起 incoai/*-Splash 包彻底不加载**（官方 Breaking change），
    /// 改用官方指定的等权重 MLX 替代仓库；老配置里的旧包名在 init(from:) 做迁移映射。
    var model: String = "mlx-community/Qwen3.8-27B-4bit"
    var maxMemory: String = "auto"
    var maxContext: String = "auto"
    var apiKey: String = ""
    var allowedHost: String = ""
    /// HTTP 端口。Splash 1.0.1 起支持 --port，改这里就能跑多个实例
    var port: String = "8000"
    /// --max-request-size。留空=不传该参数，用 Splash 默认（1.0.1 起为 128M）
    var maxRequestSize: String = ""
    /// --max-image-pixels。留空=不传该参数，用引擎默认（4194304）
    var maxImagePixels: String = ""
    /// --max-cache-disk。留空=不传该参数，**1.3.2 起引擎默认 auto**（免费空间的 1/4，
    /// 保底 10G、至多 32 GiB）；**显式 "0" 才是关闭 SSD 缓存层**。
    /// 1.1.0 起为正式特性（1.0.x 及更早不认识，传了会让 argparse 直接退出、
    /// 服务起不来）—— 所以仍走 serveArguments 的 flagAvailable 过滤，老引擎上自动降级为不传。
    /// 实测注意：默认 SSD 层不跨进程重启留存，重启后首次请求仍是 cached 0 ——
    /// 1.2.0 起可用 --persistent-cache（见下）让它跨重启保留。
    var maxCacheDisk: String = ""
    /// 手动指定 Splash 的模型目录（空 = 按 install/paths.py 的规则自动判定）
    var modelDirSplash: String = ""
    /// Splash 1.0.2：服务级默认思考强度（空 = 引擎/模型模板的默认）
    var reasoningEffort: String = ""
    /// --kv-format：KV cache 的存储精度。1.1.0 起有 int8 / bf16，1.8.0 起新增 nvfp4。
    ///   - 留空 = 不传该参数，用引擎默认（int8，只有 bf16 约一半的内存）
    ///   - bf16：保真度最高，KV 内存约 int8 的两倍
    ///   - nvfp4：**仅 Qwen4-35B-A3B 架构有效**（存该模型训练时用的 4-bit KV，
    ///     内存约为 int8 的 0.58 倍）；其它模型传了引擎会报错，所以菜单标签里要写明
    /// 值以裸字符串直传（不做枚举校验），新档位不需要改拼装代码即可生效。
    var kvFormat: String = ""
    /// Splash 1.1.0 新增：--draft-model，覆盖引擎自动选的 DFlash2 仓库/目录（空 = 自动）
    var draftModel: String = ""
    /// Splash 1.1.0 新增：--revision，模型分支/tag/commit（空 = 仓库默认）
    var revision: String = ""
    /// Splash 1.1.0 新增：--language-only，跳过视觉准备与加载
    var languageOnly: Bool = false
    // ── Splash 1.2.0/1.2.1 新增（默认值全部=「不传该参数」或引擎自身默认，老配置无缝）──
    /// --host 监听地址。引擎默认就是 127.0.0.1；只有显式改成别的才传，
    /// 这样不认识 --host 的 1.0.x/1.1.x 行为完全不变（它们本来就只绑本机）。
    /// 注意：绑 0.0.0.0 上局域网时务必同时设 API Key。
    var host: String = "127.0.0.1"
    /// --idle-release：空闲多久后引擎解绑内存、释放权重（秒或带 s/m/h 后缀）。
    /// **1.2.x 起引擎默认 10m**：十分钟没请求就卸载、下次请求重新加载。
    /// **本机默认 "off"（常驻不卸载）**：菜单栏工具的核心价值是随时秒回，
    /// 75GB 级模型重新加载即使 1.7.1 快 1.54x 仍是数十秒级；128GB 足以长期驻留。
    /// 官方 off 语义保留 POST /v1/memory/release 手动释放出口。留空 = 用引擎默认（10m）。
    var idleRelease: String = "off"
    /// --decode-share：其它请求 prefill 时，解码流应得的墙钟时间比例（0..0.9）。
    /// 引擎默认 0.5；0 = 逐条命令交替。留空 = 不传。
    var decodeShare: String = ""
    /// --request-timeout：排队/在途请求超时后以 504 过期（秒或 s/m/h 后缀）。
    /// 引擎默认无超时（1.1.x 时代的 1800s 固定超时已不存在）。留空 = 不传。
    var requestTimeout: String = ""
    /// --queue-size：同时准入（在跑+在等）的请求数，超出返回 503。引擎默认 32。
    var queueSize: String = ""
    /// --allowed-origin：允许浏览器/webview 跨源调 API 的 origin（可重复；CLI 传一个）。
    /// 例 tauri://localhost、*。留空 = 不传。
    var allowedOrigin: String = ""
    /// --persistent-cache：SSD 缓存在进程重启后保留。**本机默认开**：128GB + 大模型 +
    /// 频繁重启切换，跨重启保留前缀缓存收益极大（1.7.1 跨会话 TTFT 快 2.5–2.9x）。
    /// 守卫：引擎仅在 --max-cache-disk 显式为 0 时 parser.error；1.3.2 起留空（=auto）
    /// 也能开 —— serveArguments 的守卫相应放宽为 maxCacheDisk != "0"。
    var persistentCache: Bool = true
    /// --cache-dir：--persistent-cache 的落盘目录（同样依赖 persistentCache）。
    /// 引擎默认 ~/Library/Caches/Splash/prefix-cache。
    var cacheDir: String = ""
    /// --offline：不联系 Hugging Face Hub 直接启动已装模型（等价 HF_HUB_OFFLINE=1）
    var offline: Bool = false
    /// --allow-idle-sleep：请求进行中允许 Mac 自动休眠（默认阻止到请求结束；显示器不受影响）
    var allowIdleSleep: Bool = false
    var noWebUI: Bool = false
    var loginItem: Bool = false
    var autoStartOnLaunch: Bool = false
    /// 菜单栏图标右侧是否显示模型名
    var showModelName: Bool = true
    /// 菜单栏是否显示实时速度（只在有速率时出现，空闲时自动消失）
    var showSpeed: Bool = true

    // ── Splash 1.3.x–1.7.1 新增。外露 3 项（disableAne / maxConcurrentRequests / thinkingTokenBudget），
    // 其余为"隐藏"项：不进菜单，但字段/门控/拼装保留，手改 config.json 仍生效 ──
    /// --disable-ane（1.3.0）：反向开关，true = 关闭 ANE FFN 拆分、只用 GPU prefill。
    /// 默认 false（ANE 保持开）：官方实测本机同型号 M5 Max MLX 4-bit 14K tokens TTFT 1.14x，
    /// 1.7.1 再降 6–13%。外露理由是它是"精确性逃生门"（ANE 数值路径与 GPU-only 不同）。
    /// needs="dense_ffn"：只对 dense 模型生效，MoE 包上菜单置灰（ModelCapGate.denseFfn）。
    var disableAne: Bool = false
    /// --max-concurrent-requests（1.7.1）：并发解码 lane 数（1..8）。默认 4（官方默认）；
    /// 8 lane 吞吐更高但 verify block 翻倍、挤占上下文，14 寸散热下不宜默认拉满。
    var maxConcurrentRequests: String = "4"
    /// --thinking-token-budget（1.3.2）：未自带预算的思考请求的 thinking token 上限。
    /// 留空 = 不限（引擎默认）；与 mlx 侧 --reasoning-budget 菜单对称。
    var thinkingTokenBudget: String = ""
    /// --recalibrate-ane（1.3.0，隐藏）：本次启动重新校准 ANE 分摊（而非用本机缓存的校准）。
    /// 与 --disable-ane 互斥（check_serve_arguments），拼装侧已做二选一守卫。
    var recalibrateAne: Bool = false
    /// --activations（1.6.1，隐藏）：auto/bf16。M5+ 上 auto 走 INT8（27B prefill 省约 1/4 TTFT），
    /// 默认即最优；bf16 仅评测逃生门，手改配置。
    var activations: String = ""
    /// --verify-rows（1.4.0，隐藏）：auto/all。auto 自适应 verify（MoE 解码 +13–38%），
    /// 代价是 greedy 输出跨 run 不稳定；all 是评测逃生门。
    var verifyRows: String = ""
    /// --expert-memory（1.4.0，隐藏）：auto/SIZE/off。1.6.0 起 auto 为弹性专家存储
    /// （随内存增长、按需归还），手动固定值反而丧失弹性。
    var expertMemory: String = ""
    /// --ple-memory（1.4.0，隐藏）：auto/SIZE/off。官方实测加大 PLE 缓存无收益，
    /// 内存应留给专家存储；needs="ple_table"。
    var pleMemory: String = ""
    /// --sparse-kv-memory（1.4.0，隐藏）：块稀疏模型的 KV RAM 缓存（如 1200M），
    /// auto 不低于 floor；needs="sparse_kv"，仅 Flash-Next 生效。
    var sparseKvMemory: String = ""
    /// --state-format（1.3.2，隐藏）：fp32/bf16。bf16 省一半状态，但 1.7.0 的
    /// --cached-states int8 已把缓存状态压得更小，收益重叠；保 fp32 计算精度。
    var stateFormat: String = ""
    /// --cached-states（1.7.0，隐藏）：int8/exact。int8 把 27B 缓存状态 152.6→46.9 MiB，
    /// 默认即最优；exact 是评测逃生门。
    var cachedStates: String = ""
    /// --max-cache-disk-writes（1.3.2，隐藏）：SSD 缓存每日写入上限（如 200G）。
    /// 默认 0=无限；引擎要求 max-cache-disk 非 0，拼装侧同条件守卫。
    var maxCacheDiskWrites: String = ""
    /// --reasoning-effort（1.7.0，隐藏，强烈建议不外露）：**强制覆盖每个请求**的思考强度。
    /// 与现有 reasoningEffort 字段对应的 --default-reasoning-effort **互斥**，
    /// 同传即 parser.error 服务起不来 —— 拼装侧做二选一守卫（本字段优先）。
    var forcedReasoningEffort: String = ""
    /// --thinking-end-text（1.3.2，隐藏）：自定义思考闭合文本（须以 </think> 结尾且 ≤64 token）。
    var thinkingEndText: String = ""
    /// --sampling-default（1.7.1，隐藏）：覆盖家族发布采样默认（NAME=VALUE，如 temperature=0.6）。
    /// CLI 传一个（引擎支持 append，手改配置可填单项）。
    var samplingDefault: String = ""
    /// --chat-template-file（1.7.0，隐藏）：Jinja 模板文件路径，覆盖模型自带模板。
    /// 换模板会破坏工具调用格式，风险高收益低。
    var chatTemplateFile: String = ""
    // ── Splash 1.7.4 / 1.7.5 新增 4 项（全部外露，字段留空 = 不传 = 用引擎默认）──
    /// --shutdown-timeout（1.7.4）：收到 SIGTERM/^C 后，**已经在跑的请求**还能跑完多久
    /// （新请求与排队请求立刻 503）；第二次信号立即停。秒数，上限 15；`0`/`off` = 立即停。
    /// 引擎默认 5s。对本 App 直接相关：Stop 走的就是 SIGTERM 整组，所以这一项决定
    /// 「点 Stop 之后要不要等一条长回答写完」。
    var shutdownTimeout: String = ""
    /// --draft-revision（1.7.4）：把 DFlash2 草稿头钉到指定 branch/tag/commit。
    /// **与本地目录形态的 --draft-model 互斥**（引擎侧 `--draft-revision cannot be used
    /// with a local --draft-model directory` 直接 parser.error），拼装侧做同款守卫。
    var draftRevision: String = ""
    /// --weights（1.7.4，原始/自动两种加载模式）：`original` = 每个权重都按模型文件里
    /// 存的精度加载（默认）；`auto` = 让引擎挑形态，Q8_0 的投影/专家/输出头按约一半内存
    /// 与每 token 约一半字节加载（等价 1.7.3 的行为）。两种模式用**不同缓存命名空间**。
    var weights: String = ""
    /// --cache-history-spacing（1.7.5）：SSD 缓存为「早前轮次」写历史点的间隔，
    /// 默认 8K、最小 4K；间隔越小重算越少、写入越多。**需 --persistent-cache 才生效**，
    /// 且引擎侧要求 ==max-cache-disk 非 0（显式 0 时 parser.error），拼装侧同款守卫。
    var cacheHistorySpacing: String = ""

    /// `draftModel` 是否是**本地目录形态**（引擎 `install/models.py: local_draft()` 的判据
    /// `Path(draft_model).is_absolute()`；`parse_draft_model` 会把 `~` 和相对路径也归一成
    /// 绝对路径，所以这里同步按「/ ~ . 开头」判定）。
    ///
    /// 两处用它：① `splashServeArguments` 拦掉与它互斥的 `--draft-revision`（同传引擎
    /// parser.error，服务直接起不来）；② 菜单把 Draft revision 标成"当前不生效"，
    /// 而不是让用户存一个永远不会被传下去的值。
    var draftModelIsLocalDirectory: Bool {
        let v = draftModel.trimmingCharacters(in: .whitespaces)
        return !v.isEmpty && (v.hasPrefix("/") || v.hasPrefix("~") || v.hasPrefix("."))
    }
    /// --mmproj（launcher 1.5.0，隐藏）：本地 GGUF 的独立视觉投影器文件，依赖 --model-dir。
    var mmproj: String = ""
    /// --model-dir（launcher 1.5.0，**隐藏实现，不外露**，P2 可选项按排期跳过菜单）：
    /// 直接服务本地 GGUF 文件/MLX 目录、不联系 Hub。
    /// **注意与 modelDirSplash 语义不同**：后者是"模型发现目录"（扫描/展示用，不传 flag），
    /// 本字段是真正传给引擎的 --model-dir；保留它是为了让隐藏的 --mmproj 手改配置可用。
    var serveModelDir: String = ""
    /// 每个模型的「启动参数档」，key = `model` 字段的**完整值**（如 `org/repo`）。
    ///
    /// 起因见 `ModelProfile`：`--model` 只决定 API 报告的名字，加载什么由 `--model-dir`
    /// 决定，所以切模型必须整组换参数。用户通过手改 config.json 维护（与
    /// `serveModelDir` / `mmproj` 同为隐藏字段，不新增菜单入口）。
    ///
    /// 老配置没有这个键 → 退回空字典，行为与改动前完全一致（逐字段回退纪律）；
    /// 首次运行由 `adoptCurrentModelProfileIfNeeded()` 把当前参数认领到当前模型名下。
    var profiles: [String: ModelProfile] = [:]

    /// 手写解码：任一字段缺失（老版本配置文件）都退回默认值，不整体丢弃配置
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 引擎选择：老配置文件没有这个字段，退回 splash（保持既有行为不变）
        engine            = (try? c.decode(Engine.self, forKey: .engine)) ?? engine
        // ── 双页签迁移（只在新键缺失/非法时执行）──
        // `decodeIfPresent` 区分「键不存在」与「键存在但值非法」，而 `try?` 把两者
        // 都收敛成 nil —— 两条路都退回按老 engine 迁移，绝不因为一个坏键把整份配置丢掉
        // （逐字段回退纪律）。老配置本来就没有这两个键，走的正是同一条迁移路径。
        if let e: Engine = try? c.decodeIfPresent(Engine.self, forKey: .chatEngine) {
            chatEngine = e
        } else {
            // 老配置只有单一的 engine：
            //   .splash / .mlx  → 它本来就是 Chat 侧的引擎，原样搬过去，停在 Chat
            //   .mfluxible      → 用户此前把唯一引擎设成了生图，说明他要用图像；
            //                      Chat 侧给 mlx 兜底（.mfluxible 不是合法的 chatEngine），
            //                      并把激活页签停在 Image，升级后看到的仍是生图那一侧
            switch engine {
            case .splash:    chatEngine = .splash; activeTab = .chat
            case .mlx:       chatEngine = .mlx;    activeTab = .chat
            case .mfluxible: chatEngine = .mlx;    activeTab = .image
            case .vmlx:      chatEngine = .vmlx;   activeTab = .chat
            // 老配置里若出现 sdcpp（只可能是手改的），说明用户要生图
            case .sdcpp:     chatEngine = .mlx;    activeTab = .image
            }
        }
        if let t: Tab = try? c.decodeIfPresent(Tab.self, forKey: .activeTab) {
            activeTab = t
        }
        // Image 页签的引擎。老配置没有这个键 → 回退 mfluxible（与升级前一致）。
        // 非法值（比如手填 .splash）也回退 mfluxible —— 不能让一个坏键把图像侧搞崩。
        if let ie: Engine = try? c.decodeIfPresent(Engine.self, forKey: .imageEngine) {
            imageEngine = (ie == .sdcpp) ? .sdcpp : .mfluxible
        } else if engine == .sdcpp {
            // 老配置把唯一 engine 设成 sdcpp（手改），图像侧就该是 sd.cpp
            imageEngine = .sdcpp
        }
        // 迁移后 `engine` 必须与真值一致，否则 serveArguments 会拼错引擎的参数
        syncLegacyEngine(activeTab == .image ? imageEngine : chatEngine)
        mlx               = (try? c.decode(MLXConfig.self, forKey: .mlx)) ?? mlx
        // 老配置没有 mfluxible 键：退回默认值，不影响其他字段（逐字段回退纪律）
        mfluxible         = (try? c.decode(MfluxibleConfig.self, forKey: .mfluxible)) ?? mfluxible
        // 老配置没有 vmlx 键：退回默认值，不影响其他字段（逐字段回退纪律）
        vmlx              = (try? c.decode(VmlxConfig.self, forKey: .vmlx)) ?? vmlx
        // 老配置没有 sdcpp 键：退回默认值（默认路径指向本机 Kasugai 全家桶）
        sdcpp             = (try? c.decode(SdCppConfig.self, forKey: .sdcpp)) ?? sdcpp
        model             = (try? c.decode(String.self, forKey: .model)) ?? model
        // 老配置迁移：Splash 1.3.1 起 incoai/*-Splash 包彻底不加载，官方指定等权重替代。
        // 必须在解码层映射：否则老配置原样读出仍崩，且 splashInstalledModels 会把坏值塞回清单。
        if model == "incoai/Qwen3.8-27B-Splash" { model = "mlx-community/Qwen3.8-27B-4bit" }
        if model == "incoai/Qwen3.6-35B-A3B-Splash" { model = "mlx-community/Qwen3.6-35B-A3B-4bit" }
        maxMemory         = (try? c.decode(String.self, forKey: .maxMemory)) ?? maxMemory
        maxContext        = (try? c.decode(String.self, forKey: .maxContext)) ?? maxContext
        apiKey            = (try? c.decode(String.self, forKey: .apiKey)) ?? apiKey
        allowedHost       = (try? c.decode(String.self, forKey: .allowedHost)) ?? allowedHost
        port              = (try? c.decode(String.self, forKey: .port)) ?? port
        maxRequestSize    = (try? c.decode(String.self, forKey: .maxRequestSize)) ?? maxRequestSize
        maxImagePixels    = (try? c.decode(String.self, forKey: .maxImagePixels)) ?? maxImagePixels
        maxCacheDisk      = (try? c.decode(String.self, forKey: .maxCacheDisk)) ?? maxCacheDisk
        modelDirSplash    = (try? c.decode(String.self, forKey: .modelDirSplash)) ?? modelDirSplash
        reasoningEffort   = (try? c.decode(String.self, forKey: .reasoningEffort)) ?? reasoningEffort
        kvFormat          = (try? c.decode(String.self, forKey: .kvFormat)) ?? kvFormat
        draftModel        = (try? c.decode(String.self, forKey: .draftModel)) ?? draftModel
        revision          = (try? c.decode(String.self, forKey: .revision)) ?? revision
        languageOnly      = (try? c.decode(Bool.self, forKey: .languageOnly)) ?? languageOnly
        // Splash 1.2.x 新增字段：缺键退回默认（= 不传新 flag，行为与升级前一致）
        host              = (try? c.decode(String.self, forKey: .host)) ?? host
        idleRelease       = (try? c.decode(String.self, forKey: .idleRelease)) ?? idleRelease
        decodeShare       = (try? c.decode(String.self, forKey: .decodeShare)) ?? decodeShare
        requestTimeout    = (try? c.decode(String.self, forKey: .requestTimeout)) ?? requestTimeout
        queueSize         = (try? c.decode(String.self, forKey: .queueSize)) ?? queueSize
        allowedOrigin     = (try? c.decode(String.self, forKey: .allowedOrigin)) ?? allowedOrigin
        persistentCache   = (try? c.decode(Bool.self, forKey: .persistentCache)) ?? persistentCache
        cacheDir          = (try? c.decode(String.self, forKey: .cacheDir)) ?? cacheDir
        offline           = (try? c.decode(Bool.self, forKey: .offline)) ?? offline
        allowIdleSleep    = (try? c.decode(Bool.self, forKey: .allowIdleSleep)) ?? allowIdleSleep
        noWebUI           = (try? c.decode(Bool.self, forKey: .noWebUI)) ?? noWebUI
        loginItem         = (try? c.decode(Bool.self, forKey: .loginItem)) ?? loginItem
        autoStartOnLaunch = (try? c.decode(Bool.self, forKey: .autoStartOnLaunch)) ?? autoStartOnLaunch
        showModelName     = (try? c.decode(Bool.self, forKey: .showModelName)) ?? showModelName
        showSpeed         = (try? c.decode(Bool.self, forKey: .showSpeed)) ?? showSpeed
        // Splash 1.3.x–1.7.1 新增字段：老配置缺键一律退回默认（隐藏项默认 = 不传）
        disableAne        = (try? c.decode(Bool.self, forKey: .disableAne)) ?? disableAne
        maxConcurrentRequests = (try? c.decode(String.self, forKey: .maxConcurrentRequests)) ?? maxConcurrentRequests
        thinkingTokenBudget = (try? c.decode(String.self, forKey: .thinkingTokenBudget)) ?? thinkingTokenBudget
        recalibrateAne    = (try? c.decode(Bool.self, forKey: .recalibrateAne)) ?? recalibrateAne
        activations       = (try? c.decode(String.self, forKey: .activations)) ?? activations
        verifyRows        = (try? c.decode(String.self, forKey: .verifyRows)) ?? verifyRows
        expertMemory      = (try? c.decode(String.self, forKey: .expertMemory)) ?? expertMemory
        pleMemory         = (try? c.decode(String.self, forKey: .pleMemory)) ?? pleMemory
        sparseKvMemory    = (try? c.decode(String.self, forKey: .sparseKvMemory)) ?? sparseKvMemory
        stateFormat       = (try? c.decode(String.self, forKey: .stateFormat)) ?? stateFormat
        cachedStates      = (try? c.decode(String.self, forKey: .cachedStates)) ?? cachedStates
        maxCacheDiskWrites = (try? c.decode(String.self, forKey: .maxCacheDiskWrites)) ?? maxCacheDiskWrites
        forcedReasoningEffort = (try? c.decode(String.self, forKey: .forcedReasoningEffort)) ?? forcedReasoningEffort
        thinkingEndText   = (try? c.decode(String.self, forKey: .thinkingEndText)) ?? thinkingEndText
        samplingDefault   = (try? c.decode(String.self, forKey: .samplingDefault)) ?? samplingDefault
        chatTemplateFile  = (try? c.decode(String.self, forKey: .chatTemplateFile)) ?? chatTemplateFile
        // Splash 1.7.4 / 1.7.5 新增：老配置缺键一律退回默认（空串 = 不传 flag）
        shutdownTimeout   = (try? c.decode(String.self, forKey: .shutdownTimeout)) ?? shutdownTimeout
        draftRevision     = (try? c.decode(String.self, forKey: .draftRevision)) ?? draftRevision
        weights           = (try? c.decode(String.self, forKey: .weights)) ?? weights
        cacheHistorySpacing = (try? c.decode(String.self, forKey: .cacheHistorySpacing)) ?? cacheHistorySpacing
        mmproj            = (try? c.decode(String.self, forKey: .mmproj)) ?? mmproj
        serveModelDir     = (try? c.decode(String.self, forKey: .serveModelDir)) ?? serveModelDir
        // 模型参数档：老配置没有这个键 → 空字典（行为与改动前完全一致）。
        // 解析失败同样退回空字典，**绝不因此把整份配置丢掉**（逐字段回退纪律）。
        profiles          = (try? c.decode([String: ModelProfile].self, forKey: .profiles)) ?? profiles
    }

    /// 把老字段 `engine` 同步成「当前激活页签引擎」的镜像。
    ///
    /// 两个 choke point 调它：`applyTab`（运行期切页签）与 `save`（写盘前）。
    /// 有了这两处，`serveArguments`（冻结区，函数体 `switch engine`）拿到的
    /// 永远是激活页签那一侧的参数，同时老版 App 回滚后读到的 `engine` 也仍然正确。
    func syncLegacyEngine(_ e: Engine) { engine = e }

    // MARK: - 模型参数档（profile）

    /// 把当前这 9 个模型绑定型字段拍成一份快照。
    ///
    /// 与 `applyModelProfile` 严格互为逆运算 —— 两边字段集合必须完全一致，
    /// 漏一个字段的后果是「切走再切回来」时该项被另一个模型的设置污染。
    func snapshotModelProfile() -> ModelProfile {
        var p = ModelProfile()
        p.serveModelDir = serveModelDir
        p.mmproj        = mmproj
        p.draftModel    = draftModel
        p.revision      = revision
        p.languageOnly  = languageOnly
        p.maxContext    = maxContext
        p.pleMemory     = pleMemory
        p.expertMemory  = expertMemory
        p.maxMemory     = maxMemory
        return p
    }

    /// 把一份 profile **整组**套到这 9 个字段上（逐字段覆盖，不做字段级合并）。
    ///
    /// 刻意不合并：合并会把上一个模型的 `serveModelDir` 漏进新模型 ——
    /// 那正是本机制要消灭的错配形态（报新名字、跑旧模型）。
    func applyModelProfile(_ p: ModelProfile) {
        serveModelDir = p.serveModelDir
        mmproj        = p.mmproj
        draftModel    = p.draftModel
        revision      = p.revision
        languageOnly  = p.languageOnly
        maxContext    = p.maxContext
        pleMemory     = p.pleMemory
        expertMemory  = p.expertMemory
        maxMemory     = p.maxMemory
    }

    /// 切换 Splash 模型，并套用该模型对应的参数档。
    ///
    /// - 有 profile：9 个字段整组套上。
    /// - 没有 profile：**清空 3 个路径字段**（`serveModelDir` / `mmproj` / `draftModel`），
    ///   性能字段保持不动。理由：路径字段是「模型是什么」的绑定物，留着上一个模型的值
    ///   会让引擎**启动成功、报新名字、实际跑旧模型**；清空后引擎退回 Hub / 已装包解析，
    ///   最坏情况是明确的报错，而不是静默错配。性能字段（context / memory）不绑模型，
    ///   清掉只会让用户重设一遍，没有安全收益。
    ///
    /// - Parameter m: 模型名（`model` 字段的完整值，即 profile 的 key）
    /// - Returns: 是否套用了已有 profile（false = 走了"清空路径"分支，或被形态防线拒绝）
    ///
    /// **形态防线**：splash 的模型 id 是 `owner/name`。不含 "/" 或以 "/" 开头的值
    /// （典型：误传进来的扩散模型文件名 `qwen-image-2.1-UC-Q8_0.gguf`、绝对路径）
    /// 不是合法目标，一律拒绝写入。理由：写进 `model` 后会走到下面的「无 profile」
    /// 分支，把 `serveModelDir` / `mmproj` / `draftModel` 三个路径一起清空 ——
    /// 一个配好的大模型会因此丢掉全部三条启动参数，且**没有任何报错**。
    /// 返回值语义不变：false 仍表示"没有套用 profile"。
    @discardableResult
    func selectModel(_ m: String) -> Bool {
        guard m.contains("/"), !m.hasPrefix("/") else {
            print("[Splash-MLX] refused to switch model: '\(m)' is not an owner/name id")
            return false
        }
        model = m
        if let p = profiles[m] {
            applyModelProfile(p)
            return true
        }
        serveModelDir = ""
        mmproj        = ""
        draftModel    = ""
        return false
    }

    /// 首次迁移：`profiles` 里没有当前模型时，把当前这 9 个字段的值认领为
    /// `profiles[model]`。
    ///
    /// **不改变任何现有行为**（除了多出一条配置项），只是把用户正在用的参数登记到
    /// 当前模型名下。没有这一步，现有参数会在第一次切走时被清空、切回来就错配。
    /// 幂等：已有条目直接返回 false，绝不覆盖用户手写的 profile。
    ///
    /// - Returns: 是否新增了条目（调用方据此决定要不要落盘）
    @discardableResult
    func adoptCurrentModelProfileIfNeeded() -> Bool {
        guard !model.isEmpty, profiles[model] == nil else { return false }
        profiles[model] = snapshotModelProfile()
        return true
    }

    static func load() -> Config {
        if let data = try? Data(contentsOf: configURL),
           let cfg = try? JSONDecoder().decode(Config.self, from: data) {
            return cfg
        }
        return Config()
    }

    func save() {
        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        // 落盘前补一次镜像：调用方可能只改了 chatEngine/activeTab 就直接 save
        syncLegacyEngine(activeTab == .image ? imageEngine : chatEngine)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: configURL) }
    }

    /// 拼出 `splash serve` 的参数。
    ///
    /// **除了 `--model`，其余每一个 flag 都先问引擎认不认识。** 传一个 argparse 不认识的选项，
    /// splash 会在解析阶段就退出（`unrecognized arguments`），服务根本起不来 ——
    /// 比"参数被忽略"严重得多。典型场景：SSD 缓存层（--max-cache-disk）在 1.1.0 才转正，
    /// 用户在 1.1.0 上把它存进配置，之后回退到 1.0.x 就会踩到。
    ///
    /// 这里必须和 `gatedSubmenu` 的置灰范围**完全一致**：菜单里灰掉的项如果还被拼进命令行，
    /// 就不是"参数失效"而是"服务起不来"了。
    /// 探测失败时 `flagAvailable` 返回 true（fail open），参数照旧传 —— 不能因为问不到引擎
    /// 就把用户存好的配置悄悄丢掉。
    var serveArguments: [String] {
        switch engine {
        case .splash:    return splashServeArguments
        case .mlx:       return mlx.serveArguments
        case .mfluxible: return mfluxible.serveArguments
        case .vmlx:      return vmlx.serveArguments
        // sd.cpp 的加载参数与采样默认值都要下发（后者钉住默认行为，前端不传也有确定结果）
        case .sdcpp:     return sdcpp.fullServeArguments
        }
    }

    private var splashServeArguments: [String] {
        var a = ["serve", "--model", model]
        if Service.flagAvailable("--max-memory")  { a += ["--max-memory", maxMemory] }
        if Service.flagAvailable("--max-context") { a += ["--max-context", maxContext] }
        // 端口只在非默认时才显式传，这样旧的 Splash（1.0，无此参数）也能照常跑
        if !port.isEmpty && port != "8000", Service.flagAvailable("--port") {
            a += ["--port", port]
        }
        if !maxRequestSize.isEmpty, Service.flagAvailable("--max-request-size") {
            a += ["--max-request-size", maxRequestSize]
        }
        if !maxImagePixels.isEmpty, Service.flagAvailable("--max-image-pixels") {
            a += ["--max-image-pixels", maxImagePixels]
        }
        if !maxCacheDisk.isEmpty, Service.flagAvailable("--max-cache-disk") {
            a += ["--max-cache-disk", maxCacheDisk]
        }
        if !allowedHost.isEmpty, Service.flagAvailable("--allowed-host") {
            a += ["--allowed-host", allowedHost]
        }
        if noWebUI, Service.flagAvailable("--no-webui") { a += ["--no-webui"] }
        // 思考强度：直接决定输出前的思考量，是最影响"手感快慢"的一项
        // （none 基本不思考 → 明显更快）。留空则用引擎/模型模板的默认值。
        // **互斥守卫（1.7.0 check_serve_arguments）**：--reasoning-effort（强制覆盖每个请求，
        // 隐藏项）与 --default-reasoning-effort 同传即 parser.error 起不来 ——
        // 只能二选一，强制版优先（语义更强），不能只靠 flagAvailable。
        if !forcedReasoningEffort.isEmpty, Service.flagAvailable("--reasoning-effort") {
            a += ["--reasoning-effort", forcedReasoningEffort]
        } else if !reasoningEffort.isEmpty, Service.flagAvailable("--default-reasoning-effort") {
            a += ["--default-reasoning-effort", reasoningEffort]
        }
        // ── Splash 1.1.0 新增的四项。同样逐项问引擎认不认识：
        // 老版本 splash 不认识它们，传了会 argparse 直接退出，所以必须过滤。
        if !kvFormat.isEmpty, Service.flagAvailable("--kv-format") {
            a += ["--kv-format", kvFormat]
        }
        if !draftModel.isEmpty, Service.flagAvailable("--draft-model") {
            a += ["--draft-model", draftModel]
        }
        if !revision.isEmpty, Service.flagAvailable("--revision") {
            a += ["--revision", revision]
        }
        if languageOnly, Service.flagAvailable("--language-only") { a += ["--language-only"] }
        // ── Splash 1.2.0/1.2.1 新增。逐项问引擎认不认识，老引擎自动降级为不传。
        // --host 只在偏离默认时才传：不认识它的老引擎本来就只绑 127.0.0.1，语义一致。
        if !host.isEmpty, host != "127.0.0.1", Service.flagAvailable("--host") {
            a += ["--host", host]
        }
        // 1.2.x 引擎默认 10m 空闲卸载；传 "off" 才是老的"永不释放"行为
        if !idleRelease.isEmpty, Service.flagAvailable("--idle-release") {
            a += ["--idle-release", idleRelease]
        }
        if !decodeShare.isEmpty, Service.flagAvailable("--decode-share") {
            a += ["--decode-share", decodeShare]
        }
        if !requestTimeout.isEmpty, Service.flagAvailable("--request-timeout") {
            a += ["--request-timeout", requestTimeout]
        }
        if !queueSize.isEmpty, Service.flagAvailable("--queue-size") {
            a += ["--queue-size", queueSize]
        }
        if !allowedOrigin.isEmpty, Service.flagAvailable("--allowed-origin") {
            a += ["--allowed-origin", allowedOrigin]
        }
        // --persistent-cache / --cache-dir 有跨参数校验（check_serve_arguments：
        // max-cache-disk **显式为 0** 才 parser.error）。1.3.2 起留空 = auto ≠ 0 也能开，
        // 守卫从"必须显式配额"放宽为"非 0"，否则默认配置（留空 + persistentCache=true）
        // 会被过度保守的旧守卫静默丢弃。
        if persistentCache, maxCacheDisk != "0", Service.flagAvailable("--persistent-cache") {
            a += ["--persistent-cache"]
        }
        if persistentCache, !cacheDir.isEmpty, maxCacheDisk != "0", Service.flagAvailable("--cache-dir") {
            a += ["--cache-dir", cacheDir]
        }
        if offline, Service.flagAvailable("--offline") { a += ["--offline"] }
        if allowIdleSleep, Service.flagAvailable("--allow-idle-sleep") { a += ["--allow-idle-sleep"] }
        // ── Splash 1.3.x–1.7.1 新增。逐项 flagAvailable 过滤，老引擎静默降级为不传。
        // 外露 3 项：
        if disableAne, Service.flagAvailable("--disable-ane") { a += ["--disable-ane"] }
        if !maxConcurrentRequests.isEmpty, Service.flagAvailable("--max-concurrent-requests") {
            a += ["--max-concurrent-requests", maxConcurrentRequests]
        }
        if !thinkingTokenBudget.isEmpty, Service.flagAvailable("--thinking-token-budget") {
            a += ["--thinking-token-budget", thinkingTokenBudget]
        }
        // 隐藏项（手改 config.json 仍生效）：
        // --recalibrate-ane 与 --disable-ane 互斥（check_serve_arguments），已关 ANE 就不传
        if recalibrateAne, !disableAne, Service.flagAvailable("--recalibrate-ane") { a += ["--recalibrate-ane"] }
        if !activations.isEmpty, Service.flagAvailable("--activations") { a += ["--activations", activations] }
        if !verifyRows.isEmpty, Service.flagAvailable("--verify-rows") { a += ["--verify-rows", verifyRows] }
        if !expertMemory.isEmpty, Service.flagAvailable("--expert-memory") { a += ["--expert-memory", expertMemory] }
        if !pleMemory.isEmpty, Service.flagAvailable("--ple-memory") { a += ["--ple-memory", pleMemory] }
        if !sparseKvMemory.isEmpty, Service.flagAvailable("--sparse-kv-memory") { a += ["--sparse-kv-memory", sparseKvMemory] }
        if !stateFormat.isEmpty, Service.flagAvailable("--state-format") { a += ["--state-format", stateFormat] }
        if !cachedStates.isEmpty, Service.flagAvailable("--cached-states") { a += ["--cached-states", cachedStates] }
        // --max-cache-disk-writes 同样要求 max-cache-disk 非 0（check_serve_arguments）
        if !maxCacheDiskWrites.isEmpty, maxCacheDisk != "0", Service.flagAvailable("--max-cache-disk-writes") {
            a += ["--max-cache-disk-writes", maxCacheDiskWrites]
        }
        if !thinkingEndText.isEmpty, Service.flagAvailable("--thinking-end-text") { a += ["--thinking-end-text", thinkingEndText] }
        if !samplingDefault.isEmpty, Service.flagAvailable("--sampling-default") { a += ["--sampling-default", samplingDefault] }
        if !chatTemplateFile.isEmpty, Service.flagAvailable("--chat-template-file") { a += ["--chat-template-file", chatTemplateFile] }
        // ── Splash 1.7.4 / 1.7.5 新增 4 项。逐项 flagAvailable 过滤（回退 1.7.2 时静默不传）。
        if !shutdownTimeout.isEmpty, Service.flagAvailable("--shutdown-timeout") {
            a += ["--shutdown-timeout", shutdownTimeout]
        }
        // --draft-revision 与**本地目录**形态的 --draft-model 互斥：引擎在 install/models.py
        // 里直接 `parser.error("--draft-revision cannot be used with a local --draft-model
        // directory")`（判据 Path(draft_model).is_absolute()，相对路径也会被归一成绝对路径）。
        // 那是「服务起不来」而不是「参数被忽略」，所以必须在这里拦：本地草稿目录本身就是
        // 文件快照、没有 revision 语义，传了只会让启动失败。
        if !draftRevision.isEmpty, !draftModelIsLocalDirectory,
           Service.flagAvailable("--draft-revision") {
            a += ["--draft-revision", draftRevision]
        }
        if !weights.isEmpty, Service.flagAvailable("--weights") {
            a += ["--weights", weights]
        }
        // --cache-history-spacing 同 --max-cache-disk-writes：引擎的 check_serve_arguments
        // 要求 max-cache-disk 非 0（显式 "0" 关掉 SSD 层时 parser.error），拼装侧同条件守卫。
        if !cacheHistorySpacing.isEmpty, maxCacheDisk != "0",
           Service.flagAvailable("--cache-history-spacing") {
            a += ["--cache-history-spacing", cacheHistorySpacing]
        }
        // launcher 层（1.5.0）：--model-dir 直接服务本地包；--mmproj 依赖它，缺了不传
        if !serveModelDir.isEmpty, Service.flagAvailable("--model-dir") {
            a += ["--model-dir", serveModelDir]
            if !mmproj.isEmpty, Service.flagAvailable("--mmproj") { a += ["--mmproj", mmproj] }
        }
        return a
    }
}

// MARK: - 工具

@discardableResult
private func run(_ exe: String, _ args: [String]) -> (status: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do { try p.run() } catch { return (-1, "", error.localizedDescription) }
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? "")
}

private func esc(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
     .replacingOccurrences(of: "<", with: "&lt;")
     .replacingOccurrences(of: ">", with: "&gt;")
}

/// 以新会话（setsid）拉起进程：脱离本 App 的进程组，App 退出后仍存活，
/// 且 pgid == pid，便于整组（server.py + engine）一次性 kill。
private func spawnDetached(_ argv: [String], env: [String: String]) -> pid_t? {
    var pid: pid_t = 0

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    // 日志重定向按引擎分发：LLM 引擎仍落 ~/Library/Logs（行为不变），
    // mfluxible 落 ~/.mfluxible/logs/mfluxible-<port>.log（stdout/stderr 合并）
    posix_spawn_file_actions_addopen(&actions, 1, engineLogOutPath,
                                     O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_addopen(&actions, 2, engineLogErrPath,
                                     O_WRONLY | O_CREAT | O_APPEND, 0o644)

    let argvPtr = argv.map { strdup($0) } + [nil]
    let envPtr  = env.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]

    let rc = posix_spawn(&pid, argv[0], &actions, &attr, argvPtr, envPtr)
    for p in argvPtr { free(p) }
    for p in envPtr  { free(p) }
    posix_spawn_file_actions_destroy(&actions)
    posix_spawnattr_destroy(&attr)
    return rc == 0 ? pid : nil
}

// MARK: - 服务状态

struct Status {
    var up = false
    var maxContext = 0
    var tps = 0.0
    var accept = 0.0
    var ttftP50 = 0.0
    var memoryPressure = ""
    var residentGB = 0.0
    var deviceName = ""

    // ── mlx-serve 侧多出来的指标（Splash 没有对应项，那边保持默认 0）
    /// /metrics.json 是否拿到了数据。
    /// **服务活着 ≠ 有指标**：mlx-serve 的 metrics 要代理到 model worker，
    /// 模型没加载完时它返回的是纯文本错误，这时菜单必须说"加载中"而不是显示 0。
    var metricsAvailable = false
    var gpuPct = 0.0
    var reqRunning = 0
    var reqWaiting = 0
    /// tps 是「上次实测值」而不是本窗口实测时的年龄（秒）。-1 = 本窗口刚测到，是新鲜的。
    /// mlx-serve 的计数器是累计量，5 秒窗口只能"撞上"生成过程 ——
    /// 实测 900 token 的生成只占 1 个窗口，11 个窗口里 10 个算出来是 0。
    /// 所以必须沿用上次实测值并标明年龄，否则菜单几乎永远显示 0。
    var tpsStaleSeconds: Double = -1

    // ── mfluxible（图像引擎）侧：/health 的模型就绪状态与展示信息。
    // 图像生成没有 tok/s 语义，速率行改报模型名/量化/内存（见 speedLineText）。
    /// model_loaded=false 表示还在下载/量化（首次可能很久），true 才可生成
    var imageModelLoaded = false
    /// /health 的 model.name（引擎实际在跑的模型 key）
    var imageModelName = ""
    /// 量化档位文案："8-bit" / "4-bit" / "full"（/health 的 quantize=null 即不量化）
    var imageQuantize = ""
}

/// 进程内 HTTP GET（同步包装 URLSession），返回 (状态, 响应体)。
///
/// 用来替代 `curl` 子进程：**每次轮询 fork+exec 一个 curl 才是开销的大头**
/// （秒级轮询下约 1-3% CPU），而请求本身只是本机 loopback socket，微秒级。
/// 状态码语义与原来的 curl 对齐：HTTP 200 → 0，其余原样返回。
///
/// 注意 `connectionProxyDictionary = [:]`：原来 curl 用 `--noproxy *` 绕过公司代理，
/// 这里必须同样显式禁用，否则 127.0.0.1 的请求可能被代理拦走。
private let kHTTP: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.connectionProxyDictionary = [:]
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    c.timeoutIntervalForRequest = 2
    c.timeoutIntervalForResource = 3
    return URLSession(configuration: c)
}()

private func httpGet(_ url: String, timeout: TimeInterval = 2) -> (status: Int32, out: String) {
    guard let u = URL(string: url) else { return (-1, "") }
    var req = URLRequest(url: u)
    req.timeoutInterval = timeout
    let sem = DispatchSemaphore(value: 0)
    var code: Int32 = -1
    var body = ""
    kHTTP.dataTask(with: req) { data, resp, _ in
        if let h = resp as? HTTPURLResponse { code = Int32(h.statusCode) }
        if let d = data { body = String(data: d, encoding: .utf8) ?? "" }
        sem.signal()
    }.resume()
    if sem.wait(timeout: .now() + timeout + 0.5) == .timedOut { return (-1, "") }
    return (code == 200 ? 0 : code, body)
}

/// 读进程累计 CPU 时间（纳秒）。**纯系统调用** —— 不联网、不起进程，
/// 所以可以每秒都做，用来判断引擎忙不忙。
private func cpuNanos(of pid: pid_t) -> UInt64? {
    var info = proc_taskinfo()
    let size = MemoryLayout<proc_taskinfo>.size
    let r = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(size))
    guard r == Int32(size) else { return nil }
    return info.pti_total_user + info.pti_total_system
}

/// JSONSerialization 给的是 NSNumber，`as? Double` 对整数值不可靠，统一走这里
private func num(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    return nil
}

// MARK: - 服务控制器

enum Service {

    /// 版本探测的缓存。
    ///
    /// `versionCache` **按 pid 分键**：双引擎并行时 `buildMenu()` 会为两个 slot 各查一次
    /// 运行中版本，单份缓存在 chat pid 与 image pid 之间来回失效 —— 每次重建菜单都要
    /// spawn 两个 `lsof`（秒级轮询下每秒两个进程，正是"起进程才是开销大头"那个坑）。
    /// `installedCache` 按引擎分键同理（见其定义处）。
    private static var versionCache: [pid_t: String?] = [:]
    private static var installedCache: [Engine: String] = [:]

    // MARK: slot 化
    //
    // Chat 与 Image 是两个**并存**的进程，而下面这些方法过去全部读全局量
    // （activeEngine / activePort / pidURL），只能表达一个引擎。
    // 现在每个方法都有一个接受 `EngineSlot` 的版本作为**真相**，
    // 无参版本退化成「作用于当前激活页签」的便捷重载 —— 语义与改造前
    // 逐字一致（改造前全局量正是由 applyConfig 按激活引擎同步的），
    // 所以菜单、状态栏、tick 这些只关心激活页签的调用点一行都不用改。

    /// 当前激活页签的 slot。
    ///
    /// 用全局 `activeTab`（`applyTab` 维护的「当前对准哪个页签」）而非
    /// `activeConfig.activeTab`：CLI 带 `--image` 而配置里停在 Chat 时，
    /// `applyTab(cfg, .image)` 只改全局量、不改 cfg.activeTab。若这里读 cfg，
    /// 无参重载就会作用到 Chat、与已切换的全局上下文分叉。读全局 activeTab
    /// 才能保证「无参重载 == 当前 applyTab 对准的那一侧」。
    static var activeSlot: EngineSlot { slot(activeConfig, activeTab) }

    /// 在**指定 slot 的上下文**里执行一段闭包，返回后原样恢复全局量。
    ///
    /// 为什么非得切全局量：`Config.serveArguments`（冻结区，函数体一字不动）
    /// 与它调用的 `Service.flagAvailable` 全部读全局 `activeEngine` / `engineBin`，
    /// 且 flag 探测结果按「当前引擎」单份缓存。要拼出另一个 slot 的启动参数，
    /// 除了把上下文切过去别无他法。
    ///
    /// **线程纪律**：切换期间全局量对其它线程可见。目前只有 CLI（单线程一次性进程）
    /// 会真正走跨 slot 启动；App 侧启动的永远是当前激活 slot，此时
    /// `applyTab` 写入的是同一组值，等于空操作，不存在竞态。
    /// 批次 2 若让主线程也跨 slot 查询（状态行同时显示两侧），必须保证那部分
    /// 在后台队列上串行完成、只把结果传回主线程 —— 否则菜单可能在切换窗口里
    /// 渲染出另一侧的引擎。探测缓存本身已按引擎分键，不会因此被冲掉。
    static func withSlotContext<T>(_ s: EngineSlot, _ cfg: Config, _ body: () -> T) -> T {
        let savedTab = activeTab
        let savedEngine = activeEngine
        let savedPort = activePort
        let savedDir = activeModelDirOverride
        let savedMirror = cfg.engine
        // activeConfig 也要一并存回：applyTab 会把它指向传入的 cfg。现有调用方传的都
        // 就是 activeConfig 本身（App 与 CLI 各自持有一个实例并全程复用），所以是空操作；
        // 但万一将来有人传入另一个 Config 实例，不存回就会让全局 activeConfig 被悄悄换掉，
        // 进而 activeSlot 跟着变 —— 那种 bug 极难查，所以在这里就堵死。
        let savedConfig = activeConfig
        applyTab(cfg, s.tab)
        // applyTab 按页签取引擎；显式对齐一次，兜住「页签默认引擎 ≠ 请求的引擎」
        syncEngine(s.engine)
        syncPort(s.port)
        activeModelDirOverride = s.modelDirOverride
        defer {
            activeTab = savedTab
            activeEngine = savedEngine
            activePort = savedPort
            activeModelDirOverride = savedDir
            activeConfig = savedConfig
            cfg.syncLegacyEngine(savedMirror)
        }
        return body()
    }

    static func recordedPID(_ s: EngineSlot) -> pid_t? {
        guard let pid = recordedEntry(s)?.pid else { return nil }
        return pid
    }

    /// pidfile 的完整内容：`pid` + 写入时所属的 `engine`。
    ///
    /// **为什么要记引擎**：pidfile 按**页签**命名（`splash-mlx-chat.pid`），而 Chat 页签的
    /// 引擎是可换的（splash / mlx / vmlx）。用户在 splash@8000 运行时把 Chat 引擎切成 vmlx，
    /// pidfile 里仍留着 splash 的 pid —— 此时点 Stop，`stop()` 会照着这个 pid 直接
    /// `kill(-pid)`，**杀掉正在用的 splash 服务**（实测确认的误杀路径）。
    ///
    /// 为什么不用"查进程真实可执行路径"来判定：实测 mfluxible 与 vmlx 进程经 venv
    /// 包装后 `proc_pidpath` 返回的是**同一个** uv cpython（`…/cpython-3.12…/python3.12`），
    /// 路径里不含引擎名，无法区分。记在 pidfile 里是唯一可靠的来源。
    ///
    /// 格式向后兼容：老版本只写了裸 pid，读到没有 `\t` 的内容就视为"引擎未知"，
    /// **照样信任**（fail-open）—— 不能让升级后的第一次 Stop 变成 no-op，
    /// 那样老用户的引擎就停不掉了。
    static func recordedEntry(_ s: EngineSlot) -> (pid: pid_t, engine: Engine?)? {
        guard let raw = try? String(contentsOf: s.pidURL, encoding: .utf8) else { return nil }
        let text = raw.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else { return nil }
        // 新格式 `12345<TAB>vmlx` / 老格式 `12345`
        let parts = text.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard let p = pid_t(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
        let eng = parts.count > 1 ? Engine(rawValue: String(parts[1])) : nil
        return (p, eng)
    }

    /// pidfile 里的进程是否**确实是本 slot 当前引擎的**。
    ///
    /// 三种情况：
    /// 1. 记了引擎且与本 slot 一致 → 信任
    /// 2. 记了引擎但不一致 → **拒绝**（这是误杀路径本身）
    /// 3. 老格式（没记引擎）→ 只能靠进程真实路径兜底。老格式只可能来自 vmlx 之前的版本
    ///    （那时 Chat 引擎只有 splash / mlx），这两者的可执行路径都带自己的名字
    ///    （`/Cellar/splash/…`、`…/mlx-serve`），能可靠区分；vmlx / mfluxible 经 venv
    ///    包装后 proc_pidpath 都是同一个 uv cpython，所以**新格式必须记引擎**、不能靠路径。
    static func pidBelongsToSlot(_ s: EngineSlot) -> Bool {
        guard let e = recordedEntry(s) else { return false }
        if let recorded = e.engine {
            return recorded == s.engine
        }
        // 老格式：路径读不到就 fail-open（放行），读得到就按引擎名比对
        guard let path = executablePath(of: e.pid), !path.isEmpty else { return true }
        let name = (s.bin as NSString).lastPathComponent
        guard !name.isEmpty else { return true }
        return path.contains("/\(name)/") || (path as NSString).lastPathComponent == name
            || path.contains("/\(name)-")   // 兼容 mlx-serve 这类带后缀的包装名
    }

    static var recordedPID: pid_t? { recordedPID(activeSlot) }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    /// pid 复用判定的容忍窗口（秒）。
    ///
    /// 判据是「进程启动时刻 vs pidfile 写入时刻」（见 `pidState`）：真进程的启动必然
    /// **早于** pidfile 的 mtime（`start()` 是先 `spawnDetached` 再写文件）。两者只隔
    /// 几毫秒，留 2s 纯属给文件系统时间戳粒度/时钟微调兜底 —— 复用出来的进程与之
    /// 相差的是"上次启动到这次复用"的时长，通常是分钟到小时级，2s 不会误伤。
    private static let kPidReuseSlackSeconds: TimeInterval = 2.0

    /// 进程状态快照：一次 `sysctl(KERN_PROC_PID)` 同时拿到「进程状态」与「启动时刻」。
    ///
    /// **为什么不用 libproc 的 `proc_pidinfo(PROC_PIDTBSDINFO)`**：它对**僵尸进程直接返回 0**
    /// —— 本机实测（macOS 26 / arm64）：一个已退出、父进程尚未收尸的子进程，
    /// `kill(pid, 0)` 返回 0（看起来还活着）、`proc_pidinfo` 返回 0（读不到状态），
    /// 只有 `sysctl` 给出的 `p_stat == SZOMB` 与完整 `p_starttime` 能说明它已经死了。
    /// 顺带说明：`hasExited()` 里那条 libproc 兜底对**非本进程子进程**的僵尸同样失效，
    /// 所以这里不能复用它的结论，必须自己取状态（它的 `waitpid` 分支只覆盖自己的子进程）。
    ///
    /// **为什么不用 `/bin/ps`**：受限执行环境里外部命令会被程序策略拒绝（`paused()` 的注释
    /// 已记录），读不到就等于静默放弃僵尸/复用检测 —— 那正是本 bug 的成因。sysctl 是
    /// 系统调用，同 uid 的任何进程（含僵尸）都能查到，不受 exec 策略影响。
    struct ProcSnapshot {
        /// `p_stat`：SRUN=2 / SSLEEP=3 / SSTOP=4 / SZOMB=5
        var status: Int32
        /// 进程启动时刻（epoch 秒，微秒精度）
        var startTime: TimeInterval
        /// 内核记录的短进程名（`p_comm`，最多 16 字节，可能被截断；仅用于日志）
        var comm: String
    }

    /// pid 不存在时 sysctl **成功但 size == 0**（一行都没填），据此与"读失败"区分开。
    static func procSnapshot(_ pid: pid_t) -> ProcSnapshot? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.stride else { return nil }
        let start = TimeInterval(kp.kp_proc.p_starttime.tv_sec)
            + TimeInterval(kp.kp_proc.p_starttime.tv_usec) / 1_000_000.0
        let comm = withUnsafeBytes(of: kp.kp_proc.p_comm) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return ProcSnapshot(status: Int32(kp.kp_proc.p_stat), startTime: start, comm: comm)
    }

    /// pidfile 的写入时刻（mtime，epoch 秒）。读不到就是 nil → 复用检测自动跳过。
    static func pidFileWriteTime(_ s: EngineSlot) -> TimeInterval? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: s.pidURL.path),
              let d = attrs[.modificationDate] as? Date else { return nil }
        return d.timeIntervalSince1970
    }

    /// pidfile 里那个 pid 现在的**真实**状况。
    ///
    /// 为什么要分这么细：`kill(pid, 0) == 0` 这个判据有两个假阳性，
    /// 而它们恰好都会让「陈旧 pidfile」被当成「托管中」——
    ///   1) **僵尸**：本 App `posix_spawn` 的子进程退出后未被收尸时，进程表里还有它，
    ///      `kill(pid, 0)` 返回 0。App 存活期间崩掉的引擎都是这种形态。
    ///   2) **pid 复用**：引擎早退了，pidfile 留着旧 pid，内核后来把这个号发给了
    ///      别的进程 —— `kill` 照样返回 0，于是 Start 永远报 `already running`，
    ///      而那个 pid 指向的根本不是我们的引擎（实测：pidfile 里 74035，查无此进程）。
    /// 两种假阳性都会让用户被永久挡在门外（`start()` 直接 return，界面永久停在
    /// `starting (loading model…)`），所以判定必须穿透到"这个 pid 是不是我们那个进程"。
    enum PidState: Equatable {
        /// 就是本 App 拉起、仍在跑的那个引擎进程
        case ours
        /// 进程已不存在
        case gone
        /// 已退出但还没被收尸（僵尸）
        case zombie
        /// pid 存在，但已被内核复用给别的进程
        case reused
    }

    /// 判定 pidfile 里的 pid 属于哪种状态。
    ///
    /// 判据分三档，读不到的一律**保守放行**（当作 `.ours`）：
    /// 宁可让 Start 报一次 already running，也不能把一个正在加载模型的进程判死、
    /// 再 spawn 一个来抢同一个端口（那才是更糟的回归）。
    ///
    /// 1. 存在性 `kill(pid, 0)`：`ESRCH` = 没了；**`EPERM` 也当成"不是我们的"** ——
    ///    我们 spawn 的引擎与 App 同 uid，`EPERM` 只可能是 pid 被别人的进程复用了。
    ///    （顺手也能收掉自己 spawn 出来的僵尸：sysctl 查不到时下面的分支会兜住。）
    /// 2. 僵尸：`sysctl` 的 `p_stat == SZOMB`。
    /// 3. pid 复用：比对「进程启动时刻」与「pidfile 写入时刻」。我们自己的流程是
    ///    **先 spawn 再写 pidfile**，所以真进程的启动时刻必然不晚于 pidfile 的 mtime；
    ///    反过来说，启动时刻明显晚于 mtime 的进程一定不是当初写这个文件的那一个
    ///    （内核只有在原进程退出后才会把这个号发给别人，那必然发生在写文件之后）。
    static func pidState(_ s: EngineSlot, pid: pid_t) -> PidState {
        if kill(pid, 0) != 0 {
            return errno == EPERM ? .reused : .gone
        }
        guard let snap = procSnapshot(pid) else {
            // kill 说在、sysctl 却查不到（被策略拦掉/内核态）：无法判定，保守当成在跑
            return .ours
        }
        if snap.status == Int32(kSZOMB) { return .zombie }
        if let written = pidFileWriteTime(s), snap.startTime > written + kPidReuseSlackSeconds {
            return .reused
        }
        return .ours
    }

    /// 陈旧状态的原因（英文小写短语，供日志拼句用）。复用分支带上"现在占着这个号的是谁"，
    /// 便于用户/我们事后从日志确认那不是我们的引擎。
    static func pidStateReason(_ st: PidState, pid: pid_t) -> String {
        switch st {
        case .ours:
            return "is still running"
        case .gone:
            return "no such process"
        case .zombie:
            return "process already exited (zombie, never reaped)"
        case .reused:
            guard let snap = procSnapshot(pid) else {
                return "has been reused by an unrelated process"
            }
            let age = Int(Date().timeIntervalSince1970 - snap.startTime)
            return "has been reused by an unrelated process "
                + "(now \(snap.comm.isEmpty ? "unknown" : snap.comm), started \(max(0, age))s ago)"
        }
    }

    /// 清掉陈旧 pidfile（自愈），返回是否真的删掉了。
    ///
    /// **只在文件内容仍是 `pid` 时才删**：并发路径下（菜单连点 Start、App 与 CLI 同时动）
    /// 另一个线程可能刚 spawn 完、已经把新 pid 写进去了，这时删文件会把活着的进程变成
    /// 「看不见、停不掉、还抱着端口」的孤儿 —— 比留着旧 pid 更难排查。
    @discardableResult
    static func clearStalePidFile(_ s: EngineSlot, pid: pid_t, reason: String) -> Bool {
        if let cur = recordedPID(s), cur != pid { return false }
        try? FileManager.default.removeItem(at: s.pidURL)
        appendEngineLog("[Splash-MLX] cleared stale pidfile \(s.pidURL.lastPathComponent): "
            + "pid \(pid) — \(reason)")
        return true
    }

    /// 本 App 托管中（pid 文件有效、**归属本 slot 引擎**、且进程**确实还活着**）
    ///
    /// 注意不能退化成 `isAlive()`（`kill(pid, 0) == 0`）：那个判据对僵尸进程与
    /// 「pid 已被复用」两种情况都返回存活，正是陈旧 pidfile 把用户永久挡在门外的成因
    /// （见 `pidState` 的说明）。判定细节全部收在 `pidState` 里。
    static func managed(_ s: EngineSlot) -> Bool {
        guard pidBelongsToSlot(s), let p = recordedPID(s) else { return false }
        return pidState(s, pid: p) == .ours
    }

    static var managed: Bool { managed(activeSlot) }

    /// 是否处于暂停（SIGSTOP 冻结）状态
    /// 走 libproc 直接读 proc_bsdinfo.pbi_status，不 spawn /bin/ps —— 外部命令在受限
    /// 执行环境里可能被程序策略拒绝（实测 ps 会 "operation not permitted"），那样会误判成未暂停。
    ///
    /// 前置判定用 `pidState(...) == .ours` 而不是 `isAlive`：陈旧 pidfile 里的 pid 若已被
    /// 复用给一个**恰好被 SIGSTOP 冻结**的无关进程，`isAlive` + pbi_status 会得出
    /// "paused"，而 `managed()` 同时返回 false —— 两个状态互相打脸，
    /// 界面还会显示 "paused (frozen…)" 并把 Start 解锁。只有真是我们那个进程才谈得上暂停。
    static func paused(_ s: EngineSlot) -> Bool {
        guard pidBelongsToSlot(s), let p = recordedPID(s), pidState(s, pid: p) == .ours
        else { return false }
        var info = proc_bsdinfo()
        let n = proc_pidinfo(p, kProcPidTBSDInfo, 0,
                             &info, Int32(MemoryLayout<proc_bsdinfo>.stride))
        if n == Int32(MemoryLayout<proc_bsdinfo>.stride) {
            return info.pbi_status == kSSTOP
        }
        // 极少数情况下 libproc 读不到，退回解析 ps
        let r = run("/bin/ps", ["-o", "stat=", "-p", "\(p)"])
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("T")
    }

    static var paused: Bool { paused(activeSlot) }

    /// 暂停：向整个进程组发 SIGSTOP（进程冻结，显存/内存仍占用，但不再吃 CPU）
    static func pause(_ s: EngineSlot) -> String {
        // 同样只对我们的进程发信号：陈旧 pidfile 的 pid 可能已被复用，SIGSTOP 冻住
        // 别人的进程是纯粹的误伤（这里 kill 的是 `-pid` 整个进程组）
        guard pidBelongsToSlot(s), let p = recordedPID(s), pidState(s, pid: p) == .ours
        else { return "no managed process to pause" }
        if paused(s) { return "already paused" }
        kill(-p, SIGSTOP)
        kill(p, SIGSTOP)
        return "paused pid=\(p)"
    }

    static func pause() -> String { pause(activeSlot) }

    /// 继续：SIGCONT
    static func resume(_ s: EngineSlot) -> String {
        guard pidBelongsToSlot(s), let p = recordedPID(s), pidState(s, pid: p) == .ours
        else { return "no managed process to resume" }
        kill(-p, SIGCONT)
        kill(p, SIGCONT)
        return "resumed pid=\(p)"
    }

    static func resume() -> String { resume(activeSlot) }

    /// 占用指定 slot 端口的 pid 列表。
    /// 必须按 slot 取端口：停 Image 时若去查 Chat 的端口，会误杀另一个引擎。
    static func pidsOnPort(_ s: EngineSlot) -> [pid_t] {
        let r = run("/usr/sbin/lsof", ["-nP", "-iTCP:\(s.port)", "-sTCP:LISTEN", "-t"])
        return r.out.split(separator: "\n").compactMap { pid_t($0) }
    }

    static func pidsOnPort() -> [pid_t] { pidsOnPort(activeSlot) }

    // MARK: 版本探测

    /// 「正在运行」的版本。`/status` 不提供版本字段（1.6.0 起 schema 8，仍只有 schema_version；
    /// 1.6.0 删了两个字段但未公布字段名 —— 下方 status() 解析的键均按容错读取，
    /// 缺键退回 0/空不会崩；具体删了哪两个待 QA 对比实际响应确认），
    /// 所以从进程可执行文件路径反推：托管进程跑的是
    /// `…/Cellar/splash/<ver>/libexec/python/bin/python3.13`（brew 装）
    /// 或 `…/splash-<ver>-arm64-macos26/…`（release 包解包后手动跑）。
    /// 指定 slot 正在运行的版本。**纯 slot 实现，不碰全局量**，
    /// 所以可以安全地从后台队列调用（`refresh()` 要一次探两个 slot）。
    static func runningVersion(_ s: EngineSlot) -> String? {
        invalidateCachesIfEngineChanged(s.engine)
        // 归属校验：pidfile 里若是另一个引擎的 pid（切换引擎后遗留），它的版本号
        // 不是本引擎的 —— 不校验就会显示 "vMLX running 1.7.2"（实为 splash 的版本）。
        guard pidBelongsToSlot(s), let pid = recordedPID(s), isAlive(pid) else { return nil }
        if let cached = versionCache[pid] { return cached }
        let r = run("/usr/sbin/lsof", ["-p", String(pid), "-a", "-d", "txt", "-Fn"])
        var found: String?
        for line in r.out.split(separator: "\n") where line.hasPrefix("n") {
            if let v = versionFromPath(String(line.dropFirst())) { found = v; break }
        }
        versionCache[pid] = found
        return found
    }

    static func runningVersion() -> String? { runningVersion(activeSlot) }

    /// 指定 slot 的可执行文件路径 —— 老 pidfile 迁移要靠它判定进程归属。
    /// 用 libproc `proc_pidpath` 读，**不用 `/bin/ps`**：外部命令在受限执行环境里
    /// 会被程序策略拒绝（`paused` 的注释已记录这个坑），那样迁移就会静默失效、
    /// 用户升级后旧引擎变成谁也不认的孤儿。
    static func executablePath(of pid: pid_t) -> String? {
        // 缓冲区大小同样写字面量：PROC_PIDPATHINFO_MAXSIZE / PROC_PIDPATHINFO 是 C 宏，
        // Swift 不桥接（与上方 kProcPidTBSDInfo 同因）。MAXPATHLEN=1024 → 4*MAXPATHLEN=4096。
        // 两个 libproc 入口的 buffersize 参数类型不一致（proc_pidpath 收 UInt32、
        // proc_pidinfo 收 Int32），所以各存一份，别共用一个变量靠隐式转换。
        let capU: UInt32 = 4 * 1024
        let capI: Int32 = 4 * 1024
        let kProcPidPathInfo: Int32 = 11   // PROC_PIDPATHINFO
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(capU))
        defer { buf.deallocate() }
        if proc_pidpath(pid, buf, capU) > 0 { return String(cString: buf) }
        // proc_pidpath 拿不到时退回 proc_pidinfo(PROC_PIDPATHINFO)
        let n = proc_pidinfo(pid, kProcPidPathInfo, 0, buf, capI)
        return n > 0 ? String(cString: buf) : nil
    }

    /// 单页签时代的老 pidfile（`splash-mlx.pid`）迁移到对应页签的 pidfile。
    ///
    /// **这是「老用户升级不留孤儿」的关键**：老版本的 pid 记在 `splash-mlx.pid` 里，
    /// 新代码只认 `splash-mlx-chat.pid` / `splash-mlx-image.pid`。不迁移的话，
    /// 正在跑的引擎既停不掉也看不见 —— 它会继续抱着几十 GB 内存和端口，
    /// 而新 App 报告「已停止」、用户再启一个就撞端口。
    ///
    /// 归属判定看进程的真实可执行路径：含 `mfluxible-server` → Image，否则 → Chat。
    /// 读不到路径时保守归 Chat（设计文档 §8 的缓解措施）：Chat 是多数情况，
    /// 且归错也仍能被 `--stop` 或 `build.sh` 清掉，不会真的泄漏。
    static func migrateLegacyPidFile() {
        let fm = FileManager.default
        let legacy = appSupportDir.appendingPathComponent(kLegacyPidFileName)
        guard fm.fileExists(atPath: legacy.path) else { return }
        guard let raw = try? String(contentsOf: legacy, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = pid_t(raw), pid > 0 else {
            // 内容损坏或为空：留着只会让每次启动都重试一遍，直接删
            try? fm.removeItem(at: legacy)
            return
        }
        guard isAlive(pid) else {
            // 进程早就不在了（老 App 退出时没清干净）：删文件即可，无需迁移
            try? fm.removeItem(at: legacy)
            return
        }
        let path = executablePath(of: pid) ?? ""
        let target: Tab = path.contains("mfluxible-server") ? .image : .chat
        let dest = pidFileURL(for: target)
        // 目标已存在时**不覆盖**：那说明新代码已经托管了一个进程，
        // 覆盖会把在跑的那个变成孤儿。老进程留给用户/build.sh 显式清理。
        guard !fm.fileExists(atPath: dest.path) else {
            appendEngineLog("[Splash-MLX] legacy pidfile migration skipped: "
                + "\(dest.lastPathComponent) already exists; pid \(pid) (\(path)) left untouched")
            return
        }
        do {
            try fm.moveItem(at: legacy, to: dest)
            appendEngineLog("[Splash-MLX] migrated legacy pidfile → "
                + "\(dest.lastPathComponent) (pid \(pid), \(path.isEmpty ? "path unknown" : path))")
        } catch {
            appendEngineLog("[Splash-MLX] legacy pidfile migration failed: \(error.localizedDescription)")
        }
    }

    /// 从可执行文件路径里抽版本号。
    /// 逐个候选扫描而不是只取第一处匹配 —— 因为解包目录常被放在名字里也带 "splash-" 的
    /// 父目录下（如 /tmp/splash-test/v10/splash-1.0-arm64-macos26/…），只取第一处会解析失败。
    static func versionFromPath(_ path: String) -> String? {
        var idx = path.startIndex
        while let r = path.range(of: "/Cellar/splash/", range: idx..<path.endIndex) {
            let v = path[r.upperBound...].prefix { $0 != "/" }
            if v.first?.isNumber == true { return String(v) }
            idx = r.upperBound
        }
        idx = path.startIndex
        while let r = path.range(of: "/splash-", range: idx..<path.endIndex) {
            let v = path[r.upperBound...].prefix { $0.isNumber || $0 == "." }
            if v.contains(where: \.isNumber) { return String(v) }
            idx = r.upperBound
        }
        return nil
    }

    /// 「已安装」的版本（`splash --version` → "Splash 1.0.1"）。
    /// 会拉起一个 Python，耗时约 0.3–1s，所以**按引擎**缓存、各查一次。
    /// 指定 slot 的已安装版本。**纯 slot 实现，不碰全局量**（同上，可后台调用）。
    static func installedVersion(_ s: EngineSlot) -> String? {
        let engine = s.engine
        invalidateCachesIfEngineChanged(engine)
        if installedQueried[engine] == true { return installedCache[engine] }
        installedQueried[engine] = true
        // vmlx 没有 --version（实测 rc=2）：版本号只能从 uv tool 的 dist-info 目录名解析。
        // 必须在 run 之前 early-return —— 跑裸 vmlx 得 rc=1，进不了下面按 status==0 分发的 switch。
        if engine == .vmlx {
            installedCache[engine] = vmlxInstalledVersion()
            return installedCache[engine]
        }
        let r = run(s.bin, engine.versionArguments)
        let raw = (r.out + r.err).trimmingCharacters(in: .whitespacesAndNewlines)
        if r.status == 0 {
            switch engine {
            case .splash:
                // "Splash 1.0.1" → 取最后一个 token
                if let last = raw.split(separator: " ").last, last.contains(where: \.isNumber) {
                    installedCache[engine] = String(last)
                }
            case .mlx:
                // 输出是多行：先有一行 `[mem] …` 调试行，然后是 `mlx-serve 26.9.5`、
                // `mlx 0.32.2`… 直接取"最后一个 token"会拿到 `ds4 unknown` 里的 unknown，
                // 所以定位以 "mlx-serve" 开头的那一行，取第二个 token。
                for line in raw.split(separator: "\n") {
                    let t = line.split(separator: " ")
                    if t.first == "mlx-serve", t.count >= 2 {
                        installedCache[engine] = String(t[1]); break
                    }
                }
            case .mfluxible:
                // 实测 0.9.3 输出单行 "mfluxible 0.9.3"：定位首 token 为 mfluxible 的行取第二个。
                // 不取"最后一个 token"：venv 包装脚本将来可能多打一行警告，逐行定位更稳。
                for line in raw.split(separator: "\n") {
                    let t = line.split(separator: " ")
                    if t.first == "mfluxible", t.count >= 2 {
                        installedCache[engine] = String(t[1]); break
                    }
                }
            case .vmlx:
                break   // 不可达（上面已 early-return）；穷尽性需要
            case .sdcpp:
                // 实测输出 "stable-diffusion.cpp version unknown, commit 6f3aac6"：
                // 版本号字段是字面量 unknown，**唯一可辨识的是那条 commit hash**
                // （7 位十六进制）。所以这里取 "commit " 之后的 token，取不到退回 "git-unknown"。
                for line in raw.split(separator: "\n") {
                    let t = line.split(separator: " ")
                    if let i = t.firstIndex(of: "commit"), i + 1 < t.count {
                        installedCache[engine] = String(t[i + 1]); break
                    }
                }
                if installedCache[engine] == nil { installedCache[engine] = "git-unknown" }
            }
        }
        return installedCache[engine]
    }

    static func installedVersion() -> String? { installedVersion(activeSlot) }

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

    // MARK: 引擎能力探测

    /// 引擎身份指纹 —— 用来判断"引擎被换过了"。
    /// brew 的 bin 是指向 Cellar 版本的符号链接，读字符串即可、不用起进程，
    /// 所以每次建菜单都能安全调用。附上解析后二进制的 mtime，
    /// 兜住"同版本原地重装"这种链接目标不变的情况。
    private static func engineFingerprint(_ engine: Engine = activeEngine) -> String {
        let bin: String
        switch engine {
        case .splash:    bin = kSplashBin
        case .mlx:       bin = kMlxBin
        case .mfluxible: bin = kMfluxibleBin
        case .vmlx:      bin = kVmlxBin
        case .sdcpp:     bin = kSdCppBin
        }
        let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: bin)) ?? bin
        let resolved = URL(fileURLWithPath: bin).resolvingSymlinksInPath().path
        let attrs = try? FileManager.default.attributesOfItem(atPath: resolved)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(link)|\(resolved)|\(Int(mtime))"
    }

    /// 探测缓存**按引擎分键**（原来只有一份）。
    ///
    /// 双引擎并行后，一个进程里会交替探测两侧（CLI `--status` 要同时报两个 slot，
    /// 批次 2 的菜单也要同时渲染两侧）。单份缓存遇到交替就每次都失效重探 ——
    /// 每探一次都要 spawn 一个 Python，等于把 `--status` 拖慢好几倍。
    /// 分键之后各引擎的探测结果互不覆盖，换引擎/升级仍按各自的指纹失效。
    private static var cachedFingerprint: [Engine: String] = [:]
    private static var installedQueried: [Engine: Bool] = [:]
    private static var serveFlagsCache: [Engine: Set<String>] = [:]

    /// 引擎换了（升级 / 降级 / 重装）就让该引擎的探测缓存失效。
    /// 没有这一步，用户装完支持 --max-cache-disk 的引擎还得重启 Splash-MLX
    /// 那一项才会从置灰变可用 —— 而"装上就自动可用"正是这里承诺的行为。
    private static func invalidateCachesIfEngineChanged(_ engine: Engine = activeEngine) {
        let fp = engineFingerprint(engine)
        if cachedFingerprint[engine] == fp { return }
        cachedFingerprint[engine] = fp
        serveFlagsCache[engine] = nil
        installedQueried[engine] = nil
        installedCache[engine] = nil
        // 「正在运行的版本」按 pid 缓存，与引擎无关但同样会因重装而失准，一并清掉
        versionCache.removeAll()
    }

    /// `<引擎> --help` 里出现的所有长选项名（形如 "--max-cache-disk"）。
    /// 按引擎缓存 —— 同样要 spawn 一个 Python。
    static func serveFlags() -> Set<String> {
        invalidateCachesIfEngineChanged()
        if let c = serveFlagsCache[activeEngine] { return c }
        // mfluxible 没有 serve-flag 语义（配置全走 env/TOML，argv 只有
        // --host/--port/--config/--reload/--version）：不 spawn --help，直接返回固定小集合。
        // 非空集 → flagsProbed=true，不会误报"问不到引擎"；LLM 专属 flag 查不到 → false，
        // 而 mfluxible 的菜单/拼装本来就不走 flag 门控，两边互不干扰。
        if activeEngine == .mfluxible {
            let fixed: Set<String> = ["--host", "--port", "--config", "--reload", "--version"]
            serveFlagsCache[activeEngine] = fixed
            return fixed
        }
        let r = run(engineBin, activeEngine.helpArguments)
        let text = r.out + r.err
        var flags: Set<String> = []
        var i = text.startIndex
        while let rng = text.range(of: "--", range: i..<text.endIndex) {
            let name = text[rng.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" }
            if name.count >= 2 { flags.insert("--" + name) }
            i = rng.upperBound
        }
        serveFlagsCache[activeEngine] = flags
        return flags
    }

    /// 引擎是否认识某个可选 flag。
    /// 探测失败（拿到空集，例如 splash 不在 PATH）时返回 true：
    /// 宁可让菜单项保持可用，也不要误判成"不支持"、把用户存好的配置悄悄丢掉。
    /// `serve --help` 不需要模型，所以服务没在跑时也能安全调用。
    static func flagAvailable(_ flag: String) -> Bool {
        let known = serveFlags()
        return known.isEmpty ? true : known.contains(flag)
    }

    /// 探测是否成功（用于区分"引擎确实不支持"和"根本问不到引擎"）
    static var flagsProbed: Bool { !serveFlags().isEmpty }

    /// 启动前的跨 slot 内存预检（见 MemoryPreflight）。
    ///
    /// **必须在后台队列调用**：`estimatePeakGiB` 要遍历模型目录（几十上百 GB 的包，
    /// 上千次 stat），主线程调会卡死菜单栏。`Service.start` 的调用方（App 的启停路径
    /// 与 CLI）都已在后台/一次性进程里，满足这个前提。
    ///
    /// 返回 `(proceed, logLine)`：proceed 是用户是否同意继续（CLI 恒 true）；
    /// logLine 是待写入引擎日志的预检结论 —— **由调用方在日志截断之后落盘**，
    /// 否则会被 withSlotContext 里的 createFile 抹掉。
    ///
    /// CLI 下不弹窗（没有 UI），只产出 logLine；GUI 下由 MemoryPreflight 派发回主线程。
    static func runMemoryPrecheck(cfg: Config, s: EngineSlot, peerSlot: EngineSlot)
        -> (proceed: Bool, logLine: String?) {
        guard let avail = MemoryPreflight.availableBytes() else {
            return (true, nil)   // 读不到可用内存就不打扰用户、也不误记
        }
        let availGiB = avail / 1_073_741_824.0
        let est = MemoryPreflight.estimatePeakGiB(s, cfg)
        let headroom = availGiB - est
        // 结论用统一格式记录，verdict 因 CLI/GUI 而异：
        //   CLI 没有 NSApp 事件循环，runModal 无处可弹 —— 只判不弹、恒放行；
        //   GUI 交给 decideProceed，它会在余量不足时弹 NSAlert 并返回用户的选择。
        let verdict: String
        let proceed: Bool
        switch MemoryPreflight.decide(availableGiB: availGiB, estimatedGiB: est) {
        case .ok:
            proceed = true
            verdict = "ok"
        case .warn:
            if cliMode {
                proceed = true
                verdict = "LOW (would warn in GUI)"
            } else {
                proceed = MemoryPreflight.decideProceed(
                    cfg: cfg, slot: s, peerName: peerSlot.tab.displayName,
                    availableGiB: availGiB, estimatedGiB: est, headroomGiB: headroom)
                verdict = proceed ? "LOW — user chose to proceed" : "LOW — user cancelled"
            }
        }
        let line = String(format:
            "[Splash-MLX] memory precheck (%@): available %.1f GB - %@ estimated %.1f GB = %.1f GB headroom -> %@",
            s.tab.displayName, availGiB, s.engine.displayName, est, headroom, verdict)
        return (proceed, line)
    }

    /// 启动指定 slot 的引擎进程。
    ///
    /// 整段跑在 `withSlotContext` 里：函数体内所有引擎相关的读取
    /// （`engineBin`、`activeEngine`、`engineLogErrPath`、`pidURL`、`cfg.serveArguments`）
    /// 都走全局量，而 `serveArguments` 是冻结区、只认全局上下文。把上下文切到目标 slot，
    /// 这一百多行拼装逻辑就无需逐行改成参数传递，也不会出现「按 A 引擎探 flag、
    /// 给 B 引擎拼参数」的错配。
    static func start(cfg: Config, _ s: EngineSlot) -> String {
        // ── 跨 slot 内存协调（批次3 T7）——必须在 withSlotContext **之外**做
        //
        // 两个理由：
        // 1) 预检可能**阻塞几十秒**等用户点弹窗。若放在 withSlotContext 里，
        //    那段时间全局上下文一直停在"已切换"状态，而主线程的 rebuildMenu/withTab
        //    也在读写同一批全局量 —— 菜单可能渲染出另一侧的引擎，甚至互相覆盖。
        //    批次1 写在 withSlotContext 上的线程纪律正是为此。
        // 2) 这里用到的东西都不依赖全局量：managed/status/estimatePeakGiB/availableBytes
        //    全部是纯 slot 实现，所以放在窗口外语义完全一致。
        //
        // 「另一个 slot 是否已被占用」是预检与 os-reserve 注入共同的判据：单引擎运行时
        // 既不弹警告、也不注入（引擎默认 1/8 RAM 封顶够用，多留反而白占 KV 预算）。
        // 用 `managed || status.up` 而非只看 managed：手工在终端起的引擎同样挤内存，
        // 漏掉会低估压力。
        let peerTab = (s.tab == .chat) ? Tab.image : Tab.chat
        let peerSlot = slot(cfg, peerTab)
        let peerOccupied = managed(peerSlot) || status(peerSlot).up
        // 预检只警告不**自动**阻止 —— 决定权交给用户。但既然弹窗给了"取消"按钮，
        // 就必须真的尊重它：否则那个按钮是摆设，用户点了取消却照样起进程，比不弹更糟。
        //
        // 预检产出的日志行**不在这里写**：下面 withSlotContext 一进来就会 createFile
        // 把引擎日志截断（新进程 = 新日志），先写会被抹掉。所以先把文案攒下来，
        // 等截断之后再落盘。
        let precheckLog: String?
        let proceed: Bool
        if peerOccupied {
            let r = runMemoryPrecheck(cfg: cfg, s: s, peerSlot: peerSlot)
            proceed = r.proceed
            precheckLog = r.logLine
        } else {
            proceed = true
            precheckLog = nil
        }
        if !proceed {
            return "start cancelled: memory headroom below "
                + String(format: "%.0f GB", MemoryPreflight.kThresholdGiB)
                + " (user declined the warning dialog)"
        }

        // 下面整段仍在 withSlotContext 里：engineBin / activeEngine / engineLogErrPath /
        // cfg.serveArguments 都走全局量，切到目标 slot 才不会「按 A 引擎探 flag、
        // 给 B 引擎拼参数」。显式 return 把闭包结果带出去。
        //
        // staleNote 在闭包里算、在日志被 createFile 截断**之后**落盘（同 precheckLog 的处理）：
        // 自愈这件事必须留痕，否则用户只看到「这次能启动」，下次再遇到同样的陈旧 pidfile
        // 仍然无从判断是怎么好的。
        var staleNote: String?
        return withSlotContext(s, cfg) {
        // ── 陈旧 pidfile 自愈 ──
        //
        // 旧代码这里是 `if managed(s) { return "already running" }`，而当时的 managed()
        // 只查 pid 是否存在（`kill(pid, 0) == 0`）。上一次启动如果异常退出（App 被强杀、
        // 引擎 posix_spawn 后立刻崩、或残留的 pid 被内核复用给了别的进程），pidfile 会
        // 一直留着 —→ 于是 Start 永远返回 `already running (pid 74035)`、http 永远
        // `no response`，界面永久停在 `starting (loading model…)`，用户以为在加载模型，
        // 实际一个进程都没有（实测复现，手删 pidfile 后立刻恢复正常）。
        //
        // 现在：先判「pidfile 里那个 pid 到底是不是我们的进程」（`pidState`），
        // 不是就清掉文件继续往下正常启动 —— 用户不该为了一个能自动修的状态去手动删文件。
        if pidBelongsToSlot(s), let p = recordedPID(s) {
            let st = pidState(s, pid: p)
            if st == .ours {
                // 真在跑（含"正在加载模型、端口还没绑"的启动期）：绝不重复 spawn ——
                // 否则两个进程抢同一个端口，先到的那个还会变成停不掉的孤儿。
                return "already running (pid \(p))"
            }
            let reason = pidStateReason(st, pid: p)
            if clearStalePidFile(s, pid: p, reason: reason) {
                staleNote = "[Splash-MLX] recovered from a stale pidfile "
                    + "(pid \(p) \(reason)); starting a fresh process"
            }
        }
        // 端口已被别人占着时拒绝启动：否则会 spawn 出第二个进程、绑定失败，
        // pid 文件却被新 pid 覆盖，造成"显示托管中、实际服务是死的"的错乱状态。
        if status(s).up {
            let who = pidsOnPort(s).map(String.init).joined(separator: ",")
            return "refusing to start: port \(activePort) is held by an external process (pid \(who)). Stop it first, or use --takeover"
        }
        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        // 日志目录按引擎分发：mfluxible 的 ~/.mfluxible/logs 不存在时先创建，
        // 否则 posix_spawn 的 addopen 会失败、服务起不来
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: engineLogErrPath).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: engineLogOutPath, contents: nil)
        FileManager.default.createFile(atPath: engineLogErrPath, contents: nil)
        // 预检结论在日志**截断之后**落盘：它在 withSlotContext 外面就算好了（预检会
        // 阻塞等用户点弹窗，不能放在切换全局上下文的窗口里），但日志刚被上面两行清空，
        // 所以在这里补写，否则结论会被抹掉、用户无从知道刚才弹没弹过窗。
        if let line = precheckLog { appendEngineLog(line) }
        // 陈旧 pidfile 的自愈记录同样只能在这里写（日志刚被上面两行清空）
        if let line = staleNote { appendEngineLog(line) }

        // ── 模型兼容性门（仅图像引擎）：配置里的模型引擎根本不认识时**拒绝 spawn** ──
        //
        // 为什么要在这一层拦，而不是让引擎自己报错：mfluxible 的 runtime.py 在
        // import 期就 `MfluxEngine(model=MODEL)`，模型不认识会抛 ValueError 并退出。
        // 那时 posix_spawn 已经成功、pid 文件已经写好 —— 界面上表现为
        // 「托管中 → 起不来 → 显示 stopped」，而真正的原因只在 stderr 结尾一行。
        // 用户（本机实测）就是在这一步卡住：菜单里选了包、服务起不来、日志里
        // 一句 `Unknown model '/Users/mrt/Models/...'` 不知道是路径写法的错还是缺权重。
        //
        // 拦下的条件**只有** `.localPathNotAccepted`（引擎确定不收），
        // `needsDownload`（正常下载流程）与 `unknown`（venv 探不到，无法判定）一律放行。
        // 日志同时落盘，弹窗外也能追溯。
        if activeEngine == .mfluxible, !cfg.mfluxible.model.isEmpty {
            let verdict = MfluxibleCompat.check(cfg.mfluxible.model, hfHub: hfHubDir)
            appendEngineLog("[Splash-MLX] model compat (\(cfg.mfluxible.model)): \(verdict.summary)")
            if verdict.shouldWarn {
                return "model not loadable: \(verdict.summary)"
                    + " — mfluxible only accepts keys from its MODELS table, not file paths."
                    + " See the engine log for the full explanation."
            }
        }

        // ── sd.cpp 的启动前校验（仅图像引擎）：三件套缺一不可，缺了就别 spawn ──
        //
        // 为什么必须在这一层拦：sd-server 是 C++ 程序，三个组件路径任一为空或文件不存在，
        // 它会在**加载阶段**才报错退出 —— 那时 posix_spawn 已成功、pidfile 已写好，
        // 界面表现为「托管中 → 起不来 → stopped」，真正的失败原因只在 stderr 末尾。
        // 而且 sd.cpp 的报错信息是英文原始日志（"failed to load model from ..."），
        // 用户很难判断到底是路径写错、还是三个组件里哪一个没填。
        if activeEngine == .sdcpp {
            let sd = cfg.sdcpp
            let miss = sd.missingComponents
            if !miss.isEmpty {
                let msg = "[Splash-MLX] sd.cpp: missing required component(s): \(miss.joined(separator: ", "))"
                appendEngineLog(msg)
                return "refusing to start: sd.cpp needs all three components — missing "
                    + "\(miss.joined(separator: ", ")). Set them in Settings ▸ sd.cpp."
            }
            // 三个路径都要真的存在：填了但文件不在（换了模型、删了权重）同样起不来，
            // 报错要比 sd-server 那句 "failed to load" 更明确
            for (label, path) in [("diffusion model", sd.modelPath),
                                  ("text encoder", sd.llmPath),
                                  ("VAE", sd.vaePath)] {
                if !FileManager.default.fileExists(atPath: path) {
                    let msg = "[Splash-MLX] sd.cpp: \(label) not found at \(path)"
                    appendEngineLog(msg)
                    return "refusing to start: sd.cpp \(label) does not exist at \(path)"
                }
            }
            // --backend te=cpu 是 M5 Max + macOS 27 上的崩溃规避硬需求（见 SdCppConfig 说明）。
            // 用户手改 config.json 清空该字段时，明确警告而不是静默段错误。
            if sd.backendSpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendEngineLog("[Splash-MLX] WARNING: sd.cpp --backend is empty. On Apple Silicon + "
                    + "macOS 27 the int8_convrot text encoder crashes in Metal (EXIT=139). "
                    + "Set backendSpec to \"te=cpu\" unless you know the engine now handles it.")
            }
        }

        // 加固点四：启动前先确认引擎真的可执行，给出人话报错，
        // 而不是让 posix_spawn 失败后抛一句看不懂的 errno。
        guard FileManager.default.isExecutableFile(atPath: engineBin) else {
            // 图像引擎给专属安装指引（venv + pip），不崩、不 spawn
            if activeEngine == .mfluxible {
                return "engine not found: 未找到 mfluxible-server（\(engineBin)）。"
                     + "安装：python3.12 -m venv ~/.mfluxible/venv && ~/.mfluxible/venv/bin/pip install mfluxible；"
                     + "或用 MFLUXIBLE_BIN 指向已有二进制"
            }
            if activeEngine == .sdcpp {
                return "engine not found: 未找到 sd-server（\(engineBin)）。"
                     + "下载 stable-diffusion.cpp 的 macOS 预编译包，把 sd-server 与 "
                     + "libstable-diffusion.dylib 一起放到 /Applications/sd.cpp/；"
                     + "或用 SDCPP_BIN 指向已有二进制"
            }
            let hint = activeEngine == .mlx ? "MLX_SERVE_BIN" : "SPLASH_BIN"
            return "engine not found: 未找到 \(activeEngine.displayName) 的可执行文件"
                 + "（已扫 PATH、常见包管理器前缀与 \(hint)，均无可用二进制）"
        }
        // PATH 由探测结果动态拼出（引擎目录在最前），不再写死 /opt/homebrew，
        // 否则装在其它 prefix 的引擎，其子进程会找不到配套命令。
        var env = ["PATH": engineLaunchPath,
                   "HOME": homeURL().path]
        // Splash 的 `--api-key` 默认值就是 SPLASH_API_KEY 环境变量，所以用环境变量注入。
        // mlx-serve 26.10.1 起有 --api-key-env：serveArguments 已选择传
        // `--api-key-env kMlxApiKeyEnvVar`，密钥从下面这个环境变量读，不落 argv；
        // 老引擎（不认识 --api-key-env）走不到这条分支，密钥仍以 --api-key 直传。
        if activeEngine == .splash, !cfg.apiKey.isEmpty { env["SPLASH_API_KEY"] = cfg.apiKey }
        if activeEngine == .mlx, !cfg.mlx.apiKey.isEmpty, Service.flagAvailable("--api-key-env") {
            env[kMlxApiKeyEnvVar] = cfg.mlx.apiKey
        }
        // mfluxible：配置全走环境变量（没有 serve flag），非空才注入。
        // LoRA 是启动时 bake 进模型的 —— 换模型/LoRA/量化必须重启进程才生效。
        if activeEngine == .mfluxible {
            let m = cfg.mfluxible
            // 关掉 TOML 发现：我们全走 env，而 env 优先于文件、未识别的 TOML key 又是启动错误，
            // 显式 none 可避免工作目录/用户配置里残留的 mfluxible.toml 悄悄混入额外键
            env["MFLUXIBLE_CONFIG"] = "none"
            if !m.model.isEmpty      { env["MFLUXIBLE_MODEL"] = m.model }
            if !m.quantize.isEmpty   { env["MFLUXIBLE_QUANTIZE"] = m.quantize }
            if !m.loraPaths.isEmpty  { env["MFLUXIBLE_LORA_PATHS"] = m.loraPaths }
            if !m.loraScales.isEmpty { env["MFLUXIBLE_LORA_SCALES"] = m.loraScales }
            if !m.outputDir.isEmpty  { env["MFLUXIBLE_OUTPUT_DIR"] = m.outputDir }
            // MLX 内存调优两旋钮：**非空且校验通过**才注入（resolvedMlx*Limit 见 MfluxibleConfig）。
            // 留空 = 不注入 = 引擎内置默认（cache 1024MB / wired 不设上限），
            // 所以这里绝不在前端补默认值 —— 补了反而剥夺用户"用引擎默认"的选择权。
            // 校验不过（手改 config.json 塞的坏值）同样不注入：mfluxible 在 import 期
            // 就用 as_int 解析，坏值会让服务起不来，不如降级到默认并在日志里说清原因。
            if let v = m.resolvedMlxCacheLimit { env["MFLUXIBLE_MLX_CACHE_LIMIT_MB"] = v }
            if let v = m.resolvedMlxWiredLimit { env["MFLUXIBLE_MLX_WIRED_LIMIT_MB"] = v }
            for r in m.rejectedMlxLimits {
                appendEngineLog("[Splash-MLX] ignored invalid \(r.field)=\(r.value) — expected \(r.expect); "
                    + "starting with the engine default instead")
            }
            // host/port 同时以 flag 传（见 serveArguments，flag 优先）；env 也注入保持一致
            if !m.host.isEmpty { env["MFLUXIBLE_HOST"] = m.host }
            if !m.port.isEmpty { env["MFLUXIBLE_PORT"] = m.port }
            // **不注入 HF_ENDPOINT**：权重由 ModelScope 预先下好、再摆进 HF 缓存布局
            // （~/.cache/huggingface/hub/models--<owner>--<name>/snapshots/<pinned-commit>/），
            // mflux 的 PathResolution 命中 hf_cached 规则直接本地加载，全程不碰网络。
            // 注入镜像端点反而会让 huggingface_hub 去校验/请求远端，白白触发网络访问。
            // 只有用户显式手填未下载的 key（Custom model key…）才会走 hf_download，
            // 那条路径下用户自己在环境里设的 HF_ENDPOINT 由 spawnDetached 之外按需处理，
            // 这里保持不干预。
        }

        // ── --os-reserve-gib 自动注入（方案B：argv 层，不动 serveArguments）
        // 判据 peerOccupied 已在函数开头（withSlotContext 之外）算好。
        // serveArguments 已处理「用户显式设过值」的情况，这里只在用户没设、
        // 且双引擎并行时补 20 GiB，把内存留给 macOS，避免统一内存被引擎吃干后
        // 系统整体开始 swap。用户显式设过的值完全尊重、绝不覆盖。
        let injected = MemoryPreflight.osReserveArgs(
            engine: activeEngine,
            userSetReserveGiB: cfg.mlx.osReserveGib,
            flagAvailable: flagAvailable("--os-reserve-gib"),
            peerOccupied: peerOccupied)
        if !injected.isEmpty {
            // 显式留痕：serveArguments 是 --status / About / --engine-flags 显示的来源，
            // 而注入发生在这一层，两者会不一致。日志里说清，避免用户以为没生效。
            appendEngineLog("[Splash-MLX] dual-engine: injected \(injected.joined(separator: " ")) "
                + "(not part of serveArguments; the args shown by --status omit it)")
        }
        let argv = [engineBin] + cfg.serveArguments + injected
        guard let pid = spawnDetached(argv, env: env) else {
            return "start failed: posix_spawn returned \(errno)"
        }
        // pidfile 按 slot 隔离：Chat 与 Image 各写各的文件。若仍共用一个，
        // 启动第二个引擎会把第一个的 pid 覆盖掉，那个进程就成了「菜单看不见、
        // 却仍抱着几十 GB 内存和端口」的孤儿。
        try? "\(pid)\t\(s.engine.rawValue)".write(to: s.pidURL, atomically: true, encoding: .utf8)
        // 有被忽略的非法值时，把原因也带回给调用方（CLI 直接打印、App 打印到控制台），
        // 否则用户只看到服务起来了，不会知道自己填的数没生效。合法配置下输出与以前逐字节一致。
        if activeEngine == .mfluxible, !cfg.mfluxible.rejectedMlxLimits.isEmpty {
            let ignored = cfg.mfluxible.rejectedMlxLimits
                .map { "\($0.field)=\($0.value)" }.joined(separator: ", ")
            return "started pid=\(pid) (ignored invalid: \(ignored) — engine defaults used)"
        }
        return "started pid=\(pid)"
        }
    }

    /// 启动当前激活页签的引擎（便捷重载，语义与改造前一致）
    static func start(cfg: Config) -> String { start(cfg: cfg, activeSlot) }

    /// SIGTERM 后的优雅退出等待上限（秒），**按 slot 的引擎分档**：
    ///   - mlx-serve 26.11.3：--shutdown-persist-secs 默认 45s，SIGTERM 后要把 SSD 层
    ///     未落盘的 slice 写完 → 等 ≥46s（留 1s 余量）。旧版只等 2s 就 SIGKILL，
    ///     会截断前缀缓存落盘，正好抵消 prefix-cache-disk 的收益。
    ///     用户显式设了 shutdownPersistSecs 时跟随该值（单一真相：从 cfg.mlx 读）。
    ///   - Splash 1.7.1：SIGTERM 给持久缓存最新恢复点最多 6s 落盘，引擎自身 15s 后
    ///     强杀仍在跑的内核 → 等 ≥16s 覆盖其内部窗口。
    ///
    /// 分档依据必须是 `s.engine`（要停的那个进程），不能是 `cfg?.engine`（激活页签的镜像）：
    /// 停 Image 时用 mlx 的 46s 窗口去等 mfluxible，纯属白等 38 秒。
    private static func stopGraceSeconds(cfg: Config?, _ s: EngineSlot) -> TimeInterval {
        switch s.engine {
        case .splash:
            return 16.0
        case .mfluxible:
            // uvicorn 收 SIGTERM 即优雅退出，没有 LLM 那种 SSD 落盘窗口；
            // 给 8s 短窗口足够（生成中的请求会被中断，图像引擎无状态可落盘）
            return 8.0
        case .vmlx:
            // uvicorn/FastAPI 收 SIGTERM 优雅退出；比 mfluxible 的 8s 稍长，
            // 给 vMLX 的 SSD block cache 一点落盘窗口
            return 12.0
        case .mlx:
            // 非负整数才采纳（"0" 合法 = 引擎不落盘，立即退）；非法值退回默认 45
            if let raw = cfg?.mlx.shutdownPersistSecs, !raw.isEmpty, let n = Int(raw), n >= 0 {
                return TimeInterval(n) + 1.0
            }
            return 46.0
        case .sdcpp:
            // sd-server 是 C++ 单进程（无 uvicorn 那种优雅关闭钩子），也没有 LLM 侧的
            // SSD 持久缓存要落盘 —— 唯一在途状态是异步 job 队列（内存里，丢了就丢了）。
            // 给 10s 让正在跑的采样把当前 step 收尾，超时就强杀；10s 足够覆盖一次 512²
            // 20 步生成（实测整轮约 12s，但 kill 发生在 step 边界而非等到出图）。
            return 10.0
        }
    }

    /// 进程是否已真正退出（含僵尸处理）。
    /// kill(pid, 0) 对"已退出但未被父进程收尸"的僵尸仍返回 0 ——
    /// 本 App posix_spawn 拉起的服务在 App 存活期间退出会变成僵尸，
    /// 不处理会让轮询等待白等满整个窗口。先 waitpid(WNOHANG) 收尸自己的子进程；
    /// 非本进程子进程（CLI 停 GUI 拉起的服务 / App 重启后接管的旧服务）
    /// 走 libproc 读 pbi_status 判 SZOMB。
    private static func hasExited(_ pid: pid_t) -> Bool {
        if kill(pid, 0) != 0 { return true }
        var status: Int32 = 0
        let r = waitpid(pid, &status, WNOHANG)
        if r == pid { return true }      // 自己的子进程，已退出并收尸
        if r == 0 { return false }       // 自己的子进程，还在跑
        // ECHILD：不是本进程的子进程，用 libproc 判僵尸
        var info = proc_bsdinfo()
        let n = proc_pidinfo(pid, kProcPidTBSDInfo, 0,
                             &info, Int32(MemoryLayout<proc_bsdinfo>.stride))
        if n == Int32(MemoryLayout<proc_bsdinfo>.stride) { return info.pbi_status == kSZOMB }
        return false
    }

    /// 轮询等待进程退出：每 0.5s 查一次，**进程已死立即继续**，
    /// 而非死等满窗口 —— 正常情况引擎几秒内就退了，只有真在落盘才会等满。
    /// 超时仍存活才 SIGKILL 兜底，并短暂等待收尸避免在本 App 进程表里留僵尸。
    private static func waitExitOrKill(_ pid: pid_t, grace: TimeInterval) {
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if hasExited(pid) { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if !hasExited(pid) {
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
            for _ in 0..<10 {
                if hasExited(pid) { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }

    /// 同步停止（CLI --stop / --restart 用，阻塞至多分档窗口 + 收尾）。
    /// GUI 路径走 AppDelegate 的后台队列版本，不卡主线程。
    ///
    /// 停止范围严格限定在**这一个 slot**：pidfile 只删自己的、端口只清自己的。
    /// 双引擎并行时「停 Image 把 Chat 也带走」是最坏的回归 —— 用户的 27B 模型
    /// 重新加载是几十秒级，误杀一次就毁掉整轮对话。
    static func stop(cfg: Config? = nil, _ s: EngineSlot) -> String {
        var killed: [pid_t] = []
        // 归属校验：pidfile 若记的是**另一个引擎**的 pid（用户切换 Chat 引擎后遗留），
        // 绝不能照着杀 —— 那会把正在服务另一侧/另一个引擎的进程干掉。
        // 判定不过就当作"没有托管进程"，让下面的端口清理按 s.port 走（那才是本 slot 的）。
        if pidBelongsToSlot(s), let pid = recordedPID(s) {
            // 「归属本引擎」还不够：陈旧 pidfile 里的 pid 可能早已不存在、是僵尸，
            // 或者已被内核复用给**别的**进程。照着这种 pid 发 `kill(-pid)` 打的是
            // 整个进程组 —— 会把无辜进程一起带走。所以先穿透判定（pidState），
            // 只有确认「就是我们那个引擎进程」才发信号。
            // 判不死的场景不必担心漏杀：下面仍按 s.port 清理端口，
            // 真在跑的服务（哪怕 pidfile 被弄丢了）照样会被端口清理收掉。
            let st = pidState(s, pid: pid)
            if st == .ours {
                kill(-pid, SIGTERM)          // 整组：server.py + serve-native engine
                kill(pid, SIGTERM)
                killed.append(pid)
                waitExitOrKill(pid, grace: stopGraceSeconds(cfg: cfg, s))
            } else {
                appendEngineLog("[Splash-MLX] not signalling pid \(pid) in "
                    + "\(s.pidURL.lastPathComponent): \(pidStateReason(st, pid: pid))")
                try? FileManager.default.removeItem(at: s.pidURL)
            }
        }
        for p in pidsOnPort(s) where !killed.contains(p) {
            kill(p, SIGTERM)
            killed.append(p)
        }
        Thread.sleep(forTimeInterval: 1.0)
        for p in pidsOnPort(s) { kill(p, SIGKILL) }
        try? FileManager.default.removeItem(at: s.pidURL)
        return killed.isEmpty ? "nothing to stop" : "stopped pid=\(killed.map(String.init).joined(separator: ","))"
    }

    /// 停止当前激活页签（便捷重载，语义与改造前一致）
    static func stop(cfg: Config? = nil) -> String { stop(cfg: cfg, activeSlot) }

    static func restart(cfg: Config, _ s: EngineSlot) -> String {
        _ = stop(cfg: cfg, s)
        return start(cfg: cfg, s)
    }

    static func restart(cfg: Config) -> String { restart(cfg: cfg, activeSlot) }

    /// mlx-serve 的 `generation_tokens_total` 是**累计**值，没有现成的实时速率，
    /// 只能拿相邻两次采样求差。这是唯一需要跨调用保存的状态。
    /// 上一次采样的 (输出 token 累计, 实际解码耗时累计)。
    /// 用**解码耗时**而不是墙上时间做分母 —— 详见 status() 里的说明。
    /// 上一次采样的 (输出token累计, 解码耗时累计, 实时token累计)。
    /// 两个 token 来源各有盲区，需要同时跟踪：见 status() 里的说明。
    /// 上一次采样的 (输出 token 累计, 解码耗时累计, 实时 token 累计)。
    /// 两个 token 来源各有盲区，需要同时跟踪：见 status() 里的说明。
    ///
    /// **按端口分键**：mlx-serve 的计数器是**每进程累计值**，而双引擎并行时
    /// `refresh()` 每一轮都要探 Chat 与 Image 两个 slot。共用一份基线会有两种错法：
    ///   ① 拿 Chat 的累计值去减 Image 端口的累计值 → 算出离谱的 tok/s；
    ///   ② 图像引擎分支每轮都要清基线（防错法①），于是 Chat 的基线刚建就被抹掉，
    ///      速率**永远**出不来。
    /// 按端口存就两全：各引擎的累计量互不干扰，也不需要任何清理动作。
    private static var lastMLXSample: [String: (t: Date, outTokens: Double, decodeSeconds: Double, live: Double)] = [:]
    /// 最近一次真正测到的非零速率。窗口一旦没撞上生成就会返回 0，
    /// 靠它把上一个真实值留住，并在菜单里标出"多久之前测的"。同样按端口分键。
    private static var lastMLXRate: [String: (value: Double, at: Date)] = [:]
    /// 超过这个年龄就不再显示速率（说明确实空闲了）
    /// 生成结束后速率还保留多久（用户指定 2 秒）。
    private static let kMLXRateMaxAge: Double = 2
    /// live 计数的历史采样（约 6 秒窗口），按端口分键。
    /// `generation_tokens_live` 的更新粒度约 1.6 秒 —— 用 1 秒轮询窗口算差值，
    /// 会一会儿是 0、一会儿一次吞掉一整批（实测显示 273、367，而真实只有 184）。
    /// 所以拿 ~2.5 秒前的采样做基线，跨过它的更新粒度，得到平滑且准确的速率。
    private static var mlxLiveHistory: [String: [(t: Date, v: Double)]] = [:]

    /// Splash 瞬时速率的基线：上一次采样的 (解码输出 token 累计, 解码耗时累计 ms)，按端口分键。
    /// Splash 的 `metrics.decode_tokens_per_second` 是**启动以来的累计均值**（总 token ÷ 总解码耗时，
    /// 实测 248003÷2644.5=93.78 与自报值逐位吻合），被历史请求摊薄、几乎不动，低估当前速度约 1/3。
    /// 改用相邻两次采样的增量 Δtoken ÷ Δ解码耗时，才是「当前」解码速率。与 lastMLXSample 同理按端口分键。
    private static var lastSplashSample: [String: (tokens: Double, wallMs: Double)] = [:]

    /// 状态探测。已暂停（进程冻结）时直接短路，避免每次轮询都等 curl 超时。
    ///
    /// 按 slot 探测：双引擎并行时，CLI `--status` 与后续的状态行都要在同一个进程里
    /// 拿到**两侧**的状态，而全局量只装得下一个引擎。走 `withSlotContext` 把上下文
    /// 切到目标 slot，函数体内 200 多行探测逻辑无需逐行改成参数传递。
    /// 探测指定 slot 的状态。
    ///
    /// **这是真参数化实现，不靠 `withSlotContext` 切全局量** —— 双页签下 `refresh()`
    /// 要在后台队列上同时探两侧，而主线程此刻可能正在渲染菜单、读 `activeEngine`
    /// 与 `currentModel`。若探测靠临时改全局量实现，主线程就会在切换窗口里读到
    /// 另一侧的引擎（批次 1 写在 `withSlotContext` 上的那条线程纪律）。
    /// 所以函数体内只读 `sl` 的字段与纯函数 `httpGet`，一个全局量都不碰，
    /// 可以安全地从任意线程调用。
    static func status(_ sl: EngineSlot) -> Status {
        var s = Status()
        if paused(sl) { return s }
        if sl.engine == .sdcpp {
            // sd.cpp 没有 metrics 接口：`/v1/models` 只报一个静态的 id（"sd-cpp-local"），
            // 既没有 model_loaded 也没有 memory 字段。存活判定就是"这个端点能不能通"。
            let h = httpGet(sl.baseURL + sl.healthPath)
            guard h.status == 0 else { return s }
            s.up = true
            // 模型名从配置取（引擎不上报）：`/v1/models` 恒返回 "sd-cpp-local"，
            // 那是引擎硬编码的假名字，显示它等于什么都没说。
            // **不能用全局 cfg**：本函数是纯函数，refresh() 会在后台队列上与主线程
            // 并行调用，读全局 cfg 会撞上"主线程正在改配置"的竞态（见函数头注释）。
            // 改用 slot 自己的 modelDirOverride —— 它在 image 页签下就是扩散模型路径。
            s.imageModelName = (sl.modelDirOverride as NSString).lastPathComponent
            s.imageModelLoaded = true      // 端点通 = 权重已映射完（sd-server 不在加载态就不监听）
            s.residentGB = physicalFootprintGB(of: sl)
            return s
        }
        if sl.engine == .mfluxible {
            // 图像引擎没有 metrics/速率语义：/health 一个端点就给存活 + 模型就绪 + 内存。
            // model_loaded=false 表示还在下载/量化（首次可能很久），菜单据此显示 loading。
            // 无需清理 MLX 速率基线：基线已按端口分键（见 lastMLXSample 注释），
            // 图像引擎的探测不会再影响 Chat 侧的累计量。
            let h = httpGet(sl.baseURL + sl.healthPath)
            guard h.status == 0, let data = h.out.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return s
            }
            s.up = true
            s.imageModelLoaded = (obj["model_loaded"] as? Bool) ?? false
            if let m = obj["model"] as? [String: Any] {
                s.imageModelName = (m["name"] as? String) ?? ""
                // quantize 是整数位数；null（不量化）时 num() 返回 nil → "full"
                if let q = num(m["quantize"]) { s.imageQuantize = String(format: "%.0f-bit", q) }
                else { s.imageQuantize = "full" }
            }
            if let mem = obj["memory"] as? [String: Any], let b = num(mem["active_bytes"]) {
                s.residentGB = b / 1_073_741_824.0
            }
            return s
        }
        if sl.engine == .mlx {
            // 速率基线按本 slot 的端口取：两个引擎并行探测时各自独立累计，
            // 既不会跨端口相减算出离谱数字，也不会被另一侧的探测清掉。
            let rateKey = sl.port
            // 顺序很关键：**先取 /metrics.json**。它能解析出 gauges/counters 就同时证明了
            // "服务活着"和"有数据"，于是这次轮询只需 1 个进程而不是 2 个
            // —— 进程创建才是轮询开销的大头，这一下砍掉一半。
            let m = httpGet(sl.baseURL + "/metrics.json")
            // 这里有两种"没数据"的形态，必须都挡住：
            //   1) 没开 --metrics  → 返回合法 JSON `{"error":"metrics not enabled …"}`
            //   2) 模型没加载完    → 返回纯文本 `upstream connect failed: …`
            // 只看"能不能解析成 JSON"会把第 1 种误判成有数据（解析成功、然后全 0）。
            guard m.status == 0, let md = m.out.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: md) as? [String: Any],
                  obj["gauges"] != nil || obj["counters"] != nil
            else {
                // 拿不到 metrics（模型加载中 / 未开 metrics）：退回 /health 只判存活，
                // 这样"引擎在跑但模型未就绪"仍能被正确识别
                let h = httpGet(sl.baseURL + "/health")
                if h.status == 0, !h.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    s.up = true
                }
                return s
            }
            s.up = true          // metrics 拿到了 —— 服务必然活着
            s.metricsAvailable = true
            let g = (obj["gauges"] as? [String: Any]) ?? [:]
            if let mb = num(g["memory_mb"]) { s.residentGB = mb / 1024.0 }
            if let gp = num(g["gpu_utilization_pct"]) { s.gpuPct = gp }
            if let n = num(g["requests_running"]) { s.reqRunning = Int(n) }
            if let n = num(g["requests_waiting"]) { s.reqWaiting = Int(n) }
            // TTFT：直方图只给 count/sum，取平均。
            // 注意 Splash 报的是 p50、这里算的是均值 —— 所以菜单里两边都只写 "TTFT"，不写 p50
            if let h = obj["histograms"] as? [String: Any],
               let tt = h["time_to_first_token_seconds"] as? [String: Any],
               let cnt = num(tt["count"]), cnt > 0, let sum = num(tt["sum"]) {
                s.ttftP50 = sum / cnt * 1000.0
            }
            // 实时解码速度 = Δ(累计生成 token) / Δ(真实经过时间)
            // 速率来源用 gauges.generation_tokens_live，**不要用直方图**。
            //
            // 踩过的坑：histograms.output_tokens.sum 只在**请求完成时**才累加 ——
            // 实测长生成期间它纹丝不动（3379 → 3379 → 3379），直到请求结束才跳到 4279。
            // 而 WorkBuddy 的 agent 生成动辄几十秒，于是整个生成过程都算不出速率，
            // 菜单一直显示 idle（用户看到的正是这个）。
            //
            // generation_tokens_live 是**包含进行中请求**的实时累计量
            // （实测生成中持续增长：3403 → 3761 → 4118）。
            // 生成是连续的、会铺满整个轮询窗口，所以这里用墙上时间做分母不会被摊薄
            // —— 被摊薄的是"短请求落在长窗口里"那种情况，长生成不适用。
            let hh = (obj["histograms"] as? [String: Any]) ?? [:]
            let outSum = num((hh["output_tokens"] as? [String: Any])?["sum"]) ?? 0
            let decSum = num((hh["decode_time_seconds"] as? [String: Any])?["sum"]) ?? 0
            if let live = num(g["generation_tokens_live"]) {
                let now = Date()
                // **每次采样都记**，空闲时也记 —— 否则生成刚开始时历史是空的，
                // 要等到第 2 次采样才有基线，首次出数就慢了一拍。
                var history = mlxLiveHistory[rateKey] ?? []
                history.append((now, live))
                history.removeAll { now.timeIntervalSince($0.t) > 6 }
                mlxLiveHistory[rateKey] = history
                if let prev = lastMLXSample[rateKey] {
                    var rate: Double?
                    let dOut = outSum - prev.outTokens
                    let dDec = decSum - prev.decodeSeconds
                    if dOut > 0, dDec > 0.05 {
                        // ① 直方图：窗口内有请求**完成**时最精确（分母是真实解码耗时，不摊薄）
                        rate = dOut / dDec
                    } else if s.reqRunning > 0 {
                        // ② 实时累计量：长生成期间直方图一动不动，只有它可靠。
                        //
                        // 必须用 requests_running 把这条路径限制在"确实有请求在跑"时：
                        // 生成结束后 live 计数就不动了，再拿它算差值会得到一路衰减的假值
                        // （实测 123 → 48 → …），而这时正确的做法是保留上一个准确值。
                        //    基线要往前取 ~2.5 秒 —— 它的更新粒度约 1.6 秒，
                        //    用 1 秒窗口会一次吞掉一整批，算出来虚高（实测 367 vs 真实 184）。
                        // 优先取 ~2.5 秒前的基线（跨过计数器约 1.6 秒的刷新粒度），
                        // 但刚进入生成时还没有那么早的样本 —— 这时退回用最老的样本，
                        // 宁可数字略糙也要尽早出数（原来越是等基线越显得"迟了 2-3 秒"）。
                        let base = history.first { now.timeIntervalSince($0.t) >= 2.5 }
                                ?? history.first
                        if let base = base, base.t < now {
                            let dLive = live - base.v
                            let dt = now.timeIntervalSince(base.t)
                            if dLive > 0, dt > 0 { rate = dLive / dt }
                        }
                    }
                    if let r = rate, r > 0 {
                        lastMLXRate[rateKey] = (r, now)
                        s.tps = r
                    }
                    lastMLXSample[rateKey] = (now, outSum, decSum, live)
                } else {
                    lastMLXSample[rateKey] = (now, outSum, decSum, live)   // 第一次采样只记录基线
                }
                // 本窗口没生成（绝大多数窗口都如此）：沿用上次实测值并标出年龄，
                // 超过 kMLXRateMaxAge 才当真空闲。否则菜单几乎永远显示 0，
                // 用户根本没机会看到真实的 tok/s。
                if s.tps == 0, let lr = lastMLXRate[rateKey] {
                    let age = now.timeIntervalSince(lr.at)
                    if age <= kMLXRateMaxAge {
                        s.tps = lr.value
                        s.tpsStaleSeconds = age
                    }
                }
            }
            return s
        }
        if sl.engine == .vmlx {
            // vMLX **只有 /health 可用**：/metrics、/metrics.json、/stats 实测全是 404
            // （三个都探过，不是"没开 metrics"那种可救济的 404 —— 端点根本不存在）。
            // 好在 /health 里报的东西足够填满菜单要的每一项（字段名逐字实测）：
            //   last_request.decode.tps                最后一条**已完成**请求的实测解码速度
            //   last_request.speculative.acceptance    投机解码接受率（0~1 小数）
            //   last_request.ttft_s                    TTFT，单位**秒**
            //   last_request.finished_at               该请求完成时刻（epoch 秒，Double）
            //   memory.active_mb                       常驻内存，单位 **MB**（不是字节）
            //   request_lifecycle.*                    实时生命周期计数
            //   max_prompt_tokens                      上下文上限
            // 解析一律走 num()：vmlx 的 JSON 里 active_request_count 是 Int、
            // active_mb / finished_at 是 Double，直接 `as? Double` 会漏掉前者
            // （`as? Int` 又会漏掉后者），num() 两种混型都能吃。
            //
            // 这个分支必须**自带 return**：落到下面的 Splash 兜底分支会去读
            // `/health` 里的 `metrics` 键，而 vmlx 的 /health 没有这个键 ——
            // 那正是"vmlx 下 tok/s 恒为 0"的根因，一行都不会被填上。
            let h = httpGet(sl.baseURL + sl.healthPath)
            guard h.status == 0, let data = h.out.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return s
            }
            s.up = true      // HTTP 通了就算活着，与 model_loaded 无关（loading 也是活着）
            // 内存：vmlx 报的是 MB，别的分支存的是 GiB（那边拿到的是字节，除 2^30）。
            // 这里 MB → GiB 只需 /1024，**不要再除 2^30**，否则会小三个数量级。
            if let mem = obj["memory"] as? [String: Any], let mb = num(mem["active_mb"]) {
                s.residentGB = mb / 1024.0
            }
            if let mc = num(obj["max_prompt_tokens"]) { s.maxContext = Int(mc) }
            // 忙判定：vmlx 的推理全在 GPU 上，进程 CPU 几乎不涨，靠 CPU 判忙不可行
            // —— 与下面 Splash 分支里那条教训完全同源（"不能靠 CPU 判断 —— 那会让
            // 菜单栏的速度永远不显示"）。它自己报了真实生命周期计数，直接读：
            //   active_request_count     在飞的请求数（含还没进调度器的）
            //   scheduler_running_count  已在解码的
            // 两者有重叠，取较大值（不能相加）。填好之后 slotBusy() 里
            // `status(of: tab).reqRunning > 0` 那条路径才对 vmlx 生效；
            // CPU 那条路径一字未改（改了会影响另外两个引擎）。
            if let lc = obj["request_lifecycle"] as? [String: Any] {
                let active = num(lc["active_request_count"]) ?? 0
                let running = num(lc["scheduler_running_count"]) ?? 0
                s.reqRunning = Int(max(active, running))
                s.reqWaiting = Int(num(lc["scheduler_waiting_count"]) ?? 0)
            }
            // 速率：vmlx **没有**任何实时累计量可用。实测（一次 29 秒的生成，
            // 期间每 0.7 秒采样一次 /health）last_request.seq 与 decode.tps 全程定格
            // （162 / 5.6 一动不动），只有 active_request_count 会 0 → 1 → 0，
            // 请求结束的瞬间 last_request 才整体翻页（seq 163 / 7.5）。
            // 所以这个引擎的 tok/s 只能是「上一条已完成请求的实测值」，
            // 用 finished_at 算年龄填进 tpsStaleSeconds（-1 = 新鲜，>=0 = 旧值年龄，
            // 显示层据此在菜单里写 "(Ns ago)"）。
            //
            // 陈旧度分三段，语义与 mlx 侧 kMLXRateMaxAge 对齐：
            //   ① 刚完成（age <= kMLXRateMaxAge）：就是刚测到的值，如实报并标年龄；
            //   ② 正在生成（reqRunning > 0）：沿用上一条请求的实测值，年龄照实标 ——
            //      这是这个引擎**唯一**能拿到的数字，不沿用的话 29 秒的生成期间
            //      菜单栏一直空着（用户报的正是"不显示 tok/s"），而 ①②之间
            //      差的不是准确性而是"有没有数"。同模型相邻请求的速率量级接近
            //      （实测 5.6 / 5.7 / 7.5），作为"当前速度"够用；
            //   ③ 既空闲又超龄：归零，当作真空闲（这条就是既有 2 秒规则的原文）。
            // 若要把 ② 收紧成严格 2 秒（生成期间也不显示旧值），
            // 只需删掉下面条件里的 `|| s.reqRunning > 0`。
            // accept 的哨兵：-1 = 「这个引擎根本没有投机解码，这个数字不存在」。
            // batched 模式下 speculative 恒为 null（上方实测），冷启动时连 last_request
            // 都没有 —— 两种情形都不该显示 "accept 0.0%"：那是假数据，用户会以为
            // 接受率真掉到 0 了。显示层见 accept < 0 就整段省略。
            // Splash / mlx / mfluxible 三个分支永远给 >= 0（见各自赋值点），不会触发省略。
            s.accept = -1
            if let lr = obj["last_request"] as? [String: Any] {
                let fin = num(lr["finished_at"])
                // 时钟回拨 / 服务端时钟略快时 age 可能为负，钳到 0 免得显示 "(0s ago)"
                // 之外还出现负数年龄。没有 finished_at 时按"刚完成"处理（age=0）。
                let age = fin.map { max(0, Date().timeIntervalSince1970 - $0) } ?? 0
                let completion = num(lr["completion_tokens"]) ?? 0
                // vmlx 两种引擎的 last_request 结构**不一样**，必须判别处理（均真机实测）：
                //   SimpleEngine（bundle 内置 drafter 在跑）：decode 是对象，
                //     decode.tps 是**解码**速率；ttft_s 才是真正的首字延迟
                //     （实测 ttft_s=1.956 与 decode.seconds=112.3 差两个数量级）。
                //   BatchedEngine（--no-bundled-dflash2，本工程默认路径）：decode **恒为 null**、
                //     speculative 也是 null，且 ttft_s 实测等于**请求总时长** —— 三组对照：
                //       60tok → ttft_s=0.6728 墙钟 0.685s
                //      300tok → ttft_s=3.0260 墙钟 3.033s
                //      600tok → ttft_s=5.8917 墙钟 5.899s（误差 <2%）
                //     所以速率只能 completion_tokens / ttft_s 反算，而 ttft_s **绝不能**
                //     再当 TTFT 显示，否则 600 token 的请求会打出假的 "TTFT 5891 ms"。
                // 反算出来的是**端到端**速率（含 prefill），严格说比纯解码速率略低；
                // 但菜单要回答的是"这次跑得多快"，且长上下文下 prefill 占比很小，
                // 所以按团队决定采用该口径（若日后要改成扣掉 prefill 的纯解码速率，
                // 只改这一处即可）。
                var rate: Double = 0
                if let dec = lr["decode"] as? [String: Any] {
                    rate = num(dec["tps"]) ?? 0
                    // ttft_s 是**秒**，Status.ttftP50 的契约是**毫秒**（显示层直接 %.0f ms）
                    if let ttft = num(lr["ttft_s"]) { s.ttftP50 = ttft * 1000.0 }
                } else {
                    if let total = num(lr["ttft_s"]), total > 0, completion > 0 {
                        // **减掉 prefill 是为了得到「解码速率」而不是端到端速率。**
                        // batched 模式的 ttft_s 是请求总时长（含 prefill），直接拿
                        // completion/total 当 tok/s 在长上下文冷启动时会严重低估：
                        // 50k 提示 prefill≈42s，600 tok 答案若不减 prefill 会显示 13 tok/s，
                        // 而真实解码其实 ~100 tok/s（差 8×）。短提示下 prefill 只几十毫秒，
                        // 减不减几乎无差别（实测 16 tok / 0.0437s）。
                        // max(0.001,…) 防 total ≤ prefill（时钟抖动/取整）时除零或得负数。
                        let pre = num((lr["prefill"] as? [String: Any])?["seconds"]) ?? 0
                        rate = completion / max(0.001, total - pre)
                    }
                    // batched 模式读不到真正的首字延迟，退一步用 prefill 耗时当可见近似
                    // —— 它只是 prefill，不是完整 TTFT；命中前缀缓存时两者接近。
                    if let pre = lr["prefill"] as? [String: Any], let ps = num(pre["seconds"]) {
                        s.ttftP50 = ps * 1000.0
                    }
                }
                if rate > 0, age <= kMLXRateMaxAge || s.reqRunning > 0 {
                    s.tps = rate
                    s.tpsStaleSeconds = age
                }
                // acceptance 是 0~1 小数：显示层自己乘 100（"accept %.1f%%"），
                // 这里绝不能先转成百分数，否则会显示 5444.0%
                if let spec = lr["speculative"] as? [String: Any],
                   let a = num(spec["acceptance"]) { s.accept = a }
            }
            // 没有 last_request（刚启动、一次都没请求过）：上面整块跳过，
            // tps / ttftP50 保持 0，up 已置 true —— 不出现 NaN，也不崩。
            return s
        }
        // 换回 Splash 时清掉**这个端口**的 mlx 基线，避免下次同一端口又跑 mlx 时
        // 拿旧累计值相减算出离谱差值。只清本端口的：Chat 若是 mlx，它的基线在
        // 另一个端口上，不该被 Image/Splash 侧的探测波及（双引擎并行的关键点）。
        mlxLiveHistory.removeValue(forKey: sl.port)
        lastMLXSample.removeValue(forKey: sl.port)
        lastMLXRate.removeValue(forKey: sl.port)
        // Splash 的 /status 既报健康也报数据，同一个端点，所以这次请求在 Splash 路径下才需要
        let r = httpGet(sl.baseURL + sl.healthPath)
        guard r.status == 0,
              let data = r.out.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return s
        }
        s.up = true
        s.maxContext = (obj["maximum_context_tokens"] as? Int) ?? 0
        s.memoryPressure = (obj["memory_pressure"] as? String) ?? ""
        // Splash 的推理**全在 GPU 上**：实测生成期间它的进程 CPU 只有 0.1%（空闲 0.0%），
        // 所以"引擎忙不忙"绝不能靠 CPU 判断 —— 那会让菜单栏的速度永远不显示。
        // 它自己就报了调度状态，直接读：
        //   scheduler.decoding / .prefilling / .queued  正在解码/预填充/排队的请求数
        //   frontend.active                             前端还没交给调度器的活跃请求
        // 两者取较大值（有重叠，不能相加）。
        let sched: Int = {
            guard let sc = obj["scheduler"] as? [String: Any] else { return 0 }
            return ((sc["decoding"] as? Int) ?? 0)
                 + ((sc["prefilling"] as? Int) ?? 0)
                 + ((sc["queued"] as? Int) ?? 0)
        }()
        let frontendActive = ((obj["frontend"] as? [String: Any])?["active"] as? Int) ?? 0
        s.reqRunning = max(sched, frontendActive)
        if let m = obj["metrics"] as? [String: Any] {
            // Splash 的 /status 自带完整 metrics（decode/prefill 速率、ttft、accept），
            // 拿到了就等于「指标可用」。不置位的话 `--rate` 会一直打 metrics=no，
            // 读起来像"引擎没开 metrics"，误导排障（本字段原先只有 mlx 分支设置）。
            s.metricsAvailable = true
            // 瞬时解码速率 = Δ(解码输出 token 累计) ÷ Δ(解码耗时累计)。
            // **不用**引擎的 decode_tokens_per_second —— 那是启动以来的累计均值
            // （总 token ÷ 总解码耗时，实测 248003÷2644.5=93.78 与自报值逐位吻合），
            // 被历史请求摊薄、几乎不动，低估当前速度约 1/3（用户报的"不准"）。
            // 增量口径只反映"本次轮询间隔内"的解码速度，才是用户要的当前速率。
            if let curTokens = num(m["decode_output_tokens"]),
               let curWallMs  = num(m["decode_wall_ms"]) {
                if let prev = lastSplashSample[sl.port] {
                    let dTokens = curTokens - prev.tokens
                    let dWallSec = (curWallMs - prev.wallMs) / 1000.0
                    // 引擎重启会让累计计数回退 → 差值为负，本窗口跳过（下次自然恢复）
                    if dTokens > 0, dWallSec > 0 { s.tps = dTokens / dWallSec }
                }
                lastSplashSample[sl.port] = (tokens: curTokens, wallMs: curWallMs)
            }
            // 增量算不出（首次采样 / 本窗口无解码）时退回累计均值，保证不空显
            if s.tps == 0, let d = num(m["decode_tokens_per_second"]) { s.tps = d }
            if let d = num(m["draft_acceptance_rate"]) { s.accept = d }
            if let t = m["ttft_ms"] as? [String: Any], let p = t["p50"] as? Double { s.ttftP50 = p }
        }
        if let mp = obj["memory_plan"] as? [String: Any],
           let dev = mp["device"] as? [String: Any],
           let n = dev["device_name"] as? String { s.deviceName = n }
        if let ma = obj["memory_actual"] as? [String: Any],
           let b = ma["current_bytes"] as? Double { s.residentGB = b / 1_073_741_824.0 }
        return s
    }

    /// 探测当前激活页签（便捷重载，语义与单引擎时代一致）
    static func status() -> Status { status(activeSlot) }

    /// 某个 slot 的**物理足迹**（GiB），取自 libproc 的 `ri_phys_footprint`。
    ///
    /// **为什么不能用 `pti_resident_size`（RSS）**：
    /// sd.cpp 开着 `--mmap` 时，权重走文件映射 —— 实测同一个进程
    ///   · `ri_resident_size`  = 8457 MB  ← 含 7142 MB 的 mapped file 页
    ///   · `ri_phys_footprint` = 1277 MB  ← 引擎真正占用的私有内存
    /// 两者差 6.6 倍。RSS 会把"映射进来但没私有化的文件页"也算成己用，
    /// 而 mmap 的价值恰恰是"不进 wired、可随时回收" —— 用 RSS 显示等于
    /// 把这项优化的效果完全抹掉，还会让人误以为 sd.cpp 吃了 8 GB。
    /// `footprint -p <pid>` 命令的 1277 MB 与本函数口径一致，已逐值对齐验证。
    ///
    /// 为什么不用 `footprint` 子进程：进程创建是轮询开销的大头（本 App 已为此
    /// 把 curl 换成进程内 httpGet）。libproc 是纯系统调用，实测 0.26s→近乎 0。
    ///
    /// pid 来源：slot 自己的 pidfile（`recordedEntry`），与 Status 函数同一套
    /// 值语义，不读全局量 —— 本函数会在后台队列上被两侧并行调用。
    private static func physicalFootprintGB(of sl: EngineSlot) -> Double {
        guard let rec = recordedEntry(sl) else { return 0 }
        var ru = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &ru) { p -> Int32 in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { pp in
                proc_pid_rusage(rec.pid, RUSAGE_INFO_V4, pp)
            }
        }
        guard rc == 0 else { return 0 }
        return Double(ru.ri_phys_footprint) / 1_073_741_824.0
    }
}

// MARK: - 内存预检与 --os-reserve-gib 注入（批次3 T7）

/// 双引擎并行下的内存余量预检，以及 mlx 侧 `--os-reserve-gib` 的自动注入。
///
/// 两件事都源于同一个物理约束：Mac 的 GPU 与 CPU 共享统一内存，两个引擎同时
/// 跑就会互相挤占，一旦超配系统开始 swap，推理速度会从 tok/s 掉到近乎停摆。
/// 引擎自身的内存预检只看**它自己**这一侧，看不见另一个引擎 —— 所以必须在
/// App 层做跨 slot 的协调。
///
/// 设计原则（与 dual-engine-DESIGN.md §5.2 一致）：
/// **只警告，绝不阻止启动**。所有峰值数字都是估算，估错了顶多多弹一次窗；
/// 若拿它当硬门槛，估算偏差就会变成"用户想启动却被拦住"的严重故障。
enum MemoryPreflight {

    /// 余量阈值（GiB）。低于它就弹警告。用户已定值。
    static let kThresholdGiB: Double = 15

    /// 双引擎并行时给 mlx 自动注入的 OS 保留量（GiB）。
    static let kAutoOsReserveGiB: String = "20"

    // MARK: 可用内存

    /// 当前系统可用内存（字节）。
    ///
    /// **口径 = free + speculative**，取自 macOS 原生的
    /// `host_statistics64(HOST_VM_INFO64)`。
    ///
    /// 为什么不用 free + inactive：inactive 里含大量不可立即回收的脏页与匿名页。
    /// 实测本机（128 GB 物理内存、两引擎都停）free+inactive ≈ 97 GB，而
    /// free+speculative 只有 ≈51 GB —— 前者明显高估，会导致「该警告时不警告」，
    /// 恰好是本功能要防的失效方向。speculative 是预读文件缓存，可立即回收。
    /// 实测验证过它跟随真实占用变化：分配并 touch 4 GB 后重测，下降 3.89 GB。
    ///
    /// 也不用 `os_proc_available_memory()`：该 API 在 SDK 里标注
    /// `API_UNAVAILABLE(macos) API_AVAILABLE(ios(13.0), tvos(13.0), watchos(6.0))`，
    /// Swift 直接编译失败；用 dlsym 绕过虽能取到符号，但**返回 0 字节**（macOS 上是
    /// 空实现）。若硬用，「可用内存」恒为 0 → 阈值判断永远成立 → 每次启动第二个
    /// 引擎都弹警告，且不会崩溃、极难被发现。
    ///
    /// 返回 nil 表示读不到（host_statistics64 失败）—— 调用方应当跳过预检，
    /// 而不是按 0 处理（按 0 会变成永远弹警告）。
    static func availableBytes() -> Double? {
        let host = mach_host_self()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var stats = vm_statistics64_data_t()
        let kr = withUnsafeMutablePointer(to: &stats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        guard pageSize > 0 else { return nil }
        let page = Double(pageSize)
        return (Double(stats.free_count) + Double(stats.speculative_count)) * page
    }

    // MARK: 峰值估算

    /// 模型包在磁盘上的体积（字节）。遍历目录求和，结果按路径缓存。
    ///
    /// 为什么要缓存：模型包动辄几十上百 GB，遍历一次是上千次 stat；而预检在每次
    /// 启动第二个引擎前都会跑。模型包内容基本不变，缓存一次即可。
    /// 加锁是因为预检跑在后台队列上，可能与另一次启动并发。
    private static let folderCacheLock = NSLock()
    private static var folderCache: [String: Double] = [:]

    static func folderBytes(_ path: String) -> Double {
        guard !path.isEmpty else { return 0 }
        folderCacheLock.lock()
        if let hit = folderCache[path] { folderCacheLock.unlock(); return hit }
        folderCacheLock.unlock()

        var total: Double = 0
        let fm = FileManager.default
        if let en = fm.enumerator(atPath: path) {
            while let rel = en.nextObject() as? String {
                let full = (path as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                // 只累计普通文件（目录本身的元数据体积不计）
                if let attrs = try? fm.attributesOfItem(atPath: full),
                   let n = attrs[.size] as? NSNumber {
                    total += n.doubleValue
                }
            }
        }
        folderCacheLock.lock()
        folderCache[path] = total
        folderCacheLock.unlock()
        return total
    }

    /// 单文件字节数（测不到 / 不是普通文件时返回 0 —— 与 folderBytes 同一 fail-open 纪律）。
    ///
    /// 与 folderBytes 并列而非合并：folderBytes 是**目录**递归求和，sd.cpp 的三件套
    /// 是三个独立文件（扩散 .gguf / VAE / text encoder），拿目录函数测会得到 0。
    /// 不做缓存：只在内存预检时调用三次，且路径可能被用户随时改掉（缓存会读到旧值）。
    ///
    /// **必须显式排除目录**：`attributesOfItem` 对目录也会返回 `.size`（inode 自身
    /// 的大小，实测 256 B），不判类型就会把一个目录当成"256 字节的权重"，
    /// 而这是**低估**方向 —— 少报内存正是内存预检最不能犯的错。
    static func fileBytes(_ path: String) -> Double {
        guard !path.isEmpty else { return 0 }
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              (a[.type] as? FileAttributeType) == .typeRegular else { return 0 }
        return Double((a[.size] as? NSNumber)?.int64Value ?? 0)
    }

    /// 解析 ctx-size 配置值为 token 数。支持纯数字与 K/M 后缀
    /// （1K=1024，与菜单档位 "32K"→32768 的口径一致，不是 1000）。
    /// 空值 / 非法值返回 nil —— 调用方用保守默认。
    static func ctxTokens(_ raw: String) -> Double? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !v.isEmpty else { return nil }
        for suffix in ["K", "M"] where v.hasSuffix(suffix) {
            let digits = String(v.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            guard let n = Double(digits), n > 0 else { return nil }
            return n * (suffix == "K" ? 1024.0 : 1024.0 * 1024.0)
        }
        guard let n = Double(v), n > 0 else { return nil }
        return n
    }

    /// ctx-size 未显式设置时用于估算的 token 数。
    /// 取一个偏大的值：估高了只是多弹一次警告（可接受），估低了会漏掉真正危险的
    /// 内存超配（不可接受）。256K 也是用户实机配置的取值量级。
    static let kAssumedCtxTokens: Double = 256 * 1024

    /// KV cache 估算系数：每 token 约 64 KB。
    ///
    /// 依据（主理人实测标定）：27B 混合注意力模型在 256K ctx 下总驻留 ≈52 GB，
    /// 包体积 ≈33 GB，差值 ≈19 GB；256K × 64 KB = 16 GB，与实测同量级。
    /// KV 的真实系数取决于层数/头维度/量化档位，模型之间差异很大 —— 但本功能是
    /// warning-only，**取一个偏保守（宁可高估）的常数即可**，不值得为此加载模型实测。
    static let kKVBytesPerToken: Double = 64 * 1024

    /// mfluxible 峰值常量表（GiB），主理人实测峰值。
    /// base 与 turbo 的权重规模不同：turbo 是蒸馏加速版，驻留更小。
    static let kMfluxPeakGiB: Double = 34
    static let kMfluxTurboPeakGiB: Double = 27

    /// sd.cpp 三件套测不到时的保守峰值（GiB）。
    ///
    /// 标定来源（本机实测，`ls -l` 逐个量的字节数，2026-12-10）：
    ///   扩散模型 qwen-image-2.1-UC-Q5_K_M.gguf   5,221,284,640
    ///   VAE      qwen_image_2.1_vae_bf16.safetensors   675,509,688
    ///   encoder  qwen3vl_8b_int8_convrot.safetensors 9,350,798,360
    ///   合计                                    15,247,592,688 B = 14.20 GiB
    /// 向上取整到 15 GiB。只用于「路径空 / 文件被移动」的 fail-open 场合 ——
    /// 正常路径下走三件套实测求和，比这个更准。
    /// 注意：sd.cpp **没有 KV cache**（扩散模型逐 step 出图，不维护上下文缓存），
    /// 所以峰值就是权重总量，套 LLM 的 KV 估算毫无意义。
    static let kAssumedSdCppPeakGiB: Double = 15

    /// 模型 key 是否为 turbo 档（按名字判断，mfluxible 没有查询接口）
    static func isTurboModel(_ key: String) -> Bool {
        key.lowercased().contains("turbo")
    }

    /// **即将启动**的那个引擎的预估峰值驻留（GiB）。
    ///
    /// 关键简化：**只估这一个**。已经在跑的引擎不需要估 —— 它的实际占用已经反映在
    /// `availableBytes()` 里了（可用内存就是扣掉它之后的余量）。少估一个引擎，
    /// 误差直接减半，而且不会低估。
    ///
    /// **不读任何全局量**（activeEngine / activeModelDirOverride 都不读），只从传入的
    /// slot 与 cfg 取值：预检会在「切换全局上下文」的窗口**之外**调用（它可能阻塞等
    /// 用户点弹窗，期间主线程也在读写那些全局量），所以这里必须与全局量无关，
    /// 否则会把另一个页签的模型目录算进来。
    static func estimatePeakGiB(_ s: EngineSlot, _ cfg: Config) -> Double {
        let giB = 1_073_741_824.0
        if s.engine == .mfluxible {
            return isTurboModel(cfg.mfluxible.model) ? kMfluxTurboPeakGiB : kMfluxPeakGiB
        }
        if s.engine == .mlx {
            // 包体积 + KV 估算。路径按 slot 自己的 modelDirOverride 推，与
            // MLXConfig.resolvedModelPath 同一规则（绝对路径优先，否则落到 mlx 模型库），
            // 但不走那个属性 —— 它内部读全局 mlxModelsDir。
            let dir: URL
            if !s.modelDirOverride.isEmpty {
                dir = URL(fileURLWithPath: s.modelDirOverride)
            } else {
                dir = homeURL().appendingPathComponent(".mlx-serve/models")
            }
            let model = cfg.mlx.model
            let packPath: String
            if model.isEmpty {
                packPath = ""
            } else if model.hasPrefix("/") {
                packPath = model
            } else {
                let p = dir.appendingPathComponent(model).path
                packPath = FileManager.default.fileExists(atPath: p) ? p : ""
            }
            let diskGiB = folderBytes(packPath) / giB
            let ctx = ctxTokens(cfg.mlx.ctxSize) ?? kAssumedCtxTokens
            let kvGiB = ctx * kKVBytesPerToken / giB
            return diskGiB + kvGiB
        }
        if s.engine == .sdcpp {
            // sd.cpp 一次只加载一套权重，且**没有 KV cache**：峰值 = 三件套实体的总量。
            // 三件套都是磁盘上可测的单个文件（不是目录，所以不能用 folderBytes）。
            //
            // 扩散模型路径取 slot 自己的 modelDirOverride —— EngineSlot 在 slot()
            // 的 image 分支里明确把 cfg.sdcpp.modelPath 放进这个字段（见那段注释），
            // 不读任何全局量（本函数顶部的纪律：预检可能阻塞等弹窗）。
            let diffusion = fileBytes(s.modelDirOverride)
            let vae  = fileBytes(cfg.sdcpp.vaePath)
            let llm  = fileBytes(cfg.sdcpp.llmPath)
            let total = diffusion + vae + llm
            // 测不到（路径空 / 文件被移走）时退回保守常量，**不要返回 0** ——
            // 返回 0 等于静默放过预检，正是本分支要消灭的失效形态。
            return total > 0 ? total / giB : kAssumedSdCppPeakGiB
        }
        // Splash 没有本地包体积可测（权重按需加载到 HF 缓存，路径不由本 App 决定），
        // 用与 mlx 同口径的 KV 估算兜底。宁可高估：漏掉警告的代价远大于多弹一次窗。
        // Splash 的上下文字段是 maxContext（默认 "auto" = 交给引擎决定）。
        let ctx = ctxTokens(cfg.maxContext == "auto" ? "" : cfg.maxContext) ?? kAssumedCtxTokens
        return ctx * kKVBytesPerToken / giB
    }

    // MARK: 纯判定（单测入口）

    /// 预检结论。
    enum Decision {
        /// 余量充足（或读不到可用内存），不弹窗
        case ok
        /// 余量不足，弹警告但不阻止。携带用于文案的数字。
        case warn(availableGiB: Double, estimatedGiB: Double, headroomGiB: Double)
    }

    /// 余量判定 —— **纯函数**，所有输入由调用方给，便于单测（不碰系统调用、不读配置）。
    ///
    /// `availableGiB` 传 nil 表示"读不到"，此时返回 .ok 而不是 .warn：
    /// 拿不到数据就弹窗，等于用一个假数字吓用户，比不弹更糟。
    static func decide(availableGiB: Double?, estimatedGiB: Double,
                       thresholdGiB: Double = kThresholdGiB) -> Decision {
        guard let avail = availableGiB else { return .ok }
        let headroom = avail - estimatedGiB
        return headroom < thresholdGiB
            ? .warn(availableGiB: avail, estimatedGiB: estimatedGiB, headroomGiB: headroom)
            : .ok
    }

    /// 决定是否给 mlx 注入 `--os-reserve-gib`，以及注入什么。
    ///
    /// **纯函数**，三个输入全部由调用方传入 —— 这样三分支可以脱离真实进程/真实
    /// 配置直接单测（见验收：用户显式设值不注入 / 没设+对侧 running 注入 / 没设+
    /// 对侧没 running 不注入）。
    ///
    /// 为什么注入点在这里（argv 层）而不是 `MLXConfig.serveArguments`：
    /// 注入条件是「另一个 slot 是否在跑」，那是**跨 slot 的运行期状态**；
    /// `MLXConfig` 是纯配置结构体，拿不到 Service 的运行状态，硬塞进去只能靠读全局量
    /// 间接推断，既脆又破坏了它的值语义。放在 `Service.start` 拼 argv 的地方，
    /// 另一个 slot 的真实状态就在手边，且 `serveArguments` 三处指纹得以**完全冻结**
    /// （那是连续多轮的回归基准）。
    static func osReserveArgs(engine: Engine,
                              userSetReserveGiB: String,
                              flagAvailable: Bool,
                              peerOccupied: Bool) -> [String] {
        // 只有 mlx 有这个旋钮；mfluxible/splash 传进去会让进程启动失败
        guard engine == .mlx else { return [] }
        // 用户显式设过值 → serveArguments 已经发过该 flag，这里绝不覆盖。
        // 尊重用户配置优先于自动策略（用户可能刻意设 0 关掉保留）。
        guard userSetReserveGiB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        // 引擎不认识这个 flag 时注入 = 启动直接失败，宁可不注入退回引擎默认
        // （引擎默认是 1/8 RAM、封顶 8 GB）。
        guard flagAvailable else { return [] }
        // 单引擎运行时不注入：引擎默认的 1/8 RAM 封顶已经够用，多留 20 GB 只会
        // 白白压缩它自己的 KV/权重预算。
        guard peerOccupied else { return [] }
        return ["--os-reserve-gib", kAutoOsReserveGiB]
    }

    /// 警告文案。数字标"预估"，并给出用户可执行的下一步（而不是只说"内存不够"）。
    static func warningText(slot: EngineSlot, engineName: String, modelName: String,
                            availableGiB: Double, estimatedGiB: Double,
                            headroomGiB: Double, peerName: String) -> String {
        let fmt = { (v: Double) in String(format: "%.1f", v) }
        return """
        启动第二个引擎前请注意内存余量：

        当前可用        \(fmt(availableGiB)) GB
        \(engineName) 预估峰值  \(fmt(estimatedGiB)) GB（估算，非实测）
        预计剩余        \(fmt(headroomGiB)) GB

        已低于 \(Int(kThresholdGiB)) GB 的安全余量，同时跑 \(peerName) 与本引擎可能触发 swap，\
        推理速度会显著下降。

        模型：\(modelName)

        这只是提醒、不是硬性拦截：选「仍然启动」即可照常启动。若想降低风险：
        · 先停掉 \(peerName) 再启动本引擎
        · 调小 Context（KV cache 与上下文长度成正比）
        · 换用量化更激进的模型包
        """
    }

    /// 预检编排：采样 → 判定 → 需要时回主线程弹窗。
    ///
    /// **必须在后台队列调用**（folderBytes 要遍历几十上百 GB 的模型目录，是慢 I/O），
    /// 弹窗部分自行派发回主线程（NSAlert 不能在工作队列上 runModal）。
    /// 返回 true 表示可以继续启动，false 表示用户选择了取消。
    ///
    /// `peerOccupied`：另一个 slot 是否已在运行**或即将运行**。单引擎启动时为 false，
    /// 预检整个跳过（不弹窗、也不注入 os-reserve-gib）。
    /// GUI 下的预检决策：余量够就直接放行，不够就弹 NSAlert 让用户选「仍然启动 / 取消」。
    ///
    /// 所有数值（availableGiB / estimatedGiB / headroomGiB）由调用方算好传入 ——
    /// 本函数只负责"判定 + 弹窗"，**不写日志**：日志行由 Service.start 在引擎日志
    /// 截断之后统一落盘，否则会被抹掉（见 Service.runMemoryPrecheck）。
    ///
    /// 返回 true = 继续启动，false = 用户取消。
    static func decideProceed(cfg: Config, slot: EngineSlot, peerName: String,
                              availableGiB: Double, estimatedGiB: Double,
                              headroomGiB: Double) -> Bool {
        switch decide(availableGiB: availableGiB, estimatedGiB: estimatedGiB) {
        case .ok:
            return true
        case .warn:
            // 主线程调用会死锁：下面要等主线程弹窗，而信号量把调用方阻塞住了。
            // 直接放行（不弹窗）—— 宁可少一次警告，也不能把 App 卡死。
            if Thread.isMainThread { return true }
            let text = warningText(slot: slot, engineName: slot.engine.displayName,
                                   modelName: slot.model(in: cfg),
                                   availableGiB: availableGiB, estimatedGiB: estimatedGiB,
                                   headroomGiB: headroomGiB, peerName: peerName)
            // NSAlert 必须在主线程；用信号量等用户选择，期间占住的是启动那一个
            // 后台队列，不影响菜单栏轮询（那在主线程且只读缓存）。
            var proceed = true
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = "内存余量偏低（预估）"
                a.informativeText = text
                a.alertStyle = .warning
                a.addButton(withTitle: "仍然启动")
                a.addButton(withTitle: "取消")
                NSApp.activate(ignoringOtherApps: true)
                proceed = (a.runModal() == .alertFirstButtonReturn)
                sem.signal()
            }
            sem.wait()
            return proceed
        }
    }
}

// MARK: - 菜单状态机（纯函数，可单独验证）

/// 一次探测的快照。四个布尔量决定了整个菜单的可用性。
struct Snapshot {
    var served = false    // HTTP /status 有响应
    var owned = false     // pid 文件有效且进程存活（本 App 托管）
    var paused = false    // 托管进程处于 SIGSTOP 冻结
    var starting = false  // 刚刚下发过启动命令的短暂过渡态
    var stopping = false  // 后台优雅停机中（SIGTERM 已发，等引擎落盘退出）

    /// 端口在响应，但不是我们管的（例如手工在终端跑的 splash）
    var isExternal: Bool { served && !owned }
    /// 真正在提供服务
    var isRunning: Bool { served && !paused }
    /// 进程已起、HTTP 还没就绪（Splash 加载模型约 12s）
    var isLoading: Bool { owned && !served && !paused }
}

/// 菜单项可用性规则。写成纯函数，便于 `--states` 打印全量真值表核对。
struct MenuPolicy {
    let s: Snapshot

    /// 启动（暂停态下语义为"继续"）
    /// 关键：端口已被占用（served）时一律不可启动，否则会 spawn 第二个进程、
    /// 绑定 8000 失败，pid 文件却被新 pid 覆盖，造成"显示托管中、实际是死的"错乱。
    var canStart: Bool { !s.starting && !s.stopping && !s.served && (!s.owned || s.paused) }

    /// 暂停：只有真正在跑的托管进程才能暂停
    var canPause: Bool { s.owned && s.isRunning && !s.starting && !s.stopping }

    /// 停止：有托管进程，或端口被外部进程占用（此时"停止"即清掉外部进程）。
    /// 停机中置灰：落盘窗口（最长 46s）内重复下发启停会打断 SSD 缓存写入。
    var canStop: Bool { (s.owned || s.isExternal) && !s.starting && !s.stopping }

    /// 重启：同停止。外部进程时等价于"接管后重启"
    var canRestart: Bool { (s.owned || s.isExternal) && !s.starting && !s.stopping }

    /// 接管：仅在外部进程占用端口时显示
    var canTakeOver: Bool { s.isExternal && !s.starting && !s.stopping }

    /// 打开 Web UI
    var canOpenUI: Bool { s.isRunning }
}

// MARK: - App 委托

/// 单个页签的运行期状态。
///
/// 双引擎并行后，「探测结果」与「App 自己的过渡态」都必须**按页签各存一份**：
/// Chat 正在加载模型时 Image 可能已经在跑，共用一个 `starting` 会让 Image 的
/// 启停按钮跟着一起置灰（用户看到的就是"明明停着的引擎点不动"）。
///
/// 只在主线程读写（与原来的 starting/stopping 同一纪律），后台探测的结果
/// 统一在 `refresh()` 里派发回主线程后才写入。
struct TabState {
    /// 最近一次探测结果
    var status = Status()
    /// 刚刚下发过启动命令的短暂过渡态
    var starting = false
    /// 后台优雅停机中（SIGTERM 已发，等引擎落盘退出）。
    /// 停机窗口内该页签显示"正在停止…"并置灰启停，避免重复下发打断落盘。
    var stopping = false
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {

    var statusItem: NSStatusItem!
    var cfg = Config.load()
    /// 两个页签各自的运行期状态。**双引擎并行的核心状态容器** ——
    /// 菜单可用性、状态行、KPI 全部从这里按页签取，不再读单份全局状态。
    var tabState: [Tab: TabState] = [.chat: TabState(), .image: TabState()]
    /// 模型清单缓存（见 installedModels）。缓存**带分区的条目**：mlx 的图像/文本分组
    /// 只能来自同一次 `mlx-serve list`，若只缓存名字就得再跑一次进程（或丢掉分组信息）。
    /// **按引擎分键**：双页签下一次 `buildMenu()` 要构建 Chat 与 Image 两份清单，
    /// 单份缓存会被来回冲掉、每次重建都重 spawn 探测进程。
    private var modelListCache: [Engine: (at: Date, list: [ModelEntry])] = [:]
    var timer: Timer?

    // MARK: 按页签取状态

    /// 指定页签的状态（缺失时退回空 Status，绝不强解包）
    func status(of tab: Tab) -> Status { tabState[tab]?.status ?? Status() }
    func isStarting(_ tab: Tab) -> Bool { tabState[tab]?.starting ?? false }
    func isStopping(_ tab: Tab) -> Bool { tabState[tab]?.stopping ?? false }

    /// 当前激活页签的状态。菜单栏标题与图标只看这一侧（设计文档 §3.3：
    /// 两侧都显示会太长），菜单内的状态区则两侧都显示。
    ///
    /// 读**全局 `activeTab`** 而不是 `cfg.activeTab`：菜单构建时要临时把上下文
    /// 切到某一侧（见 `withTab`），这三个别名跟着切，于是 `stateLabel` /
    /// `speedLineText` / `ttftLineText` / `stateDotColor` / `menuBarIcon`
    /// 这些既有函数一行都不用改就能按页签取状态。
    var st: Status { status(of: activeTab) }
    /// 兼容既有语义的便捷访问：激活页签是否处于启动/停机过渡态
    var starting: Bool { isStarting(activeTab) }
    var stopping: Bool { isStopping(activeTab) }
    /// 任一页签处于停机过渡态。退出确认用它判断"SIGTERM 是否已发出"：
    /// 只要有任意一侧在落盘，就直接 terminate 而不必再等一轮。
    var anyStopping: Bool { Tab.allCases.contains { isStopping($0) } }

    /// 指定页签的 slot（配置可能已被菜单改动，所以每次现算）
    func slotFor(_ tab: Tab) -> EngineSlot { slot(cfg, tab) }

    /// 指定页签的可用性快照 + 策略。**每页签各算一份**，这是"Chat 停着不影响
    /// Image 启停"的落点：原来全菜单共用一份 Snapshot，两个页签会互相牵连。
    func snapshot(for tab: Tab) -> Snapshot {
        let s = slotFor(tab)
        return Snapshot(served: status(of: tab).up,
                        owned: Service.managed(s),
                        paused: Service.paused(s),
                        starting: isStarting(tab),
                        stopping: isStopping(tab))
    }

    func policy(for tab: Tab) -> MenuPolicy { MenuPolicy(s: snapshot(for: tab)) }

    /// 在**指定页签的上下文**里构建一段菜单，返回后恢复全局量。
    ///
    /// 为什么可以安全地切全局量（批次 1 的 `withSlotContext` 却警告过线程纪律）：
    /// 菜单构建**只在主线程、同步**发生，而 `tick()` 同样只在主线程跑 —— 两者不可能
    /// 交错；后台线程只做 `Service.status(_:)`，那已是纯 slot 实现、不读全局量。
    /// 所以这里的切换窗口内没有任何并发读者。
    ///
    /// 收益是决定性的：`modelItems()` / `currentModel` / 三套 `*SettingsItems()` /
    /// `engineModelsDir` / `engineLogErrPath` / `baseURL` 全部读全局量，
    /// 切上下文就能让它们逐个页签给出正确结果，无需把这些函数全部参数化重写。
    private func withTab<T>(_ tab: Tab, _ body: () -> T) -> T {
        let savedTab = activeTab
        let savedEngine = activeEngine
        let savedPort = activePort
        let savedDir = activeModelDirOverride
        let savedMirror = cfg.engine
        applyTab(cfg, tab)
        defer {
            activeTab = savedTab
            activeEngine = savedEngine
            activePort = savedPort
            activeModelDirOverride = savedDir
            cfg.syncLegacyEngine(savedMirror)
        }
        return body()
    }

    /// 过渡态写入。**必须按页签写**：Chat 在加载模型时把全局 starting 置真，
    /// 会让 Image 的启停按钮一起置灰 —— 那正是单份状态在双引擎下的错法。
    func setStarting(_ tab: Tab, _ v: Bool) { tabState[tab]?.starting = v }
    func setStopping(_ tab: Tab, _ v: Bool) { tabState[tab]?.stopping = v }

    /// 从菜单项取它归属的页签。
    ///
    /// **为什么不用 `sender.parent` 往上找**：`NSMenuItem.parent` 只在菜单真正挂到
    /// 状态栏并展开时才有值，离线构建的菜单（`--dump-menu` 走的就是这条路）里恒为 nil；
    /// 而 Swift 的 `NSMenu` 又没暴露 `supermenu`，从嵌套两层的 Settings 项也爬不上去。
    /// 所以启停类动作改用**成对 selector**（`startChatService` / `startImageService`），
    /// 页签在编译期就确定，运行时零猜测。
    ///
    /// 这个入口留给没有 sender 的路径（快捷键、`validateMenuItem` 兜底）：
    /// 此时激活页签是唯一合理的解释。
    func tabOf(_ sender: Any?) -> Tab {
        if let raw = (sender as? NSMenuItem)?.representedObject as? String,
           let t = Tab(rawValue: raw) { return t }
        return cfg.activeTab
    }

    /// 某个 Settings 参数属于哪个页签。
    ///
    /// 判据是**tag 区间**，而且是现成的：`pickValue` 本来就按 tag 精确分发到
    /// `cfg.mfluxible.*` 或 `cfg.mlx.*`/splash 平铺字段，所以 tag 已经唯一决定了归属，
    /// 不需要再往菜单项上盖一层页签标记（那会与 model 项复用 `representedObject` 冲突）。
    /// mfluxible 专属 tag 恰好是连续的 105…112（kTagMfluxModel…kTagMfluxWiredLimit）；
    /// 113/114/115 虽名字带 Mlx，却是 **mlx 引擎**的图像分区参数，属 Chat 页签。
    func tabForTag(_ tag: Int) -> Tab {
        // mfluxible 专属 tag 恰好是连续的 105…112（kTagMfluxModel…kTagMfluxWiredLimit）；
        // sd.cpp 是连续的 141…160（kTagSdCppPort…kTagSdCppVaeTiling），
        // 图像引擎单选是 193/194。**这三段都必须归到 .image** —— 否则用户改一个
        // sd.cpp 参数，askRestart 会去提示"重启 Chat 服务"，点了就把 67 GB 的
        // Qwen4 重启一遍，而真正该重启的 sd-server 纹丝不动。
        if (kTagMfluxModel...kTagMfluxWiredLimit).contains(tag) { return .image }
        if (kTagSdCppPort...kTagSdCppVaeTiling).contains(tag) { return .image }
        if tag == kTagImageEngineMflux || tag == kTagImageEngineSdcpp { return .image }
        return .chat
    }

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // `.accessory` = 只在菜单栏驻留，不进 Dock、不进 Cmd+Tab。
        // 与 Info.plist 的 LSUIElement=true 保持一致（两者必须同向，否则以代码为准会出现
        // "改了 plist 却不生效"的困惑）。本项目自首个提交起就是这个形态。
        NSApp.setActivationPolicy(.accessory)
        // 先做老 pidfile 迁移：升级前正在跑的引擎记在 `splash-mlx.pid` 里，
        // 新代码只认按页签分开的两个文件。不在任何探测之前迁完，那个进程就会被
        // 当成"未托管"，菜单显示已停止、端口却被占着 —— 用户再启一个必然撞车。
        Service.migrateLegacyPidFile()
        // 首次迁移（模型参数档）：把用户**当前正在用**的这组参数认领到当前模型名下。
        // 必须在 applyConfig / 任何 start 之前完成并落盘 —— 否则用户第一次切模型时
        // 这组参数就被清空了，切回来会错配（见 Config.adoptCurrentModelProfileIfNeeded）。
        // 幂等：profiles 里已有该模型时什么都不做，不覆盖手写的 profile。
        if cfg.adoptCurrentModelProfileIfNeeded() {
            cfg.save()
            print("[Splash-MLX] model profile: adopted current params for \(cfg.model)")
        }
        applyConfig(cfg)          // 必须在任何 Service 探测之前，否则会探到默认端口

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        rebuildMenu()
        refresh()

        // 自动启动只作用于**当前激活页签**：这是单引擎时代就有的语义，
        // 开机时拉起用户上次在用的那一侧。要不要开机同时拉起两个引擎是另一个产品决策，
        // 不在这批改动范围内（且两个都自动起会一次性吃掉几十 GB 内存，风险更高）。
        let bootTab = cfg.activeTab
        let bootSlot = slotFor(bootTab)
        if cfg.autoStartOnLaunch && !Service.managed(bootSlot) && !Service.status(bootSlot).up {
            setStarting(bootTab, true)
            let cfgNow = cfg
            DispatchQueue.global().async { [weak self] in
                _ = Service.start(cfg: cfgNow, bootSlot)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    self?.setStarting(bootTab, false)
                    self?.refresh()
                }
            }
            rebuildMenu()
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func applicationWillTerminate(_ aNotification: Notification) { timer?.invalidate() }

    /// 状态探测放到后台：curl 最长可能阻塞 2 秒，放主线程会让菜单卡顿
    private var lastPollAt = Date.distantPast
    /// 引擎 CPU 基线**按页签各存一份**：两个进程的 CPU 时间互不相干，
    /// 共用一份会让 Chat 的采样被 Image 的采样冲掉，忙判定直接失灵。
    private var lastEngineCPU: [Tab: (at: Date, nanos: UInt64)] = [:]
    /// 最近一次检测到引擎在忙的时刻。菜单栏的速度显示靠它决定何时隐藏 ——
    /// 两个引擎统一走这个规则。
    private var lastBusyAt = Date.distantPast
    /// 上一次写进按钮标题的文字，用来跳过无变化的重复写入
    private var lastButtonText = ""

    /// 定时器每秒调一次，但**不是每次都真去请求**：
    /// 引擎忙（正在生成）时保持 1 秒高频；空闲时降到 5 秒一次。
    ///
    /// 忙闲判断用引擎进程的 CPU 时间 —— 纯系统调用，比"发个请求看看"便宜几个数量级，
    /// 所以可以每秒做。这样既不会漏掉生成的开始（最多迟 1 秒），
    /// 又能在占绝大多数的空闲时间里把请求量砍到 1/5。
    private func tick() {
        let now = Date()
        let busy = engineBusy(now: now)
        if busy { lastBusyAt = now }
        // 按钮标题每秒都重算一次：空闲时轮询降到 5 秒，若只靠 refresh() 更新，
        // "忙完 2 秒隐藏"会被拖成最多 5 秒才生效。只改标题，代价可忽略。
        applyStatusButton()
        // 热状态自带 5 秒节流与"已在飞就跳过"，所以每秒调一次也不会堆叠子进程
        Thermal.tick()
        // 图像引擎的本机模型清单同理：探测要 spawn python，只能在后台做，
        // 自带 60 秒节流 + 防堆叠；主线程的 installedModels 只读它的缓存。
        // 双页签下 Image 是**并列常驻**的（不再是"切过去才有"），所以只要它的清单
        // 可能被用到就持续预热 —— 否则用户第一次展开 Image ▸ 会看到空清单。
        MfluxibleModels.tick()
        // 展开中的菜单要实时反映新温度，不能等 refresh()（空闲时 5 秒一次）
        updateThermalMenuItem()
        // 空闲轮询从 5 秒收紧到 1 秒（与 tick 同频）。
        // 根因：Splash 推理全在 GPU 上，生成期间进程 CPU 几乎不涨（实测 0.1%），
        // 所以 engineBusy 的 CPU 快路径对它失效，忙判定只能依赖缓存里的 reqRunning；
        // 而缓存只由 refresh() 更新。空闲 5 秒才 refresh() 一次 → 请求开始后平均要
        // 等 2.5 秒（最坏 5 秒）缓存才刷新、读到 reqRunning=1，速度才露出 —— 这正是
        // 「API 已在流式输出、菜单栏却过 2-3 秒才显示速度」的滞后来源。
        // 收紧到 1 秒后最多迟 1 秒。代价：空闲时每秒 1 次 loopback HTTP（微秒级）
        // + 1 次 pid 检查，可忽略；且 tick 本就每秒醒一次，并未增加唤醒频率。
        let idleInterval: TimeInterval = 1.0
        let interval: TimeInterval = busy ? 1.0 : idleInterval
        guard now.timeIntervalSince(lastPollAt) >= interval else { return }
        lastPollAt = now
        refresh()
    }

    /// 引擎进程 CPU 占用是否明显（阈值 25% 单核）。空闲时它的 CPU 时间几乎不涨。
    ///
    /// **两个 slot 都要看**：轮询频率是全局的（一个 timer 决定多久探一次），
    /// 若只看激活页签，另一侧正在生成时会被降频到 5 秒一探，它的状态行与
    /// `--status` 输出就会明显滞后。CPU 采样是纯系统调用（不联网、不起进程），
    /// 每 slot 一次，每秒都做也几乎免费。
    private func engineBusy(now: Date) -> Bool {
        var busy = false
        for tab in Tab.allCases {
            if slotBusy(tab, slotFor(tab), now: now) { busy = true }
        }
        return busy
    }

    /// 「这一侧正在产出」的判定：有在飞请求，**或**刚拿到 2 秒内的新速率。
    ///
    /// 后一条对 vMLX 是必需的：它的 GPU 在算时进程 CPU 只有 0.02 核
    /// （实测 1500 token / 14.9s 生成期间 6 次采样全部 0.02，用的是与
    /// `cpuNanos(of:)` 同一系统调用），远低于 0.25 的 CPU 阈值；而 `reqRunning`
    /// 只在轮询恰好撞上生成时才为 1。若短请求整个落在两次轮询之间，
    /// `lastBusyAt` 永不更新 → 菜单栏 `recentlyBusy` 为 false → 即使 tps 有值
    /// 也不显示，等于回到「vmlx 看不到速度」的原始症状。
    ///
    /// 阈值 2 秒与 `Status.tpsStaleSeconds` 的语义、菜单栏 `recentlyBusy`
    /// （见 applyStatusButton）以及 `Service.kMLXRateMaxAge` 三者对齐。
    /// 这里写字面量而不是引用 `kMLXRateMaxAge`：那个常量是 `Service` 内的
    /// `private static`，AppDelegate 访问不到；而 `recentlyBusy` 本来就是并列的
    /// 字面量 2.0，改动时请三处一起看。
    private func statusBusy(_ st: Status) -> Bool {
        if st.reqRunning > 0 { return true }
        // tpsStaleSeconds >= 0 表示这是「上次实测值」而非本窗口新鲜值；
        // 只要它还在 2 秒窗口内，就说明刚刚确实有产出。
        // Splash 的 tpsStaleSeconds 恒为 -1（它的值不会归零、也不需要标年龄），
        // 所以 `>= 0` 不成立 → 对 Splash 行为完全不变。
        // MLX 分支会设 stale，因此也会被判忙 —— 有意为之：它本就该被更快轮询。
        return st.tps > 0 && st.tpsStaleSeconds >= 0 && st.tpsStaleSeconds <= 2.0
    }

    /// 单个 slot 的忙判定。CPU 基线按页签各存一份（两个进程的 CPU 时间互不相干）。
    private func slotBusy(_ tab: Tab, _ s: EngineSlot, now: Date) -> Bool {
        guard Service.pidBelongsToSlot(s),
              let pid = Service.recordedPID(s), Service.isAlive(pid), let nanos = cpuNanos(of: pid) else {
            lastEngineCPU[tab] = nil
            return statusBusy(status(of: tab))
        }
        guard let p = lastEngineCPU[tab] else {
            lastEngineCPU[tab] = (now, nanos)      // 第一次只记基线
            return statusBusy(status(of: tab))
        }
        let dCPU = Double(nanos >= p.nanos ? nanos - p.nanos : 0) / 1e9
        let dt = now.timeIntervalSince(p.at)
        lastEngineCPU[tab] = (now, nanos)
        if dt > 0, dCPU / dt > 0.25 { return true }
        return statusBusy(status(of: tab))
    }

    /// 探测两个 slot 的状态。
    ///
    /// **主线程纪律**（批次 1 写在 `withSlotContext` 上的那条，这里正是它的应用场景）：
    /// 两次探测都在后台队列上**串行**做完，只把两个 `Status` 结果派发回主线程渲染。
    /// `Service.status(_:)` 已是纯 slot 实现（不读写全局量），所以后台探测期间
    /// 主线程渲染菜单不会读到半切换的上下文。
    ///
    /// 没在跑的 slot 也要探：菜单要如实显示它的 stopped，而不是留着上一次的旧值。
    /// 开销 = 每 slot 一次本机 loopback HTTP（超时 2s）+ 一次 pid 存活检查，
    /// 空闲时 5 秒节流下完全可接受。
    func refresh() {
        // 两个 slot 在主线程就取好值再进后台：后台期间用户若切页签/改端口，
        // 探测目标也不该跟着漂（与批次 1 启停路径同一纪律）。
        let cfgNow = cfg
        let sChat = slot(cfgNow, .chat)
        let sImage = slot(cfgNow, .image)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stC = Service.status(sChat)
            let stI = Service.status(sImage)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.tabState[.chat]?.status = stC
                self.tabState[.image]?.status = stI
                self.updateOpenMenuValues()   // 已展开的菜单是旧对象，必须原地改
                self.rebuildMenu()
            }
        }
    }

    // MARK: 菜单

    /// 把构建好的菜单挂到状态栏
    func rebuildMenu() {
        // 同 applyStatusButton：statusItem 是 IUO，CLI/测试构造的 AppDelegate 可能没有它。
        // 各动作入口都会调 rebuildMenu，缺这道 guard 会在非 GUI 路径解包 nil 崩溃。
        guard let statusItem = statusItem else { return }
        statusItem.menu = buildMenu()
        applyStatusButton()
    }

    /// 纯构建：不碰 statusItem，便于 CLI 里单独 dump 校验
    func buildMenu() -> NSMenu {
        let menu = NSMenu()
        // 必须关掉自动启用！NSMenu.autoenablesItems 默认 true，AppKit 会忽略我们
        // 手写的 isEnabled，改按"target 是否响应 action"判定；而本类实现了全部
        // 四个 action，于是启动/暂停/停止/重启会永远点亮（已实测复现）。
        menu.autoenablesItems = false
        menu.delegate = self

        // ── 状态区：两行，各自带色点，同时反映两侧（设计文档 §3.3 / §9）
        // 探测结果是 refresh() 在后台队列上按 slot 取好、派发回主线程的 tabState，
        // 所以这里只读缓存，不在主线程做任何网络探测。
        for tab in Tab.allCases {
            menu.addItem(richInfo(stateAttributedLine(for: tab)))
        }
        // KPI 行只报**当前激活页签**：两侧都铺出来菜单会长到 8 行以上，
        // 而 tok/s、TTFT 这类瞬时指标本来就只对"你正在看的那一侧"有意义。
        // 用全局 activeTab（而非 cfg.activeTab）：speedLineText()/ttftLineText() 读的是
        // 别名 st，而 st 跟随全局 activeTab —— 两者必须同源，否则可能拿 Image 的
        // isRunning 去决定要不要显示 Chat 的 tok/s。
        if snapshot(for: activeTab).isRunning {
            let it = disabled(kpiSpeedLine())
            it.representedObject = kKpiSpeed      // 供 updateOpenMenuValues 原地更新
            menu.addItem(it)
            if let t = kpiTtftLine() {
                let ttft = disabled(t)
                ttft.representedObject = kKpiTtft
                menu.addItem(ttft)
            }
        }
        // 热状态是**机器级**指标，不依赖服务是否在跑，所以始终显示。
        // 实测 macmon 单次采样 251–352ms，绝不能在主线程调 —— Thermal.tick()
        // 在后台采样并缓存，这里只读缓存（零成本）。
        let th = richInfo(Thermal.menuAttributedLine())
        th.representedObject = kKpiThermal
        menu.addItem(th)
        // 没装 macmon 时给一行**可点击**的安装指引，而不是静默降级 ——
        // 否则用户只看到 "thermal: nominal"，不知道还能有真实温度、也不知道怎么开。
        // installHintLine 内部区分"探测未完成"与"确实没装"，不会在第一秒误报。
        if let hint = Thermal.installHintLine {
            let install = NSMenuItem(title: "  ↳ 装 macmon 看真实温度：\(hint)",
                                     action: #selector(showMacmonInstallGuide), keyEquivalent: "")
            install.target = self
            install.tag = kInfoTag        // 仍是信息行，但可点，所以不打 isEnabled=false
            install.attributedTitle = NSAttributedString(string: install.title, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.linkColor])
            menu.addItem(install)
        }
        // 版本漂移告警：任一侧 running ≠ installed 都提示（哪一侧写清楚）
        for tab in Tab.allCases {
            let s = slotFor(tab)
            if let r = Service.runningVersion(s), let i = Service.installedVersion(s), r != i {
                menu.addItem(disabled("⚠️ \(tab.displayName): running \(r) ≠ installed \(i) — restart to switch"))
            }
        }
        // 外部进程占端口 / 过渡态：按页签分别提示，不再混成一行
        for tab in Tab.allCases {
            let snap = snapshot(for: tab)
            let label = tab.displayName
            if snap.isExternal {
                menu.addItem(disabled("⚠️ \(label): port held by an external process, not managed by Splash-MLX"))
            }
            if isStarting(tab) { menu.addItem(disabled("⏳ \(label): loading model…")) }
            if isStopping(tab) {
                // 两个图像引擎（mfluxible / sdcpp）都没有 SSD 落盘窗口，
                // 停机文案不套用 LLM 的说法。穷举 switch 而非 `== .mfluxible`
                // 否定式判据：后者会让后加的 sdcpp 静默落穿到 LLM 文案。
                let detail: String
                switch slotFor(tab).engine {
                case .mfluxible, .sdcpp:  detail = "stopping…"
                case .splash, .mlx, .vmlx: detail = "stopping… flushing SSD cache"
                }
                menu.addItem(disabled("⏳ \(label): \(detail)"))
            }
        }
        menu.addItem(.separator())

        // ── 两个页签并列（设计文档 §9 定稿的方案 B）。
        // 并列而不是"切页签再看"：双引擎并行的价值就在于同时监控两侧，
        // 切换式会让用户看不到另一个引擎的状态。
        menu.addItem(buildChatSubmenu())
        menu.addItem(buildImageSubmenu())
        menu.addItem(.separator())

        // ── 偏好与关于：开关 + 关于收进一个子菜单（原来平铺占 3 行）
        let showName = NSMenuItem(title: "Show model name in menu bar", action: #selector(toggleModelName), keyEquivalent: "")
        showName.target = self
        showName.state = cfg.showModelName ? .on : .off

        let showSpeed = NSMenuItem(title: "Show speed in menu bar", action: #selector(toggleShowSpeed), keyEquivalent: "")
        showSpeed.target = self
        showSpeed.state = cfg.showSpeed ? .on : .off

        let login = NSMenuItem(title: "Start at login", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = cfg.loginItem ? .on : .off

        let about = NSMenuItem(title: "About Splash-MLX", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(submenuItem("Preferences & About", items: [showName, showSpeed, login, .separator(), about]))
        menu.addItem(.separator())

        // 文案明确说停两个：双引擎并行后，只停激活那侧会把另一个留成孤儿
        let quit = NSMenuItem(title: "Quit Splash-MLX (stops both services)",
                              action: #selector(confirmQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    /// `Chat ▸` 子菜单：引擎选择（仅 Splash / MLX Serve）+ 模型 + 启停 + Settings + Open。
    ///
    /// 整段在 `withTab(.chat)` 里构建：这样 `engineItems()`、`modelItems()`、
    /// `currentModel`、`splashSettingsItems()`/`mlxSettingsItems()`、`baseURL`、
    /// `engineModelsDir` 等既有函数读到的全局量都指向 Chat，无需逐个参数化。
    private func buildChatSubmenu() -> NSMenuItem {
        let items = withTab(.chat) { () -> [NSMenuItem] in
            let policy = self.policy(for: .chat)
            let snap = self.snapshot(for: .chat)
            var out: [NSMenuItem] = []

            // 引擎：只列 Chat 侧合法的 Splash / MLX Serve。
            // mfluxible 归 Image 页签独占，在这里出现会是个永远起不来的选项
            // （chatEngine 不接受 .mfluxible，slot() 只会把它兜底成 mlx）。
            out.append(submenuItem("Engine  ·  \(cfg.chatEngine == .mfluxible ? Engine.mlx.displayName : cfg.chatEngine.displayName)",
                                   items: engineItems()))
            out.append(submenuItem("Model  ·  \(modelShortName())", items: modelItems(tab: .chat)))

            out += lifecycleItems(tab: .chat, policy: policy, snap: snap)

            // Settings：按 chatEngine 分发（三套 *SettingsItems 函数体一字未动）。
            // 渐进式披露按**本 slot** 的 running 独立判断 —— Chat 没起就不展开，
            // 但这不影响 Image 侧（它有自己的 Settings 入口与自己的判据）。
            if snap.isRunning {
                var settingsItems: [NSMenuItem] = []
                // 探测失败时在这里统一说一次，而不是在 8 个子菜单里各说一遍。
                // 此时所有参数都保持可选（fail open），提示只是让用户知道"没探测到引擎"。
                if !Service.flagsProbed {
                    settingsItems.append(disabled("Could not query the engine — options left enabled"))
                    settingsItems.append(.separator())
                }
                switch cfg.chatEngine {
                case .splash:    settingsItems += splashSettingsItems()
                case .mlx:       settingsItems += mlxSettingsItems()
                case .mfluxible: settingsItems += mlxSettingsItems()   // 兜底：Chat 不会是图像引擎
                case .vmlx:      settingsItems += vmlxSettingsItems()
                case .sdcpp:     settingsItems += mlxSettingsItems()   // 兜底：Chat 不会是图像引擎
                }
                out.append(submenuItem("Settings", items: settingsItems))
            }
            out.append(openSubmenu(tab: .chat, policy: policy))
            return out
        }
        let chatMenu = NSMenu()
        chatMenu.title = kMenuTabChat      // 识别用，见 tabForMenu
        chatMenu.autoenablesItems = false
        chatMenu.delegate = self
        for it in items { chatMenu.addItem(it) }
        let mi = NSMenuItem(title: "Chat  ·  \(chatTitleSummary())", action: nil, keyEquivalent: "")
        mi.submenu = chatMenu
        return mi
    }

    /// `Image ▸` 子菜单：模型 + 启停 + Settings（恒 mfluxible）+ Open。
    /// 没有 Engine 子菜单 —— 生图必须走 mfluxible，没有第二个选项，
    /// 放一个只有一项、且不可改的子菜单纯属噪音。
    private func buildImageSubmenu() -> NSMenuItem {
        let items = withTab(.image) { () -> [NSMenuItem] in
            let policy = self.policy(for: .image)
            let snap = self.snapshot(for: .image)
            var out: [NSMenuItem] = []

            out.append(submenuItem("Model  ·  \(modelShortName())", items: modelItems(tab: .image)))
            out += lifecycleItems(tab: .image, policy: policy, snap: snap)

            // **图像引擎切换**单独一项，位置在 Settings 之前：它是「选哪个引擎」，
            // 不是「引擎的参数」，混进 Settings 会让人以为是 mfluxible 的某个开关。
            out.append(submenuItem("Image engine  ·  \(cfg.imageEngine.displayName)",
                                   items: imageEngineChoiceItems()))

            // Settings 按 imageEngine 分派：mfluxible 走原函数体（未改动），
            // sd.cpp 走新的 sdcppSettingsItems()。两者参数集合无交集，
            // 混列只会出现一堆对当前引擎无效的项。
            //
            // **sd.cpp 例外：不要求 isRunning**。mfluxible 的模型是内置表、停着也能在
            // Model 子菜单里改，Settings 只是运行期旋钮；但 sd.cpp 的三件套路径是
            // 用户手填的**必填项**，只在运行中才给入口等于「必须先 Start 才能配路径」，
            // 而缺组件时 Start 又会被 Service.start 拒绝 —— 死锁。
            // 顺带：sdcppSettingsItems() 顶部那行「⚠ Missing …」也只有这样就才可见。
            if snap.isRunning || cfg.imageEngine == .sdcpp {
                var settingsItems: [NSMenuItem] = []
                if !Service.flagsProbed {
                    settingsItems.append(disabled("Could not query the engine — options left enabled"))
                    settingsItems.append(.separator())
                }
                if cfg.imageEngine == .sdcpp {
                    settingsItems += sdcppSettingsItems()
                } else {
                    settingsItems += mfluxibleSettingsItems()
                }
                out.append(submenuItem("Settings", items: settingsItems))
            }
            out.append(openSubmenu(tab: .image, policy: policy))
            return out
        }
        let imageMenu = NSMenu()
        imageMenu.title = kMenuTabImage    // 识别用，见 tabForMenu
        imageMenu.autoenablesItems = false
        imageMenu.delegate = self
        for it in items { imageMenu.addItem(it) }
        let mi = NSMenuItem(title: "Image  ·  \(imageTitleSummary())", action: nil, keyEquivalent: "")
        mi.submenu = imageMenu
        return mi
    }


    /// 一个页签的启停四项 + 接管。可用性全部来自**该页签自己的** policy：
    /// Chat 停着不会让 Image 的 Start 置灰，反之亦然。
    ///
    /// selector 成对（`startChatService` / `startImageService`）：页签在编译期固定，
    /// 运行时不需要从 sender 反推 —— 反推在 `--dump-menu` 这类离线构建下根本拿不到
    /// （`NSMenuItem.parent` 只在真实展开的菜单层级里才有值）。
    private func lifecycleItems(tab: Tab, policy: MenuPolicy, snap: Snapshot) -> [NSMenuItem] {
        let isChat = (tab == .chat)
        let startSel  = isChat ? #selector(startChatService)   : #selector(startImageService)
        let pauseSel  = isChat ? #selector(pauseChatService)   : #selector(pauseImageService)
        let stopSel   = isChat ? #selector(stopChatService)    : #selector(stopImageService)
        let restartSel = isChat ? #selector(restartChatService) : #selector(restartImageService)
        let takeSel   = isChat ? #selector(takeOverChat)       : #selector(takeOverImage)

        var out: [NSMenuItem] = []
        // 启动：运行中 / 端口被占用时置灰；暂停时充当"继续"
        let startItem = NSMenuItem(title: snap.paused ? "▶  Resume" : "▶  Start",
                                   action: startSel, keyEquivalent: "")
        startItem.target = self
        startItem.isEnabled = policy.canStart
        out.append(startItem)

        // 暂停：仅"真正在跑的托管进程"可用；暂停中 / 启动中 / 已停止均置灰
        let pauseItem = NSMenuItem(title: "⏸  Pause", action: pauseSel, keyEquivalent: "")
        pauseItem.target = self
        pauseItem.isEnabled = policy.canPause
        out.append(pauseItem)

        // 停止：有托管进程或外部进程时可用；已停止置灰
        let stopItem = NSMenuItem(title: snap.isExternal ? "■  Stop (external)" : "■  Stop",
                                  action: stopSel, keyEquivalent: "")
        stopItem.target = self
        stopItem.isEnabled = policy.canStop
        out.append(stopItem)

        let restartItem = NSMenuItem(title: "⟳  Restart", action: restartSel, keyEquivalent: "")
        restartItem.target = self
        restartItem.isEnabled = policy.canRestart
        out.append(restartItem)

        // 端口被外部进程占用时，给一个显式接管入口
        if policy.canTakeOver {
            let take = NSMenuItem(title: "⇪  Take over as managed", action: takeSel, keyEquivalent: "")
            take.target = self
            out.append(take)
        }
        out.append(.separator())
        return out
    }

    /// 一个页签的 Open 子菜单。日志路径与模型目录都读全局量，所以必须在 `withTab` 内构建。
    private func openSubmenu(tab: Tab, policy: MenuPolicy) -> NSMenuItem {
        let isChat = (tab == .chat)
        let logsSel = isChat ? #selector(openChatLogs) : #selector(openImageLogs)
        let dirSel  = isChat ? #selector(openChatModelDir) : #selector(openImageModelDir)
        let uiSel   = isChat ? #selector(openChatWebUI) : #selector(openImageWebUI)
        let copySel = isChat ? #selector(copyChatBaseURL) : #selector(copyImageBaseURL)

        let openUI = NSMenuItem(title: "Open Web UI in browser", action: uiSel, keyEquivalent: "")
        openUI.target = self
        // noWebUI 是 Splash 的 --no-webui 字段；mfluxible 的 GET / harness 是内置的、
        // 没有关断口，不该被 Splash 的开关连带置灰
        openUI.isEnabled = policy.canOpenUI && (tab == .image || !cfg.noWebUI)
        let copyURL = NSMenuItem(title: "Copy API base URL", action: copySel, keyEquivalent: "")
        copyURL.target = self
        var items: [NSMenuItem] = [openUI, copyURL, .separator()]

        let logs = NSMenuItem(title: "View runtime log", action: logsSel, keyEquivalent: "")
        logs.target = self
        items.append(logs)
        let dir = NSMenuItem(title: "Open models folder", action: dirSel, keyEquivalent: "")
        dir.target = self
        items.append(dir)
        let cfgDir = NSMenuItem(title: "Open config folder", action: #selector(openConfigDir), keyEquivalent: "")
        cfgDir.target = self
        items.append(cfgDir)
        return submenuItem("Open", items: items)
    }

    /// 子菜单标题的状态摘要，让用户不展开也能一眼看到两侧各自的状态。
    /// 状态文字与状态行同源（`stateLabel(for:)`），避免两处各说一套。
    private func chatTitleSummary() -> String { stateLabel(for: .chat) }
    private func imageTitleSummary() -> String { stateLabel(for: .image) }

    // MARK: 菜单展开 → 同步激活页签

    /// menu → tab 的映射，抽成**纯函数**：它是"展开哪一侧就把菜单栏标题跟到哪一侧"
    /// 的唯一判据，单独成函数才能在隔离环境里直接断言（menuWillOpen 本身是运行时
    /// UI 回调，CLI 里触发不了）。
    ///
    /// 判据是**子菜单自带的哨兵 title**，不是对象身份比较。这一点很关键：
    /// `refresh()` 每 1–5 秒就 `rebuildMenu()` 换掉整棵菜单树，而 AppKit 对
    /// **已经展开**的菜单仍持有旧对象（见 updateOpenMenuValues 的注释）。
    /// 若用 `menu === chatMenuRef` 比较，refs 指向新树、展开中的却是旧树，
    /// 于是用户展开菜单 1–5 秒后 tabForMenu 就恒返回 nil —— 标题跟随静默失效。
    /// title 是实例上的**值**，新旧两棵树各自都带着正确的哨兵，跨重建依然成立。
    ///
    /// 返回 nil 表示"这不是页签子菜单"（根菜单、Settings/Open 等更深层子菜单）。
    func tabForMenu(_ menu: NSMenu) -> Tab? {
        switch menu.title {
        case kMenuTabChat:  return .chat
        case kMenuTabImage: return .image
        default:            return nil
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        // 只有顶层那两个页签子菜单才改激活页签；展开 Settings/Open 这类更深层
        // 子菜单不该把标题切走（用户可能正停在 Chat、只是点开 Image 的某个子项）。
        guard let tab = tabForMenu(menu) else { return }
        followTab(tab)
    }

    /// 让菜单栏标题跟随用户正在看/正在操作的页签。
    ///
    /// 并列式菜单里没有"切页签"这个动作项（§9 定稿菜单树也没有 tab 切换器），
    /// 而菜单栏标题只能显示一侧的模型名+速度（两侧都显示太长）。所以用两个触发点
    /// 共同维护 activeTab，语义都是"你面对哪一侧，标题就显示哪一侧"：
    ///   ① `menuWillOpen` —— 展开某侧子菜单时即时跟随（增强，体验更跟手）
    ///   ② 各动作入口调 `followTab` —— **兜底**。万一某些 macOS 版本对子菜单的
    ///      delegate 回调行为有差异，只要用户点了那侧的按钮，标题仍会跟过去。
    /// 两条路都走这一个函数，不会出现"一处改了 activeTab 另一处忘了同步镜像"。
    func followTab(_ tab: Tab) {
        guard cfg.activeTab != tab else { return }
        cfg.activeTab = tab
        // 落盘：老版 App 回滚时读到的 engine 镜像必须与激活页签自洽
        // （见 syncLegacyEngine 的说明）
        cfg.save()
        applyTab(cfg, tab)
        applyStatusButton()
    }

    /// 状态短标签（和版本号拼在同一行，所以不重复图标之外的信息）
    ///
    /// 引擎进程已死但 pidfile 还留着的判据。
    ///
    /// splash 是两层结构：wrapper(python server.server) + 引擎子进程(splash serve-native)。
    /// 子进程崩溃后 wrapper 可能仍在，pidfile 记的是 wrapper 的 pid，于是 Service.managed()
    /// 依旧为 true，但 HTTP 已经不通。此时若把"HTTP 不通 + managed"一律解释成 starting，
    /// 菜单就会永远卡在 `starting (waiting for model)`，用户根本看不出服务已经挂了
    /// （实测 2026-12-08：pid 79774 serve-native 已死，菜单仍报 waiting for model）。
    ///
    /// 唯一的例外是 App 自己正在启动流程中（isStarting）：首次加载要下权重 + 写量化缓存，
    /// 端口还没绑、/health 也不通，但那确实是在启动，不能误判成已挂。
    private func engineExited(for tab: Tab) -> Bool {
        !isStarting(tab) && !status(of: tab).up && Service.managed(slotFor(tab))
    }

    /// 参数化为「指定页签」：双引擎并行后菜单要同时显示两侧状态，而菜单栏图标
    /// 只看激活侧，两者都要这个函数，所以页签由调用方给。
    private func stateLabel(for tab: Tab) -> String {
        let s = slotFor(tab)
        let st = status(of: tab)
        if isStopping(tab) {
            switch s.engine {
            case .mfluxible, .sdcpp:   return "stopping…"
            case .splash, .mlx, .vmlx: return "stopping (flushing SSD cache…)"
            }
        }
        if Service.paused(s) { return "paused (frozen, memory still held)" }
        if st.up {
            // 图像引擎端口通了不等于能生成：/health 的 model_loaded 才是就绪判据。
            // 实测 uvicorn 在 lifespan 里 await engine.load()，端口是加载完才绑的，
            // 所以这一支通常只在"进程活着但模型被换掉/释放"时出现，仍如实报告。
            if s.engine == .mfluxible && !st.imageModelLoaded {
                return "loading model (quantizing…)"
            }
            return Service.managed(s) ? "running (managed)" : "running (external)"
        }
        // managed 只说明 pidfile 里的进程还活着，不等于服务可用；先排除"引擎已挂"。
        if engineExited(for: tab) { return "stopped (engine exited)" }
        if Service.managed(s) || isStarting(tab) {
            // 首次加载要下权重 + 写 q8 量化缓存（分钟级），期间端口根本还没绑上，
            // /health 不可达。文案必须说清"在加载、要等几分钟"，而不是套用 LLM 的秒级预期。
            // sd.cpp 是 C++ 同步加载实体权重文件，没有下载/量化步骤，但确实在加载权重。
            switch s.engine {
            case .mfluxible:           return "starting (loading model, may take minutes)"
            case .sdcpp:               return "starting (loading weights…)"
            case .splash, .mlx, .vmlx: return "starting (waiting for model)"
            }
        }
        return "stopped"
    }

    /// 状态圆点颜色。与菜单栏图标的三态配色同源（绿=在跑、琥珀=过渡、灰=停），
    /// 让图标与面板文字不会各说一套。
    private func stateDotColor(for tab: Tab) -> NSColor {
        if isStopping(tab) { return .systemOrange }
        if Service.paused(slotFor(tab)) { return .systemOrange }
        if status(of: tab).up { return .systemGreen }
        // 引擎已挂：不能因 pidfile 还在就涂琥珀色（那会让图标和文字各说一套）。
        if engineExited(for: tab) { return .tertiaryLabelColor }
        if Service.managed(slotFor(tab)) || isStarting(tab) { return .systemOrange }
        return .tertiaryLabelColor
    }

    /// 带富文本的信息行。菜单 `autoenablesItems = false`，所以 isEnabled=false 只是
    /// 「不可点」，不会强制把颜色改成系统灰 —— 自定义配色能保留。
    /// 打 kInfoTag 让 --dump-menu 与分组标题一样跳过。
    private func richInfo(_ attributed: NSAttributedString) -> NSMenuItem {
        let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.tag = kInfoTag
        it.attributedTitle = attributed
        return it
    }

    /// 单个页签的状态行：`● Chat running (managed)  MLX Serve 26.11.3`。
    ///
    /// 两行并列（Chat 一行、Image 一行），各自带色点与各自的引擎/版本 ——
    /// 这样不用展开子菜单就能同时看到两侧，正是并列式菜单的价值所在。
    /// 圆点只是辅助，状态文字始终存在 —— 不违反「仅用颜色传达信息」。
    private func stateAttributedLine(for tab: Tab) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let sys = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let dotAttrs: [NSAttributedString.Key: Any] = [
            .font: sys, .foregroundColor: stateDotColor(for: tab)]
        out.append(NSAttributedString(string: "● ", attributes: dotAttrs))

        // 页签名：小号次要色，与后面的状态文字拉开层级
        out.append(NSAttributedString(string: tab.displayName + "  ", attributes: [
            .font: small, .foregroundColor: NSColor.tertiaryLabelColor]))

        let label = stateLabel(for: tab)
        // 状态文字本身也按档位上色（绿/橙/灰），但异常态额外加下划线做第二通道
        let stateColor: NSColor = isStopping(tab) ? .systemOrange
            : (status(of: tab).up ? .systemGreen
            : (Service.paused(slotFor(tab)) || isStarting(tab) ? .systemOrange : .secondaryLabelColor))
        out.append(NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
            .foregroundColor: stateColor]))

        let s = slotFor(tab)
        let ver = runVersionForStatusLine(tab)
        out.append(NSAttributedString(string: "  \(s.engine.displayName) \(ver) · \(s.port)", attributes: [
            .font: small, .foregroundColor: NSColor.tertiaryLabelColor]))
        return out
    }

    /// 状态行用的版本号：跑着就显示实际在跑的版本，否则显示已安装版本。
    /// 按 slot 取（`runningVersion(_:)` / `installedVersion(_:)` 都是纯 slot 实现，
    /// 不碰全局量），所以主线程读它是安全的。
    private func runVersionForStatusLine(_ tab: Tab) -> String {
        let s = slotFor(tab)
        return Service.runningVersion(s) ?? Service.installedVersion(s) ?? "?"
    }

    /// 菜单栏图标：只反映**当前激活页签**（两个都塞进 18px 图标没有意义）。
    private func menuBarIcon() -> NSImage? {
        // 全局 activeTab：与 st / applyStatusButton 读的同一份状态（见 buildMenu 的说明）
        let tab = activeTab
        let name: String
        if isStopping(tab) { name = "menubar_paused" }        // 停机中：琥珀色过渡态
        else if Service.paused(slotFor(tab)) { name = "menubar_paused" }
        else if status(of: tab).up { name = "menubar_running" }
        // 引擎已挂（pidfile 在但 HTTP 不通、且不在启动流程）：必须画成停止态，
        // 否则菜单栏一直琥珀色，用户以为还在等模型加载。
        else if engineExited(for: tab) { name = "menubar_stopped" }
        else if Service.managed(slotFor(tab)) || isStarting(tab) { name = "menubar_paused" }   // 启动中：琥珀色过渡态
        else { name = "menubar_stopped" }

        let res = Bundle.main.resourcePath ?? ""
        for suffix in ["@3x", "@2x", ""] {
            let path = "\(res)/\(name)\(suffix).png"
            if FileManager.default.fileExists(atPath: path),
               let img = NSImage(contentsOfFile: path) {
                img.size = NSSize(width: 18, height: 18)
                img.isTemplate = false
                return img
            }
        }
        return nil
    }

    private func modelShortName() -> String {
        // **必须用按引擎分发的 currentModel**。
        // 原来固定读 cfg.model（Splash 的字段）—— 于是切成 MLX 后，
        // 菜单栏标题、信息栏、Model 子菜单标题全都还显示 Splash 的模型名
        // （配置和勾号是对的，只有显示不会变），用户看到就是"换了模型但名字没变"。
        let full = currentModel
        let short = full.split(separator: "/").last.map(String.init) ?? full
        return short.replacingOccurrences(of: "-Splash", with: "")
    }

    private func applyStatusButton() {
        // statusItem 是隐式解包可选（NSStatusItem!）。GUI 路径下它在
        // applicationDidFinishLaunching 里已建好；但 CLI（--dump-menu）构造的
        // AppDelegate 从不设它。followTab 现在也会走到这里，所以显式 guard，
        // 避免任何非 GUI 路径触发时解包 nil 崩溃。
        guard let statusItem = statusItem else { return }
        guard let button = statusItem.button else { return }
        button.image = menuBarIcon()
        // 速度只在"有值"时出现（生成中 + 结束后约 30 秒），空闲时这一块消失，
        // 所以菜单栏是**间歇性变宽**，而不是常驻变宽。
        var text = ""
        if cfg.showModelName { text += " " + modelShortName() }
        // 统一规则：只在"引擎忙 + 结束后 2 秒"内显示速度。
        // 不能只看 st.tps > 0 —— Splash 的 /status 报的是它自己的平滑值、**永不归零**，
        // 那样速度会常驻菜单栏（MLX 侧有 2 秒保留期兜着，所以只有 Splash 会露出这个问题）。
        let recentlyBusy = Date().timeIntervalSince(lastBusyAt) <= 2.0
        if cfg.showSpeed, st.tps > 0, recentlyBusy {
            // 有模型名时用 ｜ 隔开，否则两者会连成一片看不出边界
            text += (text.isEmpty ? " " : " ｜ ") + String(format: "%.0f t/s", st.tps)
        }

        button.imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        // 等宽数字：比例字体下 "174" 和 "99" 宽度不同，每秒变一次会让整个图标左右跳。
        // 11pt 也比菜单栏默认字号小一点，配合 "t/s" 的缩写控制占宽。
        if text != lastButtonText {            // 不变就不重设，免得每秒无谓重绘
            lastButtonText = text
            button.attributedTitle = text.isEmpty
                ? NSAttributedString(string: "")
                : NSAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)])
        }
        button.toolTip = "Splash-MLX — \(currentModel)"
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.tag = kInfoTag          // 打标，方便 --dump-menu 跳过纯信息行
        return it
    }

    /// Settings 里的**分组标题行**。和 disabled() 的区别是刻意做出视觉层级：
    /// 小号系统字体 + 次要色，让它读起来像"分类名"而不是"一个点不动的选项"。
    /// 不可点、无 action，同样打 kInfoTag 让 --dump-menu 跳过。
    private func sectionHeader(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.tag = kInfoTag
        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.firstLineHeadIndent = 2
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ]
        it.attributedTitle = NSAttributedString(string: title.uppercased(), attributes: attrs)
        return it
    }

    /// 一个分组：标题行 + 其下参数项。首个分组不加前置分隔线，后续分组之间用分隔线断开，
    /// 这样 14–15 项的长菜单能靠"标题 + 空白"扫读，而不是逐行看 flag 名。
    private func section(_ title: String, first: Bool = false, _ items: [NSMenuItem]) -> [NSMenuItem] {
        (first ? [] : [NSMenuItem.separator()]) + [sectionHeader(title)] + items
    }

    private func submenuItem(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false      // 同上：保证子菜单里的自定义置灰生效
        for i in items { sub.addItem(i) }
        it.submenu = sub
        return it
    }

    /// 建一个"受引擎能力约束"的参数子菜单。三件事一次做完，不靠调用方记得：
    ///   1. 引擎不认识该 flag 时**整组置灰** —— 否则用户以为选了就生效，
    ///      其实 `serveArguments` 会把它丢掉（更糟的情况是没过滤，服务直接起不来）
    ///   2. 补一行说明"为什么不能选" —— 只置灰不解释，用户会以为是自己配错了
    ///   3. 选项带 tag，`validateMenuItem` 用同一张表兜底
    ///
    /// 探测失败（`serve --help` 都问不到）时**保持全部可用**：fail open。
    /// 宁可让用户能点，也不要因为问不到引擎就把他存好的配置判成无效。
    ///
    /// `cap` 是第二道门：**模型包自带的能力/分区**。引擎认识 flag ≠ 模型有对应部件，
    /// 例如 `--mtp` 引擎认识、但模型没带头时开了也白开。传了 cap 就同时按
    /// "磁盘上的包"置灰，并在可用时于菜单顶部显示探测结果（可视化）。
    ///
    /// 变参而非单值：一项可能同时受两道模型门约束（`--mtp` 既要包里有 MTP 头、
    /// 又必须是文本模型）。**全部通过**才算可用，第一条不通过的门给出它自己的理由。
    private func gatedSubmenu(_ title: String, tag: Int, items: [NSMenuItem],
                              cap: ModelCapGate...) -> NSMenuItem {
        // 门一：引擎认不认这个 flag
        if let flag = flagForTag(tag), Service.flagsProbed, !Service.flagAvailable(flag) {
            var header: [NSMenuItem] = [disabled("Engine \(Service.installedVersion() ?? "?") has no \(flag)")]
            // SSD 缓存层是 splash 1.1.0 才转正的特性，光说"不支持"不够，得告诉用户怎么拿到
            if flag == "--max-cache-disk" {
                header.append(disabled("Upgrade splash to 1.1.0 or later"))
            }
            header.append(.separator())
            for it in items where !it.isSeparatorItem { it.isEnabled = false }
            return submenuItem(title, items: header + items)
        }

        // 门二：模型包里有没有这个部件 / 属不属于这个分区（按当前引擎取包路径 ——
        // Splash 的 --disable-ane 也走这道门，不能再写死 mlx 侧路径）
        if !cap.isEmpty {
            let caps = modelCaps(currentModelPackPath)
            if let missing = cap.first(where: { !$0.present(in: caps) }) {
                var header: [NSMenuItem] = [disabled(missing.missingReason)]
                header.append(.separator())
                for it in items where !it.isSeparatorItem { it.isEnabled = false }
                return submenuItem(title, items: header + items)
            }
            // 可用：把探测结果逐条亮出来，让用户看见"为什么这项能选"
            return submenuItem(title, items: cap.map { disabled($0.presentNote) }
                                               + [.separator()] + items)
        }
        return submenuItem(title, items: items)
    }

    /// 参数对**模型包自带部件**的依赖。和 `kMlxGatedParams`（引擎能力）是两条独立门控。
    ///
    /// `.chatOnly` / `.imageOnly` 是**模型分区**门（不是部件门）：mlx-serve 同一个引擎
    /// 既服务文本 LLM 也服务图像扩散包，但两类的可用参数集合几乎不重叠 ——
    /// --ctx-size / 前缀缓存 / MTP / 思考预算都是解码器专属，对图像 DiT 毫无意义
    /// （而且会白占十几 GB 内存）；反过来 --ane-image / --w8a8 只作用于媒体 DiT。
    /// 两道门与 serveArguments 的拼装分支**同源**（都读 ModelCaps.isImage），
    /// 保证"菜单置灰的项绝不会被拼进命令行"这条既有纪律不被破坏。
    enum ModelCapGate {
        case mtp, vision, denseFfn, chatOnly, imageOnly
        func present(in caps: ModelCaps) -> Bool {
            switch self {
            case .mtp:       return caps.mtp
            case .vision:    return caps.vision
            case .denseFfn:  return caps.denseFfn
            case .chatOnly:  return !caps.isImage      // 文本模型才可用的参数
            case .imageOnly: return caps.isImage       // 图像模型才可用的参数
            }
        }
        var missingReason: String {
            switch self {
            case .mtp:      return "Model pack ships no MTP head (no mtp/ sidecar, no *.mtp.* tensors)"
            case .vision:   return "Model pack ships no vision tower"
            case .denseFfn: return "MoE pack detected — ANE FFN split only applies to dense models (needs dense_ffn)"
            case .chatOnly: return "Image model selected — this text-generation option does not apply (it would only waste memory)"
            case .imageOnly: return "Chat/completion model selected — this option only applies to image (media DiT) models"
            }
        }
        var presentNote: String {
            switch self {
            case .mtp:      return "Model pack: MTP head detected"
            case .vision:   return "Model pack: vision tower detected"
            // 措辞兼容 fail-open：探不到包时也算"未发现 MoE 证据"，不谎称已确认 dense
            case .denseFfn: return "ANE split applies to dense models (no MoE experts detected)"
            case .chatOnly: return "Model pack: text generation partition (chat/completion)"
            case .imageOnly: return "Model pack: image partition (media DiT)"
            }
        }
    }

    private func choiceItems(current: String, options: [(String, String)],
                             customLabel: String, tag: Int, custom: Bool = true) -> [NSMenuItem] {
        var items = options.map { value, label -> NSMenuItem in
            let it = NSMenuItem(title: label, action: #selector(pickValue(_:)), keyEquivalent: "")
            it.target = self
            it.tag = tag
            it.representedObject = value
            it.state = (value == current) ? .on : .off
            return it
        }
        // 三态这类封闭枚举不该给 free-text 入口：手输一个非法值只会被静默丢弃
        guard custom else { return items }
        items.append(.separator())
        let custom = NSMenuItem(title: customLabel, action: #selector(pickCustom(_:)), keyEquivalent: "")
        custom.target = self
        custom.tag = tag
        items.append(custom)
        return items
    }

    /// 速率行的文字（每个引擎各一套指标）
    private func speedLineText() -> String {
        if activeEngine == .mfluxible {
            // 图像生成没有 tok/s 语义：未就绪时明说在下载/量化，就绪后报模型 + 量化 + 内存
            guard st.imageModelLoaded else { return "⏳ loading model… (downloading / quantizing)" }
            let q = st.imageQuantize.isEmpty ? "" : " \(st.imageQuantize)"
            return String(format: "image engine · %@%@ · memory %.1f GB",
                          st.imageModelName, q, st.residentGB)
        }
        if activeEngine == .mlx {
            guard st.metricsAvailable else { return "⏳ no metrics yet — model still loading?" }
            return String(format: "%@ · GPU %.0f%% · memory %.1f GB",
                          mlxSpeedLabel(), st.gpuPct, st.residentGB)
        }
        // sd.cpp 没有 tok/s 也没有 /health 的 model_loaded 字段：它一次只加载一套权重，
        // 起来即就绪。所以这里报"加载了什么 + 当前采样档 + 内存"，比套一个
        // 无意义的 tok/s 更能说明状态。
        //
        // 采样档写"12 steps · cfg 3.5"而不是只写步骤数：给了 sigma 预设时
        // `--steps` 是被忽略的（实测 --steps 4 与 10 都跑 8 步），只写步骤数会让
        // 用户以为自己改的值生效了。turbo 的实际步数就是预设的 9 个 sigma - 1 = 8。
        // cfg 也带上：12-06 复检证明 cfg 1.0 会出棋盘网格，光看步数看不出画质问题。
        if activeEngine == .sdcpp {
            let name = cfg.sdcpp.modelPath.isEmpty
                ? "—"
                : URL(fileURLWithPath: cfg.sdcpp.modelPath).lastPathComponent
            let preset = cfg.sdcpp.usesTurboPreset ? "turbo · 8 steps"
                       : cfg.sdcpp.hasSigmaOverride ? "custom sigmas"
                       : "\(cfg.sdcpp.steps) steps"
            // memory 取 st.residentGB —— 已在 status() 的 sdcpp 分支用
            // ri_phys_footprint 填好（不是 RSS，见 physicalFootprintGB 注释）
            return String(format: "sd.cpp · %@ · %@ · cfg %@ · memory %.1f GB",
                          name, preset, cfg.sdcpp.cfgScale, st.residentGB)
        }
        // accept < 0 是 vmlx 分支的「无投机解码」哨兵（batched 模式下 speculative 恒 null），
        // 此时整段省略而不是打一个假的 0.0%。Splash / mlx / mfluxible 永远 >= 0，
        // 走的仍是下面那条原样的格式串，行为不变。
        if st.accept < 0 {
            return String(format: "%.1f tok/s · memory %.1f GB", st.tps, st.residentGB)
        }
        return String(format: "%.1f tok/s · accept %.1f%% · memory %.1f GB",
                      st.tps, st.accept * 100, st.residentGB)
    }

    /// 根级 KPI 行（速率 / TTFT）。
    ///
    /// 这两行挂在菜单**顶层**，但数值来自当前激活页签，而激活页签会随用户展开
    /// `Chat ▸` / `Image ▸` 而变（见 menuWillOpen）。裸显示 "174 t/s" 就成了歧义源：
    /// 用户可能以为那是 Chat 的速率，实际是刚展开的 Image 侧。所以**必须带页签前缀**，
    /// 让每一行都自证归属。两个函数体本身（speedLineText / ttftLineText）不动。
    private func kpiSpeedLine() -> String { "\(activeTab.displayName): \(speedLineText())" }

    private func kpiTtftLine() -> String? {
        guard let t = ttftLineText() else { return nil }
        return "\(activeTab.displayName): \(t)"
    }

    /// TTFT 行；MLX 侧没有上下文上限，改报并发队列。无可显示内容时返回 nil。
    /// 图像引擎没有 TTFT/队列语义，整行不显示。
    private func ttftLineText() -> String? {
        if activeEngine == .mfluxible { return nil }
        if activeEngine == .sdcpp { return nil }   // 图像引擎同立场：无 TTFT / 队列语义
        if activeEngine == .mlx {
            guard st.metricsAvailable else { return nil }
            var tail = ""
            if st.reqRunning > 0 { tail += " · \(st.reqRunning) running" }
            if st.reqWaiting > 0 { tail += " · \(st.reqWaiting) waiting" }
            return String(format: "TTFT avg %.0f ms%@", st.ttftP50, tail)
        }
        return String(format: "TTFT %.0f ms · limit %dK", st.ttftP50, st.maxContext / 1024)
    }

    /// 把**当前已展开**的菜单里那几行原地改掉文字。
    ///
    /// 这是"速率滞后"的最后一块：替换 `statusItem.menu` **不会**刷新已经展开的菜单
    /// —— 展开中的仍是旧对象。于是用户盯着菜单看时只能看到打开那一刻的数值，
    /// 关掉再打开（多半生成已结束）才更新，表现就是"输出都完了才显示速度"。
    /// 原地改 title 才能让展开中的菜单实时反映。
    private func updateOpenMenuValues() {
        guard let menu = statusItem?.menu else { return }
        for it in menu.items {
            switch it.representedObject as? String {
            // 必须用与 buildMenu 同一个 kpi*Line() 包装：这里若直接写 speedLineText()，
            // 原地刷新会把页签前缀抹掉，展开中的菜单就又变回"不知道是哪一侧"的数字。
            case kKpiSpeed: it.title = kpiSpeedLine()
            case kKpiTtft:  it.title = kpiTtftLine() ?? it.title
            // 必须改 attributedTitle：设 title 会把富文本覆盖掉，
            // 展开中的菜单一刷新就退回纯文本、丢掉温度分档配色。
            case kKpiThermal: it.attributedTitle = Thermal.menuAttributedLine()
            default: break
            }
        }
    }

    /// 温度行单独每秒刷一次：Thermal 的采样是后台异步的（5 秒节流），
    /// 等 refresh()（空闲时 5 秒一次）才更新会让展开的菜单多等最多 5 秒。
    /// 只改一行 attributedTitle，代价可忽略；不动 speed/TTFT 的既有更新语义。
    private func updateThermalMenuItem() {
        guard let menu = statusItem?.menu else { return }
        for it in menu.items where (it.representedObject as? String) == kKpiThermal {
            it.attributedTitle = Thermal.menuAttributedLine()
            return
        }
    }

    /// mlx-serve 的速率文案。
    /// 它的计数是累计量、只能靠窗口差值算速率，而生成往往是突发的 ——
    /// 实测 900 token 只占 1 个 5 秒窗口。所以窗口没撞上时给出**上次实测值 + 年龄**，
    /// 而不是显示一个等于"这一格恰好没生成"的 0；真空闲了才写 idle。
    private func mlxSpeedLabel() -> String {
        guard st.tps > 0 else { return "idle" }
        if st.tpsStaleSeconds < 0 { return String(format: "%.1f tok/s", st.tps) }
        return String(format: "%.1f tok/s (%ds ago)", st.tps, Int(st.tpsStaleSeconds))
    }

    /// 当前引擎选中模型包的磁盘路径（模型部件探测用）。
    /// splash 侧优先取 `serveModelDir`（= 引擎的 `--model-dir`，权威来源），没配才退回
    /// `<splashModelsDir>/<org>/<repo>` 拼接；mlx 侧走 resolvedModelPath。
    /// 探不到时 modelCaps 按 fail-open 处理。
    private var currentModelPackPath: String {
        switch activeEngine {
        // serveModelDir 就是传给引擎 `--model-dir` 的那个路径（见 Config.serveArguments），
        // 它是"这个模型到底是什么"的**权威来源**；engineModelsDir 只是"模型发现目录"
        // （扫描 / Open models folder 用，见其定义处的注释），模型放在外部模型库时两者
        // 并不重合 —— 拿发现目录拼 cfg.model 会拼出一个**根本不存在**的路径
        //（实测：serveModelDir = ~/Models/dealignai/Qwen4-…-GGUF，engineModelsDir =
        //  ~/Library/Application Support/Splash/models，拼出来没有这个目录），
        // 于是 modelCaps 抓到空气、对真实模型返回全 false 的 caps，
        // 把 gatedSubmenu 的模型能力门与 validateMenuItem 的 cap 门控一起误判成"不支持"。
        case .splash:
            if !cfg.serveModelDir.isEmpty { return cfg.serveModelDir }
            // 没配 serveModelDir（走 Hub / App 托管包）时才退回发现目录拼接
            return engineModelsDir.appendingPathComponent(cfg.model).path
        case .mlx:    return cfg.mlx.resolvedModelPath
        // 图像引擎没有本地模型包路径（按需下载到 HF 缓存）；返回空串 → modelCaps fail-open，
        // 且 mfluxible 菜单本来就不走模型部件门控
        case .mfluxible: return ""
        // vMLX 同理：模型在 HF 缓存，v1 不做快照路径解析（fail-open，modelCaps 按文本模型处理）
        case .vmlx: return ""
        // sd.cpp 有实体的本地模型文件路径 —— 就是 cfg.sdcpp.modelPath 本身，
        // 与 splash（包目录）和 mlx（快照目录）同为"真实路径"，modelCaps 可正常探测
        case .sdcpp: return cfg.sdcpp.modelPath
        }
    }

    /// 当前引擎选中的模型。两个引擎各存各的，所以读写都要按引擎分发。
    private var currentModel: String {
        switch activeEngine {
        case .splash:    return cfg.model
        case .mlx:       return cfg.mlx.model
        case .mfluxible: return cfg.mfluxible.model
        case .vmlx:      return cfg.vmlx.model
        // sd.cpp 的"模型"就是扩散模型文件名（与 EngineSlot.model(in:) 同一口径）
        case .sdcpp:     return cfg.sdcpp.modelPath.isEmpty
                                ? ""
                                : URL(fileURLWithPath: cfg.sdcpp.modelPath).lastPathComponent
        }
    }

    private func setCurrentModel(_ m: String) {
        switch activeEngine {
        case .splash:
            // **模型与参数必须一起换**：`--model` 只是 API 报告的名字，加载什么由
            // `--model-dir` 决定。只改 model 会「启动成功、报新名字、实际跑旧模型」，
            // 且没有任何报错 —— 所以这里走 Config.selectModel 整组套用参数档。
            // 必须先于 cfg.save()：中途失败也不能留下「新名字 + 旧路径」的配置。
            let applied = cfg.selectModel(m)
            print("[Splash-MLX] [Chat] model -> \(m)"
                  + (applied ? " (profile applied)" : " (no profile: local paths cleared)"))
        case .mlx:       cfg.mlx.model = m
        case .mfluxible: cfg.mfluxible.model = m
        case .vmlx:      cfg.vmlx.model = m
        case .sdcpp:
            // sd.cpp 的"换模型"= 换 .gguf 路径。菜单里传进来的是文件名，
            // 这里解析成同目录下的绝对路径（模型与 VAE/LLM 同在 Kasugai 全家桶目录）。
            // 只给文件名而原路径为空时，直接当绝对路径处理 —— 让手填路径也能用。
            let dir = (cfg.sdcpp.modelPath as NSString).deletingLastPathComponent
            cfg.sdcpp.modelPath = m.hasPrefix("/")
                ? m
                : (dir.isEmpty ? m : (dir as NSString).appendingPathComponent(m))
        }
        cfg.save()
        invalidateModelList()
        invalidateModelCapsCache()   // 换了模型包，MTP/视觉探测结果必须重算
    }

    /// 主菜单 Model 子菜单的条目。
    ///
    /// **mlx 按分区分组**：同一个引擎既服务文本模型又服务图像模型，混在一列里
    /// 用户无法分辨哪个能用（两者的参数集合几乎不重叠，选错分区连服务都起不来）。
    /// 分组用 sectionHeader 做出视觉层级，与 Settings 里的分组同一套手法。
    ///
    /// splash / mfluxible **不分组**：它们各自只服务一种模型（splash 只跑文本，
    /// mfluxible 只跑图像），加分组标题只是白占一行、还会改动既有菜单布局。
    ///
    /// - Parameter tab: 这份条目归属的页签。**必须显式传入**，不能从 `activeEngine`
    ///   反推：页签归属是编译期已知的事实，而「图像引擎」不止一个
    ///   （mfluxible / sdcpp），`activeEngine != .mfluxible` 这种反推会把 sd.cpp
    ///   误判成 Chat —— 于是 Image ▸ Model 的条目挂上 `pickChatModel`，
    ///   点一下就写脏 `cfg.model`（详见 pickModelIn / setCurrentModel）。
    private func modelItems(tab: Tab) -> [NSMenuItem] {
        // .other（embedding/vision/audio/text）不进任何一组：两个 LLM 引擎都服务不了它们，
        // 列出来等于让用户选到一个起不来的服务（与上一版 TYPE 白名单同一立场）。
        let entries = installedModels()

        // selector 随页签固定到同一侧。判据与 lifecycleItems / openSubmenu 同款
        // （`let isChat = (tab == .chat)`）：两处一旦分叉，就会出现「Image 的菜单项
        // 调 Chat 的动作」这类错配。
        let isChat = (tab == .chat)
        let pickSel = isChat ? #selector(pickChatModel(_:)) : #selector(pickImageModel(_:))
        let customSel = isChat ? #selector(pickChatCustomModel) : #selector(pickImageCustomModel)

        // badge 只对 mlx 生效：它才是「org/repo 包目录 + 根 config.json」这套布局，
        // splash / mfluxible 的清单分别是 owner/repo 与引擎模型 key，判据不适用。
        // 空串（判不出来）时 title 就是纯名字，不留尾随分隔符。
        let badge: (String) -> String = { name in
            guard activeEngine == .mlx else { return "" }
            let b = packBadge(mlxPackageDir(name))
            return b.isEmpty ? "" : "  —  \(b)"
        }

        func modelItem(_ name: String) -> NSMenuItem {
            // ⚠️ representedObject 与 state 比对都必须用**纯模型名**：
            // pickModel 把 representedObject 直接喂给 setCurrentModel，混进 badge 会切到
            // 一个不存在的模型；state 混进 badge 则勾选态永远比不上 currentModel。
            // badge 只进 title（纯展示）。
            let it = NSMenuItem(title: name + badge(name),
                                action: pickSel, keyEquivalent: "")
            it.target = self
            it.representedObject = name
            it.state = (name == currentModel) ? .on : .off
            return it
        }

        var items: [NSMenuItem] = []
        if activeEngine == .mlx {
            let chat  = entries.filter { $0.kind == .chat  }.map { $0.name }
            let image = entries.filter { $0.kind == .image }.map { $0.name }
            // 空组**整组不显示**（含标题行）：留一个灰色 "(none)" 只会让人误以为
            // 是菜单坏了或者模型被吞了；两组都空时下面那条 "(no downloaded models)"
            // 已经把话说清楚。
            if !chat.isEmpty {
                items += section("Chat models", first: true, chat.map(modelItem))
            }
            if !image.isEmpty {
                items += section("Image models", first: chat.isEmpty, image.map(modelItem))
            }
        } else {
            items = entries.map { modelItem($0.name) }
        }

        // 本机一个模型都没下载时给一条禁用信息行（disabled() 自带 kInfoTag，与文件里
        // 其他信息行同款），让用户知道是"库是空的"而不是菜单坏了；Custom 手填入口照旧。
        // 配置模型未下载时这里没有勾选项 —— 预期行为，状态栏 KPI 行仍显示配置模型名。
        if items.isEmpty { items.append(disabled("(no downloaded models)")) }
        items.append(.separator())
        let label: String
        switch activeEngine {
        case .mlx:       label = "Custom model (org/repo or path)…"
        case .splash:    label = "Custom owner/repo…"
        case .mfluxible: label = "Custom model key…"
        case .vmlx:      label = "Custom model (org/repo or path)…"
        case .sdcpp:     label = "Custom diffusion model (.gguf path)…"
        }
        let custom = NSMenuItem(title: label, action: customSel, keyEquivalent: "")
        custom.target = self
        items.append(custom)
        // P1（可选）：把当前这组参数存成「当前模型的参数档」。
        // 只在 splash 出现 —— 只有它存在 `--model` 与 `--model-dir` 的强绑定关系
        // （见 ModelProfile 的说明），mlx / mfluxible 没有这个语义，列出来会误导。
        // 这是隐藏字段 `profiles` 的**唯一显式入口**，不引入任何额外状态。
        if activeEngine == .splash {
            items.append(.separator())
            let save = NSMenuItem(title: "Save current params for this model",
                                  action: #selector(saveCurrentModelProfile), keyEquivalent: "")
            save.target = self
            save.isEnabled = !cfg.model.isEmpty
            items.append(save)
        }
        return items
    }

    /// "Engine default" 的具体值。splash 的 effort 回退链是：
    /// 请求参数 → --default-reasoning-effort → **模型 chat_template.jinja 里的默认**。
    /// 菜单选 "Engine default" 就是不传 flag、落到第三层，所以直接把第三层读出来展示：
    /// 从当前模型模板里找 `reasoning_effort|default('xhigh')` 这类写法。
    /// 读不到（模型没下载/模板没有 effort 分档）就退回笼统说法，绝不瞎猜具体档位。
    private func templateEffortDefaultHint() -> String {
        // Splash 模型包布局：<modelsDir>/<org>/<repo>/tokenizer/chat_template.jinja
        let modelDir = splashModelsDir.appendingPathComponent(cfg.model).path
        let tplPath = (modelDir as NSString).appendingPathComponent("tokenizer/chat_template.jinja")
        guard let tpl = try? String(contentsOfFile: tplPath, encoding: .utf8) else {
            return " (model template decides)"
        }
        // jinja 写法：reasoning_effort|default('xhigh')
        if let r = tpl.range(of: #"reasoning_effort\|default\('([a-z]+)'\)"#, options: .regularExpression) {
            let m = tpl[r]
            if let lo = m.firstIndex(of: "'"), let hi = m.lastIndex(of: "'"), lo < hi {
                let v = m[m.index(after: lo)..<hi]
                return " (= \(v), from model template)"
            }
        }
        // 模板没有 effort 分档（如 Qwen3.6-35B-A3B-Splash）：thinking 由模板自身开关
        if !tpl.contains("reasoning_effort") {
            return " (template has no effort levels)"
        }
        return " (model template decides)"
    }

    /// 布尔开关的子菜单项：就两项，带勾选状态，**不追加 Custom…**。
    /// 不能复用 choiceItems —— 它一定会加一个 free-text 输入项，
    /// 对"开/关"这种二值设置来说是个没有意义的入口。
    private func boolItems(on: Bool, onLabel: String, offLabel: String, tag: Int) -> [NSMenuItem] {
        let a = NSMenuItem(title: onLabel, action: #selector(pickValue(_:)), keyEquivalent: "")
        a.target = self; a.tag = tag; a.representedObject = "on"; a.state = on ? .on : .off
        let b = NSMenuItem(title: offLabel, action: #selector(pickValue(_:)), keyEquivalent: "")
        b.target = self; b.tag = tag; b.representedObject = "off"; b.state = on ? .off : .on
        return [a, b]
    }

    /// Splash 引擎的参数菜单。按**使用意图**分三组，每组一个小号标题行 + 分隔线，
    /// 靠扫读标题定位，而不是逐行看 flag 名。
    /// 分组依据是"用户调它时想解决什么问题"，不是技术子系统：
    ///   - Memory & cache：吃多少机器资源（Context 归这里，因为它决定 KV cache 占用）
    ///   - Model & decoding：模型怎么想、看什么（思考预算 / ANE 拆分 / Language only 同组）
    ///   - Serving & access：谁能连、怎么连（并发 lane 数是接口契约，归这里）
    /// 1.7.1 升级后按"默认即最优"原则隐藏了一批高级旋钮（只摘菜单，字段/拼装保留）。
    private func splashSettingsItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        // 隐藏项说明（原则 A）：--cache-dir / --max-request-size /
        // --max-image-pixels / --decode-share / --request-timeout / --queue-size /
        // --allowed-origin / --draft-model / --revision 不再进菜单，但 Config 字段、
        // tag、kGatedParams 门控与 serveArguments 拼装全保留 —— 手改 config.json 仍生效。
        //
        // 唯一的例外是 --kv-format：它在 1.8.0 新增了 nvfp4 档（Qwen4-35B-A3B 训练时
        // 用的 4-bit KV，内存只有 int8 的 0.58 倍），有实际收益且无法靠"默认即最优"
        // 覆盖，所以单独放回 Memory & cache（紧跟在 Context 之后 —— KV cache 的占用
        // 直接由 context 决定，同组最合理）。
        items += section("Memory & cache", first: true, [
            gatedSubmenu("Max memory  --max-memory", tag: kTagMaxMemory, items: choiceItems(
                current: cfg.maxMemory,
                // 1.7.1 上界是 min(working set − margin, 90% RAM)，写死 ≈107 GB 无官方依据
                options: [("auto", "auto (engine-planned)"),
                          ("24G", "24G"), ("32G", "32G"), ("48G", "48G"),
                          ("64G", "64G"), ("96G", "96G")],
                customLabel: "Custom… (e.g. 28G)", tag: kTagMaxMemory)),
            // 1.4.0 起超原生窗口自动静态 YaRN（最大 1M）；注意 YaRN 开启后
            // **短 prompt 输出也会变**，默认保持 auto（原生 256K）不宜设 1M。
            gatedSubmenu("Context  --max-context", tag: kTagMaxContext, items: choiceItems(
                current: cfg.maxContext,
                options: [("auto", "auto (262144 = 256K, native)"),
                          ("32K", "32K"), ("64K", "64K"), ("128K", "128K"), ("256K", "256K"),
                          ("512K", "512K (YaRN — changes outputs even on short prompts)"),
                          ("1M", "1M (YaRN — changes outputs even on short prompts)")],
                customLabel: "Custom… (e.g. 100K)", tag: kTagMaxContext)),
            // KV cache 存储精度。紧跟 Context：cache 占用 = context × 每 token 的 KV 字节，
            // 换 kv-format 就是在不改 context 的前提下改这块内存（/ 或换回更高保真度）。
            // 封闭枚举（引擎 --help 只认 int8/bf16/nvfp4），故不给 free-text 入口。
            // 留空 = 不传该参数 = 引擎默认 int8。nvfp4 是 1.8.0 新增且仅 Qwen4-35B-A3B
            // 架构有效（其它模型传了引擎会报错），标签里已标明。
            gatedSubmenu("KV cache  --kv-format", tag: kTagKvFormat, items: choiceItems(
                current: cfg.kvFormat,
                options: [("", "engine default (int8)"),
                          ("int8", "int8 — half of bf16, the default"),
                          ("bf16", "bf16 — about twice int8's memory, highest fidelity"),
                          ("nvfp4", "nvfp4 — Qwen4-35B-A3B only, the 4-bit KV it was trained with")],
                customLabel: "", tag: kTagKvFormat, custom: false)),
            // 1.3.2 起默认 auto（免费空间 1/4，保底 10G、至多 32 GiB）；显式 0 才是关
            gatedSubmenu("Max cache disk  --max-cache-disk", tag: kTagCacheDisk, items: choiceItems(
                current: cfg.maxCacheDisk,
                options: [("", "Auto (default, ≤32 GiB)"),
                          ("0", "Off"),
                          ("8G", "8G"), ("16G", "16G"), ("32G", "32G"), ("64G", "64G")],
                customLabel: "Custom… (e.g. 12G)", tag: kTagCacheDisk)),
            // 1.2.0 起 SSD 缓存可跨进程重启保留；1.3.2 起留空（=auto）也能开，
            // 只有 Max cache disk 显式设 0 时引擎才 parser.error。本机默认开。
            gatedSubmenu("Persistent cache  --persistent-cache", tag: kTagPersistentCache, items: boolItems(
                on: cfg.persistentCache,
                onLabel: "Keep SSD cache across restarts (local default; needs cache disk ≠ 0)",
                offLabel: "Discard on restart",
                tag: kTagPersistentCache)),
            // 1.2.x 的行为级新默认：空闲 10 分钟就卸载权重。对"菜单栏常驻、要随时秒回"的用法
            // 这项直接影响首包体感。本机默认 off（常驻不卸载），手动释放仍走 /v1/memory/release。
            gatedSubmenu("Idle release  --idle-release", tag: kTagIdleRelease, items: choiceItems(
                current: cfg.idleRelease,
                options: [("off", "Never release — keep weights resident (local default)"),
                          ("", "Engine default (10m — weights unload when idle)"),
                          ("30m", "30m"), ("60m", "60m"), ("120m", "120m")],
                customLabel: "Custom… (e.g. 45m)", tag: kTagIdleRelease)),
            // 1.7.4 新增：权重**加载模式**。归在 Memory & cache 是因为它的直接后果就是内存：
            // auto 让 Q8_0 的投影/专家/输出头按约一半内存（与每 token 约一半字节）加载，
            // original 则严格按文件存储精度。引擎默认 original（与 1.7.4 之前一致）。
            // 注意两种模式用**不同缓存命名空间**，来回切等于重建一次缓存，不是免费开关。
            gatedSubmenu("Weights  --weights", tag: kTagSplashWeights, items: choiceItems(
                current: cfg.weights,
                options: [("", "Engine default (original — load files as stored)"),
                          ("original", "original — every weight as the files store it"),
                          ("auto", "auto — engine picks (Q8_0 ≈ half the memory)")],
                customLabel: "", tag: kTagSplashWeights, custom: false)),
            // 1.7.5 新增：SSD 缓存为「早前轮次」写历史点的间隔。间隔越小，被编辑/重生成
            // 的轮次越少重算、但写入越多。**需 --persistent-cache 才生效**，且引擎要求
            // max-cache-disk 非 0（显式 0 时 parser.error）—— 两道依赖都在拼装侧做同款守卫。
            gatedSubmenu("Earlier turns  --cache-history-spacing", tag: kTagSplashCacheHistSpacing, items: choiceItems(
                current: cfg.cacheHistorySpacing,
                options: [("", "Engine default (8K)"),
                          ("4K", "4K — least recompute, most writes"),
                          ("16K", "16K"), ("32K", "32K — fewest writes")],
                customLabel: "Custom… (token count, min 4K)", tag: kTagSplashCacheHistSpacing)),
        ])

        items += section("Model & decoding", [
            gatedSubmenu("Reasoning effort  --default-reasoning-effort", tag: kTagReasoningEffort, items: choiceItems(
                current: cfg.reasoningEffort,
                options: [("", "Engine default" + templateEffortDefaultHint()),
                          ("none", "none — no thinking (fastest)"),
                          ("minimal", "minimal"), ("low", "low"),
                          ("medium", "medium"), ("high", "high")],
                customLabel: "Custom… (xhigh / max)", tag: kTagReasoningEffort)),
            // 1.3.2 新增，与 mlx 侧 --reasoning-budget 菜单对称：思考请求未自带预算时的上限
            gatedSubmenu("Thinking budget  --thinking-token-budget", tag: kTagSplashThinkingBudget, items: choiceItems(
                current: cfg.thinkingTokenBudget,
                options: [("", "Unlimited (default)"),
                          ("4096", "4096 thinking tokens"), ("8192", "8192"),
                          ("16384", "16384")],
                customLabel: "Custom… (token count)", tag: kTagSplashThinkingBudget)),
            // 1.3.0 新增，反向开关（与 --no-pld 同风格）：默认 ANE 开（本机 M5 Max 实测
            // TTFT 1.14x，1.7.1 再降 6–13%）；关闭是"精确性逃生门"（ANE 数值路径与 GPU-only 不同）。
            // needs="dense_ffn"：MoE 包上整组置灰（cap: .denseFfn）。
            gatedSubmenu("ANE prefill split  --disable-ane", tag: kTagSplashDisableAne, items: boolItems(
                on: !cfg.disableAne,
                onLabel: "Enabled — GPU+ANE split (default, faster TTFT on M5)",
                offLabel: "Disable --disable-ane (GPU only, exactness escape hatch)",
                tag: kTagSplashDisableAne), cap: .denseFfn),
            gatedSubmenu("Language only  --language-only", tag: kTagLanguageOnly, items: boolItems(
                on: !cfg.languageOnly,
                onLabel: "Load vision too (default)",
                offLabel: "Skip vision --language-only",
                tag: kTagLanguageOnly)),
            // 1.2.0 起：完全不联系 HF Hub 启动已装模型（等价 HF_HUB_OFFLINE=1）
            gatedSubmenu("Offline  --offline", tag: kTagOffline, items: boolItems(
                on: cfg.offline,
                onLabel: "Start without contacting HF Hub",
                offLabel: "Allow Hub access (default)",
                tag: kTagOffline)),
            // 1.7.4 新增：把 DFlash2 草稿头钉到 branch/tag/commit（空 = 草稿仓库的默认分支）。
            // 自由文本没有可枚举档位，所以只给一条 "Engine default" + Custom… 输入。
            // **与本地目录形态的 --draft-model 互斥**（引擎 parser.error）——那种情况下
            // 在子菜单顶部明说"当前不生效"，而不是让用户存一个永远不会被传下去的值。
            gatedSubmenu("Draft revision  --draft-revision", tag: kTagSplashDraftRevision, items:
                (cfg.draftModelIsLocalDirectory
                    ? [disabled("Ignored: --draft-model is a local directory (engine rejects both)"),
                       .separator()]
                    : [])
                + choiceItems(
                    current: cfg.draftRevision,
                    options: [("", "Engine default (draft repo's default branch)")],
                    customLabel: "Custom… (branch / tag / commit)", tag: kTagSplashDraftRevision)),
        ])

        items += section("Serving & access", [
            gatedSubmenu("Port  --port", tag: kTagPort, items: choiceItems(
                current: cfg.port,
                options: [("8000", "8000 (Splash default)"),
                          ("8080", "8080"), ("8123", "8123"), ("9000", "9000")],
                customLabel: "Custom… (e.g. 7000)", tag: kTagPort)),
            gatedSubmenu("Allowed host  --allowed-host", tag: kTagAllowedHost, items: hostItems()),
            // 这一项不是 CLI 参数：Splash-MLX 通过环境变量注入（--api-key 的 default 就是它）
            submenuItem("API Key  $SPLASH_API_KEY", items: apiKeyItems()),
            gatedSubmenu("Web UI  --no-webui", tag: kTagWebUI, items: webUIItems()),
            // 1.7.1 新增：并发解码 lane 数（1..8）。默认 4（官方默认）；8 lane 吞吐更高
            // 但 verify block 翻倍（128 行 vs 64）、挤占上下文，多客户端时再自行提到 8。
            gatedSubmenu("Concurrent requests  --max-concurrent-requests", tag: kTagSplashMaxConcurrent, items: choiceItems(
                current: cfg.maxConcurrentRequests,
                options: [("", "Engine default (4)"),
                          ("1", "1 — serialize everything"), ("2", "2"),
                          ("4", "4 (default)"), ("8", "8 — more throughput, less context")],
                customLabel: "", tag: kTagSplashMaxConcurrent, custom: false)),
            // --host 非 1.2.0 才有：实测 Splash 1.1.0 已支持（同批还有 --allowed-host）。
            // 与其它受控项一样，只由 flagAvailable 门控。与 mlx 侧同一立场：
            // 默认只绑本机；要局域网共享就显式选 0.0.0.0（并务必同时设 API Key）。
            gatedSubmenu("Bind address  --host", tag: kTagSplashHost, items: choiceItems(
                current: cfg.host,
                options: [("127.0.0.1", "127.0.0.1 — this Mac only (default)"),
                          ("0.0.0.0", "0.0.0.0 — all interfaces (LAN; set an API key!)")],
                customLabel: "Custom… (e.g. 192.168.31.61)", tag: kTagSplashHost)),
            // 1.2.0 起：默认请求进行中阻止 Mac 空闲休眠；勾选允许后可与电源策略配合
            gatedSubmenu("Idle sleep  --allow-idle-sleep", tag: kTagAllowIdleSleep, items: boolItems(
                on: !cfg.allowIdleSleep,
                onLabel: "Stay awake while requests run (default)",
                offLabel: "Allow idle sleep --allow-idle-sleep",
                tag: kTagAllowIdleSleep)),
            // 1.7.4 新增：点 Stop（我们发的是 SIGTERM 整组）之后，**已经在跑的请求**
            // 还能跑完多久 —— 新请求与排队请求立刻 503，第二次信号立即停。
            // 归在 Serving & access：它是停止语义的一部分，与并发/队列同一组。
            // 引擎默认 5s、上限 15s；0/off = 立即停（1.7.4 之前的行为）。
            gatedSubmenu("Stop grace  --shutdown-timeout", tag: kTagSplashShutdownTimeout, items: choiceItems(
                current: cfg.shutdownTimeout,
                options: [("", "Engine default (5s)"),
                          ("0", "0 — stop at once (no drain)"),
                          ("10", "10s"), ("15", "15s — engine maximum")],
                customLabel: "Custom… (seconds, 0–15 or off)", tag: kTagSplashShutdownTimeout)),
        ])

        return items
    }

    /// mlx-serve 的参数菜单。字段全部来自 `MLXConfig`（与 Splash 那套完全隔离），
    /// 每一项都过 `gatedSubmenu` —— 引擎 `--help` 里没有该 flag 就整组置灰。
    /// 分组与 Splash 同一套意图口径；Prefix cache 单独成组（内存层/SSD 层是同一缓存
    /// 的两个维度，拆开会把它们稀释掉）。26.11.3 升级后隐藏了条数/驱逐等排障旋钮。
    ///
    /// **按模型分区门控**（本次新增）：选中图像模型时，chat 专属项整组置灰并给出
    /// 理由（cap: .chatOnly）；选中 chat 模型时图像专属项同样置灰（cap: .imageOnly）。
    /// 选「置灰 + 说明」而不是「整组不显示」：
    ///   - 用户能看见"这些参数存在，只是当前模型不适用"，而不是以为自己少装了什么；
    ///   - 菜单结构稳定，切换模型时不会出现整块条目忽隐忽现（那会让人以为菜单坏了）；
    ///   - 与既有的 cap 门控（--mtp 缺头 / --no-vision 缺视觉塔）完全同一套机制，
    ///     没有第二套"隐藏"逻辑要维护。
    /// 顶部另加一行分区说明，把"为什么这一大片是灰的"一次讲清。
    private func mlxSettingsItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        // 分区判定与 serveArguments 同源（都走 modelCaps(...).isImage）：
        // 菜单置灰的项绝不会被拼进命令行，反之亦然。
        let isImage = modelCaps(currentModelPackPath).isImage
        items.append(disabled(isImage
            ? "Image model selected — chat-only options below are greyed out and NOT passed to mlx-serve"
            : "Chat/completion model selected — image-only options below are greyed out and NOT passed to mlx-serve"))
        items.append(.separator())

        // 隐藏项说明（原则 A）：--max-resident-mem / --os-reserve-gib / --skip-mem-preflight /
        // --prefix-cache-entries / --idle-evict-secs / --drafter / --mtp-greedy-tail /
        // --mtp-depth（已迁 --mtp-max-depth）/ --max-mtp-ctx / --no-decode-attn-quant
        // 不再进菜单，但 MLXConfig 字段、tag、kMlxGatedParams 门控与拼装全保留 ——
        // 手改 config.json 仍生效。
        items += section("Memory & context", first: true, [
            // --ctx-size / --kv-quant / --ple-gpu 都是解码器语义（KV 缓存、n-gram PLE 表），
            // 图像扩散包没有 token 序列，拼上去只是白占内存 → cap: .chatOnly。
            gatedSubmenu("Context  --ctx-size", tag: kTagMlxCtx, items: choiceItems(
                current: cfg.mlx.ctxSize,
                options: [("", "auto (budgeted from model + GPU memory)"),
                          ("32768", "32K"), ("65536", "64K"),
                          ("131072", "128K"), ("262144", "256K")],
                customLabel: "Custom… (e.g. 96K)", tag: kTagMlxCtx), cap: .chatOnly),
            gatedSubmenu("KV cache quant  --kv-quant", tag: kTagMlxKvQuant, items: choiceItems(
                current: cfg.mlx.kvQuant,
                options: [("off", "off (default)"), ("4", "4-bit"), ("8", "8-bit")],
                customLabel: "Custom…", tag: kTagMlxKvQuant), cap: .chatOnly),
            // 本机默认 1：单个 Flash-Next 就 ~75GB，128GB 装不下第二个大模型，
            // 设 1 避免 LRU 反复驱逐/重载；小模型用户可自行改回 3。
            // 常驻模型数是服务级配置（不分模型类型），图像模型同样适用 → 不加 cap。
            gatedSubmenu("Max resident models  --max-resident-models", tag: kTagMlxResident, items: choiceItems(
                current: cfg.mlx.maxResidentModels,
                options: [("", "Engine default (3)"),
                          ("1", "1 (local default — one big model stays resident)"),
                          ("2", "2"), ("3", "3")],
                customLabel: "Custom…", tag: kTagMlxResident)),
            // 26.10.1：Qwen3.8-Flash-Next 专属 —— ~30GB n-gram PLE 表常驻 GPU。
            // 实测该模型包的表正好 29.80 GiB，且**会算进 resident**；官方 Flash-Next
            // 模型卡明确该表 mmap 不常驻时 decode 速度不变 —— 本机应保持 off，
            // "+few% speed" 的旧文案与模型卡矛盾，已按实测口径更正。
            gatedSubmenu("PLE table on GPU  --ple-gpu", tag: kTagMlxPleGpu, items: boolItems(
                on: cfg.mlx.pleGpu,
                onLabel: "Keep PLE table on GPU (+~30 GB resident, negligible speed gain on this pack)",
                offLabel: "Read PLE table from disk (default)",
                tag: kTagMlxPleGpu), cap: .chatOnly),
            // 电源语义与 Splash 侧 --allow-idle-sleep 对齐：默认推理期间阻止空闲睡眠
            gatedSubmenu("Idle sleep during inference  --no-prevent-sleep", tag: kTagMlxNoPreventSleep, items: boolItems(
                on: !cfg.mlx.noPreventSleep,
                onLabel: "Stay awake while loading/inferring (default)",
                offLabel: "Allow idle sleep --no-prevent-sleep",
                tag: kTagMlxNoPreventSleep)),
        ])

        // 前缀缓存单独成组：四项是同一缓存的不同维度（内存层 / SSD 层 / 条数 / 驱逐），
        // 拆开会把它们稀释掉。Idle evict 放这里而非内存组 —— 用户找它的场景通常是
        // "为什么缓存没了 / 模型被踢了"，属于缓存生命周期。
        items += section("Prefix cache", [
            // 内存层预算：引擎默认只给 2GB（hybrid/Qwen3.5+、sliding-ring、qwen4_exp
            // 会自动抬到一个会话的工作上下文若更大）。本机默认显式 16GB，抬得更高。
            // 图像模型上这两层是纯浪费（16GB RAM + 32GB SSD 白白分配），故 cap: .chatOnly。
            gatedSubmenu("Prefix cache memory  --prefix-cache-mem", tag: kTagMlxPrefixMem, items: choiceItems(
                current: cfg.mlx.prefixCacheMem,
                options: [("", "Engine default (2GB; hybrid/qwen4_exp raise to session size)"),
                          ("4GB", "4GB"), ("8GB", "8GB"), ("16GB", "16GB (local default)")],
                customLabel: "Custom… (e.g. 6GB)", tag: kTagMlxPrefixMem), cap: .chatOnly),
            // 本机默认 32GB：SSD 层让前缀跨重启存活（官方 11K-token 重启 TTFT 5.9s→0.7s）。
            // 停机落盘窗口由 Service.stop 按 --shutdown-persist-secs（默认 45s）覆盖。
            gatedSubmenu("Prefix cache SSD  --prefix-cache-disk", tag: kTagMlxPrefixDisk, items: choiceItems(
                current: cfg.mlx.prefixCacheDisk,
                options: [("", "Off (engine default)"),
                          ("4GB", "4GB"), ("10GB", "10GB"), ("32GB", "32GB (local default)")],
                customLabel: "Custom… (e.g. 10GB)", tag: kTagMlxPrefixDisk), cap: .chatOnly),
        ])

        items += section("Model & decoding", [
            // MTP 投机解码。三态而非布尔。26.11.3 起 Metal（Mac）上头加载即默认开
            // （dense 与 MoE 皆然），"auto" 与 "on" 在 Mac 上等价；显式传 --mtp
            // 保留给 26.9.x 及更早（那里 MoE 默认关）。关仍只有 --no-mtp 一条路。
            // 两道模型门：包里真带头（.mtp），且是文本模型（.chatOnly）。
            gatedSubmenu("MTP speculative  --mtp", tag: kTagMlxMTP, items: choiceItems(
                current: cfg.mlx.mtpMode,
                options: [("on", "On (engine default on Mac)"),
                          ("auto", "Auto — engine default (on when a head is loaded)"),
                          ("off", "Off — pass --no-mtp")],
                customLabel: "", tag: kTagMlxMTP, custom: false), cap: .mtp, .chatOnly),
            // PLD：引擎默认开，这里只给"强制关"的出口。n-gram 投机对图像模型无意义。
            gatedSubmenu("Prompt lookup decoding  --no-pld", tag: kTagMlxPLD, items: boolItems(
                on: cfg.mlx.enablePLD,
                onLabel: "Enabled (engine default)",
                offLabel: "Force-disable --no-pld",
                tag: kTagMlxPLD), cap: .chatOnly),
            // 图像包里的视觉塔（如 Qwen-Image-2.1 的 Qwen3VL）是它的**文本编码器**，
            // 关掉模型就跑不起来 —— 所以这一项在图像模型下也置灰（.chatOnly）。
            gatedSubmenu("Vision  --no-vision", tag: kTagMlxVision, items: boolItems(
                on: !cfg.mlx.noVision,
                onLabel: "Load the vision encoder",
                offLabel: "Skip it --no-vision (saves memory)",
                tag: kTagMlxVision), cap: .vision, .chatOnly),
            gatedSubmenu("Reasoning budget  --reasoning-budget", tag: kTagMlxReasoningBudget, items: choiceItems(
                current: cfg.mlx.reasoningBudget,
                options: [("", "Unlimited (default)"),
                          ("4096", "4096 thinking tokens"), ("8192", "8192"),
                          ("16384", "16384")],
                customLabel: "Custom… (token count)", tag: kTagMlxReasoningBudget), cap: .chatOnly),
        ])
        // Metrics 不在这里出现：它被强制打开（见 MLXConfig.serveArguments）。
        // 菜单的运行信息栏要靠它取数，做成开关只会让用户把自己看瞎。

        // ── 图像（媒体 DiT）专属。基础语义取自 26.11.3 --help 原文，
        //    其中 --ane-image / --ane-video 两项已在 26.11.3 + MiniMax-H3-Image 上
        //    做过 5 组隔离实测（每组都真拉起引擎跑 2048×2048 文生图），结论一并记在下面。
        //   --ane-image    把图像 DiT 每个 block 的 MLP 拿一份到 ANE 与 GPU 并行（int8/fp16 有损，
        //                  默认关；首次请求校准一次 share（~1s）后复用）
        //                  ⚠️ 对 minimax_h3_image 是 no-op。实测 5 组配置——(--w8a8 --ane-image)、
        //                  再加 --ane-split 0.5、(--w8a8 --ane-video --ane-split 0.5)、
        //                  (--ane-image --ane-split 0.5) 不传 w8a8、( --no-w8a8 --ane-image
        //                  --ane-split 0.5)——引擎日志里 [ane] 一次都没出现，连
        //                  "image offload ready" / "image offload declined: ..." /
        //                  "image offload: AppleNeuralEngine framework not present" 三条都没有。
        //                  这三条字符串在二进制里紧邻 krea: 系列，说明 image 侧 ANE offload 只对
        //                  Krea/flux2 族实现；--help 原文 "Krea / MiniMax-H3 / ACE-Step" 里的
        //                  MiniMax-H3 指 video 侧的 minimax_h3，并不覆盖 minimax_h3_image。
        //   --ane-split    强制媒体 offload 的 ANE 份额（0..1），不按模型校准
        //                  同理对 minimax_h3_image 无效——没有可分的 offload 份额。
        //   --w8a8         图像/视频/音乐/3D DiT 的 linear 层用 rotated per-row int8×int8
        //                  跑在 Neural Accelerators（有损、更快）；M5 级 GPU + 64GiB RAM
        //                  上引擎**默认已开**（本机 M5 Max 128GB 正属此档），低于此配置才需显式开
        //                  ★ 这才是 minimax_h3_image 真正的加速项：实测 DiT 每步 --no-w8a8 时 6.2s、
        //                  w8a8 生效时 3.1s（约 2×）；且默认开，所以显式传与不传等价。
        //   --ane-video    ⚠️ 与 --w8a8 互斥：实测同时传会把 w8a8 关掉（[w8a8] 不再 engaged），
        //                  而 ANE 侧仍无任何收益。因此本菜单**故意不提供**该项，
        //                  serveArguments 也永不拼它（别"顺手"补上）。
        //   --max-concurrent  请求队列规模（n+32 个等待后新请求阻塞），默认 1
        // 参考数据（2048×2048 文生图，M5 Max 128GB，mlx-serve 26.11.3）：峰值内存
        //   peak_bytes = 27,690,824,548（27.69 GB，与 README 声明的 M5/64GB+ 档 27.6 GB 吻合）；
        //   端到端 30.5s；1024×1024 请求会在 2048×2048 画布上生成再缩回
        //   （min_generation_area 4194304），耗时同样 ~30s。
        // 这一组只在图像模型下可用；chat 模型下整组置灰并说明（.imageOnly）。
        items += section("Image model (media DiT)", [
            gatedSubmenu("ANE image offload  --ane-image", tag: kTagMlxAneImage, items: boolItems(
                on: cfg.mlx.aneImage,
                onLabel: "Share each image DiT block's MLP to ANE (lossy) — no-op on H3-Image, Krea family only",
                offLabel: "GPU only (default; share calibrated per Mac+model) — w8a8 is the real win here",
                tag: kTagMlxAneImage), cap: .imageOnly),
            gatedSubmenu("ANE split share  --ane-split (Krea only)", tag: kTagMlxAneSplit, items: choiceItems(
                current: cfg.mlx.aneSplit,
                options: [("", "Calibrated per model (engine default) — no-op on H3-Image"),
                          ("0.25", "0.25 — quarter of the media MLP on ANE"),
                          ("0.5", "0.5"), ("0.75", "0.75")],
                customLabel: "Custom… (0..1)", tag: kTagMlxAneSplit), cap: .imageOnly),
            // --w8a8 三态。留空 = 用引擎默认（M5 级 GPU + 64GiB RAM 上默认就是开的），
            // 所以档位里必须把"引擎默认"和"显式开/关"分开写清楚，
            // 否则用户以为选了 off 就一定关、选了 on 就一定更快。
            gatedSubmenu("W8A8 DiT linears  --w8a8", tag: kTagMlxW8a8, items: choiceItems(
                current: cfg.mlx.w8a8,
                options: [("", "Engine default (ON for M5-class GPU with 64 GiB+ RAM)"),
                          ("on", "Force on --w8a8 (rotated per-row int8×int8 on Neural Accelerators)"),
                          ("off", "Force off --no-w8a8 (exact, slower, more memory)")],
                customLabel: "", tag: kTagMlxW8a8, custom: false), cap: .imageOnly),
            gatedSubmenu("Concurrent requests  --max-concurrent", tag: kTagMlxMaxConcurrent, items: choiceItems(
                current: cfg.mlx.maxConcurrent,
                options: [("", "Engine default (1)"),
                          ("1", "1 — one generation at a time"),
                          ("2", "2"), ("4", "4 — queue grows to n + 32 waiters")],
                customLabel: "Custom… (queue size)", tag: kTagMlxMaxConcurrent), cap: .imageOnly),
        ])

        items += section("Serving", [
            gatedSubmenu("Port  --port", tag: kTagMlxPort, items: choiceItems(
                current: cfg.mlx.port,
                options: [("11234", "11234 (mlx-serve default)"),
                          ("8000", "8000"), ("8080", "8080"),
                          ("11434", "11434 (Ollama drop-in)")],
                customLabel: "Custom… (e.g. 11235)", tag: kTagMlxPort)),
            gatedSubmenu("Bind address  --host", tag: kTagMlxHost, items: choiceItems(
                current: cfg.mlx.host,
                // 只给"绑本机"。暴露到局域网既不是性能收益、又降低安全性，
                // 按"只开放安全且有效益的项"的原则不放进菜单 —— 真需要就手改配置。
                options: [("127.0.0.1", "127.0.0.1 — this Mac only (default)")],
                customLabel: "Custom… (e.g. 192.168.1.5)", tag: kTagMlxHost)),
            // 26.10.1 的局域网共享走 Bonjour（--lan-share），与 --host 是两回事：
            // 只把**点名的模型**共享给局域网推理，其余保持 host-local。
            // 帮助原文的隐私提示会随菜单显示：共享模型的 prompt 对本机可见。
            gatedSubmenu("LAN share  --lan-share", tag: kTagMlxLanShare, items: choiceItems(
                current: cfg.mlx.lanShare,
                options: [("", "Off (default)"),
                          ("all", "all — share every model over Bonjour")],
                customLabel: "Custom… (model ids, comma-separated)", tag: kTagMlxLanShare)),
            gatedSubmenu("LAN discover  --lan-discover", tag: kTagMlxLanDiscover, items: boolItems(
                on: cfg.mlx.lanDiscover,
                onLabel: "Discover peers' models (shown as id@peer)",
                offLabel: "Off (default)",
                tag: kTagMlxLanDiscover)),
            // 26.11.3 新增：外部插件排障开关（EXL3 等已移为独立插件，
            // "a model a refused plugin served names it in its load error"）
            gatedSubmenu("External plugins  --no-plugins", tag: kTagMlxNoPlugins, items: boolItems(
                on: !cfg.mlx.noPlugins,
                onLabel: "Load plugins from ~/.mlx-serve/plugins (default)",
                offLabel: "Skip plugins --no-plugins (troubleshooting)",
                tag: kTagMlxNoPlugins)),
            submenuItem("Model folder…", items: modelDirItems()),
        ])

        // GGUF 路由：safetensors 模型永远走原生 MLX 引擎，这一组只影响 .gguf 输入。
        // .gguf 是**文本模型**的分发格式（图像包全是 safetensors + diffusers 布局），
        // 所以整组同属 chat 专属 —— 与 serveArguments 的 !isImage 守卫一一对应。
        items += section("GGUF serving", [
            gatedSubmenu("Engine  --engine", tag: kTagMlxEngine, items: choiceItems(
                current: cfg.mlx.ggufEngine,
                options: [("", "auto (route by file metadata)"),
                          ("ds4", "ds4 — embedded engine (DSv4/Qwen3.8/GLM5.x quants)"),
                          ("llama", "llama.cpp — everything else")],
                customLabel: "", tag: kTagMlxEngine, custom: false), cap: .chatOnly),
            gatedSubmenu("Serve GGUF on MLX  --mlx-gguf", tag: kTagMlxMlxGguf, items: boolItems(
                on: cfg.mlx.mlxGguf,
                onLabel: "EXPERIMENTAL — MLX instead of llama.cpp",
                offLabel: "llama.cpp (default)",
                tag: kTagMlxMlxGguf), cap: .chatOnly),
            // DeepSeek-V4 专属草稿级（常驻 ~11GB）。26.11.3 起自带 stage 的包
            // （如 Pruned192）默认就跑 DSpark（除非 --no-mtp），此 flag 主要面向旧包。
            // 文本模型专属（图像 DiT 没有草稿级）→ cap: .chatOnly，与 serveArguments 守卫一致。
            gatedSubmenu("DSpark stages  --dspark", tag: kTagMlxDspark, items: boolItems(
                on: cfg.mlx.dspark,
                onLabel: "On — DSpark drafts (~11 GB resident; packs shipping stages run them by default)",
                offLabel: "Off (default; only affects packs without their own stages)",
                tag: kTagMlxDspark), cap: .chatOnly),
        ])

        return items
    }

    /// mfluxible（图像引擎）的参数菜单。**不走 gatedSubmenu / flagForTag**：
    /// mfluxible 配置全走环境变量，没有 serve flag 可探测，也不受 LLM 的 kGatedParams 门控。
    /// 换 model/quantize/lora 任一项都会触发 askRestart —— 因为 LoRA 是启动时 bake 进模型的，
    /// 每个组合独立量化缓存，不重启不生效。port/output dir 改动同样需重启（进程启动时才读）。
    /// vMLX 引擎的参数菜单。
    ///
    /// vMLX 参数菜单。分四组，全用固定档位（choiceItems/boolItems）——自由文本入口要在
    /// pickCustom 里逐 tag 校验，非常规值手改 config.json 仍然生效
    /// （与 Splash 隐藏项同一纪律：隐藏 ≠ 删字段）。
    ///
    /// **已摘出菜单的三项**（字段与 serveArguments 拼装都保留，手改配置仍生效）：
    ///   - --speculative-model：与包内置原生 MTP 抢通道，本默认包不需要
    ///   - --default-enable-thinking / --default-temperature：包内 jang_config.json
    ///     已定死（reasoning.default="on"、temp 0.6/1.0），菜单再暴露就是第二个真值来源
    ///
    /// **默认值全部来自真机冒烟**（Ornith JANG_4M：12s 就绪 / 400tok 102.2 tok/s），
    /// 不是照抄引擎文档。
    private func vmlxSettingsItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        items.append(disabled("Changes apply on restart"))
        items.append(.separator())

        items += section("Serving", first: true, [
            submenuItem("Port  --port", items: choiceItems(
                current: cfg.vmlx.port,
                options: [("18000", "18000 (vMLX default)"), ("18001", "18001"), ("18080", "18080")],
                customLabel: "", tag: kTagVmlxPort, custom: false)),
            submenuItem("Host  --host", items: choiceItems(
                current: cfg.vmlx.host,
                options: [("127.0.0.1", "127.0.0.1 (this Mac only)"),
                          ("0.0.0.0", "0.0.0.0 (LAN — pair with API key)")],
                customLabel: "", tag: kTagVmlxHost, custom: false)),
            // API Key 走"当前值 + Set/Clear"两段式（与 splash 的 apiKeyItems 同风格），
            // 不用 choiceItems：密钥是自由文本，档位化没有意义，还会把明文列进菜单。
            submenuItem("API Key  --api-key", items: vmlxApiKeyItems()),
            submenuItem("Max concurrent  --max-num-seqs", items: choiceItems(
                current: cfg.vmlx.maxNumSeqs,
                options: [("", "Engine default"), ("1", "1"), ("2", "2"),
                          ("4", "4"), ("8", "8"), ("16", "16")],
                customLabel: "", tag: kTagVmlxMaxNumSeqs, custom: false)),
        ])

        // 这一组是**生死项**：MTP 必须关，否则本包加载即崩（2304/1536 params not in model）。
        // Text only 是可选的省内存开关，但会牺牲视觉 —— 所以默认关，并在菜单里说清代价。
        items += section("Loading", [
            submenuItem("Disable native MTP  --disable-native-mtp", items: boolItems(
                on: cfg.vmlx.disableNativeMtp,
                onLabel: "On (required — this pack crashes with MTP on)", offLabel: "Off (use MTP head)",
                tag: kTagVmlxDisableNativeMtp)),
            submenuItem("Text only  --text-only", items: boolItems(
                on: cfg.vmlx.textOnly,
                onLabel: "On (saves ~3.5 GB, DISABLES image/video input)", offLabel: "Off (vision works)",
                tag: kTagVmlxTextOnly)),
            submenuItem("Disable DFlash2 drafter  --no-bundled-dflash2", items: boolItems(
                on: cfg.vmlx.noBundledDflash2,
                onLabel: "On (batched engine + all caches — long context best)",
                offLabel: "Off (drafter on — FORCES non-batched engine, caches dead)",
                tag: kTagVmlxNoBundledDflash2)),
            disabled("Drafter on disables continuous batching and every cache flag above."),
        ])

        items += section("Memory & cache", [
            // 引擎默认只按显存 15% 给 KV 缓存，这是提速的最大杠杆
            submenuItem("Cache memory  --cache-memory-mb", items: choiceItems(
                current: cfg.vmlx.cacheMemoryMb,
                options: [("8192", "8192 (8 GB)"), ("16384", "16384 (16 GB, tested best)"),
                          ("24576", "24576 (24 GB)"), ("32768", "32768 (32 GB)")],
                customLabel: "", tag: kTagVmlxCacheMemoryMb, custom: false)),
            // hybrid 模型专有：0 = 纯 SSD，prefix cache 命中会因缺 SSM 状态而白费
            submenuItem("SSM state cache  --ssm-state-cache-size", items: choiceItems(
                current: cfg.vmlx.ssmStateCacheSize,
                options: [("0", "0 (SSD only — prefix hits wasted)"),
                          ("4", "4"), ("8", "8 (tested best)"), ("16", "16")],
                customLabel: "", tag: kTagVmlxSsmStateCacheSize, custom: false)),
            submenuItem("KV quantization  --kv-cache-quantization", items: choiceItems(
                current: cfg.vmlx.kvCacheQuantization,
                options: [("q8", "q8 (half KV memory, no slowdown)"),
                          ("q4", "q4 (smaller, some quality loss)"),
                          ("none", "none (full precision)")],
                customLabel: "", tag: kTagVmlxKvQuant, custom: false)),
            submenuItem("Block disk cache  --block-disk-cache-max-gb", items: choiceItems(
                current: cfg.vmlx.blockDiskCacheMaxGb,
                options: [("16", "16 GB"), ("32", "32 GB"),
                          ("64", "64 GB (default)"), ("128", "128 GB")],
                customLabel: "", tag: kTagVmlxBlockDiskMaxGb, custom: false)),
            submenuItem("Paged cache  --use-paged-cache", items: boolItems(
                on: cfg.vmlx.usePagedCache,
                onLabel: "On (KV blocks stay in RAM — faster prefix reuse)",
                offLabel: "Off (disk-only — restores KV from SSD)",
                tag: kTagVmlxUsePagedCache)),
        ])

        items += section("Decoding", [
            submenuItem("Continuous batching  --continuous-batching", items: boolItems(
                on: cfg.vmlx.continuousBatching,
                onLabel: "On (recommended — throughput)", offLabel: "Off",
                tag: kTagVmlxContinuousBatch)),
            submenuItem("Prefix cache  --enable-prefix-cache", items: boolItems(
                on: cfg.vmlx.enablePrefixCache,
                onLabel: "On (engine default — KV reuse for repeated prefixes)",
                offLabel: "Off (--disable-prefix-cache)",
                tag: kTagVmlxPrefixCache)),
            submenuItem("Max output tokens  --max-tokens", items: choiceItems(
                current: cfg.vmlx.maxTokens,
                options: [("", "Engine default (4096 / 16384 reasoning)"),
                          ("2048", "2048"), ("4096", "4096"),
                          ("8192", "8192"), ("16384", "16384")],
                customLabel: "", tag: kTagVmlxMaxTokens, custom: false)),
            submenuItem("Max prompt tokens  --max-prompt-tokens", items: choiceItems(
                current: cfg.vmlx.maxPromptTokens,
                options: [("32768", "32768 (32K)"), ("65536", "65536 (64K)"),
                          ("131072", "131072 (128K)"),
                          ("262144", "262144 (256K — native, tested)")],
                customLabel: "", tag: kTagVmlxMaxPromptTokens, custom: false)),
        ])

        items += section("Diagnostics", [
            submenuItem("Log level  --log-level", items: choiceItems(
                current: cfg.vmlx.logLevel,
                options: [("", "Engine default"), ("DEBUG", "DEBUG"), ("INFO", "INFO"),
                          ("WARNING", "WARNING"), ("ERROR", "ERROR")],
                customLabel: "", tag: kTagVmlxLogLevel, custom: false)),
            // JANG affine 包在未传 --enable-jit 时会自行开 JIT，这是唯一逃生门
            submenuItem("Disable JIT  --no-jit", items: boolItems(
                on: cfg.vmlx.noJit,
                onLabel: "On (escape hatch if JIT crashes)", offLabel: "Off (default — JIT auto-on)",
                tag: kTagVmlxNoJit)),
        ])
        return items
    }

    /// vMLX 的 API Key 子菜单。与 splash 的 apiKeyItems() 同风格（当前值 + Set/Clear），
    /// 但绑的是 cfg.vmlx.apiKey —— 两个引擎的密钥互不覆盖。
    /// 只显示长度不显示明文：菜单会被截图、也会进 --dump-menu 的输出。
    private func vmlxApiKeyItems() -> [NSMenuItem] {
        let cur = cfg.vmlx.apiKey.isEmpty ? "not set (no auth)"
                                          : "set (\(cfg.vmlx.apiKey.count) chars)"
        let items = [disabled("Current: \(cur)"), .separator()]
        let set = NSMenuItem(title: "Set / change…", action: #selector(setVmlxAPIKey), keyEquivalent: "")
        set.target = self
        set.tag = kTagVmlxApiKey
        let clear = NSMenuItem(title: "Clear", action: #selector(clearVmlxAPIKey), keyEquivalent: "")
        clear.target = self
        clear.tag = kTagVmlxApiKey
        clear.isEnabled = !cfg.vmlx.apiKey.isEmpty
        return items + [set, clear]
    }

    /// vMLX 的 --speculative-model 子菜单。草稿模型是绝对路径或 org/repo，
    /// 无法枚举成档位，所以同样走 Set/Clear。
    private func vmlxSpecModelItems() -> [NSMenuItem] {
        let cur = cfg.vmlx.speculativeModel.isEmpty ? "not set (native MTP head used)"
                                                    : cfg.vmlx.speculativeModel
        let items = [disabled("Current: \(cur)"), .separator()]
        let set = NSMenuItem(title: "Set / change…", action: #selector(setVmlxSpecModel), keyEquivalent: "")
        set.target = self
        set.tag = kTagVmlxSpecModel
        let clear = NSMenuItem(title: "Clear (use native MTP)", action: #selector(clearVmlxSpecModel), keyEquivalent: "")
        clear.target = self
        clear.tag = kTagVmlxSpecModel
        clear.isEnabled = !cfg.vmlx.speculativeModel.isEmpty
        return items + [set, clear]
    }

    private func mfluxibleSettingsItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        // 顶部一行说明：这些改动都需重启才生效，且首次换模型会触发下载/量化（可能很久）
        items.append(disabled("Changes apply on restart (model/LoRA baked at startup)"))
        items.append(.separator())

        items += section("Quantization", first: true, [
            // **模型选择不在这里重复挂一次**：`Image ▸ Model` 已经是它的唯一入口。
            //
            // 早期这里还挂了一份 `mfluxModelChoiceItems()`，于是同一份模型清单出现在
            // 两个位置（`Image ▸ Model` 与 `Image ▸ Settings ▸ Model`）。两者读同一个
            // `mfluxibleInstalledModels()`、写同一个 `cfg.mfluxible.model`，行为上完全
            // 等价 —— 但用户无从判断哪个才生效，只看到重复项。
            //
            // Chat 侧三套 `*SettingsItems()` 从来都不列模型（模型只在 `Chat ▸ Model`），
            // 所以这里删掉即与 Chat 对齐，不是新设计。
            submenuItem("Quantize  $MFLUXIBLE_QUANTIZE", items: choiceItems(
                current: cfg.mfluxible.quantize,
                options: [("8", "8-bit (default)"), ("4", "4-bit (smaller, lossy)"),
                          ("none", "none (full precision)")],
                customLabel: "", tag: kTagMfluxQuantize, custom: false)),
        ])

        items += section("LoRA (baked at startup)", [
            submenuItem("LoRA paths  $MFLUXIBLE_LORA_PATHS", items: loraItems(
                current: cfg.mfluxible.loraPaths, tag: kTagMfluxLoraPaths,
                customLabel: "Set paths… (.safetensors, comma-separated)")),
            submenuItem("LoRA scales  $MFLUXIBLE_LORA_SCALES", items: loraItems(
                current: cfg.mfluxible.loraScales, tag: kTagMfluxLoraScales,
                customLabel: "Set scales… (comma-separated, one per path)")),
        ])

        items += section("Serving & output", [
            submenuItem("Port  $MFLUXIBLE_PORT", items: choiceItems(
                current: cfg.mfluxible.port,
                options: [("8420", "8420 (mfluxible default)"), ("8421", "8421"), ("8080", "8080")],
                customLabel: "Custom… (e.g. 8422)", tag: kTagMfluxPort)),
            submenuItem("Output dir  $MFLUXIBLE_OUTPUT_DIR", items: outputDirItems()),
        ])

        // MLX 内存调优：两项都是"有余量才调"的旋钮，默认留空 = 引擎内置默认。
        // cache 有实测背书（引擎源码记录 6.9s→104.6s 的颠簸劣化），所以给几个常用档位；
        // wired 的合理值取决于模型常驻大小与本机 GPU 推荐工作集，无法给出通用档位，
        // 只留自由文本入口 + 一条判断准则，避免菜单诱导用户填一个会饿死系统的数。
        items += section("MLX memory tuning", [
            submenuItem("MLX cache MB  $MFLUXIBLE_MLX_CACHE_LIMIT_MB", items: mlxLimitItems(
                raw: cfg.mfluxible.mlxCacheLimitMB,
                resolved: cfg.mfluxible.resolvedMlxCacheLimit,
                tag: kTagMfluxCacheLimit,
                emptyLabel: "engine default 1024 MB",
                options: [("1024", "1024 MB (engine default)"), ("2048", "2048 MB"),
                          ("4096", "4096 MB"), ("none", "none — MLX's own uncapped default")],
                customLabel: "Custom… (MB, or none)")),
            submenuItem("MLX wired MB  $MFLUXIBLE_MLX_WIRED_LIMIT_MB", items: mlxLimitItems(
                raw: cfg.mfluxible.mlxWiredLimitMB,
                resolved: cfg.mfluxible.resolvedMlxWiredLimit,
                tag: kTagMfluxWiredLimit,
                emptyLabel: "no wired limit (OS default)",
                options: [],
                customLabel: "Custom… (MB)")),
            // 判断准则写在这里：wired 给多大取决于模型常驻大小与本机 GPU 工作集，
            // 没有通用档位，菜单不该诱导用户随手填一个会饿死系统的数。
            disabled("Keep wired above the model's resident size, well below the GPU working set"),
        ])

        return items
    }

    /// **图像引擎选择**（mfluxible ↔ sd.cpp）。Image 页签唯一的引擎切换入口。
    ///
    /// 为什么必须显式选、不能自动：两者的能力不重叠 —— mfluxible 内置 MODELS 表、
    /// 模型按 key 下载；sd.cpp 要用户自己摆好三个 .gguf/.safetensors。自动切换
    /// 只会在配置不全时把服务搞成起不来的状态，所以让用户明确表态。
    ///
    /// 两个选项做成勾选（单选）而不是两个命令项 —— 用户需要一眼看出当前是哪个。
    private func imageEngineChoiceItems() -> [NSMenuItem] {
        var out: [NSMenuItem] = []
        let cur = cfg.imageEngine
        for (tag, eng, note) in [
            (kTagImageEngineMflux, Engine.mfluxible,
             "In-app model table; downloads on demand"),
            (kTagImageEngineSdcpp, Engine.sdcpp,
             "Your own .gguf + text encoder + VAE (stable-diffusion.cpp)"),
        ] as [(Int, Engine, String)] {
            let it = NSMenuItem(title: eng.displayName, action: #selector(pickValue(_:)), keyEquivalent: "")
            it.target = self
            it.tag = tag
            it.representedObject = eng.rawValue
            it.state = (cur == eng) ? .on : .off
            out.append(it)
            out.append(disabled("    " + note))
        }
        out.append(.separator())
        out.append(disabled("Only one image engine runs at a time —"))
        out.append(disabled("two 16 GB weight sets would not fit alongside Chat."))
        return out
    }

    /// sd.cpp 的 Settings 面板。与 `mfluxibleSettingsItems()` 结构对称（分 section、
    /// 首行提示需重启），但字段集合完全不同 —— sd.cpp 的参数是文件路径 + 采样参数，
    /// 没有量化档、没有 MLX 内存旋钮（那些是 mflux 概念，sd.cpp 没有）。
    ///
    /// **暴露原则**（每一项都有真机实测依据，见 SdCppConfig 各字段注释）：
    ///   露出 = 三件套路径、LoRA 目录、sigmas 预设、steps、cfg、sampler、scheduler、
    ///          端口/绑定/输出目录/API key/队列上限、backend、attn-type、
    ///          mmap / weight-residency-ttl / max-ram / vae-tiling
    ///   隐藏 = --offload-to-cpu（内存 +28%）、--fa / --diffusion-fa（1f84309 起 deprecated，
    ///          统一由 --attn-type 表达）、
    ///          --disable-segmented-compute（不解决问题）、--t5xxl/--clip_l/--clip_g（SD1.5/SDXL 专用）、
    ///          --taesd/--control-net/--hires-*（另一套工作流）、视频/多卡/实验性参数。
    ///          隐藏项**连字段都没有** —— 没有字段就没有手改 config.json 误开的入口。
    private func sdcppSettingsItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        items.append(disabled("Changes apply on restart (weights load at startup)"))
        // 第二行直接报"现在这组参数的实测速度档"：turbo 与默认调度差 8.2 倍，
        // 用户改任何一项之前都该看见自己站在哪一侧（否则"接进 App 就变慢了"无法归因）。
        items.append(disabled(cfg.sdcpp.usesTurboPreset
            ? "Preset: turbo · 8 steps (fixed) · cfg \(cfg.sdcpp.cfgScale) ⚠ grid noise"
            : cfg.sdcpp.hasSigmaOverride
            ? "Preset: custom sigmas · steps from the sequence · cfg \(cfg.sdcpp.cfgScale)"
            : "Preset: none · \(cfg.sdcpp.steps) steps · cfg \(cfg.sdcpp.cfgScale) → clean (grid gone at 12+)"))
        items.append(.separator())

        // 缺组件时**置顶警告**：这是唯一会让服务起不来的配置错误，
        // 放在最上面比藏在日志里有用得多（Service.start 也会拒绝 spawn 并说明）
        let miss = cfg.sdcpp.missingComponents
        if !miss.isEmpty {
            items.append(disabled("⚠ Missing: " + miss.joined(separator: ", ")))
            items.append(disabled("  Start will refuse until all three are set."))
            items.append(.separator())
        }

        items += section("Model components (all three required)", first: true, [
            submenuItem("Diffusion model  --diffusion-model", items: [
                disabled(shortPath(cfg.sdcpp.modelPath)),
                .separator(),
                menuAction("Set path… (.gguf)", #selector(pickCustomForTag(_:)), tag: kTagSdCppModelPath),
            ]),
            submenuItem("Text encoder  --llm", items: [
                disabled(shortPath(cfg.sdcpp.llmPath)),
                .separator(),
                menuAction("Set path… (.safetensors)", #selector(pickCustomForTag(_:)), tag: kTagSdCppLlmPath),
            ]),
            submenuItem("VAE  --vae", items: [
                disabled(shortPath(cfg.sdcpp.vaePath)),
                .separator(),
                menuAction("Set path… (.safetensors)", #selector(pickCustomForTag(_:)), tag: kTagSdCppVaePath),
            ]),
        ])

        items += section("LoRA", [
            submenuItem("LoRA folder  --lora-model-dir", items: [
                disabled(shortPath(cfg.sdcpp.loraDir)),
                .separator(),
                menuAction("Set folder…", #selector(pickCustomForTag(_:)), tag: kTagSdCppLoraDir),
                // 内联语法在服务端无效是最容易踩的坑，直接写进菜单：
                // 用户在 prompt 里写 <lora:name:1.0> 会原样当文本编码，不出错也不生效
                disabled("Note: sd-server ignores inline <lora:…> in prompts;"),
                disabled("clients must pass a structured lora[] array instead."),
            ]),
        ])

        items += section("Sampling", [
            // --sigmas 排在最前：它决定 steps 是否失效，其余采样参数都是它的配角。
            // 档位来自 SdCppConfig.sigmaPresets（引擎 --help 的封闭枚举，故不给自由文本入口
            // —— 手输一个错名字会让 sd-server 启动即退出）。
            submenuItem("Sigma preset  --sigmas", items: choiceItems(
                current: cfg.sdcpp.sigmas,
                options: SdCppConfig.sigmaPresets,
                customLabel: "", tag: kTagSdCppSigmas, custom: false)),
            // 这条提示是 12-06 画质复检的结论：预设只省时间，但全部带网格。
            disabled("  Presets only save time — every one of them shows grid noise."),
            // 这条提示是本次实测最重要的发现：预设生效时 steps 是废的。
            // 不说清楚，用户会把 steps 从 8 改到 20 等半天，发现时间没变。
            // 注意方向：**有**预设 → steps 被忽略；**无**预设 → steps 才生效。
            disabled(cfg.sdcpp.hasSigmaOverride
                ? "  ⚠ --steps is IGNORED while a preset is set."
                : "  --steps IS in effect (no preset). 15 is the current pick."),
            submenuItem("Steps  --steps", items: choiceItems(
                current: cfg.sdcpp.steps,
                options: [("8", "8 — grid noise returns (lap 0.035)"),
                          ("12", "12 — grid gone, slightly soft (24 s @cfg 7)"),
                          ("15", "15 (recommended — clean + detail back, 32 s)"),
                          ("20", "20 — sharpest, slight grain (61 s)"),
                          ("4", "4 — unusable unless sigmas cleared")],
                customLabel: "Custom… (e.g. 6)", tag: kTagSdCppSteps)),
            submenuItem("CFG scale  --cfg-scale", items: choiceItems(
                current: cfg.sdcpp.cfgScale,
                options: [("1.0", "1.0 ⚠ CFG off — grid noise at any step count"),
                          ("2.5", "2.5 (softest valid)"),
                          ("3.5", "3.5 (softer contrast, more relaxed)"),
                          ("7.0", "7.0 (recommended — engine default, most detail)")],
                customLabel: "Custom… (e.g. 4.5)", tag: kTagSdCppCfgScale)),
            // 只在真的没有 sigma 预设时才提示 scheduler 有意义，避免让人误以为它现在在起作用。
            // 判定走 hasSigmaOverride（任何预设/自定义序列都算），不能只看 "turbo"。
            submenuItem("Sampler  --sampling-method", items: choiceItems(
                current: cfg.sdcpp.samplingMethod,
                options: [("euler", "euler (default, measured best)"), ("euler_a", "euler_a"),
                          ("heun", "heun (needs 2x steps)"), ("dpm++2m", "dpm++2m"), ("dpm2", "dpm2")],
                customLabel: "", tag: kTagSdCppSampling, custom: false)),
            submenuItem("Scheduler  --scheduler", items: choiceItems(
                current: cfg.sdcpp.scheduler,
                options: [("smoothstep", "smoothstep (sharpest, 84% midtones)"),
                          ("beta", "beta (best shadow detail, 83% midtones)"),
                          ("discrete", "discrete (safe fallback, 80% midtones)"),
                          ("flux", "flux (engine default — washes out 45% to white)"),
                          ("karras", "karras (14% blown highlights)"),
                          ("exponential", "exponential (worst — 19% blown highlights)")],
                customLabel: "", tag: kTagSdCppScheduler, custom: false)),
            disabled(cfg.sdcpp.hasSigmaOverride
                ? "  --scheduler is ignored while a sigma preset is set."
                : "  --scheduler is in effect (no sigma preset)."),
        ])

        items += section("Serving & output", [
            submenuItem("Port  --listen-port", items: choiceItems(
                current: cfg.sdcpp.port,
                options: [("1234", "1234 (sd-server default)"), ("1235", "1235"), ("8420", "8420 (same as mfluxible)")],
                customLabel: "Custom… (e.g. 1240)", tag: kTagSdCppPort)),
            submenuItem("Bind address  --listen-ip", items: choiceItems(
                current: cfg.sdcpp.host,
                options: [("127.0.0.1", "127.0.0.1 (local only)"), ("0.0.0.0", "0.0.0.0 (whole LAN — set an API key)")],
                customLabel: "Custom… (e.g. 192.168.31.61)", tag: kTagSdCppHost)),
            submenuItem("Output folder  --output-dir", items: [
                disabled(cfg.sdcpp.outputDir.isEmpty
                         ? "engine default (<cwd>/output)"
                         : shortPath(cfg.sdcpp.outputDir)),
                .separator(),
                menuAction("Set folder…", #selector(pickCustomForTag(_:)), tag: kTagSdCppOutputDir),
            ]),
            submenuItem("API key  --api-key", items: [
                disabled(cfg.sdcpp.apiKey.isEmpty ? "none (no auth)" : "set (hidden)"),
                .separator(),
                menuAction("Set key…", #selector(pickCustomForTag(_:)), tag: kTagSdCppApiKey),
            ]),
            // 队列上限只在"队列满了被 429/拒绝"这种排查里才有用，故档位给常见的几档 + 自由文本。
            // 留空 = 不传 = 引擎默认 64（help 原文 "default: 64"）。
            submenuItem("Max pending jobs  --max-pending-jobs", items: choiceItems(
                current: cfg.sdcpp.maxPendingJobs,
                options: [("", "engine default (64)"), ("8", "8"), ("32", "32"), ("128", "128")],
                customLabel: "Custom… (e.g. 16)", tag: kTagSdCppMaxPending)),
        ])

        // --backend 单独一组并排在最前（因为默认值不是"引擎默认"而是"崩溃规避"）：
        // 清空它就会回到全 Metal，在 M5 Max + macOS 27 上必然段错误。
        items += section("Backend  --backend", [
            submenuItem("Backend assignment", items: choiceItems(
                current: cfg.sdcpp.backendSpec,
                options: [("te=cpu", "te=cpu (required on Apple Silicon + macOS 27)"),
                          ("", "empty — all Metal (crashes on this machine)")],
                customLabel: "Custom… (e.g. clip=cpu,vae=metal)", tag: kTagSdCppBackend)),
            disabled("The int8_convrot text encoder crashes in Metal here"),
            disabled("(buffer is nil → EXIT=139); te=cpu is the working bypass."),
        ])

        // ── --attn-type（P0）───────────────────────────────────────────────
        // 紧跟 --backend：两者都是「哪个模块用哪个实现」的同一层语义。
        //
        // 为什么必须露出：commit 1f84309 起 `--fa` / `--diffusion-fa` 被标成
        // deprecated，注意力统一走 `--attn-type`；而 Metal 上 `auto` 已强制开 flash
        // （启动日志逐字是 `flash attention auto: MTL0 -> on (Metal)`）。
        // 也就是说**当前没有任何别的办法关掉 flash** —— 这是唯一没有退路的地方，
        // 所以菜单里必须有一个 off 的出口。
        //
        // 档位按"用户想干什么"排，不是按引擎枚举顺序：
        //   engine default / auto → 现状（Metal = flash on）
        //   off                   → 唯一的新能力，排查疑似 flash 数值问题时用
        //   Custom…               → 复合写法（模块赋值），给 CUDA 机器与进阶排查
        // sage / int8 / sol 不进档位：它们是 diffusion-only 且 Metal 上实测无收益，
        // 放上来只会让用户在 mac 上选到一个"看起来更快"其实等价或更慢的档。
        // 从 Custom… 手填仍然可行（pickCustom 的白名单认这三个值）。
        items += section("Attention  --attn-type", [
            submenuItem("Attention type", items: choiceItems(
                current: cfg.sdcpp.attnType,
                options: [("", "engine default — auto (= flash on Metal)"),
                          ("auto", "auto — flash where supported (Metal: always on)"),
                          ("flash", "flash — force flash attention"),
                          ("off", "off — plain attention (the only way out)")],
                customLabel: "Custom… (e.g. auto,diffusion=sol,te=off)",
                tag: kTagSdCppAttnType)),
            // 这两行的作用是把"为什么有个 off"讲清楚。没有它们，用户看到
            // auto 和 off 会以为前者是"自适应、后者是降级"，实际恰恰相反。
            disabled("Metal forces flash under auto — --fa is deprecated, so this"),
            disabled("is the ONLY switch that can turn it off. sage/int8/sol are"),
            disabled("diffusion-only and flash-backed on unsupported layers."),
        ])

        // ── Memory 组 ──────────────────────────────────────────────────────
        // 这 4 项放一组，因为它们调的是同一件事：**这个引擎占多少内存**。
        // 顺序是"先决定要不要还（mmap 决定归属），再决定什么时候还（ttl），
        // 再给硬顶（max-ram），最后才动用有画质代价的手段（vae-tiling）"。
        //
        // --mmap 用 boolItems（"on"/"off" 两个 representedObject）而不是 choiceItems，
        // 因为底层是 Bool 字段，pickValue 里按 (v == "on") 还原。
        items += section("Memory & residency", [
            submenuItem("Memory-map weights  --mmap", items: boolItems(
                on: cfg.sdcpp.mmap,
                onLabel: "On — file-mapped, not GPU-wired (default)",
                offLabel: "Off — fully resident, needs its own RAM",
                tag: kTagSdCppMmap)),
            disabled(cfg.sdcpp.mmap
                ? "Measured with Qwen4 loaded: wired +0.3 GB, swap +0."
                : "Measured off: weights copied into RAM (+28% footprint),"),
            disabled(cfg.sdcpp.mmap
                ? "Keep this on — it is what makes coexistence work."
                : "and it will fight Qwen4 for memory. Turn it back on."),

            // --weight-residency-ttl：默认 300 是本 App 刻意的行为变更（引擎默认 -1）。
            // 档位里保留 "" 与 "-1" 两个"不卸载"入口："" 是"让引擎自己决定"
            // （当前 = -1），"-1" 是"显式禁用"（引擎改默认值时仍然不卸）。
            // 两者并存看着啰嗦，但语义确实不同，砍掉任一个都会让某种意图无法表达。
            submenuItem("Idle unload  --weight-residency-ttl", items: choiceItems(
                current: cfg.sdcpp.weightResidencyTTL,
                options: [("300", "300 s — default (frees ~500 MB after 5 min idle)"),
                          ("600", "600 s — 10 min"),
                          ("1800", "1800 s — 30 min"),
                          ("0", "0 — unload right after each image (slowest next start)"),
                          ("-1", "-1 — never unload (engine default; holds RAM forever)"),
                          ("", "not sent — let the engine decide (currently -1)")],
                customLabel: "Custom… (seconds; -1 disables, 0 is immediate)",
                tag: kTagSdCppResidencyTTL)),
            disabled("Measured idle: peak 2006 MB → 1313 MB after 60 s → 1203 MB after 260 s."),
            // 这句必须无条件显示：300 是本 App 的默认、不是引擎默认（-1），
            // 不讲清楚的话用户在别处看 help 会以为我们只是"没设值"，而实际是我们主动改了行为。
            disabled("This app sends 300 by default; the engine's own default is -1."),
            disabled("The first image after an unload pays a few seconds of reload."),

            // --max-ram：留空与 0 不等价（空 = 引擎决定，0 = 显式取消上限），
            // 所以档位里两个都留着，文案必须写清区别。默认留空。
            submenuItem("Host RAM budget  --max-ram", items: choiceItems(
                current: cfg.sdcpp.maxRam,
                options: [("", "not sent — engine decides"),
                          ("0", "0 — explicit no limit"),
                          ("32", "32 GiB"), ("48", "48 GiB"),
                          ("64", "64 GiB"), ("96", "96 GiB")],
                customLabel: "Custom… (GiB, e.g. 40)", tag: kTagSdCppMaxRam)),
            disabled("Cap for managed weight buffers only. Smaller than the model"),
            disabled("means it stops fitting; this is a hard ceiling, not a quota."),

            // --vae-tiling：默认关。开它降峰值但有接缝风险，是"爆内存时"的手动手段，
            // 不是默认路径 —— 方向与 --mmap（默认开）刻意相反，理由写在字段注释里。
            submenuItem("VAE tiling  --vae-tiling", items: boolItems(
                on: cfg.sdcpp.vaeTiling,
                onLabel: "On — 256×256 tiles, lower VAE peak, possible seams",
                offLabel: "Off — full-frame VAE (default, no seams)",
                tag: kTagSdCppVaeTiling)),
            disabled(cfg.sdcpp.vaeTiling
                ? "Measured 1024²: VAE decode 35.75 s, peak 2006 MB. Seams at tile"
                : "Turn this on only when a large image runs out of memory —"),
            disabled(cfg.sdcpp.vaeTiling
                ? "borders are softened by --vae-tile-overlap 0.5, not removed."
                : "it trades a lower peak for possible seams at tile borders."),
        ])

        return items
    }

    /// 路径显示用：太长时保留头尾，中间省略。菜单项放不下完整绝对路径。
    private func shortPath(_ p: String) -> String {
        if p.isEmpty { return "(not set)" }
        if p.count <= 64 { return p }
        let head = p.prefix(28)
        let tail = p.suffix(30)
        return "\(head)…\(tail)"
    }

    /// 建一个带 tag 的动作菜单项。sd.cpp 的设置面板大量需要「点开后弹输入框」的入口，
    /// 每个都要 target/tag/action 三行赋值，抽成一个函数避免重复出错。
    /// - Parameter action: 必须是形如 `#selector(pickCustomForTag(_:))` 的带参选择器，
    ///   它从 sender.tag 取自己该编辑哪个字段。
    private func menuAction(_ title: String, _ action: Selector, tag: Int) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        it.tag = tag
        return it
    }

    /// MLX 内存上限字段（cache / wired）的子菜单：与 loraItems 同款"自由文本"结构
    /// —— 首行显示当前值、中间给可选档位（可为空）、末尾自由文本入口 + 清空入口。
    /// 首行必须写清留空语义：这两项的"空"不是"0/无上限"，而是"交给引擎默认"
    /// （cache 1024MB / wired 不设上限）。
    /// - Parameters:
    ///   - raw:        config.json 里的原始字符串（可能含首尾空白或非法值）
    ///   - resolved:   校验+规范化后的值，nil = 不注入（用引擎默认）
    ///   - emptyLabel: 留空/非法时在首行显示的引擎默认说明
    ///   - options:    常用档位 (value, label)；空数组 = 只给自由文本入口
    private func mlxLimitItems(raw: String, resolved: String?, tag: Int, emptyLabel: String,
                               options: [(String, String)], customLabel: String) -> [NSMenuItem] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 三态互斥：留空 → 引擎默认；有值但校验不过 → 当场指出被忽略；否则显示生效值。
        // 用 if-let 绑定而非强解包，resolved 为 nil 的两个分支各自独立成立。
        let header: String
        if let r = resolved {
            header = r == "none" ? "Current: none (MLX default)" : "Current: \(r) MB"
        } else if trimmed.isEmpty {
            header = "Current: \(emptyLabel)"
        } else {
            // 手改 config.json 塞的坏值要当场指出：只显示 "Current: abc" 会让人以为它生效了，
            // 而实际启动时已被忽略（见 Service.start 的 rejectedMlxLimits）
            header = "Current: \(trimmed) — invalid, ignored (\(emptyLabel))"
        }
        var items: [NSMenuItem] = [disabled(header), .separator()]

        for (value, label) in options {
            let it = NSMenuItem(title: label, action: #selector(pickValue(_:)), keyEquivalent: "")
            it.target = self; it.tag = tag; it.representedObject = value
            it.state = (value == resolved) ? .on : .off
            items.append(it)
        }
        if !options.isEmpty { items.append(.separator()) }

        let set = NSMenuItem(title: customLabel, action: #selector(pickCustom(_:)), keyEquivalent: "")
        set.target = self; set.tag = tag
        items.append(set)

        let clear = NSMenuItem(title: "Use engine default", action: #selector(pickValue(_:)),
                               keyEquivalent: "")
        clear.target = self; clear.tag = tag; clear.representedObject = ""
        clear.isEnabled = !trimmed.isEmpty
        items.append(clear)
        return items
    }

    /// Settings 里 Model 子菜单的条目。
    ///
    /// **当前无调用点**：`Image ▸ Settings ▸ Model` 已删除（模型只在 `Image ▸ Model`
    /// 一处，与 Chat 侧一致）。函数本身保留是因为 `kTagMfluxModel` 的几条 tag 分派
    /// （pickValue / pickCustom / 自定义输入回填）仍按它原本的形态在编译期被引用，
    /// 未来若要把模型入口收回 Settings，这里是现成的实现。
    private func mfluxModelChoiceItems() -> [NSMenuItem] {
        let models = mfluxibleInstalledModels()
        var items = choiceItems(current: cfg.mfluxible.model,
                                options: models.map { ($0, $0) },
                                customLabel: "Custom model key…", tag: kTagMfluxModel)
        if models.isEmpty {
            items.insert(disabled("(no downloaded models)"), at: 0)
        }
        return items
    }

    /// LoRA 这类 free-text 字段的子菜单：显示当前值 + 一个设置入口 + 一个清空入口。
    /// 没有封闭枚举可选（路径/系数是自由文本），所以不用 choiceItems。
    private func loraItems(current: String, tag: Int, customLabel: String) -> [NSMenuItem] {
        var items: [NSMenuItem] = [disabled(current.isEmpty ? "Current: (none)" : "Current: \(current)"),
                                   .separator()]
        let set = NSMenuItem(title: customLabel, action: #selector(pickCustom(_:)), keyEquivalent: "")
        set.target = self; set.tag = tag
        items.append(set)
        let clear = NSMenuItem(title: "Clear", action: #selector(pickValue(_:)), keyEquivalent: "")
        clear.target = self; clear.tag = tag; clear.representedObject = ""
        clear.isEnabled = !current.isEmpty
        items.append(clear)
        return items
    }

    /// 输出目录子菜单：显示当前值 + 选目录 + 恢复默认（清空 = 引擎默认 ~/Pictures/mfluxible）。
    private func outputDirItems() -> [NSMenuItem] {
        let cur = cfg.mfluxible.outputDir
        var items: [NSMenuItem] = [disabled(cur.isEmpty ? "Default: ~/Pictures/mfluxible" : cur),
                                   .separator()]
        let pick = NSMenuItem(title: "Choose folder…", action: #selector(pickMfluxOutputDir), keyEquivalent: "")
        pick.target = self
        items.append(pick)
        let def = NSMenuItem(title: "Use engine default", action: #selector(pickValue(_:)), keyEquivalent: "")
        def.target = self; def.tag = kTagMfluxOutputDir; def.representedObject = ""
        def.isEnabled = !cur.isEmpty
        items.append(def)
        return items
    }

    @objc func pickMfluxOutputDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use this folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        cfg.mfluxible.outputDir = url.path
        // mfluxible 的输出目录只属于 Image 页签
        cfg.save(); applyConfig(cfg); askRestart("Output dir set: \(url.path)", tab: .image)
    }

    /// 手动指定模型目录 —— 兜住"每台电脑路径不一致"和 `--model-dir` 指到别处的情况。
    private func modelDirItems() -> [NSMenuItem] {
        let cur = activeEngine == .mlx ? cfg.mlx.modelDir : cfg.modelDirSplash
        var items: [NSMenuItem] = []
        items.append(disabled(engineModelsDir.path))
        items.append(.separator())
        let pick = NSMenuItem(title: "Choose folder…", action: #selector(pickModelDir), keyEquivalent: "")
        pick.target = self
        items.append(pick)
        let auto = NSMenuItem(title: "Use auto-detected", action: #selector(clearModelDir), keyEquivalent: "")
        auto.target = self
        auto.isEnabled = !cur.isEmpty
        items.append(auto)
        return items
    }

    /// 模型目录只属于 **Chat 页签**（modelDirItems 仅出现在 mlxSettingsItems 里，
    /// Image 侧的 mfluxible 没有"模型发现目录"语义）。所以这两个动作显式 `withTab(.chat)`：
    /// 菜单项点击发生在构建之后，此时 activeEngine 可能已被 menuWillOpen 切到 mfluxible，
    /// 不锁上下文就会把路径误写进 splash/mlx 之外的分支。
    @objc func pickModelDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = withTab(.chat) { engineModelsDir }
        panel.prompt = "Use this folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        withTab(.chat) {
            if activeEngine == .mlx { cfg.mlx.modelDir = url.path } else { cfg.modelDirSplash = url.path }
        }
        cfg.save(); applyConfig(cfg); invalidateModelList(); invalidateModelCapsCache(); refresh()
    }

    @objc func clearModelDir() {
        withTab(.chat) {
            if activeEngine == .mlx { cfg.mlx.modelDir = "" } else { cfg.modelDirSplash = "" }
        }
        cfg.save(); applyConfig(cfg); invalidateModelList(); invalidateModelCapsCache(); refresh()
    }

    private func apiKeyItems() -> [NSMenuItem] {
        let cur = cfg.apiKey.isEmpty ? "not set (no auth)" : "set (\(cfg.apiKey.count) chars)"
        let items = [disabled("Current: \(cur)"), NSMenuItem.separator()]
        let set = NSMenuItem(title: "Set / change…", action: #selector(setAPIKey), keyEquivalent: "")
        set.target = self
        let clear = NSMenuItem(title: "Clear", action: #selector(clearAPIKey), keyEquivalent: "")
        clear.target = self
        clear.isEnabled = !cfg.apiKey.isEmpty
        return items + [set, clear]
    }

    private func hostItems() -> [NSMenuItem] {
        let only = NSMenuItem(title: "Localhost only (127.0.0.1)", action: #selector(clearHost), keyEquivalent: "")
        only.target = self
        only.tag = kTagAllowedHost
        only.state = cfg.allowedHost.isEmpty ? .on : .off
        var items = [only, NSMenuItem.separator()]
        if !cfg.allowedHost.isEmpty { items.append(disabled("Current: \(cfg.allowedHost)")) }
        let set = NSMenuItem(title: "Allow LAN access…", action: #selector(setHost), keyEquivalent: "")
        set.target = self
        set.tag = kTagAllowedHost
        items.append(set)
        return items
    }

    private func webUIItems() -> [NSMenuItem] {
        let on = NSMenuItem(title: "On (default)", action: #selector(setWebUIOn), keyEquivalent: "")
        on.target = self
        on.tag = kTagWebUI
        on.state = cfg.noWebUI ? .off : .on
        let off = NSMenuItem(title: "Off --no-webui", action: #selector(setWebUIOff), keyEquivalent: "")
        off.target = self
        off.tag = kTagWebUI
        off.state = cfg.noWebUI ? .on : .off
        return [on, off]
    }

    /// 本地已有的 Splash 包，两个来源合并：
    ///   1) App 托管目录 —— Splash 服务过的模型会在这里留下符号链接
    ///   2) HF 缓存 —— 真正落盘的位置，包装配好就在这里
    /// 只看 (1) 会漏掉"已下载装配、但还没被服务过"的包，那样新下的模型在菜单里根本不出现，
    /// 只能靠 "Custom owner/repo…" 手打全名 —— 而用户刚下完一个包时最想看到的
    /// 恰恰是它能直接选。
    // MARK: 引擎切换

    /// Chat 页签的引擎清单：**Splash、MLX Serve 与 vMLX 三个**。
    ///
    /// mfluxible 归 Image 页签独占，不在这里出现 —— 否则用户会选到一个
    /// `chatEngine` 根本不接受的值（slot() 只会把它兜底成 mlx），表现为"点了没反应"。
    /// 勾号按 `cfg.chatEngine` 打（真值），不读 activeEngine：Image 页签激活时
    /// activeEngine 是 mfluxible，读它会让 Chat 子菜单里三项都不打勾。
    private func engineItems() -> [NSMenuItem] {
        [Engine.splash, Engine.mlx, Engine.vmlx].map { e in
            let it = NSMenuItem(title: e.displayName, action: #selector(pickEngine(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = e.rawValue
            it.state = (e == cfg.chatEngine) ? .on : .off
            return it
        }
    }

    /// 切换 **Chat 页签**的引擎。
    ///
    /// 只有 Chat 子菜单里有 Engine 这一项：Image 页签恒为 mfluxible（生图必须走它），
    /// 没有可选引擎，所以这里的目标页签恒为 `.chat`，不需要 sender 携带页签归属。
    /// 也因此 `representedObject` 继续存 Engine 的 rawValue，与页签 stamp 机制不冲突。
    ///
    /// **必须先停**：Splash 与 MLX Serve 都落在 Chat 这一个 slot 上，直接换会留下
    /// "菜单显示 MLX、实际还占着端口跑 Splash"的错乱状态，且新引擎的 pid 会覆盖
    /// pidfile、把旧进程变成孤儿。Image 侧完全不受影响（各占端口、各写 pidfile）——
    /// 这正是双引擎并行与旧版"三引擎互斥"的本质区别。
    @objc func pickEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let e = Engine(rawValue: raw),
              // 只接受 Chat 侧合法的两个引擎；mfluxible 不该出现在这个子菜单里
              e != .mfluxible, e != cfg.chatEngine else { return }
        // 停机中忽略切换（启停已置灰，这里是第二道保险）
        guard !isStopping(.chat) else { return }
        let s = slotFor(.chat)
        let needStop = Service.managed(s) || Service.status(s).up
        // 停机可能等落盘窗口（最长 46s），不能卡主线程 ——
        // **配置必须等旧服务停完再改**：否则等待期间 applyTab/端口探测/
        // 状态栏会提前切到新引擎，菜单显示与实际在跑的进程错乱。
        // 停机窗口用**旧 slot**的分档（此刻 cfg 尚未改动，直接传当前 slot 即可）。
        if needStop {
            setStopping(.chat, true)
            rebuildMenu()
            let cfgOld = cfg
            DispatchQueue.global().async { [weak self] in
                let msg = Service.stop(cfg: cfgOld, s)
                print("[Splash-MLX] [Chat] engine switch: \(msg)")
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.setStopping(.chat, false)
                    self.applyEngineSelection(e, .chat)
                    self.invalidateModelList()
                    self.refresh()
                }
            }
        } else {
            applyEngineSelection(e, .chat)
            invalidateModelList()
            refresh()
        }
    }

    /// 把用户选的引擎写进配置的真值字段，并同步全局上下文。
    ///
    /// 写的是 `chatEngine` / `activeTab`（新真值），**不直接写 `cfg.engine`** ——
    /// 老字段已降级为派生镜像，由 `save()` 与 `applyTab()` 统一维护；
    /// 直接赋它会让镜像与真值分叉，`serveArguments` 随即拼出另一个引擎的参数。
    private func applyEngineSelection(_ e: Engine, _ tab: Tab) {
        // 只有 Chat 页签的引擎可选（Image 恒为 mfluxible，没有 imageEngine 字段）
        if tab == .chat { cfg.chatEngine = e }
        cfg.activeTab = tab
        // Chat 侧若仍是非法的 .mfluxible（老配置残留），slot() 会按 mlx 兜底；
        // 这里顺手把真值修正过来，避免每次切页签都走兜底分支。
        if cfg.chatEngine == .mfluxible { cfg.chatEngine = .mlx }
        cfg.save()
        invalidateModelCapsCache()   // 换引擎 = 换模型集，能力探测结果作废
        applyTab(cfg, tab)
    }

    /// 按引擎分发：能用引擎自己的 list 就用（口径和引擎一致），
    /// 没有这个命令的（Splash 只有 serve/claude/opencode/codex/hermes）才退回扫目录。
    /// 返回**带分区**的条目（见 ModelEntry）：mlx 一个引擎同时服务文本与图像模型，
    /// 菜单必须分组显示，所以清单本身就得带上类型 —— 而不是分两次跑 `mlx-serve list`。
    fileprivate func installedModels() -> [ModelEntry] {
        // 菜单每次重建都会走到这里，而 MLX 分支要跑 `mlx-serve list`（一个进程）。
        // 刷新频率提到 1 秒后，每秒起一个进程就太浪费了 —— 模型库很少变，缓存 60 秒。
        // 换引擎 / 换模型 / 换模型目录时会主动失效（见 invalidateModelList）。
        //
        // **按引擎分键**：双页签下 `buildMenu()` 一次要为 Chat 与 Image 各构建一份清单，
        // 共用一份缓存会被来回冲掉 —— 每次重建都重跑 `mlx-serve list` + mfluxible 探测
        // （两者都要 spawn 进程），菜单刷新会明显变卡。分键后各引擎的结果互不覆盖。
        let key = activeEngine
        if let c = modelListCache[key], Date().timeIntervalSince(c.at) < 60 { return c.list }
        let list: [ModelEntry]
        switch activeEngine {
        case .mlx:    list = mlxInstalledModels()
        // Splash 只服务文本生成（图像包在扫描阶段就被排除），整表标 .chat
        case .splash: list = splashInstalledModels().map { ModelEntry(name: $0, kind: .chat) }
        // 图像引擎与两个 LLM 引擎同一原则：只列本机已下载的。
        // 探测在后台 tick 里做（要 spawn python），这里只读缓存，绝不阻塞主线程。
        case .mfluxible: list = mfluxibleInstalledModels().map { ModelEntry(name: $0, kind: .image) }
        // vMLX 同时能跑两类布局：Models 下的实体包 + Models/hf-hub 里的 HF 缓存包
        //（见 vmlxInstalledModels 的注释：不能复用 splashInstalledModels，它会把
        // hf-hub 当 org 列出垃圾条目）
        case .vmlx:   list = vmlxInstalledModels()
        // sd.cpp 的模型清单 = 模型目录下扫到的 .gguf。探测是纯文件系统操作
        // （不像 mfluxible/vmlx 要 spawn Python），所以不需要等后台 tick。
        case .sdcpp:  list = sdcppInstalledModels()
        }
        // **探测未完成时不要把结果写进 60 秒缓存**。
        //
        // `MfluxibleModels.current` 在 App 刚启动、后台 tick 的 python 探测还没回来时
        // 是空数组（`isResolved == false`）。此时 `mfluxibleInstalledModels()` 只会返回
        // **扫盘**得到的本地实体包（`chatrlabs/...`），引擎 key（`qwen-image-2.1`）
        // 要等探测结果回来才在清单里。
        //
        // 若把这半份清单按 60 秒缓存钉住，用户展开 `Image ▸ Model` 就只看得到本地包
        // 一条，而菜单本来每秒重建一次、探测一两秒内就绪 —— 修复前实测就是这个现象：
        // 菜单只有 `chatrlabs/...`，`qwen-image-2.1` 要等近一分钟后才冒出来。
        // 不缓存即让下一次重建（1 秒内）立刻重算并补全。
        if activeEngine == .mfluxible && !MfluxibleModels.isResolved {
            return list
        }
        modelListCache[key] = (Date(), list)
        return list
    }

    /// 只取名字（丢弃分区）的便捷入口：给不需要分组的调用点用。
    fileprivate func installedModelNames() -> [String] { installedModels().map { $0.name } }

    private func invalidateModelList() {
        modelListCache.removeAll()
        MfluxibleModels.invalidate()
        MfluxibleCompat.invalidate()
    }

    /// mfluxible 的本机已下载模型 key 清单。
    ///
    /// 扫 HF 缓存的完整快照、再用引擎自带的 MODELS 表把 repo 反查成 key
    /// （实现见 MfluxibleModels / kMfluxibleProbeScript）。venv 缺失或探测失败时
    /// 返回空列表 —— 由 modelItems 显示 "(no downloaded models)"，绝不退回幻影清单。
    /// 未下载的模型只能用 Custom model key… 手填（显式动作，会触发下载）。
    fileprivate func mfluxibleInstalledModels() -> [String] {
        // CLI（--models / --dump-menu）是短命进程、没有 tick 循环，缓存永远是空的，
        // 那里同步探一次（~0.15–0.5s，命令行完全可接受）。
        // --dump-menu 会把同一份菜单走两遍（autoenablesItems 两种取值），
        // 所以探完就记进缓存，第二次直接复用，不重复 spawn。
        // App 运行中只读缓存：主线程绝不能等一个 python 进程。
        let engineKeys: [String]
        if cliMode {
            if MfluxibleModels.isResolved { engineKeys = MfluxibleModels.current }
            else {
                let list = MfluxibleModels.probeSync()
                MfluxibleModels.storeForCLI(list)
                engineKeys = list
            }
        } else {
            engineKeys = MfluxibleModels.current
        }
        // 引擎 key 之后追加**本机实体扩散包**（见 localDiffusionPackages）。
        // 它们是引擎 MODELS 表里没有的包 —— 列出来的意义不是「能跑」，而是
        // 「选得到 + 选的时候立刻被告知为什么不能跑」。不列的话用户连排查入口都没有
        //（起不来 → 翻日志 → 看到一句 Unknown model，仍不知道是哪一步的事）。
        return engineKeys + localDiffusionPackages()
    }

    /// 本机 `~/Models` 下**不属于 HF 缓存布局**的扩散包（普通目录，如
    /// `chatrlabs/Qwen-Image-2.1-step90k-UNCENSORED-BF16-Turbo8`）。
    ///
    /// 为什么单列这一个函数：`MfluxibleModels.probeSync()` 只扫 HF 缓存的
    /// `models--*/snapshots/<pinned-commit>/`，因为引擎的 `PathResolution` 只在那条路径下
    /// 找权重。用户手工摆进 `~/Models/<org>/<name>` 的包**永远不会**被它看到。
    ///
    /// 判定沿用全文件唯一那份 `isDiffusionPipelinePackage`（根有 model_index.json 且
    /// 含 `_class_name`），不另造第二份真相。只扫两层（org/name），与
    /// `vmlxInstalledModels` / `mlxInstalledModels` 的扫盘分支同深度。
    ///
    /// **不判断它能不能被引擎加载** —— 那是 `MfluxibleCompat` 的事。
    /// 这里只回答「盘上有没有这么一个扩散包」，两类结论分开才不会有过滤式静默。
    fileprivate func localDiffusionPackages() -> [String] {
        let fm = FileManager.default
        let root = unifiedModelsRoot
        // 引擎表里已有的名字**不再列第二遍**。
        //
        // 这是修「菜单出现两条同义项」的正面判据。旧判据只有「HF 缓存里有同名
        // models--<org>--<name> 目录就跳过」，那只覆盖「实体包被 HF 缓存软链覆盖」
        // 这一种情况。本机 chatrlabs 这个包没有 HF 缓存条目（权重是手工摆进
        // ~/Models/chatrlabs/ 的），于是同一个包被列两次：
        //   · 引擎 key 段：`chatrlabs/Qwen-Image-2.1-step90k-...-Turbo8`
        //   · 本函数段  ：`chatrlabs/Qwen-Image-2.1-step90k-...-Turbo8`
        // 两边字符串本来就完全相同时，只靠下面那条 `out.contains` 也能挡住；
        // 但引擎 key 曾经是短名 `step90k-turbo8`，两边不同名 → 出现两条。
        // 现在 key 已统一成长名，这里仍加一道「已在本函数输出里」的判据兜底。
        //
        // 注意**不能**把「引擎已知 key」整体当成黑名单：那会让 `Qwen/Qwen-Image-2.1`
        // 这种"实体包 + 同名 engine key"的条目消失（它的 engine key 是
        // `qwen-image-2.1`，不同名，本来就该由 HF 缓存判据处理）。
        var out: [String] = []
        var seen = Set<String>()
        guard let owners = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        for owner in owners.sorted() where !owner.hasPrefix(".") {
            // hf-hub 是缓存布局容器（已在上面第一段覆盖），derived 是生成物目录
            if owner == "hf-hub" || owner == "derived" { continue }
            let ownerDir = root.appendingPathComponent(owner)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: ownerDir.path, isDirectory: &isDir), isDir.boolValue,
                  let names = try? fm.contentsOfDirectory(atPath: ownerDir.path) else { continue }
            for name in names.sorted() where !name.hasPrefix(".") {
                let pkg = ownerDir.appendingPathComponent(name)
                var pkgIsDir: ObjCBool = false
                guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue else { continue }
                // 只要扩散管线包：文本模型包不属于 Image 页签
                guard isDiffusionPipelinePackage(at: pkg) else { continue }
                // **去重**：本机的实体权重放在 `~/Models/<org>/<name>`，HF 缓存下只有
                // 指向它的软链快照（`models--<org>--<name>/snapshots/<rev>/` 全是 link）。
                // 那种包的第一段扫描（引擎 key）已经列过，这里再列一次就会出现
                // `qwen-image-2.1` 与 `Qwen/Qwen-Image-2.1` 两条同义项。
                // 判据用「HF 缓存里有没有同名的 repo 目录」—— 有就说明实体已被缓存覆盖。
                let cacheEntry = hfHubDir.appendingPathComponent(
                    "models--" + "\(owner)/\(name)".replacingOccurrences(of: "/", with: "--"))
                if fm.fileExists(atPath: cacheEntry.path) { continue }
                let full = "\(owner)/\(name)"
                if seen.contains(full) { continue }
                seen.insert(full)
                out.append(full)
            }
        }
        return out
    }

    /// mlx-serve 自带 `list` 子命令，输出是 `NAME  TYPE  SIZE` 表格。
    /// 命令失败（引擎没装 / 被换过）时退回扫 <models>/<org>/<repo>。
    ///
    /// **按 TYPE 分区返回**（见 ModelEntry / ModelKind）：chat/completion → .chat，
    /// image → .image，其余（embedding/vision/audio/text 与未来新增类型）→ .other，
    /// 由 modelItems 丢掉。这是上一版「白名单只留 chat、直接过滤 image」的升级：
    /// 过滤虽然挡住了图像权重混进 LLM 菜单，但用户从此**选不到**图像模型
    /// （而 mlx-serve 本来就正经支持它们，如 MiniMax-H3 / Qwen-Image-2.1）。
    /// 分组隔离同样解决混排问题，且两边都可选。
    ///
    /// 纪律不变：**只列 `list` 实际输出的包**（或退回扫盘时只列盘上真有的包），
    /// 绝不列引擎支持的幻影清单。
    /// vMLX 的本机模型清单。**不能直接复用 splashInstalledModels()**：
    /// 那个函数的第 1 段把 `engineModelsDir` 下的 `<owner>/<name>` 无判定地全部收下，
    /// 而 vMLX 的 engineModelsDir 是 Models 根 —— 那会把 `hf-hub` 当成 owner，
    /// 列出 `hf-hub/models--dealignai--Ornith...` 这种垃圾条目。
    ///
    /// 这里把两种布局分开扫，各自用自己的判定：
    ///   ① 实体包 `<Models>/<org>/<model>`：必须有 config.json / model_index.json /
    ///      *.safetensors 之一（looksLikeModelPackage），并排除图像扩散包。
    ///      这条判定顺带滤掉 `Models/incoai/incoai` 这类「装着模型的中间目录」。
    ///   ② HF 缓存 `<hfHubDir>/models--<org>--<name>`：显示成 `org/name`，
    ///      与 VmlxConfig.resolvedModelArg 的解析口径一致（它也是按这个名字反查 refs/main）。
    ///
    /// 只扫两层：与 mlxInstalledModels 的扫盘分支同深度，保持两个页签行为一致。
    /// **且只列 vMLX 原生包**（见下面的 isVmlxNativePackage）—— 用户在 Models 下
    /// 为其他引擎准备的通用包不进这个菜单。
    ///
    /// 是否为 **vMLX 原生包**（JANG 量化包 / vMLX 定制包）。
    ///
    /// 判据：包根带 `jang_config.json`（JANG 的采样/思考/上下文预设）
    /// 或 `vmlx_mtp_tuning.json`（原生 MTP 调参档）。这两个文件属 vMLX / JANG
    /// 生态专有，通用 mlx-community 包与 splash 包都没有 —— 真机实测
    /// `~/Models` 下 6 个实体包 + 5 个 HF 缓存包里**只有 Ornith 命中**。
    ///
    /// 为什么要这道过滤：vMLX 页签的 Model 菜单若把 Models 下所有包都列出来，
    /// 用户会看到一堆「为别的引擎下的」模型。要跑非 JANG 包仍有
    /// 「Custom model (org/repo or path)…」入口，不会堵死。
    private func isVmlxNativePackage(at dir: URL) -> Bool {
        isVmlxNativePackageDir(dir)
    }

    /// HF 缓存条目 → 当前快照目录（`refs/main` 指向的那份）。读不到返回 nil。
    /// 与 `VmlxConfig.resolvedModelArg` 同一套解析规则（refs/main 必须 trim）。
    private func hfCacheSnapshot(_ entryDir: URL) -> URL? {
        hfCacheSnapshotDir(entryDir)
    }

    /// sd.cpp 的模型清单：模型目录下的 .gguf 文件（纯文件系统扫描，不 spawn 进程）。
    ///
    /// **为什么只扫扩散模型所在的那一层**：sd.cpp 的「一个模型」是三件套
    /// （.gguf 扩散模型 + text encoder + VAE），三者分散在不同子目录。菜单里
    /// 一个条目对应的只是**扩散模型**那一个文件 —— text encoder / VAE 由
    /// SdCppConfig 的三个路径字段固定，不参与"选模型"。
    ///
    /// 排除项：`--lora-model-dir` 指向的目录里可能有 .gguf 形态的 LoRA，
    /// 但 LoRA 不会和扩散模型放同一层；这里按"与当前 modelPath 同目录"过滤，
    /// 避免把 LoRA 或 text encoder 误列成可选模型。
    private func sdcppInstalledModels() -> [ModelEntry] {
        let fm = FileManager.default
        // 与当前扩散模型同目录 —— 用户把全家桶放在一起，这就是模型库
        let dir = (cfg.sdcpp.modelPath as NSString).deletingLastPathComponent
        guard !dir.isEmpty,
              let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [String] = []
        for n in names.sorted() where !n.hasPrefix(".") {
            guard n.lowercased().hasSuffix(".gguf") else { continue }
            let full = (dir as NSString).appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            out.append(n)
        }
        return out.map { ModelEntry(name: $0, kind: .image) }
    }

    private func vmlxInstalledModels() -> [ModelEntry] {
        let fm = FileManager.default
        var out: [String: ModelKind] = [:]

        // ① 实体包：<Models>/<org>/<model>
        let root = unifiedModelsRoot
        if let owners = try? fm.contentsOfDirectory(atPath: root.path) {
            for owner in owners where !owner.hasPrefix(".") {
                // hf-hub 是缓存布局的容器，不是 org，交给下面第 ② 段
                if owner == "hf-hub" { continue }
                // derived/ 是本项目生成的派生包目录（复制了 jang_config.json，
                // 会被 isVmlxNativePackage 判成原生包），不是用户可独立运行的模型。
                if owner == "derived" { continue }
                let dir = root.appendingPathComponent(owner)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
                for name in names where !name.hasPrefix(".") {
                    let pkg = dir.appendingPathComponent(name)
                    var pkgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue else { continue }
                    guard looksLikeModelPackage(at: pkg) else { continue }
                    // vMLX 只服务文本生成，图像扩散包不列（与 splash 同一纪律）
                    if isDiffusionPipelinePackage(at: pkg) { continue }
                    if isImageModelPackage(at: pkg) { continue }
                    // 只列 vMLX 原生（JANG / vMLX 定制）包
                    guard isVmlxNativePackage(at: pkg) else { continue }
                    out["\(owner)/\(name)"] = .chat
                }
            }
        }

        // ② HF 缓存：models--<owner>--<name>
        // repo 名里本身可能含 "--"，所以只按第一处分隔（与 huggingface_hub 解析一致）
        if let entries = try? fm.contentsOfDirectory(atPath: hfHubDir.path) {
            for e in entries where e.hasPrefix("models--") {
                let body = e.dropFirst("models--".count)
                guard let sep = body.range(of: "--") else { continue }
                let owner = String(body[body.startIndex..<sep.lowerBound])
                let name  = String(body[sep.upperBound...])
                if owner.isEmpty || name.isEmpty { continue }
                let entry = hfHubDir.appendingPathComponent(e)
                if isDiffusionHFCacheEntry(entry) { continue }
                // 判定必须落在快照目录上：不同 revision 的包内容可能完全不同
                guard let snap = hfCacheSnapshot(entry), isVmlxNativePackage(at: snap) else { continue }
                if out["\(owner)/\(name)"] == nil { out["\(owner)/\(name)"] = .chat }
            }
        }

        // fail-open：配置里的模型无论如何都要出现 —— 用户手填非 JANG 包时
        // 不至于「菜单里看不见自己在跑什么」。绝对路径不塞（不是 org/repo 形态）。
        let configured = cfg.vmlx.model
        if configured.contains("/"), !configured.hasPrefix("/"), out[configured] == nil {
            out[configured] = .chat
        }

        return out.keys.sorted().map { ModelEntry(name: $0, kind: out[$0] ?? .other) }
    }

    private func mlxInstalledModels() -> [ModelEntry] {
        let fm = FileManager.default
        // 用字典而非 Set 去重：同名条目以先出现的 TYPE 为准（list 输出不会重名，
        // 这里是防御性写法，避免引擎某天重复打印时产生两条一模一样的菜单项）。
        var out: [String: ModelKind] = [:]

        let r = run(engineBin, ["list"])
        if r.status == 0 {
            for line in r.out.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespaces)
                // 跳过表头、空行，以及引擎启动时那行 [mem] 调试输出
                if s.isEmpty || s.hasPrefix("NAME") || s.hasPrefix("[") { continue }
                let cols = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                // 首列就是 org/repo
                guard let name = cols.first, name.contains("/") else { continue }
                // derived/ 是本项目生成的派生包目录，不是用户可独立运行的模型；
                // mlx-serve list 会照实列出它，这里排除（与下面扫盘兜底同一纪律）。
                if name.hasPrefix("derived/") { continue }
                // 第 2 列 TYPE（26.11.3 实测取值：chat/completion/image/embedding/vision/audio/text）。
                // 只认「纯字母（可含连字符）」的 token 为 TYPE：第 2 列若是数字（如老版输出
                // 只有 NAME SIZE 时的 "30.8"），按 TYPE 缺失走下面的 marker 兜底，
                // 避免把尺寸误读成类型而误杀 chat 模型。
                if cols.count >= 2, !cols[1].isEmpty,
                   cols[1].allSatisfy({ $0.isLetter || $0 == "-" }) {
                    if out[name] == nil { out[name] = ModelKind(listType: cols[1]) }
                    continue
                }
                // TYPE 缺失 / 无法解析的兜底：按盘上包 marker 判分区（model_index.json 的
                // 扩散管线，或 config.json 的 image 分区 —— 见 isImageModelPackage）。
                // 选「marker 判定」而非「保守排除」，是因为老版 list 只输出 NAME 一列，
                // 保守排除会把整个 chat 菜单清空（误杀正常 chat 模型）；marker 判定
                // 对老输出保持既有行为，同时让图像包落到正确的那一组。
                if out[name] == nil {
                    out[name] = isImageModelPackage(at: mlxModelsDir.appendingPathComponent(name))
                        ? .image : .chat
                }
            }
        }

        if out.isEmpty {
            // 兜底扫盘只在 `list` 完全没给出可解析的条目时才做（引擎没装 / 被换过 /
            // 输出格式彻底变了）。**注意不能改成「没有 chat 模型就扫盘」**：那样
            // 引擎如实报告 embedding/audio 时会被扫盘分支重新标成 chat，反而制造误混。
            if let owners = try? fm.contentsOfDirectory(atPath: mlxModelsDir.path) {
                for owner in owners where !owner.hasPrefix(".") {
                    // derived/ 为派生包目录，与上面 list 分支的排除保持一致
                    if owner == "derived" { continue }
                    let dir = mlxModelsDir.appendingPathComponent(owner)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                        for name in names where !name.hasPrefix(".") {
                            let pkg = dir.appendingPathComponent(name)
                            var pkgIsDir: ObjCBool = false
                            guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue else { continue }
                            // 只收「看起来是模型包」的目录（config.json / model_index.json /
                            // *.safetensors）：模型库里混放的非模型目录（如 WorkBuddy/files）
                            // 旧逻辑会当成幻影模型列进菜单，这里一并排除（同一根因的扫描无判定问题）。
                            guard looksLikeModelPackage(at: pkg) else { continue }
                            // 按 marker 分区（与 list 分支的兜底共用 isImageModelPackage，单一真相）：
                            // 图像包落进图像组而不是被丢掉 —— 分组已经隔离了混排风险，
                            // 且这条兜底路径同样不该让用户选不到图像模型。
                            out["\(owner)/\(name)"] = isImageModelPackage(at: pkg) ? .image : .chat
                        }
                    }
                }
            }
        }

        // 只列本机真实已下载的模型：配置模型不再强插 ——
        // 没下载就不该出现在菜单里（无勾选是预期行为，状态栏 KPI 行仍显示配置名）。
        // 排序按名字（稳定、可预期）；.other 类型交给 modelItems 丢掉。
        return out.keys.sorted().map { ModelEntry(name: $0, kind: out[$0] ?? .other) }
    }

    private func splashInstalledModels() -> [String] {
        let fm = FileManager.default
        var out = Set<String>()

        // 1) App 托管目录：<models>/<owner>/<name>
        //    用 engineModelsDir 而非 splashModelsDir，这样"手动指定的目录"也生效
        if let owners = try? fm.contentsOfDirectory(atPath: engineModelsDir.path) {
            for owner in owners where !owner.hasPrefix(".") {
                let dir = engineModelsDir.appendingPathComponent(owner)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                    for name in names where !name.hasPrefix(".") {
                        // 与第 3 步一致：只收**目录**。把文件放进 <owner>/ 下（实测
                        // KasugaiSakura/ 里就散落着 qwen-image-2.1-UC-Q5_K_M.gguf 与
                        // *.safetensors）时，旧逻辑会把它们拼成 "owner/file.gguf" 当模型
                        // 列出来 —— 一条永远起不来的幻影条目。splash 的可服务单元是包目录，
                        // 不是裸文件。
                        let pkg = dir.appendingPathComponent(name)
                        var pkgIsDir: ObjCBool = false
                        guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue
                        else { continue }
                        // 只收 splash 能独立服务的包（单一判据 isServableSplashPackage）：
                        // 图像扩散包 / HF 缓存容器 / 草稿头 / 组件与空目录一律不进菜单。
                        // 读不到目录内容时该判定 fail-open 保留，不误杀真模型。
                        if !isServableSplashPackage(at: pkg, entryName: name) { continue }
                        out.insert("\(owner)/\(name)")
                    }
                }
            }
        }

        // 2) HF 缓存：models--<owner>--<name>
        // repo 名里本身可能含 "--"，所以只按第一处分隔（和 huggingface_hub 的解析方式一致）。
        if let entries = try? fm.contentsOfDirectory(atPath: hfHubDir.path) {
            for e in entries where e.hasPrefix("models--") {
                let body = e.dropFirst("models--".count)
                guard let sep = body.range(of: "--") else { continue }
                let owner = String(body[body.startIndex..<sep.lowerBound])
                let name  = String(body[sep.upperBound...])
                if owner.isEmpty || name.isEmpty { continue }
                // 真实文件在 snapshots/<rev>/ 下，进快照判包类型：图像扩散包排除。
                // 快照读不到 → 保留（fail-open，维持既有「有条目就列出」行为，不误杀）。
                let entry = hfHubDir.appendingPathComponent(e)
                if isDiffusionHFCacheEntry(entry) { continue }
                // vMLX 原生包（如 JANG 量化）只在 vmlx 引擎下可用，未在 splash 转换过，
                // 列进 splash 菜单只会误导；判定同样落在快照目录上，读不到则 fail-open 保留。
                if let snap = hfCacheSnapshot(entry), isVmlxNativePackage(at: snap) { continue }
                // 草稿头 / 投机解码头（`*-DFlash2`、`*-Draft`、`draft-*`）：**任意 owner**
                // 都不是可独立服务的目标模型。先按容器名判 —— 容器名就是真实模型名，且这条
                // 不依赖 `refs/main`（只落了 snapshots、没写 refs/main 的条目也要拦住）。
                // 这是改动前 `incoai/*-DFlash2` 全局过滤的替代：旧逻辑只认一个 owner，
                // 漏掉了 RadixArk / acme 这类别的 owner 的草稿头。
                if isDraftHeadEntryName(name) { continue }
                // 布局 / 载荷规则必须落在**快照目录**上：容器目录自身没有载荷，且 `e` 是
                // `models--<owner>--<name>`，整体喂给 isServableSplashPackage 会命中规则②
                // 的 `models--` 前缀判定，把整份 HF 缓存列表清空（QA 已实证）。
                // 快照读不到（未下完 / 无 refs/main）→ fail-open 保留，不误杀。
                if let snap = hfCacheSnapshot(entry),
                   !isServableSplashPackage(at: snap, entryName: name) { continue }
                out.insert("\(owner)/\(name)")
            }
        }

        // 3) 当前模型所在的**外部模型库**（profile 的 serveModelDir → `--model-dir`）。
        //
        // 上面两处只覆盖「App 托管目录」与「HF 缓存」。但用户完全可以把模型包放在
        // 自己的目录里，靠 `--model-dir` 指过去 —— 那时模型包**不在上面任何一处**，
        // 清单里就没有它，于是「选中某个模型后再打开 Model 菜单，当前模型不见了、
        // 无法打勾」。image 侧的 `sdcppInstalledModels` 天然没这个问题：它的清单就是
        // 从当前模型所在目录枚举出来的。这里对齐同一语义：把 serveModelDir 的**同级**
        // 实体包也列进来，让「当前模型 + 同库其他模型」都能被选到。
        //
        // 只按 `<org>/<name>` 这一级展开（cfg.model 的写法就是 owner/name）。
        // 用「路径拼出的 id 是否等于 cfg.model」把布局校验住：若用户把包直接放在
        // /Users/mrt/Models 下（只有一级），拼出来的 owner 会是 "Models"，
        // 同级扫描就会把整个模型根当成一个 org 列出垃圾条目 —— 这种情况直接跳过
        //（当前模型仍由最后一步兜底，不会丢）。
        if !cfg.serveModelDir.isEmpty {
            let cur     = URL(fileURLWithPath: cfg.serveModelDir).standardizedFileURL
            let name    = cur.lastPathComponent
            let ownerDir = cur.deletingLastPathComponent()
            let owner   = ownerDir.lastPathComponent
            if !owner.isEmpty, !name.isEmpty, cfg.model == "\(owner)/\(name)",
               let siblings = try? fm.contentsOfDirectory(atPath: ownerDir.path) {
                for s in siblings where !s.hasPrefix(".") {
                    let pkg = ownerDir.appendingPathComponent(s)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkg.path, isDirectory: &isDir), isDir.boolValue
                    else { continue }
                    // 与第 1 步同一判据（单一真相）：只收 splash 能独立服务的包。
                    if !isServableSplashPackage(at: pkg, entryName: s) { continue }
                    out.insert("\(owner)/\(s)")
                }
            }
        }

        // 4) 统一模型库根（`~/Models`）的两级 `<owner>/<name>` 布局。
        //
        // **为什么需要第四个源**：上面三步各自只覆盖一个**特定**位置 —— 第 1 步是 App 托管
        // 的单一 discovery 目录、第 2 步是 HF 缓存（`models--*` 容器）、第 3 步是**当前模型
        // 所在 owner 的同级包**（只展开 `/Users/mrt/Models/dealignai/` 这一级）。而用户的
        // 实体模型库是**跨 owner** 的：`~/Models/unsloth/Qwen4-35B-A3B-GGUF` 与
        // `~/Models/dealignai/Qwen4-35B-A3B-UNCENSORED-GGUF` 同属一棵树，owner 却不同 ——
        // 当前跑 dealignai 时第 3 步只展开 dealignai/，unsloth/ 下的包**永远不会**被看到，
        // 用户明明下好了却选不到。这就是需要第四步的全部理由。
        //
        // **为什么扫 `~/Models` 是安全的**：它不是"任意目录"，而是 vMLX / sd.cpp 两个引擎
        // 共用的统一模型库根（见 unifiedModelsRoot 的说明），里面摊着大量**不属于 splash**
        // 的东西。之所以仍能安全枚举，是因为下面复用**唯一判据** isServableSplashPackage：
        // 图像扩散包（Qwen/Qwen-Image-2.1）、HF 缓存容器（hf-hub/models--*）、草稿头
        // （RadixArk/*-Dflash2）、组件目录（KasugaiSakura/text_encoders、vae）与空目录
        // 全部由它挡住，这里**不新造任何判定**（单一真相原则）。
        //
        // **去重守卫**：用户完全可以把"手动指定模型目录"设成 `~/Models` 本身，那时第 1 步
        // 已经枚举过同一棵树。`out` 是 Set 不会出错，但每多一层目录 IO 都白花，所以路径
        // 相同就直接跳过。engineModelsDir 已内含 activeModelDirOverride 覆盖语义，直接比
        // 它的 standardizedFileURL.path 即可（尾部斜杠 / `..` / 软链都能归一）。
        if unifiedModelsRoot.standardizedFileURL.path
            != engineModelsDir.standardizedFileURL.path,
           let libOwners = try? fm.contentsOfDirectory(atPath: unifiedModelsRoot.path) {
            for owner in libOwners where !owner.hasPrefix(".") {
                let ownerDir = unifiedModelsRoot.appendingPathComponent(owner)
                var isOwnerDir: ObjCBool = false
                guard fm.fileExists(atPath: ownerDir.path, isDirectory: &isOwnerDir),
                      isOwnerDir.boolValue else { continue }
                // 读不到 owner 目录内容就跳过（不是"确认空目录"，但也没东西可列）
                guard let libNames = try? fm.contentsOfDirectory(atPath: ownerDir.path)
                else { continue }
                for name in libNames where !name.hasPrefix(".") {
                    // 与第 1 步同一理由：只收**目录**。`KasugaiSakura/` 下散落着
                    // qwen-image-2.1-UC-Q5_K_M.gguf 与 *.safetensors，收裸文件会造出
                    // 永远起不来的幻影条目 —— splash 的可服务单元是包目录，不是裸文件。
                    let pkg = ownerDir.appendingPathComponent(name)
                    var isPkgDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkg.path, isDirectory: &isPkgDir),
                          isPkgDir.boolValue else { continue }
                    // 与第 1 / 3 步同一判据（单一真相）：非 splash 可服务的包一律不进菜单。
                    // 读不到目录内容时该判定 fail-open 保留，不误杀真模型。
                    if !isServableSplashPackage(at: pkg, entryName: name) { continue }
                    out.insert("\(owner)/\(name)")
                }
            }
        }

        // 过滤不可独立运行的包（只影响菜单显示，不删配置、不动缓存目录）：
        //  1) *-Splash（**任意 owner**、大小写不敏感）：Splash 1.3.1 起彻底不加载
        //     （官方 breaking change，Config 解码层已把老配置迁移到 mlx-community 替代）。
        //     列出来会误导用户选中、随后静默迁移到未下载的替代并触发下载。
        //     注意：这个排除**保留**是有意为之 —— 虽然 isServableSplashPackage 会因
        //     layout.json 把它们判为「有载荷」而放行，但引擎已经不再加载这种格式，
        //     能加载 ≠ 该列出。后缀判定必须小写化：全文件其它名字判定都走 lowercased()，
        //     这里曾是唯一例外，`foo-splash` 会漏网。
        //  2) 草稿头 / 投机解码头（*-DFlash2、*-Draft、draft-*）：**不在这里**判，统一由
        //     isServableSplashPackage 的规则③（isDraftHeadEntryName）负责。四个扫盘来源
        //     都调了它：第 1 步（App 托管包，直接传包目录）、第 3 步（外部模型库同级包）、
        //     第 4 步（统一模型库根的跨 owner 实体包）、第 2 步（HF 缓存，传**快照目录** +
        //     剥离前缀的真实名，容器目录不能直接用）。
        // 其余一律保留（fail-open）。
        out = out.filter { id in
            let name = id.split(separator: "/").last.map(String.init) ?? id
            return !name.lowercased().hasSuffix("-splash")
        }
        // 5) 兜底：当前配置的模型**必须**在清单里。
        //
        // 前四步都是「扫盘」。但当前模型的解析路径可能完全在扫盘范围外：
        // 托管目录被手动改过、包被移到别处、serveModelDir 指向一级目录（第 3 步跳过）……
        // 只要它不在清单里，Model 菜单就既显示不出勾选、也无法「取消重选」当前模型 ——
        // 用户看到的就是「选中之后再打开菜单，当前模型消失了」。
        //
        // 这一行不改配置、不触发下载，纯粹保证「当前项可见且可勾选」。空串跳过
        //（未设置模型时不制造幻影条目）。image 侧无此需求：它的清单源自当前模型目录。
        //
        // 形态守卫（与 vmlxInstalledModels 的 configured 守卫同款）：splash 的模型 id
        // 是 owner/name，必含 "/" 且不以 "/" 开头（绝对路径不是合法的 splash 模型 id）。
        // 没有它会怎样：cfg.model 一旦被写脏（历史 bug —— Image 的条目误绑
        // pickChatModel，把扩散模型文件名写进了这里），这条兜底会把脏值照原样塞进
        // Chat 菜单，制造一个点了就错的幻影条目。
        if cfg.model.contains("/"), !cfg.model.hasPrefix("/") { out.insert(cfg.model) }

        // 只列本机真实存在的模型：除「当前正在用的那一个」外不设兜底清单。
        // 扫盘为空且当前模型也为空时返回空，由 modelItems 展示 "(no downloaded models)"。
        return out.sorted()
    }

    // MARK: 动作

    // ── Open 子菜单的动作。成对 selector + `withTab` 定上下文：
    // 日志路径（engineLogErrPath）、模型目录（engineModelsDir）、Web UI 地址（baseURL）
    // 全是读全局量的计算属性，所以必须先把上下文切到目标页签再取路径。
    // 这些动作在主线程同步执行、执行时菜单已关闭，不存在并发读者（同 withTab 的说明）。
    @objc func openWebUI(_ sender: Any?) { openWebUITab(tabOf(sender)) }
    @objc func openChatWebUI() { openWebUITab(.chat) }
    @objc func openImageWebUI() { openWebUITab(.image) }
    private func openWebUITab(_ tab: Tab) {
        followTab(tab)
        let url = withTab(tab) { baseURL }
        guard let u = URL(string: url) else { return }
        NSWorkspace.shared.open(u)
    }

    @objc func copyBaseURL(_ sender: Any?) { copyBaseURLTab(tabOf(sender)) }
    @objc func copyChatBaseURL() { copyBaseURLTab(.chat) }
    @objc func copyImageBaseURL() { copyBaseURLTab(.image) }
    private func copyBaseURLTab(_ tab: Tab) {
        followTab(tab)
        let url = withTab(tab) { baseURL }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url + "/v1", forType: .string)
    }

    @objc func openLogs(_ sender: Any?) { openLogsTab(tabOf(sender)) }
    @objc func openChatLogs() { openLogsTab(.chat) }
    @objc func openImageLogs() { openLogsTab(.image) }
    private func openLogsTab(_ tab: Tab) {
        followTab(tab)
        // 按引擎分发：mfluxible 的日志在 ~/.mfluxible/logs/mfluxible-<port>.log
        let path = withTab(tab) { engineLogErrPath }
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc func openModelDir(_ sender: Any?) { openModelDirTab(tabOf(sender)) }
    @objc func openChatModelDir() { openModelDirTab(.chat) }
    @objc func openImageModelDir() { openModelDirTab(.image) }
    private func openModelDirTab(_ tab: Tab) {
        followTab(tab)
        let dir = withTab(tab) { engineModelsDir }
        NSWorkspace.shared.open(dir)
    }

    @objc func openConfigDir() { NSWorkspace.shared.open(appSupportDir) }

    /// 启动指定页签的引擎。
    ///
    /// 成对 selector（`startChatService` / `startImageService`）只是把页签固化到
    /// 编译期，真正的逻辑都在这里 —— 见 `tabOf` 上关于为什么不用 `sender.parent` 的说明。
    @objc func startService(_ sender: Any?) { startTab(tabOf(sender)) }

    @objc func startChatService() { startTab(.chat) }
    @objc func startImageService() { startTab(.image) }

    private func startTab(_ tab: Tab) {
        followTab(tab)
        let s = slotFor(tab)
        // 暂停态下"启动"即"继续"（按该 slot 判，不看另一侧）
        if Service.paused(s) {
            print("[Splash-MLX] [\(tab.displayName)] \(Service.resume(s))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
            return
        }
        setStarting(tab, true)
        rebuildMenu()
        let cfgNow = cfg
        DispatchQueue.global().async { [weak self] in
            let msg = Service.start(cfg: cfgNow, s)
            print("[Splash-MLX] [\(tab.displayName)] \(msg)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.setStarting(tab, false)
                self?.refresh()
            }
        }
    }

    @objc func pauseService(_ sender: Any?) { pauseTab(tabOf(sender)) }
    @objc func pauseChatService() { pauseTab(.chat) }
    @objc func pauseImageService() { pauseTab(.image) }

    private func pauseTab(_ tab: Tab) {
        followTab(tab)
        print("[Splash-MLX] [\(tab.displayName)] \(Service.pause(slotFor(tab)))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
    }

    /// 端口被外部进程占用时：先杀掉它，再由本 App 重新拉起，纳入托管
    @objc func takeOver(_ sender: Any?) { takeOverTab(tabOf(sender)) }
    @objc func takeOverChat() { takeOverTab(.chat) }
    @objc func takeOverImage() { takeOverTab(.image) }

    private func takeOverTab(_ tab: Tab) {
        followTab(tab)
        let s = slotFor(tab)
        setStarting(tab, true)
        rebuildMenu()
        let cfgNow = cfg
        DispatchQueue.global().async { [weak self] in
            // 只接管本 slot 的端口：另一个引擎占着它自己的端口，绝不能被连带杀掉
            let killed = Service.pidsOnPort(s)
            for p in killed { kill(p, SIGTERM) }
            Thread.sleep(forTimeInterval: 1.5)
            for p in Service.pidsOnPort(s) { kill(p, SIGKILL) }
            try? FileManager.default.removeItem(at: s.pidURL)
            let msg = Service.start(cfg: cfgNow, s)
            print("[Splash-MLX] [\(tab.displayName)] take-over: killed external process(es) [\(killed.map(String.init).joined(separator: ","))]; \(msg)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.setStarting(tab, false)
                self?.refresh()
            }
        }
    }

    /// 退出前停掉**两个**引擎。
    ///
    /// 双引擎并行后，只停激活页签会把另一侧留成孤儿：App 退了、菜单栏图标没了，
    /// 那个进程继续抱着几十 GB 内存和端口不放，用户完全看不出它还在（与 build.sh
    /// 里那条"pkill App 不会杀引擎子进程"的教训是同一个坑）。
    @objc func confirmQuit() {
        // 列出真正会被停掉的引擎，让用户确认前就看清影响面（可能有一个、两个或零个）
        let live = Tab.allCases.filter { t in
            let s = slotFor(t)
            return Service.managed(s) || Service.status(s).up
        }
        let detail = live.isEmpty
            ? "No engine is currently running."
            : live.map { t in
                let s = slotFor(t)
                return "· \(t.displayName): \(s.engine.displayName) — \(s.model(in: cfg))"
              }.joined(separator: "\n")
        let a = NSAlert()
        a.messageText = "Quit Splash-MLX?"
        a.informativeText = """
        Quitting stops BOTH engines:
        \(detail)

        Reopen Splash-MLX to start them again.
        """
        a.alertStyle = .warning
        a.addButton(withTitle: live.isEmpty ? "Quit" : "Quit and stop services")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if anyStopping {
            // SIGTERM 已发出：引擎是独立会话进程，App 退出后它仍会自行落盘退出，
            // 不会被连带强杀 —— 直接 terminate 即可，不必再等窗口。
            NSApp.terminate(nil)
            return
        }
        stopAllEngines { NSApp.terminate(nil) }
    }

    /// 停掉**两个**页签的引擎，完成后回调。
    ///
    /// 双引擎并行后，退出时只停激活那一侧会把另一侧留成孤儿：App 退了、菜单栏图标
    /// 没了，那个进程继续抱着几十 GB 内存和端口不放，用户完全看不出它还在
    /// （与 build.sh 里"pkill App 不会杀引擎子进程"是同一个坑）。
    ///
    /// 两侧都标停机过渡态：菜单在等待期间对两个页签都显示"正在停止…"，
    /// 避免用户以为某一侧没被停掉而重复下发。落盘窗口最长 46s（mlx 档），
    /// 所以全程在后台队列，主线程不死等 —— 否则退出时菜单栏会卡死到强杀。
    func stopAllEngines(completion: @escaping () -> Void) {
        for t in Tab.allCases { setStopping(t, true) }
        rebuildMenu()
        let cfgNow = cfg
        // 两个 slot 在主线程取好值：停机窗口可能长达 46s，期间配置不该再影响目标
        let slots = Tab.allCases.map { slot(cfgNow, $0) }
        DispatchQueue.global().async {
            // 顺序停：先 Chat 再 Image。两侧各自走完整落盘窗口，互不干扰
            // （pidfile 与端口都是 per-slot 的）。
            for s in slots {
                let msg = Service.stop(cfg: cfgNow, s)
                print("[Splash-MLX] [\(s.tab.displayName)] quit: \(msg)")
            }
            DispatchQueue.main.async { completion() }
        }
    }

    @objc func toggleModelName() {
        cfg.showModelName.toggle()
        cfg.save()
        applyStatusButton()
    }

    @objc func toggleShowSpeed() {
        cfg.showSpeed.toggle(); cfg.save(); applyStatusButton()
    }

    @objc func stopService(_ sender: Any?) { stopTab(tabOf(sender)) }
    @objc func stopChatService() { stopTab(.chat) }
    @objc func stopImageService() { stopTab(.image) }

    private func stopTab(_ tab: Tab) {
        followTab(tab)
        let s = slotFor(tab)
        // 优雅停机窗口按引擎分档（Splash 16s / mlx 46s / mfluxible 8s），轮询提前退出；
        // 全程后台队列 + "正在停止…"过渡态，主线程不阻塞。
        guard !isStopping(tab) else { return }   // 落盘窗口内重复下发会打断写入
        setStopping(tab, true)
        rebuildMenu()
        let cfgNow = cfg
        DispatchQueue.global().async { [weak self] in
            let msg = Service.stop(cfg: cfgNow, s)
            print("[Splash-MLX] [\(tab.displayName)] \(msg)")
            DispatchQueue.main.async {
                self?.setStopping(tab, false)
                self?.refresh()
            }
        }
    }

    @objc func restartService(_ sender: Any?) { restartTab(tabOf(sender)) }
    @objc func restartChatService() { restartTab(.chat) }
    @objc func restartImageService() { restartTab(.image) }

    /// 重启指定页签。抽出来是因为 `askRestart`（改参数后询问是否重启）也要用它，
    /// 而那条路径没有 sender —— 它重启的就是用户刚刚改动的那一侧。
    private func restartTab(_ tab: Tab) {
        followTab(tab)
        // 两阶段过渡态：先"正在停止…"（落盘窗口最长 46s），停完再"loading model…"。
        // 全程后台队列，主线程不阻塞；CLI 仍走 Service.restart 的同步合并路径。
        // 停机中收到重启请求（如改参数后的 askRestart）：不打断落盘，停完后用户再启。
        guard !isStopping(tab) else { refresh(); return }
        setStopping(tab, true)
        rebuildMenu()
        let cfgNow = cfg
        // 同一个 slot 贯穿"停→启"两阶段：中途切页签不该把重启打到另一个引擎上
        let s = slot(cfgNow, tab)
        DispatchQueue.global().async { [weak self] in
            let stopMsg = Service.stop(cfg: cfgNow, s)
            print("[Splash-MLX] [\(tab.displayName)] restart: \(stopMsg)")
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.setStopping(tab, false)
                self.setStarting(tab, true)
                self.rebuildMenu()
            }
            let msg = Service.start(cfg: cfgNow, s)
            print("[Splash-MLX] [\(tab.displayName)] \(msg)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.setStarting(tab, false)
                self?.refresh()
            }
        }
    }

    /// 把当前这 9 个模型绑定型参数存成「当前模型的参数档」（`profiles` 的显式入口）。
    ///
    /// 用户改完参数后点一下，这组值就认领到当前模型名下；之后切走再切回来，
    /// 参数自动恢复（见 `Config.selectModel`）。已存在条目会被**覆盖** ——
    /// 用户点这一项的意图就是「以当前这组参数为准」。
    @objc func saveCurrentModelProfile() {
        let onSplash = withTab(.chat) { activeEngine == .splash }
        guard onSplash else { return }
        let key = cfg.model
        guard !key.isEmpty else { return }
        cfg.profiles[key] = cfg.snapshotModelProfile()
        cfg.save()
        alert(title: "Launch params saved",
              message: "Saved the current launch params for:\n\(key)\n\n"
                     + "They are applied automatically whenever this model is selected.")
        refresh()
    }

    /// 选模型。成对 selector 把页签固定到编译期：
    /// `setCurrentModel` 按 `activeEngine` 分发写入哪套子配置，而菜单项是在
    /// `withTab(...)` 里构建的、点击时全局上下文可能已指向另一侧 —— 靠 selector
    /// 重新把上下文切回去，才能保证写的是正确那一侧的模型字段。
    /// 模型名仍走 `representedObject`（与页签不冲突，因为页签由 selector 承载）。
    @objc func pickModel(_ sender: NSMenuItem) { pickModelIn(tabOf(sender), sender) }
    @objc func pickChatModel(_ sender: NSMenuItem) { pickModelIn(.chat, sender) }
    @objc func pickImageModel(_ sender: NSMenuItem) { pickModelIn(.image, sender) }

    private func pickModelIn(_ tab: Tab, _ sender: NSMenuItem) {
        followTab(tab)
        guard let m = sender.representedObject as? String else { return }
        withTab(tab) { setCurrentModel(m) }
        // Image 页签选中**引擎不认识的包**时立刻解释原因，而不是等重启后引擎
        // 在 import 期抛 Unknown model 让用户自己翻日志。文案由 MfluxibleCompat 给，
        // 它同时覆盖三种情形：本地路径 / 拼错的 key / 未下载的已知 key。
        if tab == .image, warnIfImageModelIncompatible(m) { return }
        askRestart("Model switched to \(m)", tab: tab)
    }

    /// Image 页签的模型体检。返回 true 表示**已经弹过提示**，调用方不要再弹 restart
    /// 对话框 —— 两个模态框连着弹会让用户以为点错了。
    ///
    /// 只在 `.localPathNotAccepted` 时弹；`needsDownload` 属于正常流程（首次启动下载），
    /// 不打扰；`unknown`（venv 坏了探不到）更是绝不能拦 —— fail-open。
    @discardableResult
    private func warnIfImageModelIncompatible(_ selection: String) -> Bool {
        // sd.cpp 不走 mfluxible 的 MODELS 表规则 —— 它接受任意 .gguf 路径。
        // 对它唯一的"体检"是文件是否存在，而 setCurrentModel 的 sdcpp 分支
        // 已经把文件名解析成绝对路径、pickCustom 那条路还会当场校验存在性。
        // 所以这里直接放行，套 mfluxible 的规则只会误报 .localPathNotAccepted。
        if activeEngine == .sdcpp {
            let resolved = cfg.sdcpp.modelPath
            guard !resolved.isEmpty,
                  FileManager.default.fileExists(atPath: resolved) else {
                appendEngineLog("[Splash-MLX] sd.cpp: diffusion model not found at \(resolved)")
                let a = NSAlert()
                a.messageText = "找不到这个扩散模型文件"
                a.informativeText = resolved.isEmpty
                    ? "没有设置扩散模型路径。"
                    : "路径不存在：\n\(resolved)"
                a.alertStyle = .warning
                a.addButton(withTitle: "知道了")
                NSApp.activate(ignoringOtherApps: true)
                a.runModal()
                refresh()
                return true
            }
            return false
        }
        let verdict = MfluxibleCompat.check(selection, hfHub: hfHubDir)
        guard verdict.shouldWarn else { return false }
        // 结论同时落引擎日志：弹窗关掉之后仍可追溯，与 memory precheck 同一纪律。
        appendEngineLog("[Splash-MLX] model compat: \(verdict.summary)")
        let a = NSAlert()
        a.messageText = "这个模型 mfluxible 加载不了"
        a.informativeText = verdict.detail.isEmpty ? verdict.summary : verdict.detail
        a.alertStyle = .warning
        a.addButton(withTitle: "知道了")
        a.addButton(withTitle: "仍要重启尝试")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            refresh()
            return true
        }
        askRestart("Model switched to \(selection)", tab: .image)
        return true
    }

    @objc func pickCustomModel() { pickCustomModelIn(tabOf(nil)) }

    /// 通用的「按 sender.tag 弹输入框」入口。
    ///
    /// 与既有的 `pickCustom(_:)` 的区别：那个只从菜单项触发（sender 是 NSMenuItem），
    /// 且 tag 覆盖了全部引擎；这个是为 sd.cpp 面板的「Set path…」这类入口准备，
    /// 直接复用 `customSpec` 的文案 + `pickCustom` 的校验写入逻辑 —— 不重复实现第二份。
    /// 之所以要多一层，是因为那些菜单项的 selector 必须带 sender（`pickCustomForTag(_:)`），
    /// 而 `pickCustom(_:)` 本身也是那个签名，所以直接转调即可。
    @objc func pickCustomForTag(_ sender: NSMenuItem) { pickCustom(sender) }
    @objc func pickChatCustomModel() { pickCustomModelIn(.chat) }
    @objc func pickImageCustomModel() { pickCustomModelIn(.image) }

    private func pickCustomModelIn(_ tab: Tab) {
        followTab(tab)
        // 文案与默认值都按目标页签的引擎取，所以整段包在 withTab 里
        let (msg, current) = withTab(tab) { () -> (String, String) in
            let m: String
            switch activeEngine {
            case .mlx:       m = "Model directory path, or org/repo from the model library"
            case .splash:    m = "Hugging Face repository, in owner/repo form"
            case .mfluxible: m = "Built-in model key (e.g. qwen-image-2.1); downloaded on first start"
            case .vmlx:      m = "Hugging Face repository in owner/repo form, or a local directory path"
            case .sdcpp:     m = "Path to a .gguf diffusion model (absolute, or file name in the current folder)"
            }
            return (m, currentModel)
        }
        guard let v = askString(title: "Custom model", message: msg,
                                defaultValue: current), !v.isEmpty else { return }
        withTab(tab) { setCurrentModel(v) }
        if tab == .image, warnIfImageModelIncompatible(v) { return }
        askRestart("Model switched to \(v)", tab: tab)
    }

    @objc func pickValue(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? String else { return }
        switch sender.tag {
        case kTagMaxMemory:      cfg.maxMemory = v
        case kTagMaxContext:     cfg.maxContext = v
        case kTagPort:           cfg.port = v
        case kTagMaxRequestSize: cfg.maxRequestSize = v
        case kTagMaxImagePixels: cfg.maxImagePixels = v
        case kTagCacheDisk:      cfg.maxCacheDisk = v
        case kTagReasoningEffort: cfg.reasoningEffort = v
        case kTagKvFormat:       cfg.kvFormat = v
        case kTagDraftModel:     cfg.draftModel = v
        case kTagRevision:       cfg.revision = v
        case kTagLanguageOnly:   cfg.languageOnly = (v == "off")
        // ── Splash 1.2.x 新增。布尔项的 "on"/"off" 方向与菜单标签语义对齐（见各菜单项）
        case kTagSplashHost:      cfg.host = v
        case kTagIdleRelease:     cfg.idleRelease = v
        case kTagDecodeShare:     cfg.decodeShare = v
        case kTagRequestTimeout:  cfg.requestTimeout = v
        case kTagQueueSize:       cfg.queueSize = v
        case kTagAllowedOrigin:   cfg.allowedOrigin = v
        case kTagPersistentCache: cfg.persistentCache = (v == "on")
        case kTagCacheDir:        cfg.cacheDir = v
        case kTagOffline:         cfg.offline = (v == "on")
        case kTagAllowIdleSleep:  cfg.allowIdleSleep = (v == "off")
        // ── Splash 1.3.x–1.7.1 新增外露项。布尔项方向与菜单标签语义对齐：
        // "ANE enabled" 对应 on → disableAne=false
        case kTagSplashDisableAne:     cfg.disableAne = (v == "off")
        case kTagSplashMaxConcurrent:  cfg.maxConcurrentRequests = v
        case kTagSplashThinkingBudget: cfg.thinkingTokenBudget = v
        // ── Splash 1.7.4 / 1.7.5 新增 4 项（choiceItems 的档位值，含 "Engine default" 传来的空串；
        // 自由文本入口的校验在 pickCustom 做。**给某 tag 加了档位就必须在这里登记 case** ——
        // 兜底分支是 `return`，漏登记不会编译报错，只会让点击被静默吞掉）
        case kTagSplashShutdownTimeout:  cfg.shutdownTimeout = v
        case kTagSplashDraftRevision:    cfg.draftRevision = v
        case kTagSplashWeights:          cfg.weights = v
        case kTagSplashCacheHistSpacing: cfg.cacheHistorySpacing = v
        // ── MLX 专属（写入 cfg.mlx，与 Splash 那套完全隔离）
        case kTagMlxPort:        cfg.mlx.port = v
        case kTagMlxHost:        cfg.mlx.host = v
        case kTagMlxCtx:         cfg.mlx.ctxSize = v
        case kTagMlxKvQuant:     cfg.mlx.kvQuant = v
        case kTagMlxPrefixDisk:  cfg.mlx.prefixCacheDisk = v
        case kTagMlxPrefixMem:   cfg.mlx.prefixCacheMem = v
        case kTagMlxPrefixEnt:   cfg.mlx.prefixCacheEntries = v
        case kTagMlxResident:    cfg.mlx.maxResidentModels = v
        case kTagMlxResidentMem: cfg.mlx.maxResidentMem = v
        case kTagMlxIdle:        cfg.mlx.idleEvictSecs = v
        case kTagMlxDrafter:     cfg.mlx.drafter = v
        case kTagMlxVision:      cfg.mlx.noVision = (v == "off")
        case kTagMlxMetrics:     cfg.mlx.metrics = (v == "on")
        case kTagMlxMTP:         cfg.mlx.mtpMode = v
        case kTagMlxPLD:         cfg.mlx.enablePLD = (v == "on")
        // ── MLX 26.10.1 新增
        case kTagMlxPleGpu:          cfg.mlx.pleGpu = (v == "on")
        case kTagMlxOsReserveGib:    cfg.mlx.osReserveGib = v
        case kTagMlxSkipMemPreflight: cfg.mlx.skipMemPreflight = (v == "off")
        case kTagMlxNoPreventSleep:  cfg.mlx.noPreventSleep = (v == "off")
        case kTagMlxMtpGreedyTail:   cfg.mlx.mtpGreedyTail = (v == "on")
        case kTagMlxMtpDepth:        cfg.mlx.mtpDepth = v
        case kTagMlxMaxMtpCtx:       cfg.mlx.maxMtpCtx = v
        case kTagMlxDecodeAttnQuant: cfg.mlx.noDecodeAttnQuant = (v == "off")
        case kTagMlxReasoningBudget: cfg.mlx.reasoningBudget = v
        case kTagMlxEngine:          cfg.mlx.ggufEngine = v
        case kTagMlxMlxGguf:         cfg.mlx.mlxGguf = (v == "on")
        case kTagMlxDspark:          cfg.mlx.dspark = (v == "on")
        case kTagMlxLanShare:        cfg.mlx.lanShare = v
        case kTagMlxLanDiscover:     cfg.mlx.lanDiscover = (v == "on")
        // ── mlx-serve 26.11.x 新增外露项："Load plugins" 对应 on → noPlugins=false
        case kTagMlxNoPlugins:       cfg.mlx.noPlugins = (v == "off")
        // ── mlx-serve 图像（媒体 DiT）专属外露项。--w8a8 是三态（""/"on"/"off"），
        // choiceItems 直接给字面值；--ane-image 是布尔（"on"→true）；
        // --ane-split / --max-concurrent 收档位值（都是封闭枚举里的白名单值，
        // 自由文本入口的 0..1 / 正整数校验在 pickCustom 做）。
        // 只有当前是图像模型时菜单才允许点（cap: .imageOnly + validateMenuItem 兜底），
        // 所以这里不必再判分区 —— 能走到就说明是图像模型。
        //
        // 纪律：**给某个 tag 加了 choiceItems/boolItems 档位，就必须在这里登记 case** ——
        // switch 的兜底分支会直接 return，漏登记不会编译报错，而是让用户的点击被
        // 静默吞掉（不写 cfg、不 save、不提示重启），菜单上却仍显示可点。
        case kTagMlxW8a8:            cfg.mlx.w8a8 = v
        case kTagMlxAneImage:        cfg.mlx.aneImage = (v == "on")
        case kTagMlxAneSplit:        cfg.mlx.aneSplit = v
        case kTagMlxMaxConcurrent:   cfg.mlx.maxConcurrent = v
        // ── mfluxible（图像引擎，写入 cfg.mfluxible）。改 model/quantize/lora 任一项后
        // askRestart 会提示重启 —— LoRA/量化是启动时 bake 的，不重启不生效
        case kTagMfluxModel:      cfg.mfluxible.model = v
        case kTagMfluxQuantize:   cfg.mfluxible.quantize = v
        case kTagMfluxLoraPaths:  cfg.mfluxible.loraPaths = v
        case kTagMfluxLoraScales: cfg.mfluxible.loraScales = v
        case kTagMfluxPort:       cfg.mfluxible.port = v
        case kTagMfluxOutputDir:  cfg.mfluxible.outputDir = v
        // 菜单档位（含 "Clear"/"Use engine default" 传来的空串）都是白名单里的值，
        // 直接存原文即可；自由文本入口的校验在 pickCustom 做（见 mlxLimitSpec）
        case kTagMfluxCacheLimit: cfg.mfluxible.mlxCacheLimitMB = v
        case kTagMfluxWiredLimit: cfg.mfluxible.mlxWiredLimitMB = v
        // ── sd.cpp（写入 cfg.sdcpp，与上面两套完全隔离）
        // 这里只处理**枚举型档位**（下拉选项）。路径类字段目标不是"档位"，
        // 走 pickCustom 的自由文本入口（那里有"文件是否存在"校验）。
        case kTagSdCppPort:       cfg.sdcpp.port = v
        case kTagSdCppHost:       cfg.sdcpp.host = v
        case kTagSdCppCfgScale:   cfg.sdcpp.cfgScale = v
        case kTagSdCppSteps:      cfg.sdcpp.steps = v
        case kTagSdCppSampling:   cfg.sdcpp.samplingMethod = v
        case kTagSdCppScheduler:  cfg.sdcpp.scheduler = v
        case kTagSdCppBackend:    cfg.sdcpp.backendSpec = v
        // --sigmas：档位来自 SdCppConfig.sigmaPresets（closed enum，走 pickValue 而非 pickCustom）；
        // 空串 = "engine default"，与字段注释里"留空 = 不传 = 慢路径"语义一致。
        case kTagSdCppSigmas:     cfg.sdcpp.sigmas = v
        // --max-pending-jobs：档位含空串（= 引擎默认 64）。自由文本入口在 pickCustom 校验正整数。
        case kTagSdCppMaxPending: cfg.sdcpp.maxPendingJobs = v
        // --mmap 是 Bool 字段，boolItems 的 representedObject 是 "on"/"off"，这里还原
        case kTagSdCppMmap:       cfg.sdcpp.mmap = (v == "on")
        // ── commit 1f84309 新增 4 项 ──────────────────────────────────────
        // --attn-type：档位含空串（= 不传 = 引擎默认 auto）。空串在这里是**有效值**
        // （表达"没设"），必须原样写入而不是被当成"没选"忽略 —— 否则用户选了
        // "engine default" 之后 config.json 里还留着旧的 "off"，重启也关不掉 flash。
        case kTagSdCppAttnType:   cfg.sdcpp.attnType = v
        // --weight-residency-ttl：档位含 "" / "-1" / "0"，三个都是有效值，同样原样写入。
        // 特别注意 "0"：它是"立即卸载"，用 isEmpty 判断会把它误当未设而丢弃。
        case kTagSdCppResidencyTTL: cfg.sdcpp.weightResidencyTTL = v
        // --max-ram：同样 "" 与 "0" 语义不同，原样写入
        case kTagSdCppMaxRam:     cfg.sdcpp.maxRam = v
        // --vae-tiling 是 Bool，与 mmap 同一还原方式
        case kTagSdCppVaeTiling:  cfg.sdcpp.vaeTiling = (v == "on")
        // 图像引擎切换：两个 tag 写同一个字段，值来自 representedObject。
        //
        // 必须先停掉**旧**引擎再改字段：这是 pickValue 里唯一一个「会改变 slot 身份」
        // 的选项。其余选项改的是同一 slot 的参数，askRestart 用改后的 cfg 查 slot 仍然
        // 查得到正在跑的服务；但引擎一换，slotFor(.image) 立刻指向新引擎（新端口、
        // 新 pidfile），askRestart 的 guard 探不到旧服务，连重启弹窗都不弹，旧进程
        // 就偷偷残留了（实测 2026-12-08：sdcpp 在 1234 跑着，切到 mfluxible 后没被杀）。
        //
        // 所以这里显式按旧 cfg.imageEngine 构造旧 slot 并同步停掉，再往下走统一的
        // cfg.save() + askRestart。askRestart 此时对新 slot 探不到服务会直接 return，
        // 正是我们要的 —— 旧引擎已停，新引擎本就该由用户按需启动。
        case kTagImageEngineMflux, kTagImageEngineSdcpp:
            let oldEngine = cfg.imageEngine
            if oldEngine != (v == "sdcpp" ? Engine.sdcpp : .mfluxible) {
                let oldSlot = EngineSlot(
                    tab: .image,
                    engine: oldEngine,
                    port: oldEngine == .sdcpp
                        ? (cfg.sdcpp.port.isEmpty ? Engine.sdcpp.defaultPort : cfg.sdcpp.port)
                        : (cfg.mfluxible.port.isEmpty ? Engine.mfluxible.defaultPort : cfg.mfluxible.port),
                    modelDirOverride: oldEngine == .sdcpp ? cfg.sdcpp.modelPath : "")
                let msg = Service.stop(cfg: cfg, oldSlot)
                print("[Splash-MLX] image engine switch: stopped old \(oldEngine.rawValue) — \(msg)")
            }
            cfg.imageEngine = (v == "sdcpp") ? .sdcpp : .mfluxible
        // ── vMLX（写入 cfg.vmlx，与上面两套完全隔离）
        case kTagVmlxPort:            cfg.vmlx.port = v
        case kTagVmlxHost:            cfg.vmlx.host = v
        // 自由文本（API Key / 草稿模型路径）：菜单里只有 "Set / change…" 与 "Clear" 两个
        // 入口，实际值由 askString 在 setVmlx* 里写，action 直接指向 self，**不经过 pickValue**。
        // 这两个 case 是防御性映射（当前不可达）：保留它们，将来若有人把 tag 挂到
        // pickValue 上也不会静默丢值（default 分支是 `return`，无声无息）。
        case kTagVmlxApiKey:          cfg.vmlx.apiKey = v
        case kTagVmlxSpecModel:       cfg.vmlx.speculativeModel = v
        case kTagVmlxMaxNumSeqs:      cfg.vmlx.maxNumSeqs = v
        case kTagVmlxContinuousBatch: cfg.vmlx.continuousBatching = (v == "on")
        case kTagVmlxPrefixCache:     cfg.vmlx.enablePrefixCache = (v == "on")
        case kTagVmlxEnableThinking:  cfg.vmlx.defaultEnableThinking = v
        case kTagVmlxTemperature:     cfg.vmlx.defaultTemperature = v
        case kTagVmlxLogLevel:        cfg.vmlx.logLevel = v
        // 实测最优默认值旋钮（textOnly / disableNativeMtp 是生死项，见 VmlxConfig 注释）
        case kTagVmlxTextOnly:         cfg.vmlx.textOnly = (v == "on")
        case kTagVmlxDisableNativeMtp: cfg.vmlx.disableNativeMtp = (v == "on")
        case kTagVmlxNoBundledDflash2: cfg.vmlx.noBundledDflash2 = (v == "on")
        case kTagVmlxCacheMemoryMb:    cfg.vmlx.cacheMemoryMb = v
        case kTagVmlxSsmStateCacheSize: cfg.vmlx.ssmStateCacheSize = v
        case kTagVmlxKvQuant:          cfg.vmlx.kvCacheQuantization = v
        case kTagVmlxUsePagedCache:    cfg.vmlx.usePagedCache = (v == "on")
        case kTagVmlxBlockDiskMaxGb:   cfg.vmlx.blockDiskCacheMaxGb = v
        case kTagVmlxMaxTokens:        cfg.vmlx.maxTokens = v
        case kTagVmlxMaxPromptTokens:  cfg.vmlx.maxPromptTokens = v
        case kTagVmlxNoJit:            cfg.vmlx.noJit = (v == "on")
        default: return
        }
        cfg.save()
        applyConfig(cfg)          // 端口一改，探测用的 activePort 必须立刻跟上
        // 重启的必须是**这项参数所属的页签**，不是用户当前停在的那一侧
        askRestart("Setting updated: \(v.isEmpty ? "default" : v)", tab: tabForTag(sender.tag))
    }

    @objc func pickCustom(_ sender: NSMenuItem) {
        let tag = sender.tag
        let info = customSpec(tag)
        guard let v = askString(title: info.title, message: info.message,
                                defaultValue: info.current),
              !v.isEmpty else { return }

        switch tag {
        case kTagMaxMemory:      cfg.maxMemory = v
        case kTagMaxContext:     cfg.maxContext = v
        case kTagPort:
            // 端口必须校验：写进去一个非法值会让服务起不来，而且 lsof 探测也会失效
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n >= 1, n <= 65535 else {
                alert(title: "Invalid port", message: "Expected an integer between 1 and 65535, got \"\(v)\"")
                return
            }
            cfg.port = String(n)
        case kTagMaxRequestSize: cfg.maxRequestSize = v
        case kTagMaxImagePixels: cfg.maxImagePixels = v
        case kTagCacheDisk:      cfg.maxCacheDisk = v
        // 既有修复：reasoningEffort 的 Custom… 入口此前会被 default 吞掉（输入不保存）
        case kTagReasoningEffort: cfg.reasoningEffort = v
        case kTagDraftModel:     cfg.draftModel = v
        case kTagRevision:       cfg.revision = v
        // ── Splash 1.2.x 新增的 free-text 入口
        case kTagIdleRelease:    cfg.idleRelease = v
        case kTagDecodeShare:    cfg.decodeShare = v
        case kTagRequestTimeout: cfg.requestTimeout = v
        case kTagQueueSize:      cfg.queueSize = v
        case kTagAllowedOrigin:  cfg.allowedOrigin = v
        case kTagCacheDir:       cfg.cacheDir = v
        case kTagSplashHost:     cfg.host = v
        // ── Splash 1.3.x–1.7.1 新增外露项的 free-text 入口
        case kTagSplashThinkingBudget: cfg.thinkingTokenBudget = v
        // ── Splash 1.7.4 / 1.7.5 新增外露项的 free-text 入口，按引擎 --help 的取值约定
        // **当场校验**（宁可拒收并说清原因，也不写一个会让服务起不来的值）：
        case kTagSplashShutdownTimeout:
            // parse_shutdown_timeout：off / 0 = 立即停，否则时长上限 15s（接受 "10s" 后缀）
            let raw = v.trimmingCharacters(in: .whitespaces).lowercased()
            let secs = raw == "off" ? 0.0 : Double(raw.hasSuffix("s") ? String(raw.dropLast()) : raw)
            guard let s = secs, s >= 0, s <= 15 else {
                alert(title: "Invalid shutdown timeout",
                      message: "Expected off, 0, or a number of seconds up to 15 (e.g. 5 or 10s).\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.shutdownTimeout = raw == "off" ? "off" : v
        case kTagSplashDraftRevision:
            // 引擎侧：`--draft-revision cannot be used with a local --draft-model directory`
            // 是 parser.error（服务起不来）。在这里直接拒收并说明，比存下来再被拼装侧
            // 静默丢弃更诚实 —— 后者会让用户以为设成功了。
            guard !cfg.draftModelIsLocalDirectory else {
                alert(title: "Not applicable",
                      message: "--draft-revision cannot be combined with a local --draft-model "
                             + "directory: a directory is a file snapshot, not a repository with revisions.\n\n"
                             + "Current --draft-model: \(cfg.draftModel)\n"
                             + "Point it at an owner/repo (or clear it) to pin a draft revision.")
                return
            }
            cfg.draftRevision = v
        case kTagSplashCacheHistSpacing:
            // parse_cache_history_spacing：token 数，4K..MAX_CONTEXT（K = 1024），菜单档位写 "4K"
            // 也合法；这里归一成整数（与 mlx ctxSize 同一口径），并校验下限 4096。
            guard let tokens = parseContextTokens(v), let n = Int(tokens), n >= 4096 else {
                alert(title: "Invalid cache history spacing",
                      message: "Expected a token count of at least 4K (4096), e.g. 4K / 8K / 16K / 32768.\n\n"
                             + "Got \"\(v)\" — nothing was changed.")
                return
            }
            cfg.cacheHistorySpacing = v
        // ── MLX 26.10.1 新增的 free-text 入口
        case kTagMlxOsReserveGib:    cfg.mlx.osReserveGib = v
        case kTagMlxMtpDepth:        cfg.mlx.mtpDepth = v
        case kTagMlxMaxMtpCtx:       cfg.mlx.maxMtpCtx = v
        case kTagMlxReasoningBudget: cfg.mlx.reasoningBudget = v
        case kTagMlxLanShare:        cfg.mlx.lanShare = v
        // ── MLX 既有外露项的 free-text 入口。这 7 个 tag 的菜单里一直挂着 Custom… 入口
        // （customLabel 非空），但 switch 里从来没有对应分支 —— 于是用户的输入被兜底分支
        // **静默丢弃**：弹窗正常打开、点确定也"成功"了，config.json 却纹丝不动。
        // kTagMlxKvQuant 更糟：它连 customSpec 都没有 case，弹窗的标题/提示/预填值全部
        // 落到兜底的 "Custom context length"，等于先给用户一份误导性文案、再把输入丢掉。
        // 现在逐个登记，并按引擎 --help 的取值约定**当场校验**：非法值拒收并说明原因，
        // 绝不把会让引擎起不来的值写进配置（与 aneSplit / maxConcurrent 同一纪律）。
        case kTagMlxCtx:
            // --ctx-size <n> 收纯整数 token 数；菜单标签/文案允许写 96K、128K，
            // 这里接受 K/M/G 后缀并归一成整数（与 choiceItems 存的 32768/65536 同一形态）
            guard let n = parseContextTokens(v) else {
                alert(title: "Invalid context size", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.ctxSize = n
        case kTagMlxKvQuant:
            // --kv-quant <mode> 是封闭枚举：off (default) / 4 / 8（affine group quantization）
            let mode = v.trimmingCharacters(in: .whitespaces).lowercased()
            guard ["off", "4", "8"].contains(mode) else {
                alert(title: "Invalid KV-cache quantization", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.kvQuant = mode
        case kTagMlxResident:
            // --max-resident-models <n>（引擎默认 3）
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n > 0 else {
                alert(title: "Invalid max resident models", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.maxResidentModels = String(n)
        case kTagMlxPrefixMem:
            // --prefix-cache-mem <n>{{KB,MB,GB}}（引擎默认 2GB）
            guard let s = parseEngineSize(v) else {
                alert(title: "Invalid prefix-cache memory budget", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.prefixCacheMem = s
        case kTagMlxPrefixDisk:
            // --prefix-cache-disk <n>{{KB,MB,GB}}，帮助原文明确 "0/off disables"
            guard let s = parseEngineSize(v, allowZeroOrOff: true) else {
                alert(title: "Invalid prefix-cache SSD tier", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.prefixCacheDisk = s
        case kTagMlxPort:
            // 与 Splash / mfluxible 端口同一校验纪律：非法值会让服务起不来、lsof 探测失效
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n >= 1, n <= 65535 else {
                alert(title: "Invalid port", message: "Expected an integer between 1 and 65535, got \"\(v)\"")
                return
            }
            cfg.mlx.port = String(n)
        case kTagMlxHost:
            // --host <ip>。不做 IP 格式校验：引擎也接受主机名，硬校验只会误杀合法值。
            // 空值无需在这里挡 —— 函数开头的 guard 已经拦掉空输入（askString 返回值
            // 也已 trim），与 kTagSplashHost 同一处理。
            cfg.mlx.host = v
        // ── 图像（媒体 DiT）专属项的 free-text 入口。当场校验，拒收非法值：
        // 越界的份额/队列规模会让引擎要么放不下 ANE 副本、要么让请求无处排队。
        case kTagMlxAneSplit:
            guard let f = Double(v.trimmingCharacters(in: .whitespaces)), f >= 0, f <= 1 else {
                alert(title: "Invalid ANE split", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.aneSplit = v.trimmingCharacters(in: .whitespaces)
        case kTagMlxMaxConcurrent:
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n > 0 else {
                alert(title: "Invalid max-concurrent", message: customSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.mlx.maxConcurrent = String(n)
        // ── mfluxible（图像引擎）的 free-text 入口
        case kTagMfluxModel:      cfg.mfluxible.model = v
        case kTagMfluxLoraPaths:  cfg.mfluxible.loraPaths = v
        case kTagMfluxLoraScales: cfg.mfluxible.loraScales = v
        case kTagMfluxPort:
            // 与 Splash 端口同一校验纪律：非法值会让服务起不来、lsof 探测失效
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n >= 1, n <= 65535 else {
                alert(title: "Invalid port", message: "Expected an integer between 1 and 65535, got \"\(v)\"")
                return
            }
            cfg.mfluxible.port = String(n)
        // ── mfluxible 的 MLX 内存调优字段。校验规则见 mlxLimitSpec 的说明文字：
        // cache 允许正整数或字面量 none（引擎对这两个变量解析方式不对称 ——
        // cache 侧显式认 "none"，wired 侧只有 as_int，填 none 会让服务起不来）
        case kTagMfluxCacheLimit, kTagMfluxWiredLimit:
            let isCache = (tag == kTagMfluxCacheLimit)
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            // cache 侧认字面量 none（引擎先判 `.lower() == "none"` 再 as_int）；
            // wired 侧没有这个分支，填 none 会让引擎 import 期抛 ConfigError，故只放行正整数
            if isCache && trimmed.lowercased() == "none" {
                cfg.mfluxible.mlxCacheLimitMB = "none"
                break
            }
            // 正整数才采纳：0 与负数对这两个上限都无意义（关缓存请填 none）
            guard let n = Int(trimmed), n > 0 else {
                alert(title: "Invalid MLX memory limit",
                      message: mlxLimitSpec(tag).message + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            if isCache { cfg.mfluxible.mlxCacheLimitMB = String(n) }
            else       { cfg.mfluxible.mlxWiredLimitMB = String(n) }
        // ── sd.cpp 的路径型字段。**路径必须当场存在性校验**：
        // 写进一个不存在的路径，sd-server 要到加载阶段才报 "failed to load model"，
        // 那时进程已经起来了、pidfile 已写好，用户看到的是「起不来 + 一句英文日志」。
        // 目录型字段（loraDir / outputDir）只校验存在，文件型还要校验是文件不是目录。
        case kTagSdCppModelPath, kTagSdCppLlmPath, kTagSdCppVaePath:
            let path = (v as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                let what = (tag == kTagSdCppModelPath) ? "diffusion model (.gguf)"
                         : (tag == kTagSdCppLlmPath)   ? "text encoder (--llm)"
                         :                               "VAE"
                alert(title: "File not found",
                      message: "No \(what) file at:\n\n\(path)\n\nNothing was changed.")
                return
            }
            if tag == kTagSdCppModelPath { cfg.sdcpp.modelPath = path }
            else if tag == kTagSdCppLlmPath { cfg.sdcpp.llmPath = path }
            else { cfg.sdcpp.vaePath = path }
            invalidateModelList()      // 换了扩散模型，Model 子菜单要重算
        case kTagSdCppLoraDir:
            let path = (v as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                alert(title: "Folder not found",
                      message: "No folder at:\n\n\(path)\n\n--lora-model-dir must be a directory.")
                return
            }
            cfg.sdcpp.loraDir = path
        case kTagSdCppOutputDir:
            // 输出目录允许尚不存在（sd-server 会自己创建），只做绝对路径规范化
            cfg.sdcpp.outputDir = (v as NSString).expandingTildeInPath
        case kTagSdCppApiKey:
            // 绑 0.0.0.0 时提醒：sd-server 的 --api-key 是可选的，但暴露到局域网就必须设
            cfg.sdcpp.apiKey = v.trimmingCharacters(in: .whitespacesAndNewlines)
        // --sigmas / --scheduler / --sampling-method / --steps / --cfg-scale 的自由文本入口。
        // 前三个是引擎 --help 的封闭枚举（silently 传错名字会让 sd-server 启动即退出），
        // 菜单里已经不给 Custom… 入口了，这里做防御性分支：万一将来有人把 tag 挂过来，
        // 也不会被 default 分支无声吞掉。steps 与 cfg 的 Custom… 是**真的在用**。
        case kTagSdCppSteps:
            // --steps <int>：0 步无意义，上限按引擎实践给 200（再高只是白等）
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n >= 1, n <= 200 else {
                alert(title: "Invalid step count",
                      message: "Expected an integer between 1 and 200, e.g. 12 / 15 / 20.\n\n"
                             + "Got \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.steps = String(n)
        case kTagSdCppCfgScale:
            // --cfg-scale <float>：0 会让采样退化（引擎内部按 1.0 处理但不保证），
            // 上限 30 是常见引导倍数的边界。
            // 下界保留 1.0 不禁止（有人就想快速出草稿），但报错文案要说明 1.0 会出网格。
            guard let f = Double(v.trimmingCharacters(in: .whitespaces)), f >= 1.0, f <= 30.0 else {
                alert(title: "Invalid CFG scale",
                      message: "Expected a number between 1.0 and 30.0.\n\n"
                             + "Note that 1.0 means CFG off, which measurably produces "
                             + "checkerboard grid noise at any step count — use 2.5–7.0 "
                             + "for actual output.\n\n"
                             + "Got \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.cfgScale = v.trimmingCharacters(in: .whitespaces)
        case kTagSdCppMaxPending:
            // --max-pending-jobs <int>：0 等于"永远拒绝新任务"，对单人使用没有意义，故下界 1
            guard let n = Int(v.trimmingCharacters(in: .whitespaces)), n >= 1 else {
                alert(title: "Invalid max pending jobs",
                      message: "Expected a positive integer (engine default is 64).\n\n"
                             + "Got \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.maxPendingJobs = String(n)
        // ── --attn-type 的自由文本入口。这是**唯一**支持复合写法的参数
        // （`auto,diffusion=sol,te=off`），所以校验不能只查单个词。
        //
        // 分两层，顺序不能反：
        //   ① 逗号切分后逐段校验，每段要么是裸类型名，要么是 `模块=类型`
        //   ② 白名单都来自**实测**（`sd-server --attn-type <bad>` 的报错原文
        //      与逐个试探），不是照 help 猜的：help 只给了类型名，
        //      模块名的合法集合完全没写。
        //
        // 合法类型：auto / flash / off / sage / int8 / i8（别名）/ sol。
        //   注意 `on` **不在**这里 —— 那是 `--flash-attn` 的别名取值，
        //   `--attn-type on` 实测被引擎拒绝。
        // 合法模块：diffusion / dit / te / llm / text_encoder / text / vae /
        //   first_stage / controlnet / control_net / t5xxl / clip / t5 /
        //   unet / vision / * / all。
        // 另外：sage / int8 / sol 是 **diffusion-only**，赋给 te/vae/controlnet
        // 会被引擎拒绝（实测 `te=sol` / `vae=i8` 都报同一句错）。
        //
        // 为什么要在 App 侧拦：引擎对 `--attn-type` 的校验发生在 argparse 阶段
        // （错误信息里带 `common.cpp:330`），也就是说**服务直接起不来**。
        // 写进 config.json 再等启动失败，用户看到的是"点了启动没反应"。
        case kTagSdCppAttnType:
            let raw = v.trimmingCharacters(in: .whitespacesAndNewlines)
            // 整个字段允许为空 = 不传 = 引擎默认，这是合法选择（菜单里的第一档）
            if raw.isEmpty {
                cfg.sdcpp.attnType = ""
                break
            }
            let kinds: Set<String> = ["auto", "flash", "off", "sage", "int8", "i8", "sol"]
            let modules: Set<String> = ["diffusion", "dit", "te", "llm", "text_encoder",
                                        "text", "vae", "first_stage", "controlnet",
                                        "control_net", "t5xxl", "clip", "t5", "unet",
                                        "vision", "*", "all"]
            // 只有这三个是 diffusion-only，赋给其他模块引擎会拒绝
            let diffusionOnly: Set<String> = ["sage", "int8", "i8", "sol"]
            // 哪些模块本身**就是**那个扩散主干，因此可以承接 sage/int8/sol。
            // unet 必须在这里：它是 SD1.5/SDXL 时代对扩散主干的叫法，引擎实测
            // `unet=sage` / `unet=int8` / `unet=i8` / `unet=sol` 全部接受。
            // 漏掉它只会在 unet 写法上产生假阴性（拒收方向安全、不会崩），
            // 但对 Qwen-Image 无影响（那套权重走 diffusion 这个模块名）。
            let diffusionModules: Set<String> = ["diffusion", "dit", "unet", "*", "all"]
            var bad = ""
            for part in raw.split(separator: ",", omittingEmptySubsequences: false) {
                let seg = part.trimmingCharacters(in: .whitespaces)
                // 空段（`a,,b` 或结尾逗号）引擎实测接受，但存进配置里没意义，直接拒
                if seg.isEmpty { bad = "(empty segment)"; break }
                let pieces = seg.split(separator: "=", maxSplits: 1,
                                       omittingEmptySubsequences: false)
                if pieces.count == 1 {
                    // 裸类型名
                    let k = pieces[0].lowercased()
                    if !kinds.contains(k) { bad = seg; break }
                } else {
                    // 模块赋值 `模块=类型`
                    let module = String(pieces[0]).trimmingCharacters(in: .whitespaces).lowercased()
                    let kind = String(pieces[1]).trimmingCharacters(in: .whitespaces).lowercased()
                    if !modules.contains(module) || !kinds.contains(kind) {
                        bad = seg
                        break
                    }
                    if diffusionOnly.contains(kind) && !diffusionModules.contains(module) {
                        bad = seg + " (sage/int8/sol are diffusion-only)"
                        break
                    }
                }
            }
            guard bad.isEmpty else {
                alert(title: "Invalid attention type",
                      message: customSpec(tag).message
                             + "\n\nRejected \"\(bad)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.attnType = raw
        case kTagSdCppResidencyTTL:
            // --weight-residency-ttl <int>：引擎原文 "expects an integer greater than
            // or equal to -1"。注意 -1 是**合法值**（禁用），别把它当"负数一律拒绝"。
            let raw = v.trimmingCharacters(in: .whitespaces)
            guard let n = Int(raw), n >= -1 else {
                alert(title: "Invalid residency TTL",
                      message: customSpec(tag).message
                             + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.weightResidencyTTL = String(n)
        case kTagSdCppMaxRam:
            // --max-ram：引擎报错原文 "max_ram expects a nonnegative number of GiB"，
            // 也就是**接受小数**（如 32.5）、不接受负数与文字。
            // 存原文而不是归一成 Int，避免把 32.5 截成 32。
            let raw = v.trimmingCharacters(in: .whitespaces)
            guard let f = Double(raw), f >= 0, f.isFinite else {
                alert(title: "Invalid max RAM budget",
                      message: customSpec(tag).message
                             + "\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.maxRam = raw
        // --vae-tiling 是纯布尔开关，菜单只有 on/off 两项、没有 Custom… 入口。
        // 这里保留一个显式分支（而不是让它落进 default）是为了将来若有人给它
        // 挂 Custom… 时不会静默丢值：default 分支是 `return`，无声无息。
        case kTagSdCppVaeTiling:
            let raw = v.trimmingCharacters(in: .whitespaces).lowercased()
            guard raw == "on" || raw == "off" else {
                alert(title: "Invalid VAE tiling value",
                      message: "Expected on or off.\n\nGot \"\(v)\" — nothing was changed.")
                return
            }
            cfg.sdcpp.vaeTiling = (raw == "on")
        default: return
        }
        cfg.save()
        applyConfig(cfg)
        askRestart("Setting updated: \(v)", tab: tabForTag(tag))
    }

    /// 各参数（tag 1…6）对应的自定义弹窗文案与当前值
    private func customSpec(_ tag: Int) -> (title: String, message: String, current: String) {
        switch tag {
        case kTagMaxMemory:      return ("Custom max memory", "e.g. 28G / 512M", cfg.maxMemory)
        case kTagMaxContext:     return ("Custom context length", "e.g. 100K / 32768", cfg.maxContext)
        case kTagPort:           return ("Custom port", "1-65535, e.g. 7000", cfg.port)
        case kTagMaxRequestSize: return ("Custom max request size", "e.g. 64M / 1G", cfg.maxRequestSize)
        case kTagMaxImagePixels: return ("Custom max image pixels", "integer pixel count, e.g. 4194304", cfg.maxImagePixels)
        case kTagCacheDisk:      return ("Custom max cache disk", "e.g. 8G / 12G / 64G", cfg.maxCacheDisk)
        case kTagReasoningEffort: return ("Custom reasoning effort", "none / minimal / low / medium / high / xhigh / max", cfg.reasoningEffort)
        case kTagDraftModel:     return ("Custom draft model", "DFlash2 repo (owner/repo) or local directory", cfg.draftModel)
        case kTagRevision:       return ("Custom model revision", "branch / tag / commit hash", cfg.revision)
        // ── MLX 专属
        case kTagMlxPort:        return ("Custom port", "1-65535, e.g. 11235", cfg.mlx.port)
        case kTagMlxHost:        return ("Custom bind address", "e.g. 0.0.0.0 / 127.0.0.1", cfg.mlx.host)
        case kTagMlxCtx:         return ("Custom context size", "e.g. 32768 / 128K", cfg.mlx.ctxSize)
        case kTagMlxKvQuant:     return ("Custom KV cache quantization", "off (default), 4, or 8 — affine group quantization bits", cfg.mlx.kvQuant)
        case kTagMlxPrefixDisk:  return ("Custom prefix-cache SSD tier", "e.g. 10GB / 32GB", cfg.mlx.prefixCacheDisk)
        case kTagMlxPrefixMem:   return ("Custom prefix-cache memory budget", "e.g. 4GB / 8GB", cfg.mlx.prefixCacheMem)
        case kTagMlxPrefixEnt:   return ("Custom prefix-cache entries", "e.g. 64 / 128", cfg.mlx.prefixCacheEntries)
        case kTagMlxResidentMem: return ("Custom total resident memory cap", "e.g. 64GB / 96GB", cfg.mlx.maxResidentMem)
        case kTagMlxResident:    return ("Custom max resident models", "e.g. 2", cfg.mlx.maxResidentModels)
        case kTagMlxIdle:        return ("Custom idle evict seconds", "e.g. 300", cfg.mlx.idleEvictSecs)
        case kTagMlxDrafter:     return ("Custom drafter directory",
                                         "Gemma 4 assistant or DFlash block-drafter folder", cfg.mlx.drafter)
        // ── Splash 1.2.x 新增
        case kTagSplashHost:     return ("Custom bind address", "e.g. 0.0.0.0 / 192.168.31.61", cfg.host)
        case kTagIdleRelease:    return ("Custom idle release", "seconds, or with s/m/h suffix (e.g. 45m); off = never release", cfg.idleRelease)
        case kTagDecodeShare:    return ("Custom decode share", "0 – 0.9", cfg.decodeShare)
        case kTagRequestTimeout: return ("Custom request timeout", "seconds, or with s/m/h suffix (e.g. 90s)", cfg.requestTimeout)
        case kTagQueueSize:      return ("Custom queue size", "requests admitted at once, e.g. 8", cfg.queueSize)
        case kTagAllowedOrigin:  return ("Custom allowed origin", "e.g. tauri://localhost or *", cfg.allowedOrigin)
        case kTagCacheDir:       return ("Custom cache directory", "folder for --persistent-cache", cfg.cacheDir)
        // ── Splash 1.3.x–1.7.1 新增外露项
        case kTagSplashThinkingBudget: return ("Custom thinking token budget", "max thinking tokens per request, e.g. 8192", cfg.thinkingTokenBudget)
        // ── Splash 1.7.4 / 1.7.5 新增外露项
        case kTagSplashShutdownTimeout: return ("Custom shutdown timeout",
            "Seconds that requests already running get to finish after a stop (new and waiting ones get 503 at once).\n\n"
            + "0 or off = stop at once (the pre-1.7.4 behaviour). Engine maximum 15.", cfg.shutdownTimeout)
        case kTagSplashDraftRevision: return ("Custom draft revision",
            "Branch / tag / commit for the DFlash2 draft head, e.g. main or v2. Leaves the model's own weights untouched.\n\n"
            + "Not applicable while --draft-model is a local directory.", cfg.draftRevision)
        case kTagSplashCacheHistSpacing: return ("Custom cache history spacing",
            "Token distance between the SSD cache's history points for earlier turns (engine default 8K, minimum 4K).\n\n"
            + "Smaller = less recompute after an edit, more writes. Needs --persistent-cache.", cfg.cacheHistorySpacing)
        // ── MLX 26.10.1 新增
        case kTagMlxOsReserveGib: return ("Custom OS free-RAM reserve", "GiB, e.g. 8; 0 turns it off", cfg.mlx.osReserveGib)
        case kTagMlxMtpDepth:    return ("Custom MTP draft depth", "tokens per MTP round, e.g. 4", cfg.mlx.mtpDepth)
        case kTagMlxMaxMtpCtx:   return ("Custom MTP context ceiling", "tokens, e.g. 65536; 0 = no ceiling", cfg.mlx.maxMtpCtx)
        case kTagMlxReasoningBudget: return ("Custom reasoning budget", "max thinking tokens per request, e.g. 8192", cfg.mlx.reasoningBudget)
        case kTagMlxLanShare:    return ("Custom LAN share list", "all, or model ids separated by commas", cfg.mlx.lanShare)
        // ── 图像（媒体 DiT）专属
        case kTagMlxAneSplit:    return ("Custom ANE split share", "Fraction of the media MLP forced onto the Neural Engine, 0..1 (e.g. 0.5)", cfg.mlx.aneSplit)
        case kTagMlxMaxConcurrent: return ("Custom max-concurrent", "Request queue size, positive integer (engine default 1; waiters = n + 32)", cfg.mlx.maxConcurrent)
        // ── mfluxible（图像引擎）
        case kTagMfluxModel:      return ("Custom model key", "built-in key, e.g. qwen-image-2.1 / flux-dev", cfg.mfluxible.model)
        case kTagMfluxLoraPaths:  return ("LoRA paths", "local .safetensors files, comma-separated", cfg.mfluxible.loraPaths)
        case kTagMfluxLoraScales: return ("LoRA scales", "one per path, comma-separated, e.g. 0.8,1.0", cfg.mfluxible.loraScales)
        case kTagMfluxPort:       return ("Custom port", "1-65535, e.g. 8421", cfg.mfluxible.port)
        case kTagMfluxCacheLimit, kTagMfluxWiredLimit: return mlxLimitSpec(tag)
        // ── sd.cpp 的路径型字段
        case kTagSdCppModelPath:  return ("Diffusion model (.gguf)",
            "Absolute path to the .gguf diffusion model (--diffusion-model).\n\n"
            + "This is the file that decides which model actually runs — the text encoder and "
            + "VAE are fixed separately.", cfg.sdcpp.modelPath)
        case kTagSdCppLlmPath:    return ("Text encoder (--llm)",
            "Absolute path to the text encoder (.safetensors).\n\n"
            + "For Qwen-Image 2.1 this is Qwen3-VL-8B; the Kasugai bundle ships an "
            + "int8_convrot build, which is exactly why the backend defaults to te=cpu.",
            cfg.sdcpp.llmPath)
        case kTagSdCppVaePath:    return ("VAE",
            "Absolute path to the VAE (.safetensors), passed as --vae.", cfg.sdcpp.vaePath)
        case kTagSdCppLoraDir:    return ("LoRA folder (--lora-model-dir)",
            "Folder holding the LoRA .safetensors files.\n\n"
            + "Note: sd-server's HTTP APIs do NOT accept the inline <lora:name:weight> syntax "
            + "that sd-cli uses — the server resolves LoRA names against this folder instead.",
            cfg.sdcpp.loraDir)
        case kTagSdCppOutputDir:  return ("Output folder (--output-dir)",
            "Where generated images are written. Leave empty for the engine default (<cwd>/output).",
            cfg.sdcpp.outputDir)
        case kTagSdCppApiKey:     return ("API key (--api-key)",
            "Clients must send this as 'Authorization: Bearer KEY' or 'X-Api-Key'.\n\n"
            + "Leave empty for no auth. Set it if you bind to 0.0.0.0 and expose the service "
            + "to your LAN.", cfg.sdcpp.apiKey)
        // ── sd.cpp 的自由文本入口。sigmas / scheduler / sampling-method 是引擎 --help 的
        // 封闭枚举、菜单里不给 Custom…，但 customSpec 仍要给分支：pickCustom 的校验分支里
        // 会调 customSpec(tag).message 拼报错文案，没有分支就会拿到一句"Custom context length"
        // —— 先给用户一段误导性文案，再把输入丢掉。
        case kTagSdCppSteps:      return ("Custom step count (--steps)",
            "How many sampling steps to run.\n\n"
            + "IMPORTANT: this is IGNORED while a sigma preset is set — the preset's "
            + "number of sigmas decides the step count (qwen-image-2.1-turbo = 9 sigmas "
            + "= 8 steps). Measured: --steps 4 / 10 / 20 all log \"steps=8\".\n\n"
            + "Only takes effect with the sigma preset cleared. In that case the measured "
            + "knee is 12: at 8 steps the image carries a fine checkerboard grid "
            + "(flip-rate 0.724), at 12 it drops to 0.317 and the grid is gone. "
            + "15 is the current default — same low noise (0.352) with noticeably more "
            + "detail (full-frame gradient 0.0123 → 0.0141), 32 s. 20 is sharpest but "
            + "takes 61 s for a marginal gain.",
            cfg.sdcpp.steps)
        case kTagSdCppCfgScale:   return ("Custom CFG scale (--cfg-scale)",
            "Classifier-free guidance strength.\n\n"
            + "1.0 = CFG off. That used to be the default here to save the per-step "
            + "unconditional forward pass, but it is the direct cause of the grid noise: "
            + "measured at 12 steps, cfg 1.0 gives lap 0.041 (worse than 8 steps), "
            + "cfg 3.5 gives 0.013, cfg 7.0 gives 0.0079. Without guidance the model "
            + "cannot correct high-frequency drift, so more steps do not help.\n\n"
            + "Cost is a step, not a slope: 1.0 → 1.5 doubles the time (8.2 s → 16.2 s), "
            + "and 2.0 / 3.5 / 7.0 all sit near 17 s per 8 steps. Since the wall is "
            + "already paid, the default is 7.0 — the engine's own value and the most "
            + "detailed in testing. Drop to 3.5 if you want softer, more relaxed "
            + "contrast; be aware that high CFG crushes shadows (measured 0.46% pure "
            + "black at 6.0, stems flatten into yellow blocks).",
            cfg.sdcpp.cfgScale)
        case kTagSdCppMaxPending: return ("Max pending jobs (--max-pending-jobs)",
            "How many async jobs the server will queue before rejecting new ones "
            + "(engine default 64).\n\n"
            + "Only worth touching when you are debugging queue-full rejections.",
            cfg.sdcpp.maxPendingJobs)
        case kTagSdCppSigmas:     return ("Sigma preset (--sigmas)",
            "A preset name from the engine's own enum, or a comma-separated sigma list "
            + "such as \"14.61,7.8,3.5,0.0\".\n\n"
            + "Empty is the default and the correct choice for quality: the engine then "
            + "derives sigmas from --scheduler and --steps actually applies.\n\n"
            + "Every preset was measured at 512×512 with Q5_K_M and all of them leave a "
            + "fine checkerboard grid (flip-rate 0.58–0.71, vs 0.317 for empty + 12 steps): "
            + "turbo 8.6 s, flash-4 17.6 s, flash-6 15.0 s, flash-8 40.8 s, "
            + "minimax 15.1 s, p-h3 23.7 s. They are only worth it for draft previews — "
            + "and flash-8 is slower than everything else with no quality gain.",
            cfg.sdcpp.sigmas)
        // ── sd.cpp commit 1f84309 新增的 4 项
        case kTagSdCppAttnType:   return ("Attention type (--attn-type)",
            "Which attention kernel each module uses.\n\n"
            + "Values: auto | flash | off | sage | int8 (alias i8) | sol — or module "
            + "assignments such as \"auto,diffusion=sol,te=off\".\n"
            + "Modules: diffusion/dit, te/llm/text_encoder/text, vae/first_stage, "
            + "controlnet, t5xxl, clip, t5, unet, vision, *.\n\n"
            + "WHY THIS EXISTS: since commit 1f84309 --fa and --diffusion-fa are "
            + "deprecated and attention goes through this flag. On Metal, auto already "
            + "forces flash on (startup log: \"flash attention auto: MTL0 -> on "
            + "(Metal)\"), so off is the ONLY way to turn it back off. Use it when you "
            + "suspect flash is behind a numerical or artefact problem.\n\n"
            + "sage / int8 / sol are diffusion-only (assigning them to te or vae makes "
            + "the engine refuse to start) and are flash-backed on unsupported layers. "
            + "On this machine they measured no faster than flash; they matter on CUDA.",
            cfg.sdcpp.attnType)
        case kTagSdCppResidencyTTL: return ("Idle unload (--weight-residency-ttl)",
            "Seconds of idleness before the engine unloads model components from RAM "
            + "and VRAM. -1 = never (engine default), 0 = immediately.\n\n"
            + "This app defaults to 300, not the engine's -1. Measured idle on this "
            + "machine (1024²): peak 2006 MB → 1313 MB after 60 s → 1203 MB after "
            + "260 s, so a few minutes of idleness hands back roughly 500 MB. That is "
            + "the same goal as --mmap: leave room for the 67 GB Qwen4.\n\n"
            + "The cost is one weight reload on the first image after unloading "
            + "(a few seconds). Enter -1 to get the engine's old behaviour back, or 0 "
            + "to unload after every single image.",
            cfg.sdcpp.weightResidencyTTL)
        case kTagSdCppMaxRam:     return ("Host RAM budget (--max-ram)",
            "Ceiling in GiB for the host memory the engine may use for managed weight "
            + "buffers. 0 disables the explicit limit; leaving the field empty means "
            + "the flag is not sent at all, which lets the engine decide (not the same "
            + "thing as 0).\n\n"
            + "This is a hard ceiling, not a reservation. Setting it below the model "
            + "size stops the weights from fitting in RAM buffers and pushes the engine "
            + "onto a slower path; setting it higher than physical RAM does nothing. "
            + "Its real use is capping sd.cpp while another engine is resident.\n\n"
            + "Decimals are accepted (the engine parses a number, e.g. 32.5). Negative "
            + "or non-numeric values make sd_ctx_create fail, so they are rejected here "
            + "instead of being written to config.json.",
            cfg.sdcpp.maxRam)
        case kTagSdCppVaeTiling:  return ("VAE tiling (--vae-tiling)",
            "Process VAE encode/decode in 256×256 spatial tiles to lower the memory "
            + "peak. Off by default here.\n\n"
            + "Measured at 1024×1024 with tiling on: VAE decode 35.75 s, peak "
            + "2006 MB. The trade-off is seams at tile borders — --vae-tile-overlap "
            + "(default 0.5) blends them but does not remove them. So this is a manual "
            + "escape hatch for large images or memory-pressure situations, not the "
            + "default path.\n\n"
            + "Note this is a bare boolean flag: when it is off nothing is passed. "
            + "There is no --no-vae-tiling, so a negative spelling would make the "
            + "engine exit.",
            cfg.sdcpp.vaeTiling ? "on" : "off")
        default:                 return ("Custom context length", "e.g. 100K / 32768", cfg.maxContext)
        }
    }

    /// MLX 内存上限字段的弹窗文案。两处共用（customSpec 的入口文案 + pickCustom 的报错），
    /// 校验规则只写一遍，避免"弹窗说 A、代码校验 B"。
    ///
    /// 两个字段的合法值集合**故意不对称**，因为引擎自己就不对称（mfluxible 0.9.3 engine.py）：
    ///   - cache：`os.environ.get(..., "1024")` 后先判 `.lower() == "none"` 再 as_int
    ///     → 认正整数与字面量 none
    ///   - wired：`if _raw: as_int(...)`，没有 none 分支
    ///     → 只认正整数；填 none 会在 import 期抛 ConfigError，服务起不来
    private func mlxLimitSpec(_ tag: Int) -> (title: String, message: String, current: String) {
        switch tag {
        case kTagMfluxCacheLimit:
            return ("MLX cache limit (MB)",
                    "Megabytes MLX may keep in its reuse cache. Positive integer, or \"none\" "
                    + "for MLX's own uncapped default.\n\nEmpty = engine default 1024 MB, which "
                    + "the engine's own benchmarks favour: uncapped, the cache grew to 8.6 GB on "
                    + "top of 10.1 GB of weights and generations degraded 6.9s → 104.6s once the "
                    + "machine started thrashing; capped at 1 GB the same runs took ~5s.\n\n"
                    + "Raise it only if you have spare RAM and see cache thrash within one "
                    + "generation.",
                    cfg.mfluxible.mlxCacheLimitMB)
        case kTagMfluxWiredLimit:
            return ("MLX wired limit (MB)",
                    "Megabytes of MLX buffers wired (locked, non-pageable) so other processes "
                    + "cannot evict the weights between generations. Positive integer only — "
                    + "\"none\" is rejected by the engine and would stop it from starting.\n\n"
                    + "Empty = no wired limit (OS default).\n\nSet it above the model's resident "
                    + "size but well below the GPU recommended working set "
                    + "(mx.device_info max_recommended_working_set_size). Wiring too much "
                    + "starves the rest of the system.",
                    cfg.mfluxible.mlxWiredLimitMB)
        default:
            return ("MLX memory limit", "Megabytes, positive integer", "")
        }
    }

    /// 解析 mlx-serve 的**尺寸型**参数：`<n>{{KB,MB,GB}}`（引擎 --help 的原文约定，
    /// 用于 --prefix-cache-mem / --prefix-cache-disk / --max-resident-mem）。
    ///
    /// 返回规范化后的字符串（大写单位、去掉多余空白），非法返回 nil 由调用方拒收。
    /// 只放行 KB/MB/GB 三种后缀：引擎帮助里就这三种，放行 TB 之类只会把一个
    /// 引擎不认的值写进配置、让服务起不来 —— 宁可在菜单上当场拒收并说明。
    /// - Parameter allowZeroOrOff: 是否接受 `0` / `off`（--prefix-cache-disk 的帮助原文
    ///   明确 "0/off disables"，用它关掉 SSD 层；内存层没有这个语义）。
    private func parseEngineSize(_ raw: String, allowZeroOrOff: Bool = false) -> String? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        if allowZeroOrOff {
            let lower = v.lowercased()
            if lower == "off" { return "off" }
            if v == "0" { return "0" }
        }
        // 拆出「数字 + 单位」两段：单位可省略吗？不可以 —— 引擎要求 <n>{{KB,MB,GB}}，
        // 裸数字的含义不明确，直接拒收比猜一个单位安全。
        let upper = v.uppercased()
        guard let unit = ["KB", "MB", "GB"].first(where: { upper.hasSuffix($0) }) else { return nil }
        let digits = String(upper.dropLast(unit.count)).trimmingCharacters(in: .whitespaces)
        // 允许小数（如 1.5GB）与整数；引擎帮助里的 <n> 未限定整数，10GB/32GB 都是常见写法
        guard let n = Double(digits), n > 0 else { return nil }
        return (n == n.rounded() ? String(Int(n)) : digits) + unit
    }

    /// 解析**上下文 token 数**（--ctx-size <n>，引擎收纯整数）。
    /// 菜单档位里写的是 "32K"/"64K"/"128K" 这种人类可读标签，customSpec 的示例文案
    /// 也写 "e.g. 32768 / 128K"，所以手输必须同时接受两种写法，并**统一归一成纯整数**
    /// 存进配置 —— 否则同一个含义会出现 "128K" 与 "131072" 两种存法，
    /// 菜单勾选状态（拿 stored 值与档位 value 比对）就会显示不出勾。
    private func parseContextTokens(_ raw: String) -> String? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !v.isEmpty else { return nil }
        // K/M 后缀：1K=1024，1M=1024K（与菜单档位 32K→32768 的口径一致，不是 1000）
        if let suffix = ["K", "M"].first(where: { v.hasSuffix($0) }) {
            let digits = String(v.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            guard let n = Double(digits), n > 0 else { return nil }
            let multiplier = suffix == "K" ? 1024.0 : 1024.0 * 1024.0
            let tokens = n * multiplier
            // token 数必须是整数；1.5K 这种能整除的也接受
            guard tokens == tokens.rounded(), tokens > 0 else { return nil }
            return String(Int(tokens))
        }
        guard let n = Int(v), n > 0 else { return nil }
        return String(n)
    }

    @objc func setAPIKey() {
        guard let v = askString(title: "API Key",
                                message: "Leave empty for no auth. When set, clients must send Authorization: Bearer <key>",
                                defaultValue: cfg.apiKey) else { return }
        cfg.apiKey = v; cfg.save(); askRestart("API key updated", tab: .chat)
    }

    @objc func clearAPIKey() { cfg.apiKey = ""; cfg.save(); askRestart("API key cleared", tab: .chat) }

    // ── vMLX 的自由文本项（API Key / 草稿模型）。与上面 splash 的两个 action 平行，
    //    各自写各自的配置字段，互不影响。
    @objc func setVmlxAPIKey() {
        guard let v = askString(title: "vMLX API Key",
                                message: "Leave empty for no auth. When set, clients must send Authorization: Bearer <key>",
                                defaultValue: cfg.vmlx.apiKey) else { return }
        cfg.vmlx.apiKey = v; cfg.save(); askRestart("vMLX API key updated", tab: .chat)
    }

    @objc func clearVmlxAPIKey() {
        cfg.vmlx.apiKey = ""; cfg.save(); askRestart("vMLX API key cleared", tab: .chat)
    }

    @objc func setVmlxSpecModel() {
        guard let v = askString(title: "Speculative model",
                                message: "Absolute path or org/repo of a draft model. Leave empty to keep using the pack's native MTP head.",
                                defaultValue: cfg.vmlx.speculativeModel) else { return }
        cfg.vmlx.speculativeModel = v; cfg.save(); askRestart("vMLX speculative model updated", tab: .chat)
    }

    @objc func clearVmlxSpecModel() {
        cfg.vmlx.speculativeModel = ""; cfg.save()
        askRestart("vMLX speculative model cleared (native MTP)", tab: .chat)
    }

    @objc func setHost() {
        guard let v = askString(title: "Allowed host",
                                message: "LAN IP of this Mac (e.g. 192.168.1.20) so other devices can reach it",
                                defaultValue: cfg.allowedHost) else { return }
        cfg.allowedHost = v; cfg.save(); askRestart("Allowed host set: \(v)", tab: .chat)
    }

    @objc func clearHost() { cfg.allowedHost = ""; cfg.save(); askRestart("Reverted to localhost only", tab: .chat) }

    @objc func setWebUIOn()  { cfg.noWebUI = false; cfg.save(); askRestart("Web UI enabled", tab: .chat) }
    @objc func setWebUIOff() { cfg.noWebUI = true;  cfg.save(); askRestart("Web UI disabled", tab: .chat) }

    @objc func toggleLoginItem() {
        let wanted = !cfg.loginItem
        do {
            if wanted {
                try SMAppService.mainApp.register()
                cfg.loginItem = true
                cfg.autoStartOnLaunch = true
            } else {
                try SMAppService.mainApp.unregister()
                cfg.loginItem = false
                cfg.autoStartOnLaunch = false
            }
            cfg.save()
        } catch {
            cfg.loginItem = SMAppService.mainApp.status == .enabled
            cfg.save()
            let a = NSAlert()
            a.messageText = "Could not update the login item"
            a.informativeText = """
            \(error.localizedDescription)

            You can add it manually: System Settings → General → Login Items & Extensions → Open at Login → add SplashMLX.app
            """
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
        refresh()
    }

    /// 没装 macmon 时的安装指引。面板那行只是入口，这里说清三件事：
    /// 为什么需要它（Apple Silicon 上 pmset/powermetrics 都给不出 °C）、
    /// 装它得到什么（CPU/GPU 真实摄氏度 + 功耗）、怎么装（一条 brew 命令，可复制）。
    ///
    /// 不代跑安装：brew install 要联网且可能触发权限提示，静默替用户装第三方工具不合适，
    /// 给命令 + 复制按钮把决定权留给用户。
    @objc func showMacmonInstallGuide() {
        let cmd = "brew install macmon"
        let a = NSAlert()
        a.messageText = "需要 macmon 才能显示真实温度"
        a.informativeText = """
        Apple Silicon 上系统自带的工具拿不到摄氏度：
        · pmset -g therm 只报热告警，平时没有任何数值
        · powermetrics 没有 smc 采样器，且需要 root

        macmon 通过 IOHID 传感器读取，免 sudo，装上后面板会显示
        CPU/GPU 真实温度与整机功耗。

        安装命令：
        \(cmd)

        装完后无需重启 Splash-MLX，最多等 5 秒（下一次采样）即可生效。
        未安装时温度行仍会显示系统热压力档位（nominal/fair/serious/critical）。
        """
        a.alertStyle = .informational
        a.addButton(withTitle: "Copy command")
        a.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(cmd, forType: .string)
        }
    }

    @objc func showAbout() {
        // 版本号只认 Info.plist，避免两处各写一份对不上
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        // 双引擎并行：About 里两个 slot 都报，否则会误以为只有激活那一侧存在。
        // 每侧的引擎/版本/模型/进程都按各自 slot 取（纯 slot 实现，不依赖全局量）。
        let lines = Tab.allCases.map { tab -> String in
            let s = slotFor(tab)
            let model = withTab(tab) { currentModel }
            let pid = Service.recordedPID(s).map(String.init) ?? "none"
            let ver = Service.runningVersion(s) ?? Service.installedVersion(s) ?? "—"
            var line = "\(tab.displayName): \(s.engine.displayName) \(ver) · \(model) · pid \(pid) · :\(s.port)"
            // mlx 侧补一句 os-reserve-gib 的实际生效情况：注入在 argv 层，
            // 不体现在任何配置展示里，About 是用户排查"为什么内存被多留了 20G"的
            // 第一入口，所以在这里说清。
            if s.engine == .mlx,
               let note = osReserveNote(cfg: cfg, tab: tab, engine: s.engine) {
                line += "\n    " + note.replacingOccurrences(of: "note:      ", with: "")
            }
            return line
        }.joined(separator: "\n")
        let alert = NSAlert()
        alert.messageText = "Splash-MLX \(appVer)"
        alert.informativeText = """
        Menu-bar controller for local Splash / MLX / Mfluxible engines

        \(lines)

        Config: \(configURL.path)
        Login item: \(SMAppService.mainApp.status == .enabled ? "registered" : "not registered")
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: 菜单校验（第二道保险）

    /// 兜底：万一某处把 autoenablesItems 又开回来，AppKit 会改调这个方法来决定可用性。
    /// 判定与 rebuildMenu() 里的 isEnabled 走同一套 MenuPolicy，保证两边永不打架。
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let a = menuItem.action
        // 兜底判定也要**按页签**取快照：成对 selector（startChatService /
        // startImageService）本身就携带了归属，所以这里能精确判定，
        // 不需要从 sender 反推（离线构建的菜单反推不到，见 tabOf 上的说明）。
        for (tab, startSel, pauseSel, stopSel, restartSel, takeSel, uiSel) in [
            (Tab.chat,  #selector(startChatService),  #selector(pauseChatService),
                        #selector(stopChatService),   #selector(restartChatService),
                        #selector(takeOverChat),      #selector(openChatWebUI)),
            (Tab.image, #selector(startImageService), #selector(pauseImageService),
                        #selector(stopImageService),  #selector(restartImageService),
                        #selector(takeOverImage),     #selector(openImageWebUI)),
        ] {
            let p = policy(for: tab)
            if a == startSel   { return p.canStart }
            if a == pauseSel   { return p.canPause }
            if a == stopSel    { return p.canStop }
            if a == restartSel { return p.canRestart }
            if a == takeSel    { return p.canTakeOver }
            if a == uiSel {
                // noWebUI 是 Splash 的开关；mfluxible 的 harness 没有关断口，不受它影响
                return p.canOpenUI && (tab == .image || !cfg.noWebUI)
            }
        }
        // 无 sender 的旧入口（快捷键等）：退回激活页签的判定
        let p = policy(for: activeTab)
        if a == #selector(startService(_:))   { return p.canStart }
        if a == #selector(pauseService(_:))   { return p.canPause }
        if a == #selector(stopService(_:))    { return p.canStop }
        if a == #selector(restartService(_:)) { return p.canRestart }
        if a == #selector(takeOver(_:))       { return p.canTakeOver }
        if a == #selector(openWebUI(_:)) {
            return p.canOpenUI && (activeTab == .image || !cfg.noWebUI)
        }
        if a == #selector(clearAPIKey)    { return !cfg.apiKey.isEmpty }
        // 引擎不认识的参数：哪怕 autoenablesItems 被谁打开了，也不允许点。
        // 走和 rebuildMenu 同一张 tag→flag 表，保证两处判定范围永远一致
        // （曾经这里只兜底 cache-disk，另外两个同样会被过滤掉的 flag 漏了）。
        //
        // **必须在目标页签的上下文里探测**：flagAvailable 与 currentModelPackPath 都读
        // activeEngine，而 Chat 与 Image 是不同的引擎。tag 已唯一决定归属（见 tabForTag），
        // 切到那一侧再判，才不会拿 Chat 的引擎去门控 Image 的参数。
        let hasFlagGate = flagForTag(menuItem.tag) != nil
        let capGates = capGatesForTag(menuItem.tag)
        if hasFlagGate || !capGates.isEmpty {
            let gateTab = tabForTag(menuItem.tag)
            return withTab(gateTab) { () -> Bool in
                if let flag = flagForTag(menuItem.tag), !Service.flagAvailable(flag) { return false }
                // 模型包没带对应部件 / 不属于对应分区的参数同样不许点（与 gatedSubmenu 的第二道门同源）
                let caps = modelCaps(currentModelPackPath)
                if capGates.contains(where: { !$0.present(in: caps) }) { return false }
                return true
            }
        }
        return true
    }

    // MARK: 辅助

    /// 改动某项设置后询问是否重启。`tab` 指明重启哪一侧 —— 用户可能停在 Chat、
    /// 却在 Image 的 Settings 里改了参数，此时必须重启 Image，而不是激活页签。
    private func askRestart(_ what: String, tab: Tab) {
        let s = slotFor(tab)
        guard Service.managed(s) || status(of: tab).up else { refresh(); return }
        let alert = NSAlert()
        alert.messageText = what
        alert.informativeText = "This takes effect only after the \(tab.displayName) service restarts. Restart now?"
        alert.addButton(withTitle: "Restart now")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { restartTab(tab) } else { refresh() }
    }

    private func askString(title: String, message: String, defaultValue: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        tf.stringValue = defaultValue
        alert.accessoryView = tf
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = tf
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
            ? tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
    }

    private func alert(title: String, message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

// MARK: - CLI

private func yn(_ b: Bool) -> String { b ? "✅" : "──" }

/// `--profiles` 的单行字段摘要。空串显式写成 `""`，避免"值被清空"与"字段不存在"看不出来。
private func profileLine(_ p: ModelProfile) -> String {
    func q(_ s: String) -> String { s.isEmpty ? "\"\"" : s }
    return "serveModelDir=\(q(p.serveModelDir)) mmproj=\(q(p.mmproj)) draftModel=\(q(p.draftModel)) "
         + "revision=\(q(p.revision)) languageOnly=\(p.languageOnly) maxContext=\(q(p.maxContext)) "
         + "pleMemory=\(q(p.pleMemory)) expertMemory=\(q(p.expertMemory)) maxMemory=\(q(p.maxMemory))"
}

/// 终端列宽对齐：CJK 与 emoji 按 2 列算
private func pad(_ s: String, _ width: Int) -> String {
    let w = s.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x1100 ? 2 : 1) }
    return s + String(repeating: " ", count: max(0, width - w))
}

/// 是否处于一次性 CLI 模式（--models / --dump-menu 等）。
/// CLI 进程没有 tick 循环，后台缓存永远是空的，所以模型清单探测必须同步做一次；
/// App 运行中则相反 —— 主线程只读缓存，探测交给后台（见 MfluxibleModels）。
private var cliMode = false

/// 从 CLI 参数里解析 `--chat` / `--image` 页签选择器。
///
/// 只扫 `argv[2...]`：`argv[1]` 是子命令本身。返回 nil 表示没带选择器，
/// 调用方退回 `cfg.activeTab`（与 App 里用户当前看的那一侧一致 ——
/// CLI 是验收主手段，语义必须和菜单栏对齐，否则"App 里好的、CLI 里不对"）。
///
/// 两个都带（`--start --chat --image`）是明确的误用：报错退出，
/// 而不是悄悄取其中一个 —— 那会停错引擎。
private func cliTabSelector(_ argv: [String]) -> Tab? {
    let rest = argv.dropFirst(2)
    let wantsChat = rest.contains("--chat")
    let wantsImage = rest.contains("--image")
    if wantsChat && wantsImage {
        print("error: --chat and --image are mutually exclusive")
        exit(2)
    }
    if wantsChat { return .chat }
    if wantsImage { return .image }
    return nil
}

/// `--os-reserve-gib` 的标注行（方案B 的必要缓解）。
///
/// 注入发生在 `Service.start` 拼 argv 的那一层，**不在 `serveArguments` 里**
/// （为了保住三处冻结指纹）。于是 `--status` / About / `--engine-flags` 显示的
/// args 与实际 spawn 的 argv 会不一致 —— 必须显式说清，否则用户看不到这个 flag
/// 就会误以为没生效、或以为配置丢了。
///
/// 返回 nil 表示无需标注（非 mlx 引擎，或该引擎根本不会有注入）。
/// `peerOccupied` 由调用方给：CLI 里就是"另一个 slot 是否在跑/将跑"。
private func osReserveNote(cfg: Config, engine: Engine, peerOccupied: Bool) -> String? {
    guard engine == .mlx else { return nil }
    let user = cfg.mlx.osReserveGib.trimmingCharacters(in: .whitespacesAndNewlines)
    if !user.isEmpty {
        // 用户显式设过：serveArguments 已含该 flag，上面 args 里就能看到，无需补注
        return nil
    }
    if peerOccupied && Service.flagAvailable("--os-reserve-gib") {
        return "note:      双引擎并行，运行时注入 --os-reserve-gib "
             + MemoryPreflight.kAutoOsReserveGiB + "（不在上面 serveArguments 中）"
    }
    // 单引擎：不注入，引擎用自身默认（1/8 RAM、封顶 8 GB）。说明一下免得用户以为漏了。
    return "note:      单引擎运行，未注入 --os-reserve-gib（引擎默认 1/8 RAM、封顶 8 GB）"
}

/// 便捷重载：按**指定 slot 的对侧**实际占用推断。
///
/// 对侧必须由传入的 tab 决定，**不能读 cfg.activeTab**：CLI `--status` 会为两个 slot
/// 各调一次 printSlotStatus，而 activeTab 只指向其中一侧 —— 用它会算错对侧
/// （打印 Image 块时可能把 Image 自己当成对侧），标注就变成假的。
private func osReserveNote(cfg: Config, tab: Tab, engine: Engine) -> String? {
    let peerSlot = slot(cfg, tab == .chat ? .image : .chat)
    let occupied = Service.managed(peerSlot) || Service.status(peerSlot).up
    return osReserveNote(cfg: cfg, engine: engine, peerOccupied: occupied)
}

/// 打印一个 slot 的完整状态块。CLI `--status` 要同时报两侧，所以这段逻辑
/// 必须是 per-slot 的、且不依赖全局量 —— 所有探测都显式传入 `s`。
private func printSlotStatus(_ cfg: Config, _ s: EngineSlot, _ isActive: Bool) {
    let st = Service.status(s)
    let title = "\(s.tab.displayName)\(isActive ? "  (active)" : "")"
    print("")
    print("── \(title) \(String(repeating: "─", count: max(0, 44 - title.unicodeScalars.count)))")
    // 版本号探测要跑对应引擎的二进制，走 slot 版本（内部切上下文 + 按引擎分键缓存）
    let runVer = Service.runningVersion(s) ?? "—"
    let instVer = Service.installedVersion(s) ?? "—"
    // 状态必须以 HTTP 探测为准，不能硬编码 running：引擎子进程崩溃后 wrapper 仍在、
    // pidfile 不清，旧写法会和下面 state: stopped 自相矛盾（实测 2026-12-08）。
    print("engine:    \(s.engine.displayName) · \(st.up ? "running" : "stopped") \(runVer) · installed \(instVer)")
    print("model:     \(s.model(in: cfg))")
    print("port:      \(s.port)")
    print("pidfile:   \(s.pidURL.path)")
    // pid 归属：切换 Chat 引擎后 pidfile 可能还记着上一个引擎的 pid。直接印数字会误导
    // （实测出现过「engine 写着 vMLX、pid 却是 splash 的 52012」），所以显式标注来源。
    if let e = Service.recordedEntry(s) {
        // 归属本引擎时不加后缀；记着别家引擎时明确标出，避免用户以为那是自己的进程
        let tag = e.engine.map { $0 == s.engine ? "" : " ← stale, belongs to \($0.displayName)" }
                  ?? " (legacy, engine unrecorded)"
        print("pid:       \(e.pid)\(tag)")
    } else {
        print("pid:       none")
    }
    // 启动参数必须在该 slot 的上下文里拼：cfg.serveArguments 是冻结区，
    // 函数体 `switch engine` 读的是全局镜像，切过去才能拿到正确那一侧的 argv
    let args = Service.withSlotContext(s, cfg) { cfg.serveArguments }
    print("args:      \(args.joined(separator: " "))")
    // 方案B 的代价必须显式缓解：os-reserve-gib 在 argv 层注入，不在 serveArguments 里，
    // 所以上面这行 args 看不到它。补一行标注，否则用户会误以为没生效。
    if let note = osReserveNote(cfg: cfg, tab: s.tab, engine: s.engine) { print("           \(note)") }
    let state = Service.paused(s) ? "paused"
              : (st.up ? (Service.managed(s) ? "running (managed)" : "running (external)") : "stopped")
    print("state:     \(state)")
    print("managed:   \(Service.managed(s) ? "pid \(Service.recordedPID(s)!)" : "none")")
    if !Service.pidBelongsToSlot(s), let e = Service.recordedEntry(s) {
        print("note:      pidfile holds pid \(e.pid) from a different engine — ignored "
              + "(Stop/Restart will not touch it; switch back to that engine to manage it)")
    }
    print("http:      \(st.up ? "ok" : "no response")")
    if st.up {
        if s.engine == .mfluxible {
            // 图像引擎：没有 tok/s，报模型就绪状态与内存
            if st.imageModelLoaded {
                print(String(format: "image:     %@ %@ · memory %.1f GB",
                             st.imageModelName, st.imageQuantize, st.residentGB))
            } else {
                print("image:     loading model… (downloading / quantizing)")
            }
        } else if s.engine == .sdcpp {
            // sd.cpp 没有 tok/s / accept 语义：一次只加载一套权重，起来即就绪。
            // 报"加载了什么 + 采样档 + 内存"，与 speedLineText 的 sdcpp 分支同口径。
            let name = cfg.sdcpp.modelPath.isEmpty
                ? "—"
                : URL(fileURLWithPath: cfg.sdcpp.modelPath).lastPathComponent
            let preset = cfg.sdcpp.usesTurboPreset ? "turbo · 8 steps"
                       : cfg.sdcpp.hasSigmaOverride ? "custom sigmas"
                       : "\(cfg.sdcpp.steps) steps"
            print(String(format: "image:     %@ · %@ · cfg %@ · memory %.1f GB",
                         name, preset, cfg.sdcpp.cfgScale, st.residentGB))
        } else if s.engine == .mlx {
            if st.metricsAvailable {
                // 注意：CLI 每次都是新进程，没有上一次采样做基线，
                // 所以速率这里永远是 idle —— 要看真实速率得用菜单栏（它有常驻状态）。
                let sp = st.tps > 0 ? String(format: "%.1f tok/s", st.tps) : "idle"
                print(String(format: "speed:     %@ · GPU %.0f%% · memory %.1f GB · %d running",
                             sp, st.gpuPct, st.residentGB, st.reqRunning))
            } else {
                print("metrics:   unavailable — model not loaded yet?")
            }
        } else {
            // 与 speedLineText() 同一规则：accept < 0 是 vmlx 的「无投机解码」哨兵，
            // 省略该段，免得 --status 打出 "accept -100.0%"。
            if st.accept < 0 {
                print(String(format: "speed:     %.1f tok/s · memory %.1f GB",
                             st.tps, st.residentGB))
            } else {
                print(String(format: "speed:     %.1f tok/s · accept %.1f%% · memory %.1f GB",
                             st.tps, st.accept * 100, st.residentGB))
            }
        }
    }
}

func runCLI(_ argv: [String]) -> Bool {
    guard argv.count >= 2 else { return false }
    let cmd = argv[1]
    cliMode = true
    switch cmd {
    case "--start", "--stop", "--restart", "--status", "--states", "--takeover",
         "--pause", "--resume", "--login-on", "--login-off", "--dump-menu", "--version-of",
         "--engine-flags", "--models", "--compat", "--rate", "--thermal", "--thermal-watch", "--thermal-attrs",
         "--profiles":
        break
    case "--help", "-h":
        print("""
        Splash-MLX CLI

        Chat and Image run as two independent engines and can be up at the same time.
        Every command below takes an optional slot selector: --chat or --image.
        Without one it acts on the currently active tab (the one the menu bar shows).

          Splash-MLX --status     Show BOTH slots: engine, pid, state, port, model
          Splash-MLX --start      Start (detached session; survives quitting this app)
          Splash-MLX --pause      Freeze the process group with SIGSTOP (memory stays held)
          Splash-MLX --resume     Thaw with SIGCONT
          Splash-MLX --stop       Stop (kill the whole process group)
          Splash-MLX --restart    Restart
          Splash-MLX --login-on   Register as a login item (launch Splash-MLX and start the service at login)
          Splash-MLX --login-off  Unregister the login item
          Splash-MLX --takeover   Kill the external process holding the port and take it over
          Splash-MLX --states     Print the menu state-machine truth table plus the live state
          Splash-MLX --dump-menu  Build the real menu and recursively print item availability (post-AppKit-validation)
          Splash-MLX --version-of <path>  Run the version parser against an executable path (debug)
          Splash-MLX --engine-flags  List the serve flags this engine accepts, and which get filtered (debug)
          Splash-MLX --models     List locally available Splash packages as the Model submenu sees them (debug)
          Splash-MLX --profiles   Print the per-model launch-param profiles and the 9 model-bound fields (debug)
                                  --profiles --set-model <name>  switch the model through the same code
                                  path the Model menu uses (writes config.json)
          Splash-MLX --thermal    Sample machine temperature synchronously and report each data source (debug)

        Examples:
          Splash-MLX --start --chat     Start the Chat engine only
          Splash-MLX --start --image    Start the Image engine only (Chat keeps running)
          Splash-MLX --stop --image     Stop Image, leave Chat alone
          Splash-MLX --status           Report both slots
        """)
        return true
    default:
        return false
    }

    let cfg = Config.load()
    // 页签选择器在这里一次性解析并落到全局上下文：后面所有子命令读的都是全局量
    // （activeEngine / activePort / cfg.serveArguments / Service 的无参重载），
    // 一次 applyTab 就让它们全部对准目标 slot —— 不必在每个 case 里重复判定。
    let selectedTab = cliTabSelector(argv) ?? cfg.activeTab
    applyTab(cfg, selectedTab)    // 同上：CLI 也要先同步引擎与端口再探测
    switch cmd {
    case "--status":
        // 双引擎并行的验收主手段：**无条件报两个 slot**。
        // `--status --chat` 也照样报两侧 —— 用户排查时最需要看到的就是
        // "Chat 在跑、Image 也在跑"这种全貌，只报一侧反而误导。
        print("config:    \(configURL.path)")
        print("active:    \(cfg.activeTab.displayName)")
        for t in Tab.allCases {
            printSlotStatus(cfg, slot(cfg, t), t == cfg.activeTab)
        }
        print("")
        print("login:     \(SMAppService.mainApp.status == .enabled ? "registered" : "not registered")")
    case "--start":
        let s = slot(cfg, selectedTab)
        print("[\(s.tab.displayName)] \(Service.start(cfg: cfg, s))")
        Thread.sleep(forTimeInterval: 3)
        print("http: \(Service.status(s).up ? "ok" : "no response")")
    case "--stop":
        let s = slot(cfg, selectedTab)
        print("[\(s.tab.displayName)] \(Service.stop(cfg: cfg, s))")
    case "--restart":
        let s = slot(cfg, selectedTab)
        print("[\(s.tab.displayName)] \(Service.restart(cfg: cfg, s))")
    case "--states":
        // 全量真值表：所有可达状态的菜单可用性
        let rows: [(String, Snapshot)] = [
            ("stopped", Snapshot(served: false, owned: false, paused: false, starting: false)),
            ("running (managed)", Snapshot(served: true,  owned: true,  paused: false, starting: false)),
            ("paused (managed)", Snapshot(served: false, owned: true,  paused: true,  starting: false)),
            ("starting (loading)", Snapshot(served: false, owned: true,  paused: false, starting: false)),
            ("stopping (flushing)", Snapshot(served: true,  owned: true,  paused: false, starting: false, stopping: true)),
            ("external process", Snapshot(served: true,  owned: false, paused: false, starting: false)),
        ]
        print(pad("state", 20) + pad("start", 8) + pad("pause", 8) + pad("stop", 8) + pad("restart", 8) + pad("take", 8) + "WebUI")
        print(String(repeating: "─", count: 70))
        for (name, snap) in rows {
            let p = MenuPolicy(s: snap)
            print(pad(name, 20) + pad(yn(p.canStart), 8) + pad(yn(p.canPause), 8) + pad(yn(p.canStop), 8) + pad(yn(p.canRestart), 8) + pad(yn(p.canTakeOver), 8) + yn(p.canOpenUI))
        }
        print(String(repeating: "─", count: 70))
        // live 行报的是 selectedTab（CLI 入口已 applyTab）；真值表对两个 slot 通用，
        // 因为 MenuPolicy 的规则与引擎无关，差异只在喂进去的 Snapshot。
        let liveSlot = slot(cfg, selectedTab)
        let s = Service.status(liveSlot)
        let live = Snapshot(served: s.up, owned: Service.managed(liveSlot),
                            paused: Service.paused(liveSlot), starting: false)
        let lp = MenuPolicy(s: live)
        let label = live.paused ? "paused (managed)" : live.isLoading ? "starting (loading)"
                  : live.isExternal ? "external process" : live.served ? "running (managed)" : "stopped"
        print("live:      [\(selectedTab.displayName)] \(label)")
        print("           start \(yn(lp.canStart))  pause \(yn(lp.canPause))  stop \(yn(lp.canStop))  restart \(yn(lp.canRestart))  take \(yn(lp.canTakeOver))")
    case "--dump-menu":
        // 走与 App 完全相同的构建路径，再让 AppKit 跑一遍它的启用校验，
        // 打印校验之后的真实结果 —— 这是唯一能证明"置灰真的生效"的方法。
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let d = AppDelegate()
        d.cfg = Config.load()
        applyTab(d.cfg, d.cfg.activeTab)
        // **两个 slot 都要探并塞进 tabState**：菜单是并列式，Chat 与 Image 的
        // 可用性各自独立判定，只填一侧会让另一侧永远显示 stopped。
        // 这正是双引擎并行验收要看的东西（一侧 running、另一侧 stopped 时各自是否正确）。
        for t in Tab.allCases {
            d.tabState[t]?.status = Service.status(slot(d.cfg, t))
        }
        let menu = d.buildMenu()

        // 递归打印（子菜单也走 AppKit 的校验）；信息行单独标注，便于核对顶部布局
        func walk(_ m: NSMenu, _ indent: String, _ auto: Bool) {
            m.autoenablesItems = auto
            m.update()
            for it in m.items {
                if it.isSeparatorItem { continue }
                if it.tag == kInfoTag {
                    print("\(indent)\(pad("  info", 14))\(it.title)")
                    continue
                }
                // 只用 ✅ / ❌ 做标记：两者都是 Emoji_Presentation，列宽确定为 2。
                // 不要用 ─ 或 ·——它们属于东亚「歧义宽度」，Swift 按 2 算、终端却按 1 渲染，会错列。
                let mark = pad(it.isEnabled ? "✅ enabled" : "❌ disabled", 14)
                let arrow = it.submenu != nil ? "  ▸" : ""
                print("\(indent)\(mark)\(it.title)\(arrow)")
                if let sub = it.submenu { walk(sub, indent + "    ", auto) }
            }
        }

        func dump(_ auto: Bool, _ label: String) {
            print("")
            print("── \(label) ──")
            walk(menu, "  ", auto)
        }
        dump(false, "autoenablesItems = false (what the app runs with)")
        dump(true,  "autoenablesItems = true (AppKit overrides isEnabled)")
    case "--takeover":
        let s = slot(cfg, selectedTab)
        let killed = Service.pidsOnPort(s)
        for p in killed { kill(p, SIGTERM) }
        Thread.sleep(forTimeInterval: 1.5)
        for p in Service.pidsOnPort(s) { kill(p, SIGKILL) }
        try? FileManager.default.removeItem(at: s.pidURL)
        print("killed external process(es) [\(killed.map(String.init).joined(separator: ","))]")
        print("[\(s.tab.displayName)] \(Service.start(cfg: cfg, s))")
        Thread.sleep(forTimeInterval: 3)
        print("http: \(Service.status(s).up ? "ok" : "no response")")
    case "--pause":
        let s = slot(cfg, selectedTab)
        print("[\(s.tab.displayName)] \(Service.pause(s))")
    case "--models":
        // 调试验证用：看 Model 子菜单会列出哪些本地已有的包，以及它们来自哪个来源
        let fm = FileManager.default
        var hosted = Set<String>(), hf = Set<String>()
        if let owners = try? fm.contentsOfDirectory(atPath: engineModelsDir.path) {
            for o in owners where !o.hasPrefix(".") {
                let d = engineModelsDir.appendingPathComponent(o)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: d.path, isDirectory: &isDir), isDir.boolValue else { continue }
                for n in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where !n.hasPrefix(".") {
                    // 与菜单扫描同一判定（单一真相 isServableSplashPackage），保持诊断与菜单一致：
                    // 否则 `App-managed:` 会把菜单里已经不列出的垃圾条目照旧打出来 ——
                    // 诊断视图与真实菜单两张皮，恰恰是最容易让人误判「修复没生效」的地方。
                    // 与菜单的唯一差别：*-Splash 也照实打印（这里是诊断，不是可选项）。
                    let pkg = d.appendingPathComponent(n)
                    var pkgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue
                    else { continue }
                    if !isServableSplashPackage(at: pkg, entryName: n) { continue }
                    hosted.insert("\(o)/\(n)")
                }
            }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: hfHubDir.path) {
            for e in entries where e.hasPrefix("models--") {
                let body = e.dropFirst("models--".count)
                guard let sep = body.range(of: "--") else { continue }
                let o = String(body[body.startIndex..<sep.lowerBound])
                let n = String(body[sep.upperBound...])
                if o.isEmpty || n.isEmpty { continue }
                // 与菜单扫描同一判定：进快照判包类型，图像扩散包不标记进 hf 集合
                let entryDir = hfHubDir.appendingPathComponent(e)
                if isDiffusionHFCacheEntry(entryDir) { continue }
                // 与菜单第 2 步逐条对齐（单一真相）：vmlx 原生包 / 草稿头 / 快照载荷判定。
                // 这里用文件作用域的 isVmlxNativePackageDir / hfCacheSnapshotDir —— 菜单侧
                // 的同名 AppDelegate 方法只是它们的薄包装，两侧判定完全同源。
                if let snap = hfCacheSnapshotDir(entryDir), isVmlxNativePackageDir(snap) { continue }
                if isDraftHeadEntryName(n) { continue }
                if let snap = hfCacheSnapshotDir(entryDir),
                   !isServableSplashPackage(at: snap, entryName: n) { continue }
                hf.insert("\(o)/\(n)")
            }
        }
        // 与菜单第 4 步逐条对齐（单一真相）：统一模型库根（`~/Models`）的跨 owner 实体包。
        // 菜单侧新增这个来源的理由见 splashInstalledModels 第 4 步的长注释；诊断这里必须
        // **同一份逻辑、同一个去重守卫**，否则 `App-managed:` 会漏掉菜单里明明能选到的模型，
        // 而「诊断与菜单同一份真相」正是这个分支存在的意义。
        // 去重守卫同样按 standardizedFileURL.path 比对（engineModelsDir 已内含手动覆盖语义）。
        // 注意：命中项并入 `hosted`（打印标签仍是 "App-managed:"，保持输出格式稳定）——
        // 该集合的语义是「磁盘上扫到的实体包（第 1 步 + 第 4 步）」，不含 HF 缓存容器。
        if unifiedModelsRoot.standardizedFileURL.path
            != engineModelsDir.standardizedFileURL.path,
           let libOwners = try? fm.contentsOfDirectory(atPath: unifiedModelsRoot.path) {
            for o in libOwners where !o.hasPrefix(".") {
                let ownerDir = unifiedModelsRoot.appendingPathComponent(o)
                var isOwnerDir: ObjCBool = false
                guard fm.fileExists(atPath: ownerDir.path, isDirectory: &isOwnerDir),
                      isOwnerDir.boolValue else { continue }
                guard let names = try? fm.contentsOfDirectory(atPath: ownerDir.path) else { continue }
                for n in names where !n.hasPrefix(".") {
                    // 只收目录（裸 .gguf / .safetensors 不是可服务单元），再用同一判据过滤。
                    let pkg = ownerDir.appendingPathComponent(n)
                    var pkgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: pkg.path, isDirectory: &pkgIsDir), pkgIsDir.boolValue
                    else { continue }
                    if !isServableSplashPackage(at: pkg, entryName: n) { continue }
                    hosted.insert("\(o)/\(n)")
                }
            }
        }
        print("hf cache: \(hfHubDir.path)")
        print("models dir: \(engineModelsDir.path)")
        print("library dir: \(unifiedModelsRoot.path)")
        print("App-managed: \(hosted.isEmpty ? "(none)" : hosted.sorted().joined(separator: " "))")
        print("HF cache:    \(hf.isEmpty ? "(none)" : hf.sorted().joined(separator: " "))")
        let app = AppDelegate()
        app.cfg = Config.load()
        print("menu lists:")
        if activeEngine == .mfluxible {
            // 图像引擎与两个 LLM 引擎同一原则：只列本机已下载的。
            // 扫 HF 缓存的完整快照（缺组件 / .incomplete / 分片缺失 / 非 pinned commit 都不算），
            // 再用引擎自带的 MODELS 表把 repo 反查成 MFLUXIBLE_MODEL 的 key。
            print("  (source: 扫 HF 缓存完整快照 → 引擎 MODELS 表反查 key)")
            let list = app.installedModelNames()
            let configured = app.cfg.mfluxible.model
            for m in list {
                print("  [\(m == configured ? "cfg " : "list")] \(m)")
            }
            if !list.contains(configured), !configured.isEmpty {
                print("  [cfg ] \(configured)  (custom/未下载)")
            }
        } else if activeEngine == .mlx {
            // MLX 的清单来自 `mlx-serve list`，拿 Splash 的 App/HF 目录去比对毫无意义
            // （那样每一条都会被标成 cfg）。这里改成区分"库里的"和"配置里手填的"。
            // **按分区分两段列出**，与 modelItems 的分组渲染同源（同一份 ModelEntry 清单），
            // 便于验证 TYPE=image 的包确实归入 Image 段而非被过滤掉。
            print("  (source: `mlx-serve list` 的 TYPE 列；无 TYPE 的老输出退回包 marker 判定，")
            print("           `list` 完全失败才退回扫模型目录)")
            let configured = app.cfg.mlx.model
            let entries = app.installedModels()
            func dumpGroup(_ title: String, _ kind: ModelKind) {
                let group = entries.filter { $0.kind == kind }
                print("  \(title):")
                if group.isEmpty { print("    (none)") }
                for e in group {
                    // badge 追加在名字后（判不出来时为空串，输出与改动前逐字节相同）。
                    // `cfg` 标记的比对仍用纯名字 —— badge 只是展示，不参与任何判定。
                    let b = packBadge(mlxPackageDir(e.name))
                    print("    [\(e.name == configured ? "cfg " : "list")] \(e.name)\(b.isEmpty ? "" : "  —  \(b)")")
                }
            }
            dumpGroup("Chat models ", .chat)
            dumpGroup("Image models", .image)
            // 引擎报告但两个 LLM 引擎都服务不了的类型（embedding/vision/audio/text）：
            // 显式列出来，让 --models 成为完整的诊断视图（菜单里它们是丢掉的）。
            let other = entries.filter { $0.kind == .other }
            if !other.isEmpty {
                print("  Skipped (not chat/image):")
                for e in other { print("    [list] \(e.name)") }
            }
            if !entries.contains(where: { $0.name == configured }), !configured.isEmpty {
                print("  [cfg ] \(configured)  (custom/未下载)")
            }
        } else {
            for m in app.installedModelNames() {
                let mark = hosted.contains(m) ? "App" : (hf.contains(m) ? "HF " : "cfg")
                print("  [\(mark)] \(m)")
            }
        }
    case "--profiles":
        // 调试验证用：模型参数档（profile）的完整视图。
        //
        //   --profiles                   只读打印（不落盘）：profiles、9 个绑定字段、首次迁移判定
        //   --profiles --set-model <名>  走与 Model 菜单**完全相同**的 Config.selectModel
        //                                切模型并落盘，随后打印切换后的 9 个字段
        //
        // 存在理由：这个机制的正确性无法靠"服务起来了"断言 —— 错配的形态恰恰是
        // 「启动成功、报新名字、实际跑旧模型」。只能把内存里的 9 个字段逐个打出来比对。
        let profArgs = Array(argv.dropFirst(2)).filter { $0 != "--chat" && $0 != "--image" }
        var setModelTarget: String? = nil
        if let i = profArgs.firstIndex(of: "--set-model"), i + 1 < profArgs.count {
            setModelTarget = profArgs[i + 1]
        }
        // 先报首次迁移的判定（此时 cfg 尚未被切换污染），再执行切换
        let adopted = cfg.adoptCurrentModelProfileIfNeeded()
        let beforeProfile = cfg.snapshotModelProfile()
        print("config:      \(configURL.path)")
        print("model:       \(cfg.model)")
        print("adopt:       \(adopted ? "ADDED a profile for the current model (in memory)" : "already present (no-op)")")
        print("fields(before): \(profileLine(beforeProfile))")
        if let t = setModelTarget {
            let before = cfg.model
            let applied = cfg.selectModel(t)
            cfg.save()
            print("switch:      \(cfg.model)")
            // selectModel 返回值只有 false 两种含义，必须分开报告：形态防线拒绝时
            // 配置**没有被改动**，说成 "local paths cleared" 是假话（实测这条误导
            // 会让人以为模型被换掉了）。判据用 cfg.model 是否真的变了。
            if cfg.model == before && t != before {
                print("profile:     REJECTED (not an owner/name id) -> config unchanged")
            } else {
                print("profile:     \(applied ? "applied" : "NOT found -> local paths cleared")")
            }
            print("fields(after):  \(profileLine(cfg.snapshotModelProfile()))")
        }
        print("profiles (\(cfg.profiles.count)):")
        let penc = JSONEncoder()
        penc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? penc.encode(cfg.profiles),
           let s = String(data: data, encoding: .utf8) {
            for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
                print("  \(line)")
            }
        }
    case "--compat":
        // 调试验证用：对模型清单里每一个候选做一次兼容性体检，并单独跑一遍
        // 当前配置里那个模型的结论。这是「弹出提醒」那条路径的可验收出口 ——
        // 弹窗本身没法在 CLI 里断言，但它依赖的判定必须能被逐条看到。
        //
        // 用法：--compat              体检当前配置的模型 + 菜单全部候选
        //       --compat <model>      只体检指定模型（可传路径 / key / org/repo）
        let rest = Array(argv.dropFirst(2)).filter { $0 != "--chat" && $0 != "--image" }
        let hub = hfHubDir
        func report(_ sel: String, label: String) {
            let v = MfluxibleCompat.check(sel, hfHub: hub)
            print("  \(label): \(sel)")
            print("    status : \(v.status)")
            print("    summary: \(v.summary)")
            if let k = v.engineKey { print("    engine key: \(k)") }
            if !v.detail.isEmpty {
                for line in v.detail.split(separator: "\n") { print("      | \(line)") }
            }
            print("    would warn before start: \(v.shouldWarn ? "YES" : "no")")
        }
        let known = MfluxibleCompat.engineKnownKeys()
        print("engine model table: \(known.isEmpty ? "(unreachable — compat checks fail open)" : "\(known.count) keys")")
        print()
        if let one = rest.first {
            report(one, label: "requested")
        } else {
            // installedModelNames 是 AppDelegate 的方法（要读 cfg），
            // 这里显式构造一个实例 —— 与上面 --models 分支同一手法。
            let ad = AppDelegate()
            ad.cfg = Config.load()
            let configured = ad.cfg.mfluxible.model
            if !configured.isEmpty { report(configured, label: "configured") }
            let others = ad.installedModelNames().filter { $0 != configured }
            if !others.isEmpty {
                print()
                print("menu candidates:")
                for m in others { report(m, label: "candidate") }
            }
        }
    case "--rate":
        // 图像引擎没有 tok/s 语义，速率调试不适用（也不该向它发 chat 请求）。
        // 必须穷举两个图像引擎：sd-server 的 1234 端口上根本没有
        // /v1/chat/completions 端点，漏掉 sdcpp 会拿一个不存在的端点去轮询。
        switch activeEngine {
        case .mfluxible, .sdcpp:
            print("--rate 不适用于图像引擎（\(activeEngine.displayName)）：无 tok/s 指标，状态请看 --status 的 image 行")
            return true
        case .splash, .mlx, .vmlx:
            break
        }
        // 调试验证用：在**单个进程**里跑真实的 status() 轮询，并同时发一次生成，
        // 打印每次算出的 tps。菜单栏的速率逻辑必须跨调用才有基线，
        // 单次 --status 永远测不出来（那是新进程、没有 lastMLXSample）。
        print("polling Service.status() while a generation runs…")
        DispatchQueue.global().async {
            // 用当前引擎真实的模型名：MLX 的 API 只认不带 org 的仓库名，
            // Splash 认完整的 owner/repo。原来硬编码 MLX 的名字，切到 Splash 就必然被拒。
            let apiModel = activeEngine == .mlx
                ? String(cfg.mlx.model.split(separator: "/").last ?? "")
                : cfg.model
            let body = "{\"model\":\"" + apiModel + "\",\"messages\":[{\"role\":\"user\",\"content\":\"Count from 1 to 40.\"}],\"max_tokens\":60}"
            _ = run("/usr/bin/curl", ["-s", "--noproxy", "*", "--max-time", "120",
                                      "-X", "POST", "-H", "Content-Type: application/json",
                                      "-d", body, baseURL + "/v1/chat/completions"])
        }
        for i in 0..<10 {
            let s = Service.status()
            print(String(format: "  t=%2ds  metrics=%@  tps=%6.1f  stale=%3.0f  state=%@",
                         i * 2, s.metricsAvailable ? "yes" : "no", s.tps, s.tpsStaleSeconds,
                         s.up ? "up" : "down"))
            Thread.sleep(forTimeInterval: 2)
        }
        return true
    case "--engine-flags":
        // 调试验证用：看引擎到底认哪些 flag，以及当前配置里有没有被过滤掉的
        let known = Service.serveFlags().sorted()
        print("engine:  \(Service.installedVersion() ?? "?")")
        print("probed:  \(Service.flagsProbed ? "ok" : "FAILED — assuming every flag is supported")")
        print("flags:   \(known.isEmpty ? "(none)" : known.joined(separator: " "))")
        // 逐项列出受门控的参数 —— 范围与顺序都取自 kGatedParams，
        // 也就是菜单置灰 / serveArguments 过滤的同一张表
        // 用当前引擎自己的那张门控表，否则 MLX 下会去查一堆 Splash 专属 flag。
        // mfluxible 没有 serve-flag 语义（配置全走 env），LLM 门控表对它不适用 ——
        // 跳过逐项诊断，只说明配置方式，避免把一堆 ❌ 误报成"引擎不支持"
        if activeEngine == .mfluxible {
            print("gating:  (不适用 —— mfluxible 配置全走环境变量，无 serve flag 门控)")
            print("  env: MFLUXIBLE_MODEL / MFLUXIBLE_QUANTIZE / MFLUXIBLE_LORA_PATHS / MFLUXIBLE_LORA_SCALES / MFLUXIBLE_OUTPUT_DIR")
            print("       MFLUXIBLE_MLX_CACHE_LIMIT_MB / MFLUXIBLE_MLX_WIRED_LIMIT_MB")
            // 把这两个性能旋钮的实际生效值也打出来：留空 = 不注入 = 引擎内置默认，
            // 而这层"空等于默认"的间接性光看 config.json 看不出来，必须显式报告。
            let m = cfg.mfluxible
            print("  mlx cache limit: \(m.resolvedMlxCacheLimit ?? "(not set — engine default 1024 MB)")")
            print("  mlx wired limit: \(m.resolvedMlxWiredLimit ?? "(not set — no wired limit)")")
            for r in m.rejectedMlxLimits {
                print("  ❌ ignored invalid \(r.field)=\(r.value) — expected \(r.expect)")
            }
        } else if activeEngine == .sdcpp {
            // sd.cpp 没有"LLM 门控参数"这套语义：它的参数集合与 chat 完全不相交
            // （--diffusion-model / --vae / --llm / --steps …），拿 kGatedParams 去查
            // 只会把 LLM 专属 flag 全报成 ❌（实测 44 行假阴性）。这里只说明当前配置。
            print("gating:  (不适用 —— sd.cpp 的参数集合与 chat 不相交，无 serve flag 门控)")
            let sd = cfg.sdcpp
            print("  diffusion model: \(sd.modelPath.isEmpty ? "(not set)" : sd.modelPath)")
            print("  vae:             \(sd.vaePath.isEmpty ? "(not set)" : sd.vaePath)")
            print("  text encoder:    \(sd.llmPath.isEmpty ? "(not set)" : sd.llmPath)")
            print("  lora dir:        \(sd.loraDir.isEmpty ? "(not set)" : sd.loraDir)")
            // 1f84309 新增的 4 项也逐条打印：它们的"空"全都是**有语义的**
            // （attn-type 空 = 不传=引擎默认 auto；residency-ttl 空 = 引擎默认 -1；
            // max-ram 空 = 引擎决定，与 0「显式取消上限」不同），
            // 光看 config.json 看不出"没设"与"设了但等于默认"的差别。
            print("  attn-type:       \(sd.attnType.isEmpty ? "(not set — engine default auto = flash on Metal)" : sd.attnType)")
            print("  residency ttl:   \(sd.weightResidencyTTL.isEmpty ? "(not set — engine default -1 = never unload)" : sd.weightResidencyTTL + " s")")
            print("  max-ram:         \(sd.maxRam.isEmpty ? "(not set — engine decides)" : sd.maxRam + " GiB")")
            print("  vae tiling:      \(sd.vaeTiling ? "on (256x256 tiles)" : "off")")
        } else {
            for p in (activeEngine == .mlx ? kMlxGatedParams : kGatedParams) {
                print("  \(Service.flagAvailable(p.flag) ? "✅" : "❌") \(p.flag)")
            }
        }
        // 模型包自带部件 / 分区（第二道门）：和菜单置灰、serveArguments 拼装同一套探测
        if activeEngine == .mlx {
            let path = cfg.mlx.resolvedModelPath
            let caps = modelCaps(path)
            print("model:   \(path.isEmpty ? "(none / on-demand)" : path)")
            // 分区决定 chat / 图像两组参数各自是否可拼，是本次门控的总开关，必须显式报告
            print("  \(caps.isImage ? "🖼" : "💬") partition: \(caps.isImage ? "image (media DiT) — chat-only flags are NOT passed" : "chat/completion — image-only flags are NOT passed")")
            print("  \(caps.mtp ? "✅" : "❌") MTP head (mtp/ sidecar or *.mtp.* tensors)")
            print("  \(caps.vision ? "✅" : "❌") vision tower")
        }
        print("args:    \(cfg.serveArguments.joined(separator: " "))")
        // 同 --status：os-reserve-gib 在 argv 层注入、不在 serveArguments 里，必须标注
        if let note = osReserveNote(cfg: cfg, tab: selectedTab, engine: activeEngine) {
            print("         \(note)")
        }
    case "--version-of":
        // 调试验证用：把一条可执行文件路径喂给版本解析逻辑
        guard argv.count >= 3 else { print("usage: --version-of <path>"); return true }
        print(Service.versionFromPath(argv[2]) ?? "(unrecognized)")
    case "--thermal":
        // 调试验证用：同步采一次热状态，逐项报告数据来源与可用性
        let start = Date()
        let s = Thermal.sampleSync()
        let ms = Date().timeIntervalSince(start) * 1000
        print(String(format: "采样耗时: %.0f ms", ms))
        print("macmon:  \(kMacmonBinResolved ?? "(未找到 — 面板将只显示原生 thermalState)")")
        print("原生档位: \(Thermal.thermalStateName)")
        if let s {
            if s.hasTemps {
                print(String(format: "CPU: %.1f °C", s.cpuTemp))
                print(String(format: "GPU: %.1f °C", s.gpuTemp))
                print(String(format: "整机功耗: %.2f W", s.sysPower))
            } else {
                print("温度: (macmon 未返回有效值)")
            }
            print("pmset 告警: \(s.pmset ?? "(无 — Apple Silicon 正常状态)")")
        }
        print("面板行: \(Thermal.menuLine())")
    case "--thermal-watch":
        // 调试验证用：跑 GUI 真正走的那条**异步**链路（Timer → Thermal.tick() →
        // 后台采样 → cache → menuLine 读缓存），而不是 --thermal 的同步路径。
        // --dump-menu 一次性构建、不跑 Timer，所以只有这里能证明面板会真的填上温度。
        print("观察 \(argv.count >= 3 ? argv[2] : "12") 秒内异步采样的填充过程…")
        let secs = Double(argv.count >= 3 ? argv[2] : "12") ?? 12
        let t0 = Date()
        let deadline = t0.addingTimeInterval(secs)
        var n = 0
        while Date() < deadline {
            Thermal.tick()                       // 与 GUI 的 tick() 同一个入口
            if let s = Thermal.current {
                n += 1
                print(String(format: "  t=%4.1fs  hasTemps=%@  面板行: %@",
                             Date().timeIntervalSince(t0), s.hasTemps ? "yes" : "no",
                             Thermal.menuLine()))
            } else {
                print(String(format: "  t=%4.1fs  (缓存仍为空)", Date().timeIntervalSince(t0)))
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
        print("最终面板行: \(Thermal.menuLine())")
    case "--thermal-attrs":
        // 调试验证用：把温度行富文本的**每段颜色**打出来。
        // 数据层可客观验证；渲染层（AppKit 是否对 disabled 项减淡）需肉眼确认。
        let s = Thermal.sampleSync()
        let attr = Thermal.menuAttributedLine()
        print("采样: \(s?.hasTemps == true ? "有温度" : "无温度（降级路径）")")
        print("macmon: \(Thermal.macmonAvailable ? "已安装" : "未安装")")
        print("installHintLine: \(Thermal.installHintLine ?? "nil（不该提示）")")
        print()
        print("富文本分段（共 \(attr.length) 字符）:")
        var idx = 0
        while idx < attr.length {
            var range = NSRange(location: idx, length: 0)
            let a = attr.attributes(at: idx, effectiveRange: &range)
            let text = (attr.string as NSString).substring(with: range)
            let colorDesc: String
            if let c = a[.foregroundColor] as? NSColor {
                // 转成 sRGB 十六进制，便于核对是否真是语义色而非系统灰
                let rgb = c.usingColorSpace(.sRGB)
                if let rgb {
                    colorDesc = String(format: "#%02X%02X%02X a=%.2f (%@)",
                        Int(rgb.redComponent*255), Int(rgb.greenComponent*255), Int(rgb.blueComponent*255),
                        rgb.alphaComponent,
                        c.description.split(separator: " ").first.map(String.init) ?? "?")
                } else { colorDesc = c.description }
            } else { colorDesc = "(继承/默认)" }
            print(String(format: "  [%2d..%2d] %-22@ → %@", range.location, range.location+range.length, text as NSString, colorDesc as NSString))
            idx = range.location + range.length
        }
    case "--resume":
        let s = slot(cfg, selectedTab)
        print("[\(s.tab.displayName)] \(Service.resume(s))")
    case "--login-on":
        do {
            try SMAppService.mainApp.register()
            cfg.loginItem = true; cfg.autoStartOnLaunch = true; cfg.save()
            print("login item: registered (status=\(SMAppService.mainApp.status == .enabled ? "enabled" : "notEnabled"))")
        } catch { print("register failed: \(error.localizedDescription)") }
    case "--login-off":
        do {
            try SMAppService.mainApp.unregister()
            cfg.loginItem = false; cfg.autoStartOnLaunch = false; cfg.save()
            print("login item: unregistered")
        } catch { print("unregister failed: \(error.localizedDescription)") }
    default: break
    }
    return true
}

// MARK: - main

if runCLI(CommandLine.arguments) { exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
