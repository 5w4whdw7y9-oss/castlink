import Foundation

/// 亿连业务命令号。
///
/// 把握说明：本文件里讲的「车机」行为（命令号、回执与超时），依据是测试台上的一版接收端和一台实车——
/// 有的是量到、见到的，有的是推出来的；别的车机、别的版本可能不一样。已知没在实车上验过的地方单独写明。
public enum EasyConnCommand {
    /// 控制口（`10711`）上的。
    public enum Control {
        /// 「不支持的命令」，空体。对未知控制命令都须回这一包（不回包的只有触控 / 按键 `0x20`）：
        /// 车机发完控制命令后同步等回包，不回会在控制口等到 9–10 秒超时断链。
        public static let unsupported: UInt32 = 0x7f02
    }

    /// car → phone（0x0001xxxx）
    public enum C2P {
        /// 车机发完**不读应答**的单向命令。手机对它们一个字节都不能回：C2P 是严格的一问一答，
        /// 多回的那一包会被车机当成下一个请求的应答读走，此后每个应答都错一位。
        public static let oneWay: Set<UInt32> = [
            vehicleInfo, checkOTAUpdateStatus, getOTAUpdateData, getBulkData,
        ]

        /// 车机借手机网络做授权校验的两条。我们一律回「不支持」（`0x80000010`），不替车机伪造授权结果。
        public static let licenseChecks: Set<UInt32> = [checkCarUuid, checkSN]

        /// 车机向手机上报日志的命令（`0x10780`）。
        public static let remoteLogReport: UInt32 = 0x00010780

        /// 内容不解析也不留存、仅回「命令号 + 1」空体的命令：带宽设定（`0x10690`）、日志上报与播放结束通知
        /// （`0x10480`）。同一种声音类型换格式需先停再声明，`0x10480` 会频繁到来，回空体回执可避免车机记错。
        public static let acknowledgedUnread: Set<UInt32> = [
            setPhoneFtpBandwidth, remoteLogReport, audioPlayEnd,
        ]

