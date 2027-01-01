import CoreGraphics
import Foundation

enum SharingError: LocalizedError {
  case unreachable, invalidMessage, unavailable, encoderUnavailable, windowMismatch

  var errorDescription: String? {
    switch self {
    case .unreachable: return "无法连接这台 Mac"
    case .invalidMessage: return "对端消息与当前授权状态不符"
    case .unavailable: return "无法读取这个窗口"
    case .encoderUnavailable: return "无法创建 HEVC 编码器，已达到并发上限"
    case .windowMismatch: return "无法确认源窗口的辅助功能元素"
    }
  }
}

enum MessageKind: UInt8 {
  case hello = 0x01
  case helloAck, matched, offer, commitPair, paired, receipt, end
  case input = 0x30
  case resize = 0x32
  case operationResult
  // Access negotiation has its own range. 0x10...0x12 belong to media streams.
  case access = 0x60
  case previewRequest, preview, controlRequest
  // Lossy picture negotiation. Frames themselves travel as QUIC datagrams.
  case videoStart = 0x70
  case videoStop, videoStarted
  case controlStatus = 0x74
  // Optional logical window geometry; older peers ignore this message.
  case videoGeometry = 0x75
}

enum Purpose: String, Codable { case pair, resume }
struct SessionFeatures: OptionSet, Codable {
  let rawValue: UInt32
  // The low four bits are reserved for media capabilities.
  static let jpegPreview = Self(rawValue: 1 << 8)
  static let controlRequests = Self(rawValue: 1 << 9)
  static let windowVideo = Self(rawValue: 1 << 10)
  // The legacy bit stays reserved. Compatible older peers retain pairing and
  // JPEG previews, while continuous video requires scoped control and frames.
  static let scopedWindowVideo = Self(rawValue: 1 << 11)
  static let windowControl = Self(rawValue: 1 << 12)
  static let multiWindow = Self(rawValue: 1 << 13)
  static let videoFEC = Self(rawValue: 1 << 14)
  static var supported: Self {
    if #available(macOS 14.2, *) { return available(canExcludeChildWindows: true) }
    return available(canExcludeChildWindows: false)
  }

  static func available(canExcludeChildWindows: Bool) -> Self {
    var features: Self = [.jpegPreview, .controlRequests]
    if canExcludeChildWindows {
      features.formUnion([.scopedWindowVideo, .windowControl, .multiWindow, .videoFEC])
    }
    return features
  }
}

struct Hello: Codable {
  let name: String
  let purpose: Purpose
  let features: SessionFeatures?
}
struct Empty: Codable {}
enum EndReason: String, Codable {
  case rejected, cancelled, mismatch, revoked, needsPairing, expired, stopped

  var label: String {
    switch self {
    case .rejected: return "配对请求已拒绝"
    case .cancelled: return "配对已取消"
    case .mismatch: return "配对码不一致，请重新配对"
    case .revoked: return "设备信任已撤销"
    case .needsPairing: return "源机要求重新审批"
    case .expired: return "配对请求已过期"
    case .stopped: return "连接已结束"
    }
  }
}

struct Permissions: Codable, Equatable {
  var recording: Bool
  var accessibility: Bool
}

struct WindowEntry: Identifiable, Codable, Equatable {
  let id: String
  let title: String
  // Older peers send only the combined display title.
  var applicationName: String? = nil
  var bundleID: String? = nil

  var application: String {
    if let applicationName, !applicationName.isEmpty { return applicationName }
    return title.components(separatedBy: " · ").first.flatMap { $0.isEmpty ? nil : $0 } ?? "未知应用"
  }

  var windowTitle: String {
    let prefix = application + " · "
    if title.hasPrefix(prefix) { return String(title.dropFirst(prefix.count)) }
    return title == application || title.isEmpty ? "无标题窗口" : title
  }
}

struct SharedWindow: Identifiable, Codable, Equatable {
  let window: WindowEntry
  let control: Bool
  let controlRequested: Bool
  var id: String { window.id }
}

struct AccessSnapshot: Codable, Equatable {
  let permissions: Permissions
  let windows: [SharedWindow]
  var revision: UInt64
  var inventoryReady: Bool? = nil
  var inventoryError: String? = nil

  // Older sources can include password managers in their granted-window list.
  var viewableWindows: [SharedWindow] {
    guard permissions.recording else { return [] }
    return windows.filter {
      WindowPrivacy.allows(application: $0.window.application, bundleID: $0.window.bundleID, hidden: false)
    }
  }
}

struct WindowRequest: Codable {
  let id: String
  let revision: UInt64
}

struct WindowPreview: Codable {
  let request: WindowRequest
  let image: Data
}

struct ScopedVideoRequest: Codable, Equatable {
  let id: String
  let revision: UInt64
  let stream: UInt64
  var fec: Bool? = nil
}

/// Logical geometry of the captured source window in points, plus the source
/// screen backing scale used to turn those points into capture pixels. A
/// viewer cannot infer either from the frame pixels alone: the capture may be
/// capped to its pixel budget and the two Macs may use different display scales.
struct SourceVideoGeometry: Codable, Equatable {
  let windowWidth: Double
  let windowHeight: Double
  let backingScale: Double

  var logicalSize: CGSize {
    CGSize(width: windowWidth, height: windowHeight)
  }

  var isValid: Bool {
    windowWidth.isFinite && windowHeight.isFinite && backingScale.isFinite
      && windowWidth > 0 && windowHeight > 0 && backingScale > 0
  }
}

struct ScopedVideoGeometry: Codable, Equatable {
  let id: String
  let stream: UInt64
  let geometry: SourceVideoGeometry
}

struct ScopedVideoStatus: Codable, Equatable {
  let id: String
  let stream: UInt64
  let ok: Bool
  let message: String
  // Older sources omit this; viewers then fall back to frame pixels / display scale.
  var geometry: SourceVideoGeometry? = nil
  // Present only when a newer access snapshot still grants the requested window.
  var retryRevision: UInt64? = nil
}

struct ScopedVideoStop: Codable, Equatable {
  let id: String
  let stream: UInt64
  var reason: String? = nil
}

enum OperationResult: String, Codable {
  case denied, unavailable
}
