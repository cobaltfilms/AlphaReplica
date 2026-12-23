import Foundation
import ReplicaHash

extension Batch {
    /// The manifest as a JSON Schema (`replica batch schema`), for a program that writes or checks one.
    public static var schema: [String: Any] {
        func text(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
        func list(_ d: String) -> [String: Any] {
            ["description": d, "oneOf": [["type": "string"], ["type": "array", "items": ["type": "string"]]] as [[String: Any]]]
        }
        let hashNames = HashAlgorithm.allCases.map(\.name)
        let options: [String: Any] = [
            "to": list("Absolute folders. The copy is made in <to>/<label> in each of them, all written at once from one read of the source. Missing folders are created; the volume must be mounted."),
            "hash": ["description": "Checksums; the first one is used for read-back. Default: the app's COPY settings.",
                     "oneOf": [["enum": hashNames], ["type": "array", "items": ["enum": hashNames]]] as [[String: Any]]] as [String: Any],
            "verify": ["enum": ["readback", "size"],
                       "description": "readback: every copy is read again and hashed, then sealed with an ASC MHL. size: sizes only, never sealed. Default: the app's COPY settings."] as [String: Any],
            "incremental": ["type": "boolean", "default": true,
                            "description": "Files already sealed at a destination are not read again; only new ones are added. false reads and checks everything."] as [String: Any],
            "rereadSource": ["type": "boolean", "description": "Hash the whole source a second time after the copy. Default: the app's COPY settings."] as [String: Any],
            "ignore": list("Patterns left out, .gitignore style: *.tmp, Proxy/"),
        ]
        var job = options
        job["id"] = text("Unique name of the job in the results. Default job1, job2…")
        job["from"] = text("Absolute path of the folder (or volume) to copy.")
        job["label"] = text("Folder name at the destinations, may hold subfolders (DAY04/A012). Default: the name of \"from\".")
        job["include"] = list("Only these files or folders, relative to \"from\". Default: everything.")
        return [
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": "AlphaReplica batch",
            "type": "object",
            "additionalProperties": false,
            "required": ["jobs"],
            "properties": [
                "$schema": ["type": "string"],
                "version": ["const": version] as [String: Any],
                "name": text("Shown in the app and in lists."),
                "note": text("A line for the operator, shown under the name."),
                "defaults": ["type": "object", "additionalProperties": false, "properties": options,
                             "description": "Options for every job; a key given in a job replaces the default (lists are not merged)."] as [String: Any],
                "jobs": ["type": "array", "minItems": 1,
                         "items": ["type": "object", "additionalProperties": false, "required": ["from"], "properties": job] as [String: Any]] as [String: Any],
            ] as [String: Any],
        ]
    }

    public static let example = """
    {
      "version": 1,
      "name": "PEX DAY04",
      "note": "Camera A, sound and the LUTs",
      "defaults": {
        "to": ["/Volumes/RAID/PEX/DAY04", "/Volumes/SHUTTLE/PEX/DAY04"],
        "hash": ["xxh128", "md5"]
      },
      "jobs": [
        { "id": "cam-a", "from": "/Volumes/A012", "label": "A012" },
        { "id": "sound", "from": "/Volumes/SOUND_04", "label": "SOUND/S004" },
        { "id": "luts",  "from": "/Volumes/RAID/PEX/LUTS", "include": ["show.cube", "CDL"],
          "to": "/Volumes/SHUTTLE/PEX" }
      ]
    }
    """
}
