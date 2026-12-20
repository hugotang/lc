//
//  MultitaskManager.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import Foundation

enum MultitaskMode : Int {
    case virtualWindow = 0
    case nativeWindow = 1
}

@objc class MultitaskManager : NSObject {
    static private let lock = NSLock()
    static private var usingMultitaskContainers: [String: UUID] = [:]

    @objc class func registerMultitaskContainer(container: String, request: UUID) {
        lock.lock()
        usingMultitaskContainers[container] = request
        lock.unlock()
    }

    @objc class func unregisterMultitaskContainer(container: String, request: UUID) {
        lock.lock()
        if usingMultitaskContainers[container] == request { usingMultitaskContainers.removeValue(forKey: container) }
        lock.unlock()
    }

    @objc class func isUsing(container: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return usingMultitaskContainers[container] != nil
    }

    @objc class func isMultitasking() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return usingMultitaskContainers.count > 0
    }
}
