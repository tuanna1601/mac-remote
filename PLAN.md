# Mac remote desktop

## Product scope

One Mac views and controls another Mac's existing desktop over a LAN, Tailscale, or ZeroTier. The first release must work when the host, viewer, or both use 5G, including through a phone hotspot. Both people see the same actions. The host runs the apps. The viewer keeps a local image of the desktop and updates it as data arrives.

Proposed first release uses one native Swift app with Share and Connect modes, one selected display, one viewer, and explicit approval for each session. Start testing on two Apple silicon Macs running macOS 14 or later. Revisit minimum hardware and OS after measuring performance. Defer audio, clipboard, file transfer, unattended access, separate logins, app-operated relays, and Windows RDP compatibility.

## 5G and VPN connectivity

Both Macs must share a reachable Tailscale or ZeroTier network for remote use. Connect to the host's VPN IP or a resolvable VPN hostname. Allow the app port through VPN policy and the host firewall. Keep pairing and TLS on every route. Avoid dependencies on LAN discovery, public IPs, port forwarding or provider SDKs. If a VPN route fails, retry the selected endpoint without falling back to a public address.

[Tailscale uses WireGuard](https://tailscale.com/docs/concepts/tailscale-encryption). Carrier NAT or restricted UDP can force a relay on either VPN. Accept direct and relayed paths. Diagnose routes during tests using [tailscale ping](https://tailscale.com/docs/reference/connection-types) or [zerotier-cli peers](https://docs.zerotier.com/faq/relaying/). Adapt to measured performance regardless of provider or interface type. A Mac on a phone hotspot may see Wi-Fi.

- **Control responsiveness.** Keep input and heartbeats on a separate reliable TLS connection bound to the approved display session using a single-use token. Coalesce pointer moves while preserving key and button transitions. Limit outstanding display bytes using viewer acknowledgments so bulk transfers cannot build a long backlog.
- **Variable bandwidth.** Measure round-trip time, acknowledged throughput, queue delay, and bytes transferred. Host upload and viewer download both matter. Reduce frame rate and video bitrate under congestion, then downscale if needed. Restore quality gradually. Offer a manual data budget in Mbps and show session traffic as app bytes, excluding VPN overhead.
- **Handoffs and outages.** If the same authenticated connections survive a route change, continue after checking display state. On heartbeat timeout, suspend control, release held inputs, stop capture, and mark the image disconnected. Discard pending input. Retry with bounded backoff. Require fresh approval for a new session, then refresh the image before enabling input. Local Stop or revocation cancels retries.

## What crosses the network

Windows RDP supports [drawing commands and bitmap updates](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegdi/804c3948-3cd0-4169-ac34-3778b672137b). Microsoft also describes [mixed content and full-screen video modes](https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-encoding). For arbitrary Mac apps, plan around the pixels and change metadata available through [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit). The viewer needs no knowledge of the host's fonts, apps, or UI widgets.

| Event | Host sends | Viewer does |
| --- | --- | --- |
| Connection approved | Display geometry, pixel format, full compressed baseline | Allocate a Metal texture and populate it |
| Typing in an editor | Compressed tiles covering redraws, including caret and suggestions | Replace those regions and keep the rest |
| Desktop unchanged | No image payload | Keep displaying cached image |
| Continuous scrolling or video | Benchmark tile updates against a low-delay H.264 stream | Apply tiles or decode frames using VideoToolbox |
| Resize, reconnect, or lost state | Fresh geometry and baseline, or video keyframe | Discard old state and resume from new baseline |

Screen capture may provide a full pixel buffer locally. Only encoded updates travel over the network. A full-screen change can still require updating every pixel. Video interframes can reuse prior image content even when the encoder receives a full frame.

## Build sequence

1. **Prove reconstruction locally.** Capture one display with screen recording permission. Exclude the preview window to prevent feedback. Start with 64 × 64 pixel tiles, lossless compression, SDR and a fixed color space. Map [dirty rectangles](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/dirtyrects) to tiles, merge duplicates and clip edge tiles. Skip idle samples. Compare the reconstructed image against the source pixel by pixel, including Retina scaling and a display resize. If metadata is missing or capture continuity breaks, refresh from a complete frame.
2. **Connect two Macs in view-only mode.** Use a direct address so VPN users need no discovery service. Start with Network.framework and reliable, ordered TLS connections. Pair by verifying the host certificate fingerprint out of band and pinning it. Require host approval of the specific connection before capture starts. Show sharing status and a local Stop button. Bound message sizes and validate dimensions and tile coordinates before decoding.
3. **Add control.** Require a separate host grant for remote input and check [macOS event posting access](https://developer.apple.com/documentation/coregraphics/cgrequestposteventaccess%28%29). Send pointer coordinates relative to the displayed image, excluding letterboxing. Convert to host display points, including display origin. Post Core Graphics mouse, scroll, keyboard, and modifier events. Preserve click and key order. Release held inputs and stop capture on disconnect, lock, or revocation. Start with the captured cursor and evaluate local cursor rendering if latency is noticeable.
4. **Choose the graphics path.** Replay identical workloads through the tile prototype and [low-latency H.264](https://developer.apple.com/videos/play/wwdc2021/10158/). Ship one approach if it meets the targets. Only add adaptive switching if each wins on distinct workloads. Switch at a new baseline or keyframe and refresh text losslessly after motion settles if needed.

## Keep the image correct under load

Tag each update with a display generation and sequence number. Present complete batches. On a sequence gap, request a baseline. When the network falls behind, accumulate all unsent changed regions and take their pixels from the latest complete capture. Dropping intermediate updates without preserving their changes can leave stale pixels indefinitely. Bound queued data and measure input delay during large refreshes.

## First benchmark

Use a 1920 × 1080 stream first, then repeat at native Retina resolution. Compare with [Apple Screen Sharing](https://support.apple.com/guide/mac-help/mchl1883115d/mac) on the same Macs and network. Record throughput, input-to-visible-response latency, delivered frames, CPU/GPU load, and text quality. Use a high-speed camera for end-to-end latency so clocks on separate Macs need no synchronization.

| Test | Proposed acceptance criterion |
| --- | --- |
| Static image for 30 seconds, cursor still, no blinking caret | Zero image updates after initial sync |
| Typing in a code editor on LAN | 95th percentile input-to-visible-response under 80 ms at 1080p |
| Scrolling and video on LAN | Sustain 30 fps at 1080p without growing latency |
| Throttled link, dropped capture, resize, reconnect | Exact tile-mode image after settling, no stale regions |
| Rejected pairing, view-only session, local Stop | No capture before approval, no unauthorized input, no further updates after stop |

## Mobile acceptance tests

Run each row separately over Tailscale and ZeroTier. Record direct or relayed path, round-trip time, input latency, delivered fps and MB per minute for idle, typing, scrolling and video. Keep LAN targets separate.

| Host | Viewer | Verify |
| --- | --- | --- |
| Fixed broadband | 5G | Connect by VPN address, type and scroll, then move viewer between Wi-Fi and 5G |
| 5G | Fixed broadband | Reach the host without public port forwarding and adapt to falling host upload |
| 5G | Separate 5G connection | Test independent carrier paths, including a relayed path where available |
| Either end changing networks | Other end online | Interrupt connectivity with a key held, then restore it. Verify release, no replay, and a correct refreshed image |

Also reproduce congestion with a 10 → 2 → 10 Mbps bandwidth limit, 100 ms round-trip time and 1% packet loss. Proposed target is 95th percentile typing response within measured round-trip time plus 150 ms after adaptation, with no growing queue. Report untested route types explicitly. Treat all thresholds as design targets until measured.

First deliverable is a local reconstruction demo with image comparisons and byte counts for idle, typing, scrolling, and video.
