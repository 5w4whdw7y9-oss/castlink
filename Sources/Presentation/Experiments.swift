import CastLinkAppCore
import Foundation

/// 设置里「实验功能」那一组的一行：界面照它画，不自己去查表、拼字。
public struct ExperimentRow: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public let id: String
        public let label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public enum Control: Equatable, Sendable {
        /// 一个开关。
        case toggle(isOn: Bool)
        /// 几档里选一档：右边显示当前那一档，点进去选。
        case choice(options: [Option], selected: String)
    }

    public let id: String
    public let title: String
    /// 那一句说明，后面接着「拨了之后什么时候算数」那一句。置灰的那一行是一句「为什么这会儿拨不了」。
    public let note: String
    public let control: Control
    /// 这会儿拨不拨得了。拨不了的那一行置灰，开关照存着的值画（存着的值不改）。
    public let isEnabled: Bool

    public init(id: String, title: String, note: String, control: Control, isEnabled: Bool = true) {
        self.id = id
        self.title = title
        self.note = note
        self.control = control
        self.isEnabled = isEnabled
    }
}

/// 设置页上「实验功能」那一行：各项在点进去的那一页里。
public struct ExperimentsEntry: Equatable, Sendable {
    public let title: String
    /// 行尾那一句：开着几项（开着的开关都算，默认开着的也在内；几选一选了别的档也算一项）；一项都没有时不写。
    public let value: String?

    public init(title: String, value: String?) {
        self.title = title
        self.value = value
    }
}

/// 设置页「声音」那一组：只有「投屏时传输声音」一个开关。
public struct AudioSettingRow: Equatable, Sendable {
    public let header: String
    public let title: String
    public let isOn: Bool
    public let footer: String

    public init(header: String, title: String, isOn: Bool, footer: String) {
        self.header = header
        self.title = title
        self.isOn = isOn
        self.footer = footer
    }
}

extension CastPresentation {
    /// 设置页「声音」一组的呈现。开关画的是设置里的值——它对下一次投屏生效（页脚里写着）。正投着、而这一遍开投时
    /// 的值和现在拨成的不一样（`session.audio` 是不是 `.off(.leftToPhone)` 说的是开投时的值）：页脚后面接一句
    /// 「本次投屏仍按开始时的设置进行」，免得用户拨了、这一遍没变化，以为这个开关没用。排着队还没开投的那一台
    /// 跟着开关走，不接这一句。
    ///
    /// 要整份快照：只有设置拿不到这一遍开投时的值。
    public func audioSetting(_ snapshot: CastSnapshot) -> AudioSettingRow {
        let wanted = snapshot.settings.sendsAudio
        var footer = copy.sendsAudioFooter
        if let session = snapshot.session {
            let carried = session.audio != .off(.leftToPhone)
            if carried != wanted { footer = copy.sentences(footer, copy.sendsAudioPending) }
        }
        return AudioSettingRow(
            header: copy.audioSection, title: copy.sendsAudio, isOn: wanted, footer: footer)
    }

    /// 设置页上那一行。表是空的（没有在试的功能）时为 nil：那一行不出现。
    /// 行尾的数和点进去那一页对得上：那一页里开着几个开关就写几——默认开着的也算，手动关掉的不算。只数
    /// 「额外打开的」的话，用户看着那一页比行尾写的多开着一个。置灰的那一行照它开关画的样子算（画的是存着的值）。
    public func experimentsEntry(
        _ choices: ExperimentChoices, in table: [Experiment] = Experiments.all
    ) -> ExperimentsEntry? {
        guard !table.isEmpty else { return nil }
        let turnedOn = table.filter { experiment in
            switch experiment.kind {
            case .toggle:
                return choices.isOn(experiment.id, in: table)
            case .choice:
                guard let picked = choices.option(experiment.id, in: table) else { return false }
                return picked != experiment.defaultValue
            }
        }.count
        return ExperimentsEntry(
            title: copy.experimentsSection, value: turnedOn > 0 ? copy.experimentsTurnedOn(turnedOn) : nil)
    }

    /// 「实验功能」那一页照整份设置画：当「投屏时传输声音」关闭时，依赖投屏声音的实验项置灰并说明原因。
    public func experimentRows(_ settings: CastSettings, in table: [Experiment] = Experiments.all)
        -> [ExperimentRow]
    {
        experimentRows(settings.experiments, in: table).map { row in
            if row.id == Experiments.siriCarMic, !settings.sendsAudio {
                return ExperimentRow(
                    id: row.id, title: row.title,
                    note: copy.experimentDisabledNote(row.id) ?? row.note,
                    control: row.control, isEnabled: false)
            }
            return row
        }
    }

    /// 「实验功能」那一页现在该画哪几行（照表里的先后）、各是什么样。一项都没开也是这几行。
    ///
    /// 字从 `CastCopy` 按标识取；取不到的（表里加了一行、字还没写）拿标识本身顶着，不让界面空着——
    /// 这种情形有用例拦着，进不了主干。
    public func experimentRows(
        _ choices: ExperimentChoices, in table: [Experiment] = Experiments.all
    ) -> [ExperimentRow] {
        table.map { experiment in
            let id = experiment.id
            let effect = copy.experimentEffect(experiment.effect)
            let note = copy.experimentNote(id).map { copy.sentences($0, effect) } ?? effect
            let control: ExperimentRow.Control
            switch experiment.kind {
            case .toggle:
                control = .toggle(isOn: choices.isOn(id, in: table))
            case .choice(let options):
                control = .choice(
                    options: options.map { .init(id: $0, label: copy.experimentOption(id, $0) ?? $0) },
                    selected: choices.option(id, in: table) ?? experiment.defaultValue)
            }
            return ExperimentRow(id: id, title: copy.experimentTitle(id) ?? id, note: note, control: control)
        }
    }
}
