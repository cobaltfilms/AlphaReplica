import Foundation
import ReplicaHash

// MARK: - Writing

public enum MHLWriter {
    public static func xml(_ list: MHLHashList) -> String {
        var o = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        o += "<hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\">\n"
        let c = list.creator
        o += "  <creatorinfo>\n"
        o += "    <creationdate>\(MHLDate.string(c.creationDate))</creationdate>\n"
        o += "    <hostname>\(esc(c.hostName))</hostname>\n"
        o += "    <tool version=\"\(esc(c.toolVersion))\">\(esc(c.toolName))</tool>\n"
        for a in c.authors {
            var attrs = ""
            if let e = a.email { attrs += " email=\"\(esc(e))\"" }
            if let p = a.phone { attrs += " phone=\"\(esc(p))\"" }
            if let r = a.role { attrs += " role=\"\(esc(r))\"" }
            o += "    <author\(attrs)>\(esc(a.name))</author>\n"
        }
        if let l = c.location { o += "    <location>\(esc(l))</location>\n" }
        if let cm = c.comment { o += "    <comment>\(esc(cm))</comment>\n" }
        o += "  </creatorinfo>\n"
        o += "  <processinfo>\n"
        o += "    <process>\(list.process.rawValue)</process>\n"
        if !list.rootContent.isEmpty {
            o += "    <roothash>\n"
            o += "      <content>\n" + list.rootContent.map { "        " + hashElement($0, fractional: true) + "\n" }.joined() + "      </content>\n"
            o += "      <structure>\n" + list.rootStructure.map { "        " + hashElement($0, fractional: true) + "\n" }.joined() + "      </structure>\n"
            o += "    </roothash>\n"
        }
        if !list.ignorePatterns.isEmpty {
            o += "    <ignore>\n"
            for p in list.ignorePatterns { o += "      <pattern>\(esc(p))</pattern>\n" }
            o += "    </ignore>\n"
        }
        o += "  </processinfo>\n"
        o += "  <hashes>\n"
        for f in list.files {
            var attrs = " size=\"\(f.size)\""
            if let cd = f.creationDate { attrs += " creationdate=\"\(MHLDate.string(cd))\"" }
            if let md = f.lastModificationDate { attrs += " lastmodificationdate=\"\(MHLDate.string(md))\"" }
            o += "    <hash>\n"
            o += "      <path\(attrs)>\(esc(f.path))</path>\n"
            for h in f.hashes { o += "      " + hashElement(h, fractional: true) + "\n" }
            o += "    </hash>\n"
        }
        for d in list.directories {
            var attrs = ""
            if let md = d.lastModificationDate { attrs += " lastmodificationdate=\"\(MHLDate.string(md))\"" }
            o += "    <directoryhash>\n"
            o += "      <path\(attrs)>\(esc(d.path))</path>\n"
            o += "      <content>\n" + d.content.map { "        " + hashElement($0, fractional: true) + "\n" }.joined() + "      </content>\n"
            o += "      <structure>\n" + d.structure.map { "        " + hashElement($0, fractional: true) + "\n" }.joined() + "      </structure>\n"
            o += "    </directoryhash>\n"
        }
        o += "  </hashes>\n"
        o += "</hashlist>\n"
        return o
    }

    static func hashElement(_ h: MHLHash, fractional: Bool) -> String {
        var attrs = ""
        if let a = h.action { attrs += " action=\"\(a.rawValue)\"" }
        attrs += " hashdate=\"\(fractional ? MHLDate.fractionalString(h.hashDate) : MHLDate.string(h.hashDate))\""
        return "<\(h.algorithm.name)\(attrs)>\(h.value)</\(h.algorithm.name)>"
    }

    static func esc(_ s: String) -> String {
        var o = ""
        o.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": o += "&amp;"
            case "<": o += "&lt;"
            case ">": o += "&gt;"
            case "\"": o += "&quot;"
            case "'": o += "&apos;"
            default: o.append(ch)
            }
        }
        return o
    }
}

// MARK: - Reading

public enum MHLReadError: Error, CustomStringConvertible {
    case malformed(String, String)
    public var description: String {
        switch self { case .malformed(let file, let why): return "\(file): not a readable ASC MHL (\(why))" }
    }
}

