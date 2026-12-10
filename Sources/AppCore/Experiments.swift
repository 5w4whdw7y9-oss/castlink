import Foundation

/// 一项实验功能：代码做完了、真机上还没验过，先放进设置里「实验功能」那一组给用户自己开着试。
///
/// 规矩：
/// - 用户用得到的功能不许只有启动参数这一个入口。做完 → 进这张表 → 用户试 → 能用就转正（默认生效，这一行
///   拿掉）；最终做不成，这一行和它的代码一起删。每一项的状态和凭据写在 `docs/EXPERIMENTS.md`。
/// - 默认是现在的做法：开 / 关的那一种通常默认关（若某项明确默认开，通过 `defaultOn: true` 声明），几选一的那一种默认头一档。用户拨成了非默认的值记进诊断记录。
/// - 启动参数（`-CastLink…`，只在调试构建里认）留给自动化和台子，可以盖过这里的值。
///
/// 标题、那一句说明、各档的叫法不在这里：界面上的字都在 `CastCopy`，按 `id`（和档的名字）取。
public struct Experiment: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// 一个开关（默认关，或按 `defaultOn: true` 默认开）。
        case toggle
        /// 几档里选一档。头一档是现在的做法，也是默认。
        case choice(options: [String])
    }

    /// 拨了之后什么时候算数。界面上要告诉用户——不然他拨了、马上投一次没变化，会以为这一项没用。
    public enum Effect: String, Sendable, Equatable {
        /// 下一次开始投屏时。
        case nextCast
        /// 把 App 关掉重开之后。
        case nextLaunch
    }

    /// 存档、诊断记录、文档里都用这个词。定了就不改：改了等于删掉旧的一项、另加一项，用户存着的选择跟着丢。
    public let id: String
    public let kind: Kind
    /// 仅对 `.toggle` 生效：用户未手动拨过时该开关是否为开（默认 `false`）。
    public let defaultOn: Bool
    public let effect: Effect

    /// 一个开关。
    public init(_ id: String, defaultOn: Bool = false, effect: Effect) {
        self.init(id: id, kind: .toggle, defaultOn: defaultOn, effect: effect)
    }

    /// 几档里选一档；`choices` 的头一档是现在的做法。
    public init(_ id: String, choices: [String], effect: Effect) {
        self.init(id: id, kind: .choice(options: choices), defaultOn: false, effect: effect)
    }

    private init(id: String, kind: Kind, defaultOn: Bool, effect: Effect) {
        self.id = id
        self.kind = kind
        self.defaultOn = defaultOn
        self.effect = effect
    }

    /// 用户没拨过时的值，写成存档里的那个词：开关是 `off`（或 `defaultOn == true` 时为 `on`），几选一是头一档。
    public var defaultValue: String {
        switch kind {
        case .toggle: return defaultOn ? ExperimentChoices.on : ExperimentChoices.off
        case .choice(let options): return options.first ?? ExperimentChoices.off
        }
    }

    /// 这一项认哪些值（存档里的词）。
    public var values: [String] {
        switch kind {
        case .toggle: return [ExperimentChoices.off, ExperimentChoices.on]
        case .choice(let options): return options
        }
    }
}

/// 现在在试的那几项。**加一项 = 在 `all` 里加一行**（另在 `CastCopy` 里给它标题和一句说明、在
/// `docs/EXPERIMENTS.md`「当前实验项」那张表里记一条；少了哪样用例会说）。这张表可以是空的——
/// 都转正或者删完的时候它就该是空的。
public enum Experiments {
    // 各项的标识。定了就不改（见 `Experiment.id`）。
    /// 「圆角」（`CastSettings.cornerMasks` 读写的就是它）。
    public static let cornerMasks = "cornerMasks"
    public static let audioFeedbackV2 = "audioFeedbackV2"
    public static let videoBackpressure = "videoBackpressure"
    public static let ignoreActivation = "ignoreActivation"
    public static let quietWhenSilent = "quietWhenSilent"
    public static let siriCarMic = "siriCarMic"

    /// 先后就是设置页上的先后。
    public static let all: [Experiment] = [
        Experiment(videoBackpressure, effect: .nextCast),
        Experiment(quietWhenSilent, effect: .nextCast),
        Experiment(cornerMasks, effect: .nextCast),
        Experiment(audioFeedbackV2, effect: .nextCast),
        Experiment(ignoreActivation, defaultOn: true, effect: .nextCast),
        Experiment(siriCarMic, effect: .nextCast),
    ]

    public static func find(_ id: String, in table: [Experiment] = all) -> Experiment? {
        table.first { $0.id == id }
    }
}

/// 「实验功能」那一组此刻对内容源和接收端生效的值，给控制器之外的地方当场读：造内容源的那一下、常驻的接收端
/// （它们在别的任务里问，够不着控制器手里的设置）。控制器读出存档时放一次；空闲时改设置当场放；投屏期间只放
/// 非 `.nextCast` 的项，`.nextCast` 的改动暂不放进盒子里，待这一次投屏收场再一并放行
/// （`CastEnvironment.experimentsChanged`，App 的组合根接到这里）。
///
/// 启动参数盖过的值不在这里：那是组合根自己的事，而且只在调试构建里有。
public final class CurrentExperiments: @unchecked Sendable {
    private let lock = NSLock()
    private var choices = ExperimentChoices()

    public init() {}

    public func replace(with choices: ExperimentChoices) {
        lock.withLock { self.choices = choices }
    }

    public var now: ExperimentChoices {
        lock.withLock { choices }
    }

    public func isOn(_ id: String) -> Bool {
        now.isOn(id)
    }

    public func option(_ id: String) -> String? {
        now.option(id)
    }
}

