# Cochlea

Identify music on an iPhone or Mac as you listen with Apple's ShazamKit. Offline captures are saved automatically and identified on your next online use. Music Sync delivers recognized songs to Spotify.

## Use

1. Open the enrollment link Music Sync's operator sends you (`just clients issue "<device>"` in the music-sync repo) on the phone and tap **Open in Cochlea**. The app checks that Music Sync accepts the connection and stores it in the iOS Keychain; Settings shows which service it is connected to and can disconnect, but the URL and token are never typed in. Allow microphone access and song notifications when prompted.
2. Tap **Capture song**, or use the **Capture song** App Shortcut. Shazam listens and stops recording as soon as it identifies the song. If there is no early match, the app saves the first 12 seconds as a Shazam signature for later identification (Shazam accepts saved signatures of 3 to 12 seconds); recordings shorter than 3 seconds are discarded.
3. Check recent captures for their status: saved for identification, **Sending to Spotify…** (only during the upload itself), **Saved to Music Sync** (Music Sync holds it and adds it to Spotify from its own queue), **Not on Spotify (no exact match)** with Music Sync's next check, **Not available on Spotify** when Music Sync has finished checking without an addition (kept locally and asked about again when you open the app), **Not on Spotify, task created for you** once Music Sync has filed a task for you to reconcile it, **Spotify busy, retrying at** a time, **Retrying at** a time, **Needs reconnect**, **Waiting for internet**, confirmed **Added to Spotify**, **Replacement added to Spotify** with the version that was picked for a recording Spotify does not have, or **Not identified** with the reason. There is no manual sync step. Saving a connection automatically starts delivery of already identified songs.
4. **Settings > Export captures** shares one zip with every capture's recording, its Shazam signature (until delivery) and `captures.json`: capture ID, timestamps, title, artist, ISRC, Apple Music ID and URL, Shazam URL, delivery state, Spotify outcome and last error.

On iOS 18+, the capture Shortcut records in the background with a Live Activity. iOS 17 opens the app to use the microphone. For an existing audio-recording Shortcut, add the **Save audio capture** action after **Record Audio**, passing its audio output. Clips must be 3 to 30 seconds and at most 16 MiB; only the first 12 seconds are used. This action waits for signature persistence and a bounded recognition pass before returning; it does not launch detached recognition work.

A saved signature longer than 12 seconds is cut to its first 12 seconds before identification, so captures saved before the 12-second limit are identified too. When Shazam cannot read a saved recording (damaged, missing, or outside its 3 to 12 second range) or finds no match, the capture shows **Not identified** with the reason and is not retried automatically. Network, timeout and service failures keep the capture saved for the next use.

Live recognition receives the same microphone audio used to generate the offline signature. Captures and recognized metadata are stored before reporting success. A new match is displayed and queued for Spotify delivery before older recognition work. Saved-signature recognition processes at most three captures per invocation, with the new capture first, and queues each match for delivery as it is found. A larger backlog continues on subsequent use. Delivery uses file-backed background URLSession uploads, following the same native iOS mechanism used by Receptor. iOS may continue an enrolled upload while the app is suspended. Recognition of an offline signature needs the app to run again; reconnecting while it stays closed does not guarantee immediate recognition. Swiping the app away cancels background transfers. Running Capture song again explicitly launches the app process in the background on iOS 18+ and resumes saved work; passive reconnect alone cannot override a force quit.

Shazam provides recognition. No Mac or replacement recognition provider is required. When Shazam supplies an ISRC, Music Sync requires that exact recording on Spotify. Otherwise, it uses conservative title and artist matching. An exact-match miss follows Music Sync's retry decision rather than adding a different recording.

## One-tap capture during playback

On iOS 18 or later, use **Capture song** directly from Shortcuts or Cochlea's Control Center control. When other audio is playing, the action asks ShazamKit to listen through the microphone for up to 15 seconds. It needs audible sound and a network connection. It cannot read another app's audio stream directly. A match saves song details only, without a clip or offline retry. With no other audio playing, or when capturing inside the app, the usual recording and offline signature path applies.

For automatic routing, open the signed **Capture Song** file in Shortcuts, tap Add Shortcut and assign it to your usual trigger. Choose this shortcut instead of the standalone Capture song control. Allow requested permissions on first use.

- **Check playback and connectivity** checks for other audio and a usable network path before starting a microphone session. If both are present, Apple’s **Recognize Music** runs first. On a match, **Save Shazam match** stores the song details in Cochlea and uses its usual Music Sync queue. This branch has no clip or offline retry. The shortcut reads title, artist, Apple Music ID and Shazam URL directly from the match. Apple’s recognition action reports a failed lookup. No microphone retry follows a failed lookup.
- Otherwise **Capture song** records through the microphone with **Always use microphone recording** enabled. It preserves the recording and offline signature for identification on a later online use. A microphone cannot hear audio routed only to headphones. iOS can refuse background recording, and network availability does not guarantee access to Shazam.

