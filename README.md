# POV Monitor

An iPhone viewfinder and SD recording remote for the Zowietek POVZoom. The iPhone preview uses MobileVLCKit over RTSP/TCP. Fast uses the camera’s substream. Full detail uses its main stream. The Record button controls the SD-card task and reads its status back from the camera. Preview audio defaults to muted. Settings can enable monitoring on connected headphones or a Bluetooth audio output. The camera applies its own audio, video, and file-splitting settings to recordings.

POV Monitor is an independent project. It is not affiliated with or endorsed by Zowietek.

## Connect

Join your camera’s POVZoom hotspot or your home Wi-Fi in iPhone Wi-Fi settings, launch POV Monitor and allow Local Network access. Auto selects 170.128.88.1 on the camera hotspot and the saved home address (initially 10.0.0.169) elsewhere. Tap the network name to edit the home address or select a network manually.

The green LIVE indicator requires displayed video frames. SD-card status comes from the camera independently. After losing the connection or returning to the app, the app checks whether the camera is recording. Closing the app does not send a stop command.

## Use the monitor

The SD card status, free space, and estimated recording time left appear above the preview. The estimate uses the bitrates of the main encoder and audio. With **Settings → Low space warning** on, an orange warning replaces them when the time left reaches the chosen limit. Tap the picture to enter or leave full screen. Record starts and stops an SD-card recording. When overlays are visible, the elapsed timer occupies the top-right corner during a take. A leading ~ means the camera omitted its elapsed time and the app is timing from its first observation. A red border frames the preview while the camera confirms a recording. Turn it off under **Settings → Preview overlays**.

The stereo meters on the left show −60 to 0 dBFS. A white line holds the highest reading on each channel for two seconds. **… → Show overlays** hides or shows the preview badges, expand icon, and meters. **Audio → Show audio meters** sets whether meters appear when overlays are on. The app remembers both preferences. A speaker badge beside LIVE shows whether camera audio is on. When camera audio is off, including after the mic button on the camera’s remote, an orange crossed-out speaker stays on the preview even with overlays hidden.

On **Lens**, choose **Optical** to use the physical lens, **Digital** to adjust the camera’s crop at the current optical framing, or **Hybrid** to continue from optical into digital zoom on one slider. The tick on the Hybrid slider marks the optical limit. The Lens controls display the reported digital magnification when a crop is active. The digital range follows the camera’s configured maximum. Zoom and focus track the motor positions reported by the POVZoom. The focus range is calibrated for the 3× lens. Choose **Manual** to drag focus from Near to Far, **Auto** to follow autofocus, or **One-push → Refocus** to focus once. Under **Presets**, tap **P1**, **P2** or **P3** to recall the zoom, focus and digital crop saved in that slot on the camera. These are the same slots as the P1 to P3 buttons on the camera’s infrared remote, and unlike the remote they work without line of sight. To save, touch and hold a preset and choose **Save Current Position**. That replaces what the slot held, so the remote’s button recalls the new position too.

Exposure has automatic and manual modes, shutter priority, gain, and exposure compensation. In automatic and shutter priority modes, **Gain limit** caps the gain the camera may apply, which holds noise down in dim light at the cost of a darker picture. Color includes white balance and color temperature. Audio controls the camera input, gain, channel count, and audio enable.

In Video, **HDMI/SDI output** sets the wired video format, such as 2160p30. **Recording resolution** sets the pixel dimensions of new SD clips and the main RTSP stream. The app requests a fixed resolution and reads it back from the camera. Frame rate, codec, and bitrate also belong to the main encoder. Output format determines the available recording resolutions and frame rates. These settings are locked during recording.

Use the **Play Last Take** playback icon to the right of Record to open the newest completed clip. Open **… → SD card clips** to browse and play recordings directly from the camera. Swipe all the way left on a clip to delete it immediately. A shorter swipe reveals the same **Delete** action. To delete several clips, tap **Select**, choose clips across any pages, then tap **Delete** and confirm the count. Touching and holding a clip also offers deletion with a filename confirmation. Pull down to refresh.

To share a clip, swipe right on it, touch and hold it, or tap the share icon while it plays, including in **Play Last Take**. To share several clips, tap **Select**, choose clips across any pages, then tap the share icon. The app downloads the clips over Wi-Fi one after another and shows the progress, then opens one share sheet for Save Video, Save to Files or AirDrop. The phone needs enough free space for every clip being shared. Some POVZoom recordings declare a media length that stops short of the clip’s index, so Photos and QuickTime refuse them. The app corrects the downloaded copy and leaves the clip on the card unchanged. A clip the camera didn’t finish writing can still be shared, but other apps may not open it. The app deletes its copy when sharing ends.

