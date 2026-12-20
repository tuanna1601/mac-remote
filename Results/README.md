# Prototype results

## Live ZeroTier check

On 2026-12-20 the tester reported a successful view-only connection between two Macs over ZeroTier. Moving a window on the host updated the viewer. An earlier TCP probe had returned a refusal. The cause of that refusal was not established.

This confirms that the desktop appeared and updated in that session. The tester did not report whether the path was direct or relayed, either Mac's access network, resolution, frame rate or latency. Remote input and recovery need separate checks.

## Synthetic reconstruction

Apple silicon, macOS 15.7.3, release build. The benchmarks below use synthetic fixtures. They collected no desktop pixels or network traffic.

| Workload | 1080p baseline bytes | 1080p subsequent bytes | 4K baseline bytes | 4K subsequent bytes |
| --- | ---: | ---: | ---: | ---: |
| Idle | 114,215 | 0 | 249,990 | 0 |
| Typing | 114,335 | 10,452 | 250,075 | 10,452 |
| Scrolling | 114,215 | 1,293,099 | 249,990 | 2,420,046 |
| Video | 521,809 | 18,094,000 | 3,251,040 | 106,769,947 |

[1080p](1080.csv) and [4K](2160.csv) replays had **zero mismatched pixels** on every sample. Each row includes one initial frame. Idle repeats it 900 times, representing 30 seconds at 30 fps in virtual time. Other rows have 30 subsequent frames each. Typing adds glyph-size marks and moves a caret. Scrolling pans over a generated editor. Video uses a moving full-screen pattern. Tile bytes include batch headers and indices, excluding transport framing. Timings cover encoding and reconstruction only. A 4K fixture does not exercise native Retina capture.

## Per-frame codec time

The table shows the 95th percentile in milliseconds for a single replay at each size. Both paths start with BGRA and finish with a reconstructed BGRA image. Each sample includes encoding and decoding. Idle tile samples after the first image measure the unchanged-image check. The [software H.264 replay](software-latency.csv) used FFmpeg 8.1.1, libx264 and a single-threaded decoder. Its times include conversion to and from YUV420P. All eight encoded byte counts matched the [original software comparison](software.csv).

| Workload | 1080p tiles | 1080p software H.264 | 4K tiles | 4K software H.264 |
| --- | ---: | ---: | ---: | ---: |
| Idle | 0.910 | 4.393 | 1.252 | 15.213 |
| Typing | 2.989 | 6.783 | 3.483 | 23.550 |
| Scrolling | 9.589 | 7.395 | 19.897 | 21.993 |
| Video | 29.928 | 11.873 | 138.387 | 30.701 |

At 30 fps the frame interval is 33.3 ms. The 1080p tile video p95 leaves about 3.4 ms for everything else if stages run serially. The 4K tile video p95 exceeds four frame intervals. These measurements exclude capture, network, presentation and input. Each moving workload has only 31 samples. Repeat on the target Macs before choosing a production codec.

## Graphics decision

Keep lossless tiles for the current prototype. [Software H.264](software.csv) used 1,209,438 bytes including the initial 1080p video frame versus 18,615,809 bytes for tiles. It also used fewer bytes for scrolling. Tiles used fewer bytes for idle and typing. Software H.264 used FFmpeg libx264, veryfast, zerolatency, yuv420p, 8 Mbps target and a keyframe interval of 60. The encoder received every frame, including idle repeats.

The [software decode comparison](software-quality.csv) measured RGB peak signal-to-noise ratio (PSNR) over 31 frames per moving workload. Higher values mean less pixel distortion. For typing and scrolling, the top-left 1120 × 512 crop contains the editor text and caret. Average typing PSNR fell from 40.66 dB at 1080p to 33.76 dB at 4K with the same bitrate target. Scrolling fell from 39.74 to 33.28 dB. The video comparison used full frames. Human text legibility, hardware decoding and end-to-end delay remain unmeasured. VideoToolbox initialization returned -12902 with low-latency rate control and -12908 in standard real-time mode. A production codec choice still needs live measurements.

## Session and capture tests

A host session test delayed nine acknowledgments by 200 ms each. The capture size dropped from 128 × 64 to 96 × 48. After 2.1 simulated seconds without another changed frame, the host requested a new 128 × 64 baseline. The decoded pixels matched the source. This covers idle recovery separately from the continuous-motion congestion replay.

The test suite fed generated Core Video buffers with padded rows into the app's sample reader. It verified idle suppression, edge damage, missing metadata and a resolution change. In-memory channels connected host and viewer session code through approval, binding, image acknowledgment and control. A recording sink received Core Graphics key and mouse events without posting them to the desktop. The simulated heartbeat timeout released both held inputs and discarded a late key press. A handoff test kept input suspended while an old delta drained and restored it after a new baseline.

Input tests checked Shift with key repeat, secondary-button dragging, double-click counts, horizontal and vertical scrolling, and pointer coordinates on a display with a negative origin. A drag continued across a full image sent after missing change metadata. Resize and network handoff released held input. Simulated permission revocation between timer checks stopped sharing and requested a session end. A reconnect required fresh approval and accepted a new view-only grant without replaying pending input.

## Congestion replay

[Virtual-time results](congestion.csv) use three 15-second stages at 10, 2 and 10 Mbps with 100 ms RTT. Every hundredth 1,400-byte segment is counted as lost. Each affected batch incurs one extra RTT and retransmission bytes. The replay uses the same tile codec, bounded sample buffer and pacing policy as the app. It omits a damage record in each stage and drains the last pending capture. All delivered batches and final images matched. Scrolling ended the stages at 100%, 50% and 75% scale. The FPS column reports a cap. At most one batch can be in flight, so RTT limits actual throughput. This simulation omits real TCP congestion control, external interference and input-to-display delay.

## Remaining acceptance checks

- The automated environment exposed zero display width, no Metal device and no Screen Recording or event-posting access. Local demo pixel comparisons, native Retina capture, real resize, keyboard and mouse behavior, held-key release, lock and permission revocation need a graphical Mac.
- The sandbox denied a loopback listener with EPERM. The successful ZeroTier session exercised normal pairing. A live wrong-pin rejection and two-Mac LAN performance remain unverified.
- No live Tailscale run or confirmed direct or relayed path on either provider. Fixed-to-5G, 5G-to-fixed, independent 5G, hotspot handoff and outage cases remain unverified on both providers. No real throttled-link or Apple Screen Sharing comparison ran. LAN p95 under 80 ms, 30 fps and mobile p95 within RTT plus 150 ms remain design targets.