On macOS 14.2 and later the same shortcut checks Core Audio for active output streams. A silent stream can still count as active. On older Macs or when the check is unavailable, Cochlea uses the microphone. The check does not record system audio.

The [iOS Shortcuts repo](https://github.com/alexjmiller5/ios-shortcuts#capture-song) owns the Cherri source, signing instructions and tests. The shortcut needs no service credentials.

## Develop and install

Requirements: macOS, Xcode, XcodeGen, just, and an iOS 17+ phone or simulator. Install development tools through your machine's supported package configuration. No third-party Swift packages are required.

```sh
just dev       # Generate the Xcode project and open it
just test      # Unit, native SDK, Keychain, delivery, and UI tests
just check     # Simulator build
IOS_TEAM_ID='<developer-team>' just build
# Phone distribution: dispatch ios-adhoc.yml with an ephemeral age recipient.
# After decrypting the downloaded artifact:
IOS_TEAM_ID='<developer-team>' IOS_DEVICE_ID='<device-udid>' just ota /path/to/Cochlea.ipa
```

On a host with the managed `ota-install` publisher, use the retained command
for an explicitly approved IPA:

```sh
IOS_TEAM_ID='<developer-team>' IOS_DEVICE_ID='<device-udid>' just ota-retain /path/to/Cochlea.ipa
```

It verifies both bundles on a private copy and publishes that copy through the
earliest expiration of either provisioning profile or the signing certificate.
Use `just ota` for a temporary 48-hour listing.

`project.yml` is the source of truth for the generated Xcode project. Override `IOS_TEST_DESTINATION` to select an installed simulator, and `IOS_DERIVED_DATA` for build output. The default build directory lives in Xcode's DerivedData location, outside the source checkout. Simulator tests use local ad hoc code signing so the real Keychain works; they require no developer account or provisioning profile.

For a device build, sign into your Apple Developer account in Xcode Settings. Set the app's bundle identifier in `project.yml` if building under another publisher. Register that explicit identifier and enable **ShazamKit** under **App Services** in the [Apple Developer account](https://developer.apple.com/help/account/services/shazamkit). ShazamKit is an App ID service, not a code-signing entitlement: do not add a `com.apple.developer.shazamkit` entitlement. For a stable installation, supply an Apple Distribution identity and an Ad Hoc profile for that App ID and phone. The embedded recording Live Activity uses the app identifier with `.activity` appended; provide an Ad Hoc profile covering that identifier and the same phone/certificate through `IOS_ACTIVITY_PROFILE` (a matching wildcard profile is sufficient). `IOS_PROFILE` signs the main app. The manual `ios-adhoc.yml` workflow signs both bundles in a temporary keychain and uploads only an age-encrypted IPA, retained for one day. Generate an ephemeral age identity locally and dispatch with its public recipient, then download and decrypt the artifact locally. `just ota` verifies both bundles and device eligibility before adding the IPA to the shared cloud install page (Install Page project, behind Cloudflare Access). The command returns immediately, preserves other Serve routes, and the entry expires after 48 hours. Open that page in Safari on the enrolled phone with Tailscale connected. Remove the decrypted source IPA and ephemeral identity when no longer needed. Main-branch pushes run checks only; device builds require an explicit workflow dispatch. Native developer account sign-in and device registration remain publisher setup.

Allow microphone access on the phone when prompted. On a replacement phone, reinstall and open a new enrollment link (a new capture-only Music Sync token). Revoke the old device's token through Music Sync. The Keychain credential is device-bound. Local pending captures are not a cross-device sync service.

## Service contract

Music Sync owns the capture API, Spotify account connection, revocable client tokens, and durable delivery receipts. Cochlea knows only its HTTPS capture endpoint and its own issued bearer token. It carries no Spotify, Modal, R2, or infrastructure credentials.

A request contains `capture_id` (stable UUID), `title`, `artist`, `apple_music_id`, and `shazam_url`, with optional `isrc`. Music Sync stores the capture and answers `202` with `ok: true`, the same capture UUID and `status: queued`: the upload is done and the row shows **Saved to Music Sync**. The app then asks `GET <endpoint>/<capture_id>` with the same token (on app open, on each Capture song run, on its retry timer while the app runs, and in a background refresh when iOS grants one), backing off from 30 seconds to an hour while it stays queued and honoring Music Sync's `retry_at`. `status: added` with a nonempty recording ISRC (matching Shazam's, when it supplied one) produces the green **Added to Spotify**; `status: not_added` with `reason: no_match` shows **Not on Spotify (no exact match)** and when Music Sync checks again, or **Not on Spotify, task created for you** when the view carries the `task_id` of the reconcile task Music Sync filed; `404` sends the capture again (the capture UUID makes that safe). A direct `200` receipt with `ok: true`, the same UUID and an ISRC is also a delivery. Other responses retain the matched metadata for automatic retry; numeric or HTTP-date `Retry-After` is respected, with a minimum 30-second delay. A `422` receipt with `reason: no_match` shows **Not on Spotify (no exact match)** and is retried once a day; a `503` or `429` with `Retry-After` (Spotify is limiting Music Sync) shows **Spotify busy, retrying at** its time; any other failure backs off from 30 seconds, doubling up to an hour. An upload the service does not answer within five minutes counts as a failure, so a row never shows Sending indefinitely. A single timer wakes the next retry while the app can run, and app activation resumes persisted deadlines. Missing credentials prompt setup. A stored authentication rejection is rechecked automatically on app/Shortcut use; an accepted connection clears the old pause and sends waiting songs. Rejected keys and incorrect URLs have specific messages. Connection verification uses an authenticated empty capture payload, expects the service's validation response (its required-field list), and cannot add a song. Native background uploads can continue while the app is suspended; iOS controls that execution, and reopening the app resumes unfinished work. Request redirects are rejected. The server durably pins the selected recording before Spotify side effects and deduplicates repeat requests.

