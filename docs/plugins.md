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
| R3D | `REDline` (REDCINE-X PRO) | [red.com/downloads](https://www.red.com/downloads), free; RED's installer | adapter written; key names to confirm on a real R3D |
| MXF/ARRIRAW, MXF/HDE, ARRICORE, .ari/.arx | `art-cmd` (ARRI Reference Tool CMD 1.1) | [arri.com › ARRI Reference Tool](https://www.arri.com/en/learn-help/learn-help-camera-system/tools/arri-reference-tool), free; installed from RAW tools | options checked against art-cmd 1.1.1; CSV column names to confirm on a real clip |
| BRAW | `braw-replica` plugin (`Plugins/braw`) | [Blackmagic RAW SDK](https://www.blackmagicdesign.com/developer/products/braw/sdk-and-software), free; RAW tools builds the plugin | builds with SDK 4.x–6.0; checked on Blackmagic's sample clip (SDK 6.0) |
| MXF/X-OCN (Sony) | `rawexporter` inside Sony RAW Viewer | [Sony › RAW Viewer](https://www.sony.co.uk/electronics/support/software/00380509), free; Sony's installer | checked on VENICE 2 X-OCN LT/ST/XT clips with RAW Viewer 5.1 |
| Cinema RAW Light (Canon), CinemaDNG | — | SDKs on request from the vendors | plugin protocol ready, no plugin yet |

## RAW tools (installing them)

*Settings (⌘,) › Media Tools* lists which tools and plugins were found (a project's *Media tools…*
button, beside *Picture report*, leads there); **RAW tools…** opens a window
with one card per camera maker: what is installed, the vendor's download page, and **Test with a
clip…**, which shows the still, what AlphaReplica reads and every value the tool reported (to check
the names an adapter reads; *Copy as text* gives it all).

What the user downloaded (ARRI's `.dmg`, a `.zip`, a `.tar.gz` or a folder) is dropped on the window
or chosen. AlphaReplica opens it read-only and installs (`Sources/ReplicaMedia/MediaTools.swift`):

- **ARRI Reference Tool CMD** into `~/Library/Application Support/AlphaReplica/Tools/art-cmd/`, only
  when `art-cmd` carries a valid Developer ID signature of ARRI's team (`34E6756YB7`). The copy is
  checked again and must start (`art-cmd --version`) before it replaces an installed one. A copy left
  in the Plugins folder by hand is offered for installing and then moved out (to the Trash).
- **Plugins** (a folder with `plugin.json`) into the Plugins folder, with the same rules as loading
  (plain id, the executable a regular file inside the plugin's folder, not writable by others).
- REDline is not installed by AlphaReplica: REDCINE-X PRO's own installer puts it in Applications.
- **Blackmagic RAW**: once the user has installed Blackmagic's SDK, **Build the plugin** compiles
  `Plugins/braw` (shipped in the app's Resources by make-app.sh) with Apple's compiler (Xcode or its
  command line tools; the window offers Apple's installer when they are missing), only when the
  SDK's framework is signed by Blackmagic Design (`9ZGFBWLSYP`). The framework is copied beside the
  plugin, which must read the SDK's sample clip before it is installed (`BRAWPlugin.swift`).
  `Plugins/braw/build.sh` does the same from a terminal.
- Remove moves a tool or plugin to the Trash.

## Sony

Every Sony camera (VENICE, BURANO, FX9, FX6, FX3…) writes `<clip>M01.XML` beside each clip. AlphaReplica
reads it for every Sony clip, without Sony's software (`SonyClipXML` in `Sources/ReplicaMedia/Sony.swift`):
the start timecode, the codec, and the camera settings — model and serial, ISO, white balance, tint,
shutter, focal length, T-stop, ND, gamma. A copy that kept only the clips loses this.

X-OCN pictures need Sony's decoder. Sony's free **RAW Viewer** includes `rawexporter`, whose options
are documented by `rawexporter --help`. AlphaReplica runs it **where Sony's installer put it**
(`/Applications/RAW Viewer.app`), only when it carries Sony's Developer ID signature (`VH49J2FYHE`):

- metadata: `rawexporter -I <clip> --metalist` (also when the XML is missing);
- still: `rawexporter -I <clip> --in <frame> --duration 1 -V DPX -A NONE --width 2048 --height 1080 -D <tmp> -O still`.
  It renders only to broadcast sizes (1920×1080, 2048×1080, 4096×2160…) in Rec.709; AlphaReplica reads the 16-bit DPX
  itself and scales it.

Sony's licence for RAW Viewer forbids copying it, giving it to others, and taking it apart. AlphaReplica
never copies, bundles or installs it, and uses only the command-line options Sony documents. XAVC and
ProRes clips are read by ffmpeg as usual; only X-OCN goes to RAW Viewer.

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
