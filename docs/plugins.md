# Media plugins

AlphaReplica reads clip metadata and stills with ffprobe/ffmpeg (when installed) and
AVFoundation. RAW formats need the camera makers' SDKs, which are proprietary and may
not be linked into a GPL program. So AlphaReplica never links them: it runs **separate
programs** and talks to them through files and JSON.

Two kinds, tried in this order for a clip's extension:

1. **Plugins** in `~/Library/Application Support/AlphaReplica/Plugins/<name>/`.
2. **Vendor command-line tools** AlphaReplica knows how to drive:

| Format | Tool | Where to get it | Status |
|---|---|---|---|
| R3D | `REDline` (REDCINE-X PRO) | red.com, free | adapter written; key names to confirm on a real R3D |
| MXF/ARRIRAW, MXF/HDE, ARRICORE, .ari/.arx | `art-cmd` (ARRI Reference Tool CMD 1.1) | arri.com, free | adapter written from the ART CMD 1.1 manual; CSV column names to confirm |
| BRAW | `braw-replica` plugin (`Plugins/braw`) | build against the free Blackmagic RAW SDK | source written after the SDK sample; not compiled here (no SDK on the build machine) |
| X-OCN (Sony), Cinema RAW Light (Canon), CinemaDNG | — | SDKs on request from the vendors | plugin protocol ready, no plugin yet |

The app's Settings › Picture report lists which tools and plugins it found.

## The plugin protocol (version 1)

A folder with `plugin.json`:

```json
{ "id": "braw", "name": "Blackmagic RAW", "extensions": ["braw"], "executable": "braw-replica", "protocol": 1 }
```

and an executable that answers two commands:

```
<exe> probe <file>
    → exit 0, JSON on stdout. Every field optional:
      {"codec","width","height","fps","frames" or "duration","timecode","audioChannels",
       "camera": {"camera","iso","wb","tint","lens","focal","shutter","sensorFps"}}

<exe> still <file> --seconds S --max N --out FILE
    → exit 0, an image (JPEG, PNG or TIFF) at FILE, longest edge ≤ N, display-referred (Rec.709).
```

Any non-zero exit means "cannot read this clip"; AlphaReplica falls back to the next provider.
Calls time out (probe 60 s, still 120 s).

`Plugins/example/` is a minimal plugin in bash. `Plugins/braw/` is a real one in Objective-C++.

## Licences

AlphaReplica is GPL-3.0. Plugin sources in `Plugins/` are **MIT**, so anyone may build them
against a vendor SDK and distribute the result under the SDK's terms. Vendor SDKs and tools
are never committed to this repository.
