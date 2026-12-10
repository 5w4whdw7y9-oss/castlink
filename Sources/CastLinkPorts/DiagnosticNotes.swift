import Foundation

/// 现场记录里的一笔：一个主题，加几项「名字 = 文字」。
///
/// 给人看的，不是给程序解析的：出了问题之后用户把记录导出来发给我们，靠它知道当时发生了什么。
public struct DiagnosticNote: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        public var value: String

        public init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    /// 主题，带模块前缀的小写点分名字，比如 `link`、`encoder.open`、`easyconn.invite`。
    public var topic: String
    /// 按写的顺序保留。
    public var fields: [Field]

    public init(_ topic: String, _ fields: KeyValuePairs<String, String> = [:]) {
        self.topic = topic
        self.fields = fields.map { Field($0.key, $0.value) }
    }

    public init(topic: String, fields: [Field]) {
        self.topic = topic
        self.fields = fields
    }

    /// 取某一项的文字（同名的取第一个）。
    public subscript(name: String) -> String? {
        fields.first { $0.name == name }?.value
    }
}

/// 「记一笔」端口：插件把查问题时用得上、而状态快照里没有的事记下来。
/// 真实 = App 里的现场诊断记录器（`DiagnosticsNotebook`）；仿真 = `RecordingNotes`；运行环境里没给就什么都不记。
///
/// 写的一方要守的规矩：
/// - **只记参数和事件**：协商出的尺寸、对端要了什么、哪一步失败、为什么失败。不记画面与声音的内容，
///   不记密钥、配对材料这类不该离开手机的东西。
/// - **不在每一帧上调**。一次会话里几十笔是正常的量；每秒都有的读数走统计，不走这里。
/// - 调用是同步的、不抛错：记不下来不影响投屏。实现的一方要立刻返回，不能在里面等磁盘或网络。
public protocol DiagnosticNotes: Sendable {
    func record(_ note: DiagnosticNote)
}

extension DiagnosticNotes {
    /// `notes.note("link", ["state": "down"])`
    public func note(_ topic: String, _ fields: KeyValuePairs<String, String> = [:]) {
        record(DiagnosticNote(topic, fields))
    }
}
