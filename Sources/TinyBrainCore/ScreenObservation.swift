import CryptoKit
import Foundation

public enum ScreenCaptureMethod: String, Codable, Sendable { case ax, ocr }

public struct ScreenObservation: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var observedAt: Date
    public var bundleID: String
    public var appName: String
    public var windowID: UInt32
    public var windowTitle: String
    public var text: String
    public var method: ScreenCaptureMethod
    public var contentHash: String
    public var generation: UInt64
    public var isTruncated: Bool

    public init(id: String = UUID().uuidString, observedAt: Date = Date(), bundleID: String,
                appName: String, windowID: UInt32, windowTitle: String, text: String,
                method: ScreenCaptureMethod, generation: UInt64, isTruncated: Bool = false) {
        self.id = id; self.observedAt = observedAt; self.bundleID = bundleID; self.appName = appName
        self.windowID = windowID; self.windowTitle = windowTitle; self.text = text; self.method = method
        self.contentHash = Self.hash(text); self.generation = generation
        self.isTruncated = isTruncated
    }

    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func isDuplicate(of other: ScreenObservation) -> Bool {
        bundleID == other.bundleID && windowID == other.windowID
            && windowTitle == other.windowTitle && contentHash == other.contentHash
    }
}
