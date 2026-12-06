//
//  G6Logger.swift
//  G6SensorKit
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//
//  Hands every log line to the host's device log, as G7SensorKit does, so it
//  ends up in the host's own log export. The core has no LoopKit, so the CGM
//  manager installs the sink.
//

import Foundation

public final class G6Logger {

    public static let shared = G6Logger()

    public enum Level {
        case debug, info, `default`, error
    }

    public typealias Sink = (_ category: String, _ level: Level, _ message: String) -> Void

    private let lock = NSLock()
    private weak var owner: AnyObject?
    private var sink: Sink?

    private init() {}

    /// Routes lines to `sink` until `owner` detaches or goes away.
    public func attach(owner: AnyObject, sink: @escaping Sink) {
        lock.lock()
        defer { lock.unlock() }
        self.owner = owner
        self.sink = sink
    }

    public func detach(owner: AnyObject) {
        lock.lock()
        defer { lock.unlock() }
        guard self.owner === owner else {
            return
        }
        self.owner = nil
        sink = nil
    }

    public func write(category: String, level: Level, message: String) {
        lock.lock()
        let sink = owner != nil ? self.sink : nil
        lock.unlock()
        sink?(category, level, message)
    }
}
