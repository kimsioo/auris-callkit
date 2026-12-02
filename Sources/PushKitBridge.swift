import Foundation
import PushKit
import CallKit

/// VoIP 推送。锁屏时靠它叫醒 App 弹来电，不用每 3 秒问一次服务端。
///
/// 注意：iOS 13 之后收到 VoIP 推送必须在当下就 report 一个来电，否则系统会直接杀进程。
/// 所以 onIncoming 里不要做网络请求，直接交给 CallCenter.ring()。
public final class PushKitBridge: NSObject, PKPushRegistryDelegate {

    /// 收到 VoIP 推送。参数是服务端下发的 callId。
    public var onIncoming: ((String) -> Void)?
    /// 拿到（或失效时清空）的 token，交给服务端保存。
    public var onToken: ((String) -> Void)?

    private var registry: PKPushRegistry?

    public func register() {
        let queue = DispatchQueue.main
        let r = PKPushRegistry(queue: queue)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        registry = r
    }

    public var token: String? {
        guard let data = registry?.pushToken(for: .voIP) else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - PKPushRegistryDelegate

    public func pushRegistry(_ registry: PKPushRegistry,
                             didUpdate pushCredentials: PKPushCredentials,
                             for type: PKPushType) {
        let hex = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        onToken?(hex)
    }

    public func pushRegistry(_ registry: PKPushRegistry,
                             didReceiveIncomingPushWith payload: PKPushPayload,
                             for type: PKPushType,
                             completion: @escaping () -> Void) {
        let body = payload.dictionaryPayload
        let callId = (body["callId"] as? String)
            ?? (body["call_id"] as? String)
            ?? UUID().uuidString

        onIncoming?(callId)
        completion()
    }

    public func pushRegistry(_ registry: PKPushRegistry,
                             didInvalidatePushTokenFor type: PKPushType) {
        onToken?("")
    }
}