/// 用户在「实验功能」那一组里拨成了什么。只记和默认值不一样的那几项；别的照默认。
///
/// 存的是「标识 → 一个词」：开关开着是 `on`，几选一是选的那一档的名字。读的时候不认表——认不认得、算不算数
/// 在问的时候才看表（`isOn`、`option`）：一项转正或者删掉之后，存档里它那一条就没人问了，下次存设置时
/// （`pruned`）顺手丢掉。
public struct ExperimentChoices: Sendable, Equatable, Codable {
    public static let on = "on"
    public static let off = "off"

    private var stored: [String: String]

    public init() {
        stored = [:]
    }

    /// 这一个开关现在开着吗。表里没有的、不是开关的，一律算关；没拨过或存档值不可识别时按 `defaultOn`。
    public func isOn(_ id: String, in table: [Experiment] = Experiments.all) -> Bool {
        guard let experiment = Experiments.find(id, in: table), experiment.kind == .toggle else {
            return false
        }
        if let value = stored[id] {
            if value == Self.on { return true }
            if value == Self.off { return false }
        }
        return experiment.defaultOn
    }

    /// 这一项「几选一」现在选的是哪一档。存着的那一档已经不在可选的里面了（那一档后来删了）就是默认那一档。
    /// 表里没有的、不是几选一的为 nil。
    public func option(_ id: String, in table: [Experiment] = Experiments.all) -> String? {
        guard let experiment = Experiments.find(id, in: table), case .choice(let options) = experiment.kind
        else { return nil }
        if let picked = stored[id], options.contains(picked) { return picked }
        return experiment.defaultValue
    }

    /// 用户拨了一个开关。表里没有的、不是开关的不记；拨回默认值的不再记着。
    public mutating func set(_ id: String, on: Bool, in table: [Experiment] = Experiments.all) {
        guard let experiment = Experiments.find(id, in: table), experiment.kind == .toggle else { return }
        let value = on ? Self.on : Self.off
        stored[id] = value == experiment.defaultValue ? nil : value
    }

    /// 用户在一项「几选一」里选了一档。表里没有的、不是几选一的、没有这一档的不记；选回默认那一档的不再记着。
    public mutating func choose(_ id: String, _ option: String, in table: [Experiment] = Experiments.all) {
        guard let experiment = Experiments.find(id, in: table), case .choice(let options) = experiment.kind,
            options.contains(option)
        else { return }
        stored[id] = option == experiment.defaultValue ? nil : option
    }

    /// 和默认不一样的那几项，照表里的先后：默认关的开关被拨开写标识，默认开的开关被拨关写「标识=off」，几选一写「标识=那一档」。记进诊断记录的就是它。
    public func summary(in table: [Experiment] = Experiments.all) -> [String] {
        table.compactMap { experiment in
            switch experiment.kind {
            case .toggle:
                let current = isOn(experiment.id, in: table)
                guard current != experiment.defaultOn else { return nil }
                return current ? experiment.id : "\(experiment.id)=\(Self.off)"
            case .choice:
                guard let picked = option(experiment.id, in: table), picked != experiment.defaultValue
                else { return nil }
                return "\(experiment.id)=\(picked)"
            }
        }
    }

    /// 这两份选择之间，表里哪几项的值不一样（照表里的先后）。
    public func changed(from other: ExperimentChoices, in table: [Experiment] = Experiments.all)
        -> [Experiment]
    {
        table.filter { experiment in
            switch experiment.kind {
            case .toggle: return isOn(experiment.id, in: table) != other.isOn(experiment.id, in: table)
            case .choice: return option(experiment.id, in: table) != other.option(experiment.id, in: table)
            }
        }
    }

    /// 把 `updated` 里满足 `accept` 条件的项合进当前选择里，其余项保持不变（照表里的项来）。
    ///
    /// 控制器投屏期间用它冻住 `.nextCast` 项、放行其余项：
    /// 不把尚未生效的 `.nextCast` 改动推进 `CurrentExperiments` 盒子，直到本次投屏收场再一并放行。
    public func merging(
        _ updated: ExperimentChoices,
        where accept: (Experiment) -> Bool,
        in table: [Experiment] = Experiments.all
    ) -> ExperimentChoices {
        var result = self
        for experiment in table where accept(experiment) {
            switch experiment.kind {
            case .toggle:
                result.set(experiment.id, on: updated.isOn(experiment.id, in: table), in: table)
            case .choice:
                if let picked = updated.option(experiment.id, in: table) {
                    result.choose(experiment.id, picked, in: table)
                }
            }
        }
        return result
    }

    /// 只留表里还有、而且还算数的那几条：转正了、删了的项，和已经没有的档，都丢掉。存设置之前叫它。
    public func pruned(in table: [Experiment] = Experiments.all) -> ExperimentChoices {
        var kept = ExperimentChoices()
        for experiment in table {
            guard let value = stored[experiment.id], experiment.values.contains(value),
                value != experiment.defaultValue
            else { continue }
            kept.stored[experiment.id] = value
        }
        return kept
    }

    /// 读存档时宽容处理，和 `CastSettings` 一个规矩：读不懂的（不是「标识 → 词」的样子、某一条的值不是字符串）
    /// 当成没拨过，从不因此抛错——这一组读坏了不能把别的设置一起带坏。
    public init(from decoder: any Decoder) throws {
        var read: [String: String] = [:]
        if let container = try? decoder.container(keyedBy: Key.self) {
            for key in container.allKeys {
                guard let value = try? container.decode(String.self, forKey: key) else { continue }
                read[key.stringValue] = value
            }
        }
        stored = read
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for (id, value) in stored.sorted(by: { $0.key < $1.key }) {
            try container.encode(value, forKey: Key(id))
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
