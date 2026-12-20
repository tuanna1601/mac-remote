# Mac Remote

Native macOS 14+ prototype with a local reconstruction demo and attended, one-viewer screen sharing. The app uses lossless tiles. H.264 is a benchmark option. See [measured results and validation gaps](Results/README.md) and [the plan](PLAN.md).

## Build and run

Use a Mac with Xcode and the Swift toolchain selected. No third-party Swift packages are needed.

```sh
Scripts/build-app.sh
open ".build/Mac Remote.app"
```

The script builds the app and benchmark, signs locally and verifies the bundle. Set `SIGN_IDENTITY` for an installed signing identity. The default ad hoc build is for local testing and may need permission grants again after rebuilding. Build locally on both Macs. This prototype hasn't been notarized or validated for production.

### Local demo

1. Choose **Local demo**, a display and **Start demo**. Allow Screen Recording, then reopen if macOS requests it. The default fits the display within 1920 × 1080 while preserving its aspect ratio. **Native pixels** uses the display mode's pixel size.
2. Wait for the first image. All Mac Remote windows are excluded from capture. The preview is reconstructed from the same binary batches used by Connect. Counters compare each processed source snapshot against the reconstructed BGRA image before Metal presentation.
3. Select a workload, press **Reset counts** after initial sync and record the totals before changing workloads. Labels identify manual activity. For idle, keep the cursor still for 30 seconds on a static desktop with no blinking caret, menu clock changes or notifications. Repeat with typing, scrolling and video in another app. **Differing pixels** should stay at zero. **Full** counts baselines. A metadata miss means the full-image check caught a change outside reported damage and sent a baseline.
4. Repeat at native resolution. Change resolution in Displays during capture and verify a fresh baseline. Supported sizes are up to 8,192 per axis and 25,165,824 pixels total. Use the default fit if the native size exceeds either bound.

### Share and Connect

1. On the host, create a dedicated encrypted identity once with `Scripts/create-identity.sh`. Set a nonempty export password. Keep the resulting `mac-remote.p12` and its password on the host. macOS 14 may import the identity into the login keychain. macOS 15+ uses a memory-only import.
2. Choose **Share**, select one display, pick a budget, choose the identity, enter its password and click **Listen**. Allow incoming TCP 49431 only from trusted LAN or VPN peers. No discovery or public forwarding is needed.
3. Both Macs must be on the same reachable LAN, Tailscale or ZeroTier network. On the viewer, choose **Connect**. Enter the host's private IP or resolvable VPN hostname and its full SHA-256 certificate fingerprint, verified over a separate trusted channel. The app pins that certificate for both TLS 1.3 connections. It uses the first private, shared-address, link-local or loopback result and retries only that numeric address. Public addresses are excluded. Use a private VPN IP if a hostname has multiple routes.
4. Compare the displayed six-digit session codes over the trusted channel. Approve only the intended viewer. Leave **Allow control** off for view-only sharing. For control, the host also needs event posting permission in Accessibility. If prompted, grant it and select **Allow control** again before approving. Remote control lets that person act as the logged-in user.
5. Click inside the image to focus remote input. Some system shortcuts stay local. **Stop** ends the session and clears pending input. Stop also revokes control. Following a connection loss the viewer retries after 1, 2, 4, 8 and 16 seconds. A new connection requires fresh host approval. Lock, sleep or a local stop cancels the session.

If Connect reports **Connection refused**, check that Share says **Listening on TCP 49431**. Share lists private addresses assigned to the host and refreshes them every five seconds while listening. Choose the address on the network both Macs use. The list does not guarantee reachability. Verify the listener on the host with `lsof -nP -iTCP:49431 -sTCP:LISTEN`. From the viewer run `nc -vz HOST_IP 49431`, replacing `HOST_IP` with that address. If the host is listening and the viewer still gets a refusal, check the firewall and VPN policy for that pair of Macs.

### Traffic and recovery

