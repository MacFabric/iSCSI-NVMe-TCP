//
//  SetupAutoOpen.swift
//
//  Whether Setup opens by itself — Settings, on its Setup tab — with the
//  main window. Asked by the window itself, once per appearance: every way
//  of showing it (a launch by hand, a Dock click, the menu bar's item, the
//  URL an attach-at-login run ends with) passes through it appearing. The
//  question is put when it appears and again each time the setup check
//  moves on, until the answer is something other than "wait". A silent
//  login launch shows no window, so nothing asks.
//

import Foundation

public enum SetupAutoOpen {
    public enum Verdict: Equatable, Sendable {
        /// The check has not finished: ask again when it has. An unfinished
        /// check is not an unfinished setup.
        case wait
        case open
        /// Setup is ready, or this appearance has had its answer already.
        case nothing
    }

    /// - Parameters:
    ///   - hasReported: any check has published its steps.
    ///   - isWorking: a check, or a step's action, is running. A pass
    ///     publishes after every step, so its first steps have reported long
    ///     before it ends.
    ///   - alreadyDecided: this appearance has had an answer other than
    ///     `wait`, or there is no window to answer for. Closing Setup is the
    ///     user's answer; a check run later, on coming to the front, must
    ///     not open it again.
    public static func verdict(hasReported: Bool, isWorking: Bool, isReady: Bool,
                               alreadyDecided: Bool) -> Verdict {
        if alreadyDecided { return .nothing }
        guard hasReported, !isWorking else { return .wait }
        return isReady ? .nothing : .open
    }

    /// One window's appearances, and whether the current one has had its
    /// answer. Closed and shown again, the window asks again; told it
    /// appeared again without having gone, it is the same appearance.
    public struct Tracker: Equatable, Sendable {
        private var isShown = false
        private var awaitsVerdict = false

        public init() {}

        public mutating func appeared() {
            guard !isShown else { return }
            isShown = true
            awaitsVerdict = true
        }

        public mutating func disappeared() {
            isShown = false
            awaitsVerdict = false
        }

        public func verdict(hasReported: Bool, isWorking: Bool, isReady: Bool) -> Verdict {
            SetupAutoOpen.verdict(hasReported: hasReported, isWorking: isWorking,
                                  isReady: isReady, alreadyDecided: !awaitsVerdict)
        }

        /// Whether Setup opens now. Any answer but `wait` settles this
        /// appearance.
        public mutating func shouldOpenSetup(hasReported: Bool, isWorking: Bool,
                                             isReady: Bool) -> Bool {
            switch verdict(hasReported: hasReported, isWorking: isWorking, isReady: isReady) {
            case .wait:
                return false
            case .open:
                awaitsVerdict = false
                return true
            case .nothing:
                awaitsVerdict = false
                return false
            }
        }
    }
}