public enum MHLReader {
    /// Larger than any real hash list (a card of 100 000 files is ~50 MB): a file over this is refused, not read into memory.
    nonisolated(unsafe) static var maxFileBytes: UInt64 = 512 << 20

    public static func read(url: URL) throws -> MHLHashList {
        try read(data: try boundedData(url), name: url.lastPathComponent)
    }

    /// The file's bytes (memory-mapped when possible), refusing anything larger than `maxFileBytes`.
    static func boundedData(_ url: URL) throws -> Data {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= maxFileBytes else {
            throw MHLReadError.malformed(url.lastPathComponent, "\(size) bytes is too large for a hash list")
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    public static func read(data: Data, name: String = "hashlist") throws -> MHLHashList {
        let d = HashListDelegate()
        let p = XMLParser(data: data)
        p.delegate = d
        guard p.parse(), d.sawRoot else {
            throw MHLReadError.malformed(name, p.parserError?.localizedDescription ?? "no <hashlist> element")
        }
        return d.list
    }
}

private final class HashListDelegate: NSObject, XMLParserDelegate {
    var list = MHLHashList(creator: MHLCreatorInfo(creationDate: Date(timeIntervalSince1970: 0), hostName: "", toolName: "", toolVersion: ""),
                           process: .inPlace, ignorePatterns: [])
    var sawRoot = false
    private var stack: [String] = []
    private var text = ""
    private var attrs: [String: String] = [:]
    private var file: MHLFileEntry?
    private var dir: MHLDirectoryEntry?
    private var authorAttrs: [String: String] = [:]

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        stack.append(name); text = ""; attrs = attributes
        switch name {
        case "hashlist": sawRoot = true
        case "hash": file = MHLFileEntry(path: "", size: 0, lastModificationDate: nil, hashes: [])
        case "directoryhash": dir = MHLDirectoryEntry(path: "", lastModificationDate: nil, content: [], structure: [])
        case "path":
            if file != nil {
                file!.size = UInt64(attributes["size"] ?? "") ?? 0
                file!.creationDate = attributes["creationdate"].flatMap(MHLDate.parse)
                file!.lastModificationDate = attributes["lastmodificationdate"].flatMap(MHLDate.parse)
            } else if dir != nil {
                dir!.lastModificationDate = attributes["lastmodificationdate"].flatMap(MHLDate.parse)
            }
        case "tool": list.creator.toolVersion = attributes["version"] ?? ""
        case "author": authorAttrs = attributes
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = stack.count >= 2 ? stack[stack.count - 2] : ""
        defer { stack.removeLast(); text = "" }
        if let a = HashAlgorithm(rawValue: name) {
            let h = MHLHash(algorithm: a, value: value, action: attrs["action"].flatMap(MHLAction.init(rawValue:)),
                            hashDate: attrs["hashdate"].flatMap(MHLDate.parse) ?? Date(timeIntervalSince1970: 0))
            let grand = stack.count >= 3 ? stack[stack.count - 3] : ""
            if parent == "hash" { file?.hashes.append(h) }
            else if parent == "content" && grand == "directoryhash" { dir?.content.append(h) }
            else if parent == "structure" && grand == "directoryhash" { dir?.structure.append(h) }
            else if parent == "content" && grand == "roothash" { list.rootContent.append(h) }
            else if parent == "structure" && grand == "roothash" { list.rootStructure.append(h) }
            return
        }
        switch name {
        case "creationdate" where parent == "creatorinfo":
            list.creator.creationDate = MHLDate.parse(value) ?? list.creator.creationDate
        case "hostname": list.creator.hostName = value
        case "tool": list.creator.toolName = value
        case "location": list.creator.location = value
        case "comment" where parent == "creatorinfo": list.creator.comment = value
        case "author":
            list.creator.authors.append(MHLAuthor(name: value, email: authorAttrs["email"], phone: authorAttrs["phone"], role: authorAttrs["role"]))
        case "process": list.process = MHLProcess(rawValue: value) ?? .inPlace
        case "pattern": list.ignorePatterns.append(value)
        case "path":
            if file != nil { file!.path = value } else if dir != nil { dir!.path = value }
        case "hash":
            if let f = file { list.files.append(f) }
            file = nil
        case "directoryhash":
            if let d = dir { list.directories.append(d) }
            dir = nil
        default: break
        }
    }
}