Signatures, recordings and queue metadata stay in the app's Application Support directory. Each capture keeps its recording (the microphone audio as AAC, up to 15 seconds, or the imported clip) so **Export captures** can hand it over; temporary files are removed after processing. Successful delivery removes the signature while retaining recent song history. Unidentified recordings remain visible and retained. There is no analytics SDK.

The waveform and status icons are from [Tabler](https://icon-sets.iconify.design/tabler/), delivered through Iconify and used under the MIT license.

## Recording and notifications

Tap the capture button again to cancel an accidental recording. Explicit Cancel discards that recording; an interruption retains useful audio for the next use. The Dynamic Island and Lock Screen recording activity also have Cancel. The activity runs only for the requested recording, up to 15 seconds, then shows the result for a few seconds: the song and artist, "No match", or "Saved for later" when offline.

On iOS 18+, the Capture song Shortcut uses the native audio-recording intent and runs without opening the app, including when the app was previously swiped away. Enable Live Activities in the app's system settings. iOS 17 asks to continue in the foreground. Microphone access, native notification authorization and Live Activities are user settings; a replacement phone must be enrolled again with its own Music Sync token.

Recognition sends one notification with the song and artist. Successful upload or Spotify addition does not replace it or alert again. The capture list shows confirmed delivery separately. A timeout or generic server error leaves the song queued; it does not prove the song is absent from Spotify. Denying notifications does not prevent capture or delivery; notification permissions can be changed in iOS Settings.

## Mac app

The same capture, queue and delivery code ships as a native macOS app (macOS 14+) with a Capture window and a menu-bar item (Capture song, pending count, Open, Quit). Open the Mac's own enrollment link; each device gets its own token. There is no Live Activity or Shortcut on the Mac; the app must be running to capture. Allow microphone access and notifications when prompted.

Releasing the Mac app = pushing a tag `vX.Y.Z`: `.github/workflows/release.yml` builds an unsigned Release with `just build-mac`, Developer ID-signs and notarizes it, publishes a GitHub release and bumps the `cochlea` cask in the Homebrew tap. Install it declaratively from the tap. `just check-mac` / `just test-mac` are the Mac CI gates; `just run-mac` makes a development-signed local build for a microphone smoke test.

The app accepts `cochlea://enroll` links and compatible `offlineshazam://enroll` links. `cochlea://capture` (or `offlineshazam://capture`) runs **Capture song**, the same action as the Shortcut, Control and menu-bar item, so a global hotkey can start a capture: `open -g cochlea://capture` on the Mac records without opening a window or taking focus (the menu-bar item shows the result and the recognition notification names the song); on iOS the link opens the app, which records in the foreground. A link that arrives while a capture is recording leaves it running. Its shipped bundle identifiers stay stable so updates retain Keychain access and permissions. Existing queues and signature files are moved together to the `cochlea` Application Support directory on first launch.

On iOS 18+, add the native **Capture song** control to the Lock Screen or Control Center. Touch and hold the Lock Screen, choose **Customize**, remove the flashlight control, and select **Cochlea - Capture song**. It uses the same capture action and Dynamic Island result as the built-in App Shortcut.


## Terminal receipt regression

Use a fresh disposable iPhone simulator for the synthetic terminal-result UI check.
The fixture refuses any other simulator or an existing capture queue, does not enroll
an account and retains its synthetic capture only in that simulator. With its UDID in
`SIMULATOR_UDID`, generate the project, then run:

```sh
TEST_RUNNER_COCHLEA_TEST_TERMINAL_SIMULATOR="$SIMULATOR_UDID" \
xcodebuild -project Cochlea.xcodeproj -scheme Cochlea \
  -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  CODE_SIGN_IDENTITY=- -parallel-testing-enabled NO test \
  -only-testing:CochleaTests/TerminalReceiptUIFixtureTests \
  -only-testing:CochleaUITests/CaptureUITests/testTerminalUnavailableResultSurvivesRelaunch
```

The app-host fixture applies the capture-only HTTP contract through `CaptureStore`;
the UI check verifies the visible result across relaunch and attaches both screenshots.
`CaptureTests`, `DeliveryTests` and `SpotifyOutcomeTests` cover persistence, queue
exclusion, retryable results, identity checks and one-time notification behavior.
