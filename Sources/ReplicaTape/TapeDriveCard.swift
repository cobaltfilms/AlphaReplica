import Foundation

/// What one drive's card in TAPE › Drives says and allows, from what the app knows of the drive
/// (SPEC § 3.8, the TAPE workspace of 2026-12-07). A pure mapping, so the rules are tested: a
/// button that cannot be used says why (shown on hover), Eject only for an unmounted, idle tape,
/// nothing at all on a drive another program or another AlphaReplica holds.
public struct DriveCard: Equatable, Sendable {
    /// What this AlphaReplica is doing with the drive right now.
    public enum Activity: Equatable, Sendable {
        case checking, mounting, ejecting, formatting, restoring, indexing
        /// LTFS writes the tape's index on the way out: it can take minutes.
        case unmounting
        /// A session holds the drive but has not started writing yet (identifying, formatting, mounting).
        case preparing
        case writing(bytesPerSecond: Double?)
        case verifying(bytesPerSecond: Double?)
        /// A job waits for this tape in this drive (a restore asked for it).
        case waitingForTape(String)
        /// A firmware update (ITDT) runs: every drive is left alone meanwhile.
        case firmware
    }

    /// A mount this AlphaReplica made.
    public enum Mount: Equatable, Sendable {
        case readOnly(URL)
        case readWrite
    }

    public struct Input: Equatable, Sendable {
        public var drive: String
        public var holds: TapeDriveScheduler.Holds
        /// Another program, or another AlphaReplica process, holds it.
        public var heldBy: DriveHolder?
        public var mount: Mount?
        public var activity: Activity?
        /// The driver can eject a blank tape (LTFS cannot: it only ejects what it can mount).
        public var canEjectBlank: Bool
        /// The last look failed (LTFS could not read the drive).
        public var problem: String?
        public init(drive: String, holds: TapeDriveScheduler.Holds, heldBy: DriveHolder? = nil, mount: Mount? = nil,
                    activity: Activity? = nil, canEjectBlank: Bool = false, problem: String? = nil) {
            self.drive = drive; self.holds = holds; self.heldBy = heldBy; self.mount = mount; self.activity = activity
            self.canEjectBlank = canEjectBlank; self.problem = problem
        }
    }

    public enum Kind: String, Equatable, Sendable {
        case unknown, free, blank, notMounted, mountedReadOnly, mountedReadWrite, writing, verifying
        case unmounting, busy, waitingForTape, held, failed
        /// Ejected, the cartridge still in the drive's mouth: never loaded again unless Reload.
        case ejected
    }

    /// The state line's dot: grey (nothing), green (mounted, reading), orange (writing), amber (wait), red.
    public enum Dot: String, Equatable, Sendable { case off, idle, ok, writing, wait, error }

    public struct Action: Equatable, Sendable {
        public var enabled: Bool
        /// Why it cannot be used now (nil when it can).
        public var reason: String?
        public init(enabled: Bool, reason: String?) { self.enabled = enabled; self.reason = reason }
        static let ok = Action(enabled: true, reason: nil)
        static func no(_ why: String) -> Action { Action(enabled: false, reason: why) }
    }

    /// The third button of the row: Label normally, Stop while a session writes, Cancel while a job waits.
    public enum Third: String, Equatable, Sendable { case label, stop, cancel }

    public var kind: Kind
    public var state: String
    public var dot: Dot
    /// The pill beside the tape's name (nil: none).
    public var pill: String?
    /// Mount (read-only) or, once mounted, Unmount: the first button.
    public var mount: Action
    public var unmount: Action
    public var eject: Action
    public var label: Action
    public var third: Third
    /// The ⋯ menu.
    public var check: Action
    public var format: Action
    public var erase: Action
    /// Show in Finder (a read-only mount of this app's).
    public var finder: Action
    /// Load again a cartridge ejected into the drive's mouth, then read its name (the only action
    /// that loads it; automatic looks never do).
    public var reload: Action
    /// The tape's name when the drive holds a named one.
    public var tape: String?

