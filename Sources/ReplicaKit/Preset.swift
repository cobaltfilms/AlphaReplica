import Foundation
import ReplicaHash
import ReplicaEngine

/// What a project offloads with. Shareable as a `.replicapreset` JSON file.
public struct Preset: Codable, Equatable, Sendable {
    public var name: String
    /// Where camera and sound cards go: one folder per shoot day and media.
    public var folderTemplate: FolderTemplate
    /// Where drives and folders go: by default as they are, under their own name.
    public var dataTemplate: FolderTemplate
    public var algorithms: [HashAlgorithm]
    public var verification: VerificationMode
    public var rereadSource: Bool
    public var writeCertificate: Bool
    /// Eject a source automatically once it is sealed on every destination.
    public var ejectWhenSealed: Bool
    /// Before this hour, the shoot date is still the previous day (night shoots).
    public var dayRolloverHour: Int
    /// Shoot cards: add stills and clip metadata to the certificate.
    public var pictureReport: Bool = true
    /// Cards of ARRIRAW clips are offloaded as HDE: every destination gets the HDE only, encoded once
    /// from the card by ARRI's `arrirawhde` (`HDEOffloadEngine`). Off by default.
    public var hdeOffload: Bool = false

    public init(name: String = "Default",
                folderTemplate: FolderTemplate = FolderTemplate("{project}/{shootday}_{date:yyMMdd}/{media}/{card}"),
                dataTemplate: FolderTemplate = FolderTemplate("{card}"),
                algorithms: [HashAlgorithm] = [.xxh128], verification: VerificationMode = .readBack,
                rereadSource: Bool = false, writeCertificate: Bool = true, ejectWhenSealed: Bool = false, dayRolloverHour: Int = 4) {
        self.name = name; self.folderTemplate = folderTemplate; self.dataTemplate = dataTemplate; self.algorithms = algorithms; self.verification = verification
        self.rereadSource = rereadSource; self.writeCertificate = writeCertificate; self.ejectWhenSealed = ejectWhenSealed
        self.dayRolloverHour = dayRolloverHour
    }

    /// Settings files from older versions lack newer fields: every field has a default.
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = Preset()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? base.name
        folderTemplate = try c.decodeIfPresent(FolderTemplate.self, forKey: .folderTemplate) ?? base.folderTemplate
        dataTemplate = try c.decodeIfPresent(FolderTemplate.self, forKey: .dataTemplate) ?? base.dataTemplate
        algorithms = (try? c.decodeIfPresent([HashAlgorithm].self, forKey: .algorithms)) ?? base.algorithms
        verification = (try? c.decodeIfPresent(VerificationMode.self, forKey: .verification)) ?? base.verification
        rereadSource = try c.decodeIfPresent(Bool.self, forKey: .rereadSource) ?? base.rereadSource
        writeCertificate = try c.decodeIfPresent(Bool.self, forKey: .writeCertificate) ?? base.writeCertificate
        ejectWhenSealed = try c.decodeIfPresent(Bool.self, forKey: .ejectWhenSealed) ?? base.ejectWhenSealed
        dayRolloverHour = try c.decodeIfPresent(Int.self, forKey: .dayRolloverHour) ?? base.dayRolloverHour
        pictureReport = try c.decodeIfPresent(Bool.self, forKey: .pictureReport) ?? true
        hdeOffload = try c.decodeIfPresent(Bool.self, forKey: .hdeOffload) ?? false
    }

    public func copyOptions(authors: [String]) -> CopyOptions {
        var o = CopyOptions()
        o.algorithms = algorithms.isEmpty ? [.xxh128] : algorithms
        o.verification = verification
        o.rereadSource = rereadSource
        o.mhlAuthors = authors
        return o
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }

    public static func decode(_ data: Data) throws -> Preset { try JSONDecoder().decode(Preset.self, from: data) }
}

/// Production context shared by every card of the day.
public struct ProjectInfo: Codable, Equatable, Sendable {
    public var name: String
    public var shootDay: String
    public var operatorName: String
    public var cameraLetter: String
    public var nextCounter: Int
    public init(name: String = "Project", shootDay: String = "DAY01", operatorName: String = "",
                cameraLetter: String = "A", nextCounter: Int = 1) {
        self.name = name; self.shootDay = shootDay; self.operatorName = operatorName
        self.cameraLetter = cameraLetter; self.nextCounter = nextCounter
    }

    /// The shoot day `delta` days on: the last number in it moves, keeping its zero padding and the
    /// text around it ("DAY09" → "DAY10", "J3B" → "J4B"). Never below 0. A day without a number
    /// gets one ("PREP" → "PREP02"); an empty one starts at DAY01.
    public static func shootDay(_ day: String, adding delta: Int) -> String {
        let s = day.trimmingCharacters(in: .whitespaces)
        guard let last = s.lastIndex(where: \.isASCIIDigit) else {
            if delta <= 0 { return s }
            return s.isEmpty ? String(format: "DAY%02d", delta) : s + String(format: "%02d", 1 + delta)
        }
        var start = last
        while start > s.startIndex, s[s.index(before: start)].isASCIIDigit { start = s.index(before: start) }
        let digits = s[start...last]
        guard let n = Int(digits) else { return s }
        let moved = String(format: "%0\(digits.count)d", max(0, n + delta))
        return String(s[..<start]) + moved + String(s[s.index(after: last)...])
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
