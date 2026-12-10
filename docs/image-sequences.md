# Image sequences

An image sequence is a clip kept as **one file per frame**, numbered, in one folder:
`REEL_01.0086400.dpx`, `REEL_01.0086401.dpx`, … A film scan, a VFX render, the pictures of a DCP
before they are wrapped and some cameras' RAW come this way. A reel of scan is 20,000 files of
10–50 MB; a drive of CinemaDNG rushes is 150,000 files.

## What AlphaReplica does with them

**The copy does not depend on the format.** Every file is copied, read back and sealed the same
way, whatever its name. The two things that make thousands of small files copy fast are decided by
the files' **size**, never by their extension (SPEC § 3.1, *Image sequences*):

- the next files are read ahead while one is written (`FilePrefetcher`): one file ahead from a card
  or a drive (files up to 64 MB, 256 MB in memory), four at once from a share;
- files are finished behind the copy, in groups (`FileFinisher`).

So a `.dpx`, a `.exr` or a format that is not in the list below is read ahead like any other small
file. When a sequence copies slowly, the cause is elsewhere; the one met in practice is in
*When a sequence copies slowly*, below.

**Recognising a sequence** is for what is shown, not for what is copied (`ImageSequences`, in
`ReplicaMedia`):

- what a source is said to hold: `Drive · 2 image sequences (DPX), 1 WAV`, with a sequence counted
  as one clip (`CardDetector`);
- the picture report of a certificate: a sequence is **one clip** (`ClipAnalyzer.clipList`), named
  by its range, `SCAN/REEL_01/REEL_01.[0086400-0088399].dpx`, with its format, the size of its
  pictures, its number of frames, the sum of its files' sizes, how many frames are missing in the
  range, and stills from its first, middle and last frames. Before, every `.dng` or `.ari` frame was
  a clip of its own and the other formats were not shown at all.

The frame rate is not read from the frames (a DPX or OpenEXR header can carry one, and is often
empty): a sequence has a rate and a duration in the report only when a camera maker's tool gave them
(ARRIRAW through `art-cmd`). ffprobe gives every still picture 25 frames a second; that figure is not
used.

## How a sequence is recognised

From the names alone, with no file opened:

1. the files are in **one folder**, in a format of the list below;
2. their names differ only by **the number that ends them**, just before the extension:
   `name.0001.dpx`, `name_0001.dpx`, `name0001.dpx`, `0001.dpx`. Upper and lower case extensions
   are one sequence; a number followed by something else (`shot_0001_v2.exr`) is not a frame number;
3. there are **at least 4** of them. Holes are allowed and counted (a frame that was not rendered,
   or was lost);
4. a **photo format** (JPEG) needs at least 24 files with few holes (at most a tenth): photos picked
   from a shoot are numbered too, but with gaps;
5. JPEG and DNG are **never a sequence under `DCIM`**, a camera's own stills folder
   (`DCIM/100MEDIA/DJI_0001.DNG` is a photo).

The rules can be wrong both ways, and nothing depends on them but the display: single pictures saved
as `v001`…`v004` are shown as a sequence; a sequence whose frame number is not at the end of the name
is shown as files.

## The formats

Extensions are compared without regard to case.

| Family | Format | Extensions | Comes from |
|---|---|---|---|
| Scanning, grading, mastering | DPX (SMPTE ST 268) | `dpx` | film scanners, DI, deliveries |
| | Cineon | `cin` | older film scans |
| | OpenEXR | `exr` | VFX, ACES deliveries |
| | TIFF | `tif`, `tiff` | DCDM, scans, titles |
| | JPEG 2000 / HTJ2K | `j2c`, `j2k`, `jp2`, `jpc`, `jph` | DCP and IMF pictures before wrapping |
| | JPEG XS | `jxs` | |
| | Cintel RAW | `cri` | Blackmagic Cintel scanner |
| Renders and graphics | PNG | `png` | |
| | Targa | `tga`, `targa`, `tpic` | |
| | SGI | `sgi`, `rgb`, `rgba`, `bw` | |
| | Maya IFF | `iff` | |
| | Wavefront RLA | `rla` | |
| | Softimage PIC | `pic` | |
| | Radiance HDR | `hdr` | |
| | BMP | `bmp` | |
| | Netpbm | `ppm`, `pgm`, `pbm`, `pnm`, `pfm` | |
| | JPEG XL | `jxl` | |
| Camera RAW, one file per frame | CinemaDNG | `dng` | Blackmagic (older cameras), DJI, Sigma fp, recorders |
| | ARRIRAW | `ari` | ALEXA with Codex recorders |
| | ARRIRAW HDE | `arx` | Codex High Density Encoding of `.ari` |
| | Canon Cinema RAW | `rmf` | EOS C500, C700 |
| Photo formats | JPEG | `jpg`, `jpeg`, `jpe` | time-lapse, stop motion, proxies of a sequence |

