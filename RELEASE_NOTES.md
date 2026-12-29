# MP4Splice v1.0.2

A native macOS app to **join** and **split** video files, built in Swift + SwiftUI on
AVFoundation. Universal binary (Apple Silicon + Intel), no bundled binaries, no Carbon.
A clean-room successor to the old wxWidgets/ffmpeg MP4Tools.

## Fixed in 1.0.2
- Fixed a crash when a video was loaded into the Split preview on recent macOS versions.
- Cancelling a running re-encode no longer stalls the job queue.
- Fixed a crash when a lossless job was cancelled just as it started.
- Re-encoded joins now work when none of the clips has an audio track.
- Lossless joins keep the rotation of portrait and rotated videos.
- Re-encoded joins no longer turn some rotated clips black.
- Failed or cancelled jobs no longer leave partial files behind, and never delete or damage a
  file that was already at the destination.
- Reusing the name of a finished join now replaces that file instead of failing.
- The bitrate slider now covers the full range of recommended values.

## Highlights

### Join
- Drag-and-drop files in, or use Choose Files.
- Automatic Finder-style natural sorting (numeric-aware), with manual reorder and a sort menu.
- Per-file info (resolution, frame rate, video/audio codec, audio bitrate).
- Mismatch warnings that flag files differing from the majority and say what differs.
- Smart output filename suggested from the shared name of the inputs.

### Split
- Built-in video preview player (AVKit).
- Three modes: equal parts, custom split points, and extract a single range by start/end timecode.
- "Use playhead" buttons to capture in/out points from the preview.

### Re-encoding (optional, hardware-accelerated via VideoToolbox)
- Codec: H.264 or HEVC.
- Resolution: 480p, 720p, 1080p, 2K, 4K, 8K (aspect-preserving).
- Frame rate: NTSC (29.97), PAL (25), 24, 30, 60, 120, 240.
- Letterbox or fill when aspect ratios differ.
- Live bitrate recommendations pane (from the VideoToolbox guide) by content type, with
  HEVC suggested at ~2/3 of H.264; click a value to apply it.

### Job queue
- Add multiple join/split jobs and keep working while they run.
- Sequential background processing with live progress, an active-job indicator on every pane,
  cancel, reveal-in-Finder for completed jobs, and collision-free output names.

## Requirements
- macOS 13.0 or later
- Apple Silicon or Intel Mac

## Install
Download `MP4Splice.dmg`, open it, and drag **MP4Splice** into the Applications folder.
The app is signed with a Developer ID and notarized by Apple, so it launches normally with
no Gatekeeper warning. Then eject the disk image.
