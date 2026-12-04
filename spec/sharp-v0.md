# Keep-sharp v0: hold the sharp picture through quality drops

Status: draft, Dec 2026. Implemented in `core/sharp/` (`wire.zig`, `host.zig`,
`client.zig`); the session glue is in `app/host_session.zig`, `app/client_session.zig` and
`app/apps.zig`; the C ABI part is `telecons_sharp_plan` in
[include/telecons.h](../include/telecons.h).

A remote desktop is mostly still. When the link gets worse the stream drops quality: the
rate controller cuts the bitrate, the rate ladder steps to a lower resolution (a new
config and a keyframe), or a loss costs a recovery keyframe. Each of those re-codes the
whole screen at the lower quality, so text that has not changed goes soft in front of the
user. Keep-sharp keeps it sharp: the client holds a copy of the picture at the stream's top
size, and after a drop it takes from the new stream only the cells that changed. The rest
keep showing the copy until they change or the stream is good again.

It complements the other sharp-text steps ([refine-v0.md](refine-v0.md),
[docs/regional-refine.md](../docs/regional-refine.md)): idle refinement and QP maps make
the video itself sharper, lossless tiles put exact pixels over still cells, and keep-sharp
stops a drop from throwing either away.

## Negotiation

The client sets bit 1 of the hello's `tiles` word ([wire-v0.md](wire-v0.md)). A host
with keep-sharp on sends `sharp` messages to that client, and never otherwise. The bit is
independent of bit 0 (QOI tiles). A client without the message keeps showing the video.

## The sharp space

The host's *sharp space* is the stream's top size: the capture size before any rate-ladder
step (a new display, a display mode change or a colour change starts a new one; a ladder
step does not). It is cut into 64×64 cells, row-major from the top left; the last column
and row are cut to the size. At most 16 384 cells (8K is 8 160).

Each space has an id, `space`. A client drops its copy when the id changes.

## `refine` kind 3: sharp

Host to client on stream 6 (`refine`), one per encoded frame, sent twice: before the
frame's first shard and after its last. All integers little-endian.

| Offset | Size | Field | Meaning |
| ---: | ---: | --- | --- |
| 0 | 4 | `space` | The sharp space. |
| 4 | 4 | `frame_id` | The newest frame the message covers. |
| 8 | 2 | `width` | The sharp space's size, pixels. |
| 10 | 2 | `height` | |
| 12 | 1 | `count` | Frames, 1–3: `frame_id`, `frame_id − 1`, `frame_id − 2`. |
| 13 | var | frames | `count` entries, newest first. |

Each entry:

| Size | Field | Meaning |
| ---: | --- | --- |
| 1 | `quality` | 1–255, how good the frame's picture is in the sharp space. |
| 1 | `flags` | Bit 0 keyframe, 1 refresh (against an older long-term reference), 2 refine (an idle-refinement frame), 3 bridged (the changed cells come from a comparison across a capture restart), 7 `all`. Bits 4–6 are 0. |
| var | bitmap | Without `all`: the cells the frame changed, run-length coded as in [refine-v0.md](refine-v0.md) (uvarint runs, clean first, summing to the cell count). |

`all` means every cell changed, or it is not known which did. A message that breaks any
rule (a `quality` of 0, a cell count of 0 or over 16 384, bytes left over) is malformed and
dropped.

`quality` only orders frames of one space. The reference host folds in the encoder
bitrate per sharp-space pixel (24 per doubling above 0.001 bit per pixel and frame, capped
at 170), the stream's height against the space's (a 720p rung of a 1440p space halves it),
and the frame kind: an idle-refinement frame counts as 200 before scaling, a keyframe or
refresh as 0.6 of what it would be.

The changed cells are the capture's damage ([refine-v0.md](refine-v0.md), "Host
behaviour") scaled from the frame's size to the sharp space and rounded outwards. A frame
the capture reported nothing for is `all`. Frames captured but not sent fold into the next
one sent.

**Across a ladder step** the capture restarts at the new size and can't say what changed
meanwhile. The host compares the last picture before the step with the first after it:
mean luma per 8×8 block of sharp-space pixels (means survive scaling), a cell changed where
any of its blocks moved by more than 10 of 255. That bitmap goes out with `bridged`. Where
the pictures can't be read (no CPU access, HDR10) the frame is `all`.

HDR10 streams carry no keep-sharp messages in v0.

## Client: the plan

Per presented frame the client makes a *plan*: for each cell, one of

- `video`: show the video;
- `copy`: show the video and copy it, scaled to the sharp space, into the copy;
- `hold`: show the copy instead of the video.

Per cell it keeps `vq`, the quality of the frame that last coded the cell, and `sq`, the
quality of the copy. Presenting frame `p`, it folds in every frame since the last one it
presented, in order:

- a keyframe or refresh sets `vq` of every cell to its quality (the whole picture was
  re-coded at it); a refine frame raises `vq` of every cell to its quality;
- a cell the frame changed gets `vq` = the frame's quality and is marked changed;
- a frame whose message is missing (lost twice and not repeated by the next two) changes
  every cell, at the lowest quality; so does a gap longer than the client keeps (64
  frames).

Then per cell: changed, or `vq` > `sq`: `copy`, and `sq` = `vq`. `vq` = `sq`: `video`, or
`copy` for 30 more frames after the cell last changed or got better (so the copy follows
the encoder settling: regional refine, the frames after a keyframe). `vq` < `sq`: `hold`.

So the copy never shows over a change: a cell's copy is replaced in the same present the
video changes there. If the app could not show a frame (it failed to decode, or gave no
picture), the cells that plan would have copied are marked as having no copy (`sq` = 0).

## Presenting

The copy is the sharp space's size. When a plan holds any cell, what goes on screen is the
video scaled to the sharp space with the held cells taken from the copy; otherwise the
video as it is. The reference iOS/tvOS client copies the decoded NV12 planes as they are
(no colour conversion, so held and live cells match) with Metal, and shows a small sparkle
badge while cells are held and 1.5 s after.
The desktop and web clients do the same and draw a small star near the top right of the
picture for the same span: macOS in its decoder, on the NV12 planes in Metal
(platform/client/macos/macc_sharp.m); Linux (GLES) and Windows (D3D11) in the presenter, on
the RGB picture drawn at the sharp size; the browser on a 2D canvas (web/src/media/sharp.ts).

## Changes

- v0 (Dec 2026): first draft.