**… → About** shows the installed version, the date it was published, and remaining days from the app’s embedded signing profile.

## Settings

Open **… → Settings** for connection tests, preview quality, headphone monitoring, display sleep, confirmed recording haptics, a low-space warning, SD card details and a speed test, and LIVE and timer overlays. The connection test reports camera control, displayed frames, and SD-card state independently. Camera info includes firmware and a copyable diagnostic summary. App signing details are under About.

Under **Camera tally light**, **Red while recording** lights the camera’s front LED red once the camera confirms an SD recording. **Green while connected** shows green while POV Monitor is on screen and connected. Green switches off when you leave the app, including from the app switcher. Red stays on while the camera keeps recording. The app sets the LED only while it is open and connected. These options put the camera’s tally in Manual mode, which replaces NDI tally. The camera’s own Recorder tally mode does not light the LED on POVZoom firmware 2.0.

**SD card** shows the inserted card’s format, such as exFAT or FAT32, and its size. **Test card speed** has the camera write and read back a test file, which takes a few seconds. The result shows write and read speed in MB/s. The camera needs at least 10 MB/s write speed to record and recommends 20 MB/s. The app shows the camera’s most recent result when Settings opens. After changing cards, run the test again. The test is unavailable while the camera records. Outgoing streams can lower the result.

**Streaming** lists the camera’s RTSP endpoints with copy buttons. Tap **RTSP Main** to edit the encoder shared by SD recordings and Full detail preview. Tap **RTSP Sub** for the Fast preview encoder. The camera’s output and NDI mode determine the available resolutions, frame rates, codecs and bitrates.

Under **NDI Sender → Sender settings**, edit the format, source name and groups. Expand **Advanced** for multicast addressing, subnet mask, TTL and discovery server addresses. POV Monitor saves these directly to the camera and verifies its response. Changing the NDI switch asks for confirmation. Use **Settings → Restart camera** when ready to apply NDI changes. Streaming also includes the SRT listener port, stream ID and encryption, and outgoing RTMP(S) and SRT destinations. New destinations are saved with streaming off.

**Network** configures Ethernet DHCP or static IPv4, gateway, subnet mask, and DNS. Wi-Fi, hotspot, and advanced port settings open the camera’s network console inside the app. The camera can restart after a LAN change. Applying a static address updates the matching saved address. After switching to DHCP, use the address assigned by the router if it changes.

**Restart camera** asks for confirmation, checks the SD recorder, and waits for the camera to return. A restart interrupts live streams.

## Install through AltStore Classic

Run `./scripts/package-ipa.sh` to create a signed IPA in `Dist/`. With AltServer running and the phone connected by USB or on the same Wi-Fi, open the IPA in AltStore Classic, or choose it in **My Apps → +**. Use **Refresh** to renew signing. For a new version, import its updated IPA.

## Build

Open **POV Monitor.xcodeproj**, select the **POVMonitor** scheme and a development iPhone, then run. The deployment target is iOS 16. The project uses automatic signing. For a different Apple development account, choose that team and a unique bundle ID in Signing & Capabilities.

For a fresh checkout, run `./scripts/fetch-vlckit.sh` first. It downloads the pinned VideoLAN XCFramework and checks it against the official MobileVLCKit 3.7.5 podspec SHA-256. The framework is saved under Vendor, which git does not track. XcodeGen is only needed when changing project.yml.

Run the recorder tests with `swift test --scratch-path .build/swift-tests`.

To verify the device build without signing or a simulator runtime, run the following command.

```sh
xcodebuild -project 'POV Monitor.xcodeproj' -target POVMonitor -configuration Debug \
  -sdk iphoneos ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
  SYMROOT="$PWD/.build/products" OBJROOT="$PWD/.build/intermediates" build
```

[VideoLAN’s VLCKit](https://github.com/videolan/vlckit) supplies the RTSP player. Its license is included in the app bundle. [Zowietek’s recording-control example](https://zowietek.com/knowledge-base/4k-hdmi-video-recorder/general-4k-hdmi-video-recorder/how-to-use-zowieapi-with-bitfocus-campanion-and-stream-deck-for-scheduled-recording/) documents the camera controls.

## License

POV Monitor is released under the [MIT License](LICENSE). VideoLAN distributes MobileVLCKit under the GNU LGPL 2.1. Its license text is in [POVMonitor/Notices/VLCKit-License.txt](POVMonitor/Notices/VLCKit-License.txt).