        public static let disableDownloadPhoneAudio: UInt32 = 0x00010030
        public static let enableDownloadPhoneHud: UInt32 = 0x00010040
        public static let disableDownloadPhoneHud: UInt32 = 0x00010050
        public static let carRecordData: UInt32 = 0x00010060
        public static let compassBearing: UInt32 = 0x00010090
        public static let vehicleSpeed: UInt32 = 0x000100A0
        public static let engineRpm: UInt32 = 0x000100B0
        public static let odometer: UInt32 = 0x000100C0
        public static let fuelStatus: UInt32 = 0x000100D0
        public static let parkingBrakeStatus: UInt32 = 0x000100E0
        public static let gearStatus: UInt32 = 0x000100F0
        public static let nightMode: UInt32 = 0x00010200
        public static let environmentStatus: UInt32 = 0x00010210
        public static let drivingStatus: UInt32 = 0x00010220
        public static let passengerStatus: UInt32 = 0x00010230
        public static let lightStatus: UInt32 = 0x00010250
        public static let tirePressure: UInt32 = 0x00010260
        public static let accelerometerStatus: UInt32 = 0x00010270
        public static let gyroscopeStatus: UInt32 = 0x00010280
        public static let sensorError: UInt32 = 0x000102A0
        public static let vehicleInfo: UInt32 = 0x000102B0
        public static let startPhoneBluetooth: UInt32 = 0x000102E0
        public static let lightPhoneScreen: UInt32 = 0x000102F0
        public static let setPhoneScreenBrightness: UInt32 = 0x00010300
        public static let checkOTAUpdateStatus: UInt32 = 0x00010310
        public static let getOTAUpdateData: UInt32 = 0x00010320
        public static let getBulkData: UInt32 = 0x00010330
        public static let bulkDataToPhone: UInt32 = 0x00010340
        public static let btnEvent: UInt32 = 0x00010350
        public static let statistics: UInt32 = 0x00010370
        public static let switchAppToMainPage: UInt32 = 0x00010380
        public static let ftpServiceRequest: UInt32 = 0x000103A0
        /// 没有本地授权文件的车机发。收到「不支持」之后车机弹「软件尚未激活」、
        /// 约 0.4 秒后拆掉整条会话。
        public static let checkCarUuid: UInt32 = 0x000103B0
        /// 已激活的车机每次连接都发。收到「不支持」之后静默跳过。
        public static let checkSN: UInt32 = 0x000103E0
        public static let openAppPage: UInt32 = 0x000103F0
        public static let carBluetoothInfo: UInt32 = 0x00010400
        public static let checkPhoneNetwork: UInt32 = 0x00010410
        public static let stopPhoneNavigation: UInt32 = 0x00010420
        public static let stopPhoneVR: UInt32 = 0x00010440
        public static let audioPlayEnd: UInt32 = 0x00010480
        public static let switchFront: UInt32 = 0x00010490
        public static let oTAFile: UInt32 = 0x000104B0
        public static let notifyOTAFtpFile: UInt32 = 0x000104C0
        public static let notifyOTAFtpFileDownload: UInt32 = 0x000104D0
        public static let carTTS: UInt32 = 0x000104E0
        public static let inputText: UInt32 = 0x000104F0
        public static let inputAction: UInt32 = 0x00010500
        public static let customData: UInt32 = 0x00010600
        public static let getPageList: UInt32 = 0x00010610
        public static let getPageIcon: UInt32 = 0x00010620
        public static let queryWeather: UInt32 = 0x00010630
        public static let queryVRTips: UInt32 = 0x00010640
        public static let oTADownloadFromRemote: UInt32 = 0x00010650
        public static let phoneControlCarResult: UInt32 = 0x00010680
        public static let setPhoneFtpBandwidth: UInt32 = 0x00010690
        public static let requestAppStopService: UInt32 = 0x000106F0
        public static let closeAppPage: UInt32 = 0x00010720
        public static let appVirtualMachine: UInt32 = 0x00010730
        public static let requestPhoneNotification: UInt32 = 0x00010740
        public static let bLEHIDStatus: UInt32 = 0x00010760
        public static let hardwareAuthState: UInt32 = 0x00010770
    }
    /// phone → car（0x0002xxxx）。
    ///
    /// **请求号全是偶数**：车机只按偶数号分发，处理完回「请求号 + 1」的奇数号作回执；
    /// 发奇数号过去会被判不支持并回 `0x80000010`。`EasyConnCommandTableTests` 锁定整张命令表。
    public enum P2C {
        public static let remoteAuthResult: UInt32 = 0x00020010
        public static let appStatusForeground: UInt32 = 0x00020020
        public static let appStatusBackground: UInt32 = 0x00020030
        public static let appStatusScreenLocked: UInt32 = 0x00020040
        public static let appStatusScreenUnlocked: UInt32 = 0x00020050
        public static let appHorizontalUnsupported: UInt32 = 0x00020060
        public static let appHorizontalSupport: UInt32 = 0x00020070
        public static let callOutByBluetooth: UInt32 = 0x00020080
        public static let audioStart: UInt32 = 0x00020090
        public static let audioVolume: UInt32 = 0x000200A0
        public static let audioStop: UInt32 = 0x000200D0
        public static let audioInterrupt: UInt32 = 0x000200E0
        /// 车麦上行开始（手机→车请求录车麦，用于 Siri/通话语音回传）。
        /// body = JSON `{"sampleRate":int,"channel":int,"format":int}`，回执 `0x200F1`。
        public static let carRecordStart: UInt32 = 0x000200F0
        /// 车麦上行停止（手机→车请求），回执 `0x20101`。
        public static let carRecordStop: UInt32 = 0x00020100
        public static let appHud: UInt32 = 0x00020110
        public static let bulkData: UInt32 = 0x00020140
        public static let stopService: UInt32 = 0x00020150
        public static let appJsonData: UInt32 = 0x00020160
        public static let switchToSystemMainPage: UInt32 = 0x00020170
        public static let checkCarUuidResult: UInt32 = 0x00020180
        public static let downloadCarUuidLicenseResult: UInt32 = 0x00020190
        public static let registerCarUuidResult: UInt32 = 0x000201A0
        public static let ftpServerOpened: UInt32 = 0x000201B0
        public static let checkSNResult: UInt32 = 0x000201C0
        public static let switchToFront: UInt32 = 0x000201D0
        public static let naviStatus: UInt32 = 0x000201E0
        public static let vRStatus: UInt32 = 0x000201F0
        public static let musicStatus: UInt32 = 0x00020200
        public static let acquireBluetooth: UInt32 = 0x00020210
        public static let carCmd: UInt32 = 0x00020230
        public static let openBluetooth: UInt32 = 0x00020250
        public static let launchPhoneApp: UInt32 = 0x00020260
        public static let phoneAppQuit: UInt32 = 0x00020270
        public static let oTAFtpServerOpened: UInt32 = 0x00020280
        public static let oTAResult: UInt32 = 0x00020290
        public static let bluetoothSetting: UInt32 = 0x000202A0
        public static let musicInfo: UInt32 = 0x000202B0
        public static let inputStart: UInt32 = 0x000202C0
        public static let inputCancel: UInt32 = 0x000202D0
        public static let vRText: UInt32 = 0x000202E0
        public static let customData: UInt32 = 0x000202F0
        public static let inputText: UInt32 = 0x00020300
        public static let talkieStatus: UInt32 = 0x00020310
        public static let pageListResult: UInt32 = 0x00020320
        public static let pageIconResult: UInt32 = 0x00020330
        public static let weatherResult: UInt32 = 0x00020340
        public static let vRTipsResult: UInt32 = 0x00020350
        public static let oTADownloadFromPhone: UInt32 = 0x00020360
        public static let switchEasyconnToBackground: UInt32 = 0x00020370
        public static let huBTNotMatch: UInt32 = 0x00020380
        public static let enableOrDisableUploadGPSInfo: UInt32 = 0x00020390
        public static let enableOrDisableAOAHid: UInt32 = 0x000203A0
        public static let dlnaAction: UInt32 = 0x000203B0
        public static let phoneControlCar: UInt32 = 0x000203C0
        public static let speechAction: UInt32 = 0x000203D0
        public static let appHudRoadJunctionPicture: UInt32 = 0x000203E0
        public static let pageInstallResult: UInt32 = 0x000203F0
        public static let appPageStatus: UInt32 = 0x00020400
        public static let appAdbShellCmd: UInt32 = 0x00020410
        public static let mobilePhoneNotification: UInt32 = 0x00020420
        public static let notifyFunctionState: UInt32 = 0x00020430
        public static let appHudLaneGuidancePicture: UInt32 = 0x00020440
        public static let notifyMusicInfoCover: UInt32 = 0x00020450
        public static let notifyParallelWorldCache: UInt32 = 0x00020460
        public static let notifyParallelWorldAudioSource: UInt32 = 0x00020470
        public static let talkTeamUpStatus: UInt32 = 0x00020490
        public static let virtualInstStateChanged: UInt32 = 0x000204B0
        public static let hardwarePermissionStateChanged: UInt32 = 0x000204C0