    public init(_ i: Input) {
        tape = { if case .tape(let t) = i.holds { return t }; return nil }()
        third = .label
        finder = .no("Not mounted")
        reload = .no("Nothing is ejected in this drive")
        let labelOK: Action = tape == nil ? .no(i.holds == .blank ? "A blank tape has no name yet" : "No tape") : .ok
        label = labelOK
        check = .ok
        format = i.holds == .blank ? .ok : .no(i.holds == .empty ? "No tape" : tape != nil ? "This tape is formatted: Erase… destroys it" : "Check the drive first")
        erase = tape != nil ? .ok : .no(i.holds == .blank ? "A blank tape: Format… it" : "No LTFS tape")
        pill = nil

        // Another program, or another AlphaReplica, holds it: nothing is done to it, not even a look.
        if let h = i.heldBy {
            let why = "\(h.isAlphaReplica ? "Another AlphaReplica session" : "Another program") holds this drive (\(h.owner)): AlphaReplica leaves it alone"
            kind = .held
            state = "Held by \(h.description)"
            dot = .wait
            pill = h.isAlphaReplica ? "OTHER SESSION" : "IN USE"
            mount = .no(why); unmount = .no(why); eject = .no(why); label = .no(why)
            check = .no(why); format = .no(why); erase = .no(why)
            if let t = h.tape { tape = t }
            return
        }

        if let a = i.activity {
            let stopFirst = "Writing: stop the session first"
            switch a {
            case .writing(let r), .verifying(let r):
                let writing: Bool = { if case .writing = a { return true }; return false }()
                kind = writing ? .writing : .verifying
                state = "Mounted read-write" + (r.map { " · \(Int(($0 / 1e6).rounded())) MB/s" } ?? "")
                dot = writing ? .writing : .ok
                pill = writing ? "WRITING" : "VERIFYING"
                third = .stop
                let why = writing ? stopFirst : "Reading back: stop the session first"
                mount = .no(why); unmount = .no(why); eject = .no(why)
                check = .no(why); format = .no(why); erase = .no(why)
                label = labelOK
            case .unmounting:
                kind = .unmounting
                state = "Unmounting · LTFS writes the tape's index"
                dot = .wait
                pill = "UNMOUNTING"
                let why = "Unmounting: LTFS writes the tape's index (it can take a few minutes)"
                mount = .no(why); unmount = .no(why); eject = .no(why); check = .no(why); format = .no(why); erase = .no(why)
            case .waitingForTape(let t):
                kind = .waitingForTape
                state = "Insert \(t) in this drive"
                dot = .wait
                pill = "INSERT"
                third = .cancel
                let why = "Waiting for \(t)"
                mount = .no(why); unmount = .no(why); eject = .no(why); format = .no(why); erase = .no(why)
                label = .no(why)
                tape = nil
            default:
                kind = .busy
                let words: String
                switch a {
                case .checking: words = "Reading the tape (about 30 s)"
                case .mounting: words = "Mounting read-only"
                case .ejecting: words = "Ejecting"
                case .formatting: words = "Formatting"
                case .restoring: words = "Restoring"
                case .indexing: words = "Indexing"
                case .firmware: words = "Firmware update running (ITDT): do not use the drive"
                default: words = "Preparing the session"
                }
                state = words
                dot = a == .restoring || a == .indexing ? .ok : .wait
                pill = a == .restoring ? "RESTORING" : a == .preparing ? "PREPARING" : nil
                if a == .preparing || a == .restoring { third = .stop }
                let why = "\(words): wait"
                mount = .no(why); unmount = .no(why); eject = .no(why); check = .no(why); format = .no(why); erase = .no(why)
            }
            return
        }

        switch i.mount {
        case .readOnly(let url)?:
            kind = .mountedReadOnly
            state = "Mounted read-only"
            dot = .ok
            pill = "MOUNTED"
            mount = .no("Mounted already")
            unmount = .ok
            eject = .no("Unmount first")
            finder = .ok
            _ = url
            format = .no("Unmount first"); erase = .no("Unmount first")
            return
        case .readWrite?:
            kind = .mountedReadWrite
            state = "Mounted read-write"
            dot = .writing
            mount = .no("Mounted already")
            unmount = .ok
            eject = .no("Unmount first")
            format = .no("Unmount first"); erase = .no("Unmount first")
            return
        case nil: break
        }

        unmount = .no("Not mounted")
        switch i.holds {
        case .unknown:
            kind = i.problem == nil ? .unknown : .failed
            state = i.problem.map { "Could not be read: \($0)" } ?? "Not checked yet"
            dot = i.problem == nil ? .off : .error
            mount = .no("Check the drive first")
            eject = .no("Check the drive first")
        case .empty:
            kind = .free
            state = "Free"
            dot = .off
            mount = .no("No tape")
            eject = .no("No tape")
        case .blank:
            kind = .blank
            state = "Blank tape · not formatted"
            dot = .idle
            mount = .no("A blank tape has nothing to mount: Format… it first")
            eject = i.canEjectBlank ? .ok : .no("LTFS ejects only a tape it can mount: use the drive's eject button")
        case .tape:
            kind = .notMounted
            state = "Not mounted"
            dot = .idle
            mount = .ok
            eject = .ok
        case .ejected(let t):
            kind = .ejected
            state = "Ejected\(t.map { " · \($0)" } ?? "") — still in the drive"
            dot = .idle
            pill = "EJECTED"
            let why = "Ejected: Reload it first (or take it out)"
            mount = .no(why); eject = .no("Ejected already"); format = .no(why); erase = .no(why)
            label = .no(why)
            reload = .ok
        }
    }
}
