import Foundation

/// AirPlay / HomeKit 配对（pair-setup / pair-verify）用到的 TLV8 类型与常量。
/// 取自公开的 Apple 配件/HAP 规范
/// （`application/pairing+tlv8`、`Pair-Setup-Encrypt-Salt/Info`、`pair-setup state` 等）。
public enum PairingTLV {
    /// TLV8 类型（kTLVType_*）。
    public enum Kind {
        public static let method: UInt8 = 0x00
        public static let identifier: UInt8 = 0x01
        public static let salt: UInt8 = 0x02
        public static let publicKey: UInt8 = 0x03
        public static let proof: UInt8 = 0x04
        public static let encryptedData: UInt8 = 0x05
        public static let state: UInt8 = 0x06
        public static let error: UInt8 = 0x07
        public static let retryDelay: UInt8 = 0x08
        public static let certificate: UInt8 = 0x09
        public static let signature: UInt8 = 0x0A
        public static let permissions: UInt8 = 0x0B
        public static let fragmentData: UInt8 = 0x0C
        public static let fragmentLast: UInt8 = 0x0D
        public static let separator: UInt8 = 0xFF
    }

    /// kTLVType_State 的取值（pair-setup/pair-verify 的 M1..M6）。
    public enum State {
        public static let m1: UInt8 = 1
        public static let m2: UInt8 = 2
        public static let m3: UInt8 = 3
        public static let m4: UInt8 = 4
        public static let m5: UInt8 = 5
        public static let m6: UInt8 = 6
    }

    /// kTLVType_Error 的取值。
    public enum PairError {
        public static let unknown: UInt8 = 0x01
        public static let authentication: UInt8 = 0x02
        public static let backoff: UInt8 = 0x03
        public static let maxPeers: UInt8 = 0x04
        public static let maxTries: UInt8 = 0x05
        public static let unavailable: UInt8 = 0x06
        public static let busy: UInt8 = 0x07
    }

    /// HKDF 盐/info 标签。pair-setup 从 SRP 共享密钥派生会话密钥，
    /// pair-verify 从 Curve25519 共享密钥派生。
    public enum HKDF {
        public static let setupEncryptSalt = "Pair-Setup-Encrypt-Salt"
        public static let setupEncryptInfo = "Pair-Setup-Encrypt-Info"
        public static let verifyEncryptSalt = "Pair-Verify-Encrypt-Salt"
        public static let verifyEncryptInfo = "Pair-Verify-Encrypt-Info"
    }
}