### Left out, and why

- **Clips in one file**, however they are numbered: `mov`, `mxf`, `mp4`, `r3d` (a RED clip spans
  several numbered `.R3D` files: segments, not frames), `braw`, `crm` (Canon Cinema RAW Light),
  `cine` (Phantom), `nev` (Nikon). `vrw` (Panasonic V-RAW) is left out until it is confirmed to be one
  file per frame.
- **Photo RAW** (`cr2`, `cr3`, `nef`, `arw`, `raf`, `rw2`, `orf`…), **HEIF** (`heic`, `heif`,
  `hif`, `avif`), `webp`, `gif`: photos first. Resolve and Nuke read numbered ones as a sequence
  (time-lapse); here they stay files, copied and verified like the rest.
- **Photoshop** (`psd`, `psb`): layered stills.
- Formats met only in one application (`als`, `pxr`, `pict`, `dtex`, `xpm`, `yuv`, `dds`…), and extensions
  none of the sources below lists (`sxr`, `jpf`, `jpx`, `jhc`, `rpf`).

Adding a format is one line in `ImageSequences.formats`; the test
`testEveryFormatOfTheListIsRecognised` covers the whole list.

## Where the list comes from

Consulted on 2026-12-10. A format is in the list when it is kept one file per frame and at least one
of these reads it as a numbered sequence:

- FFmpeg, the extension table of its `image2` reader:
  [libavformat/img2.c](https://github.com/FFmpeg/FFmpeg/blob/master/libavformat/img2.c)
- OpenImageIO, *Bundled ImageIO Plugins*:
  [src/doc/builtinplugins.md](https://github.com/AcademySoftwareFoundation/OpenImageIO/blob/main/src/doc/builtinplugins.md)
- Foundry Nuke, *Supported File and Camera Formats*:
  [learn.foundry.com](https://learn.foundry.com/nuke/content/misc/supported_file_formats.html)
- Autodesk Flame, *Supported File Formats* (image sequence formats):
  [help.autodesk.com](https://help.autodesk.com/cloudhelp/2026/ENU/Flame-ImportExportMedia/files/GUID-982B4FA6-2DB9-4E0D-ABAA-6AC9FD64568C.html)
- Blackmagic Design, *DaVinci Resolve 20 Supported Codec List*, table *Still and Sequence Formats*
  (and `ari`/`arx`, `cri` among the camera formats):
  [documents.blackmagicdesign.com](https://documents.blackmagicdesign.com/SupportNotes/DaVinci_Resolve_20_Supported_Codec_List.pdf)
- Canon Cinema RAW `.rmf` as one file per frame: AbelCine, *What exactly is Canon RAW*:
  [abelcine.com](https://www.abelcine.com/articles/blog-and-knowledge/tutorials-and-guides/what-exactly-is-canon-raw)

Other offload tools: ShotPut Pro's manual says an image sequence is treated as one continuous clip
in its report thumbnails, as here; OffShoot's says image sequences are not supported where it sends
clips to a grading project.

## When a sequence copies slowly

Measured in December 2026 on some 24,000 DPX frames of 11 MB going from a drive to a share: 0.5 frame
a second (6 MB/s) on a 10 GbE link without an error. The frames were read ahead and written in under
0.2 s each; giving each file its name and its dates took 1.9 s. A **Finder window** on the copying Mac
showed the folder being filled: at every new file the Finder listed the whole folder again (20,000
entries, 3 MB/s of listing), and the share answered the copy after it. With the window closed, the
same copy ran at 5.5 frames a second (61 MB/s).

Since then the copy times this step and says so in the job's log when it is slow (0.75 s a file on
average over 12 files; a few milliseconds is usual):

> Destination 1: giving each file its name and dates takes 1.9 s (a few milliseconds is usual), and
> the copy cannot go faster than that. On a share, a Finder window that shows the folder being filled
> does this: close it, or show another folder.

The same holds for any program that watches the folder being filled (an indexer, a sync client, an
antivirus).