        /// 车机认得的全部请求号（上面每一条）。此外的号——包括各条的回执号——车机一律回 `0x80000010`。
        public static let requests: Set<UInt32> = [
            remoteAuthResult, appStatusForeground, appStatusBackground, appStatusScreenLocked,
            appStatusScreenUnlocked, appHorizontalUnsupported, appHorizontalSupport, callOutByBluetooth,
            audioStart, audioVolume, audioStop, audioInterrupt, carRecordStart, carRecordStop, appHud,
            bulkData, stopService, appJsonData, switchToSystemMainPage, checkCarUuidResult,
            downloadCarUuidLicenseResult, registerCarUuidResult, ftpServerOpened, checkSNResult,
            switchToFront, naviStatus, vRStatus, musicStatus, acquireBluetooth, carCmd, openBluetooth,
            launchPhoneApp, phoneAppQuit, oTAFtpServerOpened, oTAResult, bluetoothSetting, musicInfo,
            inputStart, inputCancel, vRText, customData, inputText, talkieStatus, pageListResult,
            pageIconResult, weatherResult, vRTipsResult, oTADownloadFromPhone, switchEasyconnToBackground,
            huBTNotMatch, enableOrDisableUploadGPSInfo, enableOrDisableAOAHid, dlnaAction, phoneControlCar,
            speechAction, appHudRoadJunctionPicture, pageInstallResult, appPageStatus, appAdbShellCmd,
            mobilePhoneNotification, notifyFunctionState, appHudLaneGuidancePicture, notifyMusicInfoCover,
            notifyParallelWorldCache, notifyParallelWorldAudioSource, talkTeamUpStatus,
            virtualInstStateChanged, hardwarePermissionStateChanged,
        ]
    }
    /// 系统 / 错误（0x7000xxxx / 0x8000xxxx）
    public enum Sys {
        public static let heartBeat: UInt32 = 0x70000001
        public static let authReqClientInfo: UInt32 = 0x70000020
        public static let inputSelection: UInt32 = 0x70000030
        public static let unSupport: UInt32 = 0x80000010
        /// AOA-HID 触控注入命令号（USB HID 报告路径，队列上限 200），
        /// 与投屏 TCP 触控 `EasyConnTouch.command`(0x40010) 属不同功能路径。
        public static let appTouchEventSDK: UInt32 = 0x60000050
    }
}
