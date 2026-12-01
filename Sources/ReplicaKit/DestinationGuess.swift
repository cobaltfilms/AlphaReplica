import Foundation

/// What a newly added destination most likely is. macOS reports most external
/// USB/Thunderbolt SSDs as neither ejectable nor removable, so those flags are
/// not used: network → NAS, a shuttle-like name or an external drive up to
/// 8 TB → shuttle, anything else → RAID. The operator can change it in one click.
public enum DestinationGuess: String, Sendable {
    case raid, nas, shuttle

    public static func kind(name: String, isNetwork: Bool, isInternal: Bool, totalBytes: UInt64) -> DestinationGuess {
        if isNetwork { return .nas }
        if name.range(of: #"navette|shuttle|transfer|transfert"#, options: [.regularExpression, .caseInsensitive]) != nil { return .shuttle }
        if !isInternal, totalBytes > 0, totalBytes <= 8_000_000_000_000 { return .shuttle }
        return .raid
    }
}
