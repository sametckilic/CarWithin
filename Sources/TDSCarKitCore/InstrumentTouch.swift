// SPDX-License-Identifier: AGPL-3.0-only
// 仪表触屏回传：PXC 媒体通道 cmdType 32 的触控帧解析与多点归一化。
// 线格式与 OpenCfMotoCore/PxcTouchFrame.swift 一致（源自 OpenCfMoto Android EasyConnProber）：
//   u16 action @0 (2=DOWN, 3=MOVE, 1=UP) | u16 x @2 | u16 y @4 | u16 pointerId @6 |
//   u32 timestamp @8 | 6 unknown bytes，坐标是画布像素、左上原点、小端。
// 不回应答（needsGenericAck 已排除 0x0003_0040）。

import Foundation

/// 一帧已解码的仪表触控事件（归一化坐标）。
public struct InstrumentTouchPoint: Equatable, Sendable {
    /// 稳定的手指标识（同一 pointerId 从按下到抬起保持一致）。
    public let id: Int
    /// 归一化到 0…1 的画布坐标。
    public let x: Double
    public let y: Double
    /// true=按下/移动，false=抬起。
    public let down: Bool

    public init(id: Int, x: Double, y: Double, down: Bool) {
        self.id = id
        self.x = x
        self.y = y
        self.down = down
    }
}

/// PXC 媒体触控帧解析 + 每个 pointerId 的槽位跟踪。
/// 纯值类型，无 UI/网络依赖，便于单测。
public struct InstrumentTouchDecoder {
    /// 原始 wire action。
    public enum Action: Equatable, Sendable {
        case down, move, up, unknown(UInt16)
    }

    private struct Held {
        let x: Double
        let y: Double
    }

    /// 画布尺寸（像素），用于把上报坐标归一化；必须为正。
    public let canvasWidth: Int
    public let canvasHeight: Int
    private var held: [Int: Held] = [:]

    public init(canvasWidth: Int, canvasHeight: Int) {
        self.canvasWidth = max(1, canvasWidth)
        self.canvasHeight = max(1, canvasHeight)
    }

    /// 解析 cmdType 32 的 body；body 短于 8 字节视为无效。
    public static func decodeAction(_ body: Data) -> (action: Action, x: Int, y: Int, pointerId: Int)? {
        guard body.count >= 8 else { return nil }
        let b = Array(body.prefix(8))
        func u16(_ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) }
        let raw = UInt16(u16(0))
        let action: Action
        switch raw {
        case 2: action = .down
        case 3: action = .move
        case 1: action = .up
        default: action = .unknown(raw)
        }
        return (action, u16(2), u16(4), u16(6))
    }

    /// 消费一帧，返回应当发给 CarPlay 的归一化触点（可能为空，如未知 action 或抬起点未跟踪）。
    /// 多点时每帧只带一个触点，但 `held` 会保留所有已按下的手指，UI 侧据此聚合即可。
    @discardableResult
    public mutating func consume(_ body: Data) -> [InstrumentTouchPoint] {
        guard let frame = Self.decodeAction(body) else { return [] }
        let x = min(max(Double(frame.x) / Double(canvasWidth), 0), 1)
        let y = min(max(Double(frame.y) / Double(canvasHeight), 0), 1)
        switch frame.action {
        case .down, .move:
            // CarPlay exposes two contact slots. Ignore orphan moves from retired connections.
            if held[frame.pointerId] == nil && (frame.action == .move || held.count >= 2) { return [] }
            held[frame.pointerId] = Held(x: x, y: y)
            return [InstrumentTouchPoint(id: frame.pointerId, x: x, y: y, down: true)]
        case .up:
            guard let last = held.removeValue(forKey: frame.pointerId) else { return [] }
            return [InstrumentTouchPoint(id: frame.pointerId, x: last.x, y: last.y, down: false)]
        case .unknown:
            return []
        }
    }

    /// 当前所有按住的手指（用于把单点帧聚合成完整多点状态后上报）。
    public var heldPoints: [InstrumentTouchPoint] {
        held.map { InstrumentTouchPoint(id: $0.key, x: $0.value.x, y: $0.value.y, down: true) }
            .sorted { $0.id < $1.id }
    }

    /// 会话重连时清空，避免残留手指。
    public mutating func reset() { held.removeAll() }
}

/// Draft single-contact wire format for issue #433. One instance per session.
/// Feed on a serial queue. Call expire on a timer and disconnect on session end.
/// The caller must close the stream on invalid input. No network access here.
public struct JPEGTouchReader {
    public enum Event: Equatable {
        case contact(x: Double, y: Double)
        case release
        case invalid
    }
    private var partial = [UInt8]()
    private var lastContact: UInt64?
    private var closed = false
    private let width: Int
    private let height: Int

    public init?(width: Int, height: Int) {
        guard (2...65536).contains(width), (2...65536).contains(height) else { return nil }
        self.width = width
        self.height = height
    }

    public mutating func feed<S: Sequence>(_ bytes: S, nowMilliseconds: UInt64,
                                           emit: (Event) -> Void) where S.Element == UInt8 {
        guard !closed else { return }
        if let event = expire(nowMilliseconds: nowMilliseconds) { emit(event) }
        for byte in bytes {
            partial.append(byte)
            guard partial.count == 5 else { continue }
            let flag = partial[0]
            let x = Int(partial[1]) * 256 + Int(partial[2])
            let y = Int(partial[3]) * 256 + Int(partial[4])
            partial.removeAll(keepingCapacity: true)
            guard flag <= 1, x < width, y < height else {
                if let event = disconnect() { emit(event) }
                emit(.invalid)
                return
            }
            if flag == 0 {
                if let event = release() { emit(event) }
            } else {
                lastContact = nowMilliseconds
                emit(.contact(x: Double(x) / Double(width - 1), y: Double(y) / Double(height - 1)))
            }
        }
    }

    private mutating func release() -> Event? {
        guard lastContact != nil else { return nil }
        lastContact = nil
        return .release
    }

    public mutating func expire(nowMilliseconds: UInt64) -> Event? {
        guard let last = lastContact, nowMilliseconds >= last,
              nowMilliseconds - last >= 500 else { return nil }
        return release()
    }

    public mutating func disconnect() -> Event? {
        closed = true
        partial.removeAll()
        return release()
    }
}