The host reads one latest snapshot with merged damage. Missing metadata, damage outside reported regions, a new display geometry or a resync request forces a full image. Packets contain 64 × 64 pixel tiles, clipped at edges and compressed together using LZFSE with a raw fallback. The viewer validates dimensions, indices and decoded length before committing a batch. An out-of-order delta invalidates the image. A fresh generation restores it.

One image batch may await acknowledgment. Control, acknowledgments and heartbeats use a second TLS connection bound by a single-use session token. A six-second heartbeat timeout releases held events. The budget paces image bytes between sends. A single large batch can burst above it. Host FPS counts sent batches. Viewer FPS counts unique images that Metal reports as [presented onscreen](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime). App traffic counts framed messages in both directions and excludes TLS, network and VPN overhead. Host throughput is the latest acknowledged batch size divided by its elapsed time. ACK delay minus RTT includes transfer and decoding and is only an estimate of queueing. Capture-to-encode time starts when a snapshot enters the pending buffer.

When congestion forces downscaling, the host restores resolution in 25 percentage point steps. After two quiet seconds following the last image acknowledgment, it can request a sharper baseline even if the desktop stays still. The data budget still applies. Adaptive resizing waits for held keys and mouse buttons to be released. Once back at the selected resolution, a static desktop sends no more image updates.

### Measure a live workload

In **Connect**, wait for the initial baseline, select the workload and choose **Measure**. Keep the viewer visible. Perform the workload, then choose **Finish measurement**. Repeat for the other workloads. **Save CSV** exports all completed intervals in this app run. Stop or disconnect marks a running interval as interrupted. The CSV excludes desktop contents, typed characters, key codes, addresses and pairing data.

- Compare `decoded_batches` with `presented_frames` to spot frames coalesced or dropped before presentation. Redrawing an unchanged image adds no frames. `delivered_fps` uses the full interval, so static screens should report zero after sync.
- `app_mb_per_min` uses both channels and decimal megabytes. `mean_rtt_ms` averages heartbeat samples. Empty timing fields indicate missing samples.
- During measurement, key-down messages carry a probe number. The host returns it after posting each event. `post_ack_p95_ms` measures round-trip time from the viewer sending the event until it receives that receipt. `post_ack_during_image_p95_ms` uses just the samples where a display batch awaited acknowledgment at the host. Compare `post_acks` with `key_downs` to identify missing receipts. Leave time for responses before finishing. Use a high-speed camera for the separate physical input-to-visible-response metric.

## Reproduce checks

```sh
swift test
Scripts/build-app.sh
.build/release/Benchmark
.build/release/Benchmark --retina
.build/release/Benchmark --congestion
.build/release/Benchmark --h264
.build/release/Benchmark --h264 --retina
Scripts/software-comparison.sh
Scripts/software-quality.sh
Scripts/software-latency.sh
```

`--quick` reduces each replay to three updates. `--h264` uses VideoToolbox low-latency rate control at 8 Mbps. Add `--realtime` to try the standard real-time encoder without that rate-control requirement. The benchmark encodes one frame at a time, decodes to BGRA and checks the timestamp, pixel format and size. It fails on dropped frames. The encode and decode times are totals per workload. Each round-trip p95 measures per-frame codec time, excluding fixture generation, pixel comparison, network and presentation.

The three software scripts require FFmpeg with libx264. They use the same synthetic BGRA frames. The quality script decodes each moving workload and compares it to the original in RGB. The latency script also needs `pkg-config` and FFmpeg development headers for libavcodec, libavutil and libswscale. It builds a separate command-line tool under `.build`. The app has no FFmpeg dependency. No desktop recordings or credentials are written by the benchmarks.

For live acceptance, follow the [LAN and mobile matrix](PLAN.md#first-benchmark) and record each workload separately in [the measurement template](Results/live-template.csv). Use a high-speed camera to measure the time from physical input to a visible response. Record both the host and viewer loads and compare Apple Screen Sharing using the same hardware, image dimensions, route and workload. Do not use ACK timing as input latency.

## License

[MIT](LICENSE)
