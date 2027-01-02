# Bubble for iOS

SwiftUI, iOS 17+, iPhone. Messages and audio/video calls between Bubble numbers; anything else is
handed to the phone's own `sms:` / `tel:`.

## Structure

```
project.yml                 XcodeGen. The .xcodeproj, Info.plist and entitlements are generated, not committed.
Bubble/                     the app
  BubbleApp.swift           root: first run or tabs, call screen, error banner, in-app browser
  AppModel.swift            mirrors the streams for the screens; `Backend` wires real or sample
  Runtime.swift             lifecycle, APNs, notifications, Recents call-back
  Calling/                  WebRTC media, CallKit + PushKit, video views, Bubble on the cards of the Phone app
  Onboarding.swift          enabling with one call, "Waiting for your other phone", permissions
  Messages / Thread/ / Details / Calls / Contacts / Keypad / CallView / Settings
  Glass.swift               floating controls: the system's glass from iOS 26, a blurred stand-in before; the switch between the halves
  Tour.swift                opens one screen on sample data, for the pictures the build takes (debug builds only)
  Shared.swift              colours, avatar (`PlaceholderPicture` is the one place for its artwork), motion, dates
  SystemViews.swift         camera, contact editor, Safari wrappers
Packages/BubbleCore/        no UIKit; `swift test` runs both test targets
  Sources/BubbleCore/       models, the protocols, E.164, screen logic, fakes + sample data
  Sources/BubbleNet/        the real engine
    Wire, Socket, API       CONTRACT.md: frames, one WebSocket (ping, rid, store-then-ack, backoff), REST
    BubbleClient            enabling, my other devices, Keychain token, network changes, push tokens
    AppAttest               shows the server that this is our app on a real iPhone
    LocalStore              SQLite through GRDB
    LocalPeople             one person with several numbers
    LocalThreadStore        conversations, events, the outgoing queue
    Files                   attachment cache; streaming with the auth header
    DeviceContactsStore     the address book
    CallEngine              the call state machine (WebRTC and CallKit behind two protocols)
    CameraSwitch            which camera and format, one change at a time, and back to the old one when the new one does not start
    VideoLadder             how good the video may be right now, from the numbers WebRTC gives
```

`BubbleNet` is a module of the `BubbleCore` package (not its own directory) because CI tests only
that package. It can move out when the workflow runs a second `swift test`.

**Why GRDB, not SwiftData:** an event is acknowledged to the server only after it is stored, and
GRDB's write returns once the transaction is committed. Its records are our own value types (no
context-bound model classes across tasks), and it runs under `swift test` on the build machine.

**WebRTC:** `webrtc-sdk/Specs` 150.7871.10, a maintained binary of Google's source. It has H.265 on Apple's video chip,
which the plain builds leave out for iPhones. The download is large (700 MB, all of Apple's platforms); the app only gets
its own part.

## Building

There is no Mac in the loop: `.github/workflows/ios.yml` runs on every push to `main` and `ios*`
branches with Xcode 26 (`runner` in the workflow's inputs takes an Intel machine, or Xcode 27; package tests, simulator build, pictures of every screen on sample data as the
artifact `screens`, unsigned `Bubble.ipa`). On a Mac:
`brew install xcodegen && xcodegen generate`, and `swift test --package-path Packages/BubbleCore`.

For another server: Actions → ios → Run workflow, with `base_url`. The address is kept out of the log,
but it is inside the app, and anybody with a GitHub account can download the artifact. An address that
should stay private is better set in the finished, still unsigned app, before signing it:

```
unzip Bubble.ipa
plutil -replace BubbleBaseURL -string "http://address:8787" Payload/Bubble.app/Info.plist
```

## Settings at build time

| Build setting | Default | |
|---|---|---|
| `BUBBLE_BASE_URL` | `https://bubble.example.com` | The server, without `/api/v1`. The default is a placeholder: **the app needs a real one**. Plain http works only on the local network (`NSAllowsLocalNetworking`: `.local` names and IP addresses). |
| `BUBBLE_SAMPLE_DATA` | `NO` | `YES` = everything on sample data, no server, no call. SwiftUI previews always use it. |
| `BUBBLE_TEST_BUILD` | `NO`; the workflow sets `YES` unless `release` is ticked | `YES` = the test build: "Look around with sample data", "Sign in on a test server" and "Diagnostics", at the top of the first screen and in Settings. Set it in the environment too (`BUBBLE_TEST_BUILD=YES xcodebuild … BUBBLE_TEST_BUILD=YES`): without it the last two are not compiled at all. |

On sample data the contact editor is still the real one: pressing Done saves that sample card
into the phone's Contacts.

## Needed before it works on a phone

| What | Where |
|---|---|
| Apple developer team | signing; the `.ipa` from CI is unsigned |
| An explicit App ID (no wildcard) for the bundle id the app is signed with, with **Push Notifications** | the provisioning profile. See "Push" |
| Signing for `WebRTC.framework` | embedded binary; re-signing must include it |
| APNs key (`.p8`), its key id, the team id | the **server**: `PUSH_APNS_KEY_FILE`, `PUSH_APNS_KEY_ID`, `PUSH_APNS_TEAM_ID`, `PUSH_APNS_BUNDLE_ID`. The same key sends message pushes and VoIP pushes (topic `<bundle id>.voip`) |
| App Attest | nothing to add for a first try: without the entitlement a development-signed app uses Apple's sandbox. See below |
| A TURN server | the server: `TURN_URLS`, `TURN_SECRET`. Without it calls fail between many mobile networks |

Without push keys everything works while the app is open; nothing arrives when it is closed.

## Push: calls and messages with the app closed

- **App ID:** only the capability Push Notifications. Calls (PushKit) and CallKit have none of their own: they need `voip` in
  `UIBackgroundModes`, which is in the app.
- **Entitlements:** the `.ipa` from CI is unsigned and carries none, so the signer has to put in those of the profile:
  `aps-environment` (`development` or `production`, as the profile says), `application-identifier`, `com.apple.developer.team-identifier`,
  `keychain-access-groups`, and `get-task-allow` in a development profile. `com.apple.developer.devicecheck.appattest-environment` can be left out. The
  profile has to stay in the app as `embedded.mobileprovision`.
- **Which of Apple's servers:** the app reads `aps-environment` in that profile and tells our server (`sandbox` in `POST /me/push`). There is no setting for it.
- **Server:** `PUSH_APNS_KEY_FILE`, `PUSH_APNS_KEY_ID`, `PUSH_APNS_TEAM_ID`, and `PUSH_APNS_BUNDLE_ID` exactly as signed, with an ending if the signing
  tool added one, without `.voip` and without the team id in front. The key has to be for both environments when both kinds of apps are used.
- **Calls** come as a VoIP push, which starts the app even when it was swiped away. **Messages** come as a silent push: iOS decides when to deliver
  it, saves on them when there are many, and brings none to an app that was swiped away or has Background App Refresh off. Those messages arrive when the app is opened.
- **To see it work:** Diagnostics in a test build says "Push token: yes" and "Push token for calls: yes".

## How it behaves

- The socket is up while the app is in front, during a call, and briefly for a `wake` push or a
  notification action. In the background it is closed (contract §5), after the queue is flushed.
- Messages are written locally first and survive relaunch. They go in order per conversation and
  become "Not Delivered" only when the server refuses; losing the connection just leaves them "Sending".
- Video streams while it downloads; a video is not kept in the cache by viewing it.
- A 401 returns to "Enable" and keeps the history; "Turn off Bubble" deletes it.
- One person can have several numbers (contract §5.7). Whoever goes on from another one stays one conversation, with the line "Now writing
  from …"; calls, the call list and the contact follow the newest number. When a number changes hands, what was said stays with the person,
  under a number they still have, or can only be read ("+1… until 29 Dec 2026"). Whoever has the number next is a stranger in a new
  conversation. A conversation keeps its id for all that; `LocalPeople` says which number leads where. An iPhone has one number itself.
- A number without Bubble: "Send as SMS · costs money" opens the phone's own Messages, which asks once
  more. Nothing is ever sent as SMS by itself.

## The look

The current iPhone look: controls float on glass, lists run under them, there are no bars. Standard controls
(`TabView`, toolbars, search) are drawn by the system, `glass()` is for our own. The app still runs on iOS 17: there and on 18 the
system draws its older bars, and our own controls get a blurred shape.

**Two halves.** Messages has no tab bar: search and the compose button float at the bottom. Phone has the tabs Calls, Contacts,
Keypad and the round Search. The title at the top, with the small arrows, switches between the two; a red dot says that something
is new on the other side. The app opens in the half it was left in.

Favourites are Bubble's own list (from the contact card): iOS does not show apps which contacts are favourites in the Phone app.

## Calls: either way, and as good as the network allows

- With a picture the buttons stand in one column at the right edge, in every language, and only then the phone may be held sideways.
- A call starts with or without the camera, and each side turns its own on or off at any time. One picture is a normal call. The
  speaker comes on with the first picture and goes off with the last one, unless it was chosen by hand or there is a headset.
- H.264 on the video chip. VP9 and AV1 are not offered: an Android phone puts them first in its answer, and then the iPhone would encode in its
  processor. H.265 between two iPhones is ready but **off** until it has worked on real ones (Settings of a test build, "Try H.265 in calls").
  When a picture arrives and cannot be decoded, the
  call goes on without H.265 by itself. The build checks with the real WebRTC (`-screen codecs`) that calls come together, and that a
  picture arrives in the size each step asks for.
- `VideoLadder`: 180p15, 360p24, 540p30, 720p30, 1080p30. Both phones in one network: it starts at 720p with 3 Mbit/s, and 1080p gets 6. Other
  Wi-Fi starts at 540p with an estimate of 1.5 Mbit/s, mobile data at 360p. In one network an estimate that is
  stuck is set to 3 Mbit/s again, up to six times after each time the camera goes on. The first look is right after connecting, on Wi-Fi then every second
  for ten seconds, and every two after that. On Wi-Fi one good look makes a step up until something goes wrong, otherwise three; trouble goes
  straight down to what fits; each failed climb doubles the wait. When not even 180p fits, the video pauses, the sound goes on, and
  the video comes back by itself. Within a step WebRTC adapts on its own.
- **Auto:** 1080p on Wi-Fi, 720p on mobile data, 540p on somebody's hotspot, the last two with 60 % of the bits. **Best:** mobile data and
  hotspots get 720p and all the bits. **Data saver**, and always Low Data Mode: 360p. A hot phone stops at 720p. So does a call in which H.264 is
  agreed on for less than level 4 (an Android phone that says 3.1 means 720p), or whose video chip gives less than 20 frames a second. iOS does not tell apps about roaming.
- `call.state` says `quality` (`auto`, `saver`, `best`: what the sender chose) and `maxHeight` (the largest picture it wants, by its short
  side); the other side never sends more. Without `maxHeight` it is 720, or 360 with `saver`. It is sent again when the choice or the
  network changes. `videoPaused` says that the camera is on but the network carries no picture; the other phone shows it at once.

- The camera is our own (`Camera`, `CaptureGuard`), not WebRTC's: that one adds the second camera beside the first when they are switched, and
  AVFoundation answers with an exception on a queue where nobody catches it. Everything that may throw is in `CaptureGuard`, in Objective-C. In
  the dark the camera may go down to 24 frames a second for more light.
- The end of a call is said again until the server has it, for a minute at most; iOS keeps the app awake for that as long as it does.
- The screen never goes off by itself during a call with pictures: the camera would go with it (`Runtime.updateSleep`, the one place for it). A camera that
  brings nothing for three seconds starts anew, three times at most. The call screen also shows over an open sheet (`CallOnTop`).
- A call is in the list from its start, or from the moment it is answered, and is completed at its end. One that ended with the app is finished
  at the next start.
- The arrow on the call screen leads to the rest of the app, with a green bar back. Over other apps their picture goes on in a small window; the
  system shows its own sign for every call.

## In the Phone and Contacts apps

- Whoever is on Bubble and in the address book can be called with it from their card there: hold the call or the video button and choose Bubble. iOS
  takes that from the calls an app donates (`SystemCallOffers`, `INInteraction` with `INStartCallIntent`), and only from outgoing ones. They are
  donated as soon as somebody is found on Bubble, and taken back when they leave, are blocked, their number changes hands, or Bubble is off.
  Apple means donations for calls that really were; which cards show Bubble, and when, is for iOS to decide.
- iOS is told a number and the contact's own id. No name, no picture; and nothing of it goes to our server.
- A tap there, or on a Bubble call in Recents, starts a Bubble call of that kind, also when the app was not running. It never becomes a phone call: when it
  cannot go over Bubble, the app says why.
- This needs no capability, only a signed app: iOS refuses it from one without any signature. What would need one:

| | Adds | Needs |
|---|---|---|
| Siri | "Call Ada with Bubble" | the capability Siri on the App ID and in the profile (`com.apple.developer.siri`), `INIntentsSupported`, and a handler in the app |
| An Intents extension | Siri answers without opening the app | the same, and a second App ID with a profile of its own |
| Default calling app (iOS 18.2) | a tap on any number anywhere comes to Bubble | the capability Default Calling App (`com.apple.developer.calling-app`) on the App ID and in the profile |

## Bubble Web (contract §5.7)

Settings, "Linked devices": the camera reads the browser's QR code, or the code under it is typed; nothing is linked before it is
confirmed. An iPhone shares no SMS and no phone calls (`sms:false`, `cellularCalls:false`). The browser works while Bubble here has
its socket, which is while the app is open or a call is up: iOS closes it in the background.

`WebBridge` answers `bridge.req`. The contract names the operations; these are their `data` on this phone (times in ms):

| `op` | asks | gets |
|---|---|---|
| `sync.init` | | `{threads, contacts, callLog, calls:[], sims:[], capabilities}` |
| `thread.messages` | `{threadId, before?, limit?}` (50, at most 200) | `{threadId, messages, hasMore}`, oldest first |
| `thread.open` | `{threadId}` or `{address}` / `{addresses}` (E.164, on Bubble) | `{thread}` |
| `thread.markRead`, `thread.delete` | `{threadId}` | `{}` |
| `thread.pin`, `thread.mute` | `{threadId, pinned}`, `{threadId, muted}` | `{}` |
| `msg.action` | `{threadId, msgId\|messageId, action: delete\|retry\|react\|edit\|unsend, emoji?, text?}` | `{}` |
| `media.get` | `{threadId, msgId\|messageId, attachmentId, offset?}` | `{id, mime, name?, size, offset, data, eof}`, base64, 1 MiB at a time |
| `sms.send`, `call.action` | | the error `not_supported` |

Pushed while a browser is connected: `threads.changed {threads}` (the whole list), `message.upsert {threadId, message}` (a
conversation's newest one), `contacts.changed {contacts}`, `callLog.changed {callLog}`.

## Blocking

- One block for Bubble messages and Bubble calls, in the menu of a conversation, a call, a contact and the call screen. It works on
  this phone at once (`LocalBlocks`) and then on the server (`POST /me/blocks`), which stops them there; they are not told. Without the
  server's part a call that a push announces flashes on the screen: Apple wants every such push to show a call.
- No ring, notification, badge, receipt or entry. What was stopped is in Settings, Privacy, Blocked, "Blocked calls and messages",
  for 90 days (30, 90, forever). Unblocking moves it back.
- "Report spam" blocks too, and sends the number (`POST /spam/report`); the message only when the user says so. Reports wait for a connection,
  and for a server that has checked this iPhone (App Attest).
- An iPhone app can stop neither phone calls nor SMS. There is no spam filter here: nothing from strangers is judged or looked up.

## Enabling

Nobody types a number or a code. iOS tells no app its own number, so the network has to: the phone
places one call that nobody answers, and the server learns the caller ID.

An iPhone can enable only where we have a phone number of our own. iOS does not tell where the SIM is from, only which country the iPhone is set to
(`EnablingCountries`): when that is the only served one, nothing is asked. Otherwise the screen lists the served countries, with "Bubble is not available on
iPhone in … yet." when the iPhone's own is not among them, and has no button before one is chosen. A caller ID from another country is refused by the server
(`wrong_country`), and so is a hidden one.

1. `GET /verify/methods`: without `detect`, without a `gateway`, or with `problems.ios` (the server cannot check iPhones:
   `iphone_check_not_set_up`) the screen says what the server lacks, and has no button. Coming back to the app asks again.
2. While the screen is open, `prepareDetection` makes the claim ahead (`POST /verify/challenge`, then App Attest: Apple takes up to 40 s for
   a new key) and makes it anew 50 s before the challenge runs out. A tap that comes earlier waits, and the screen says for what.
3. Tap: iOS asks once for notifications, then `POST /verify/start {platform:"ios", method:"detect", canProve:false, country, device, claim}`. Once
   the server has taken it, it has the key: every later try only signs, also after a call that was broken off.
4. iOS asks whether to call the number we have in that country (`tel:`), and from which line when there are two: that line's number becomes the Bubble
   number. Meanwhile the app holds `GET /verify/wait`, also from the background while the call is in front, and is signed in when the call
   arrives. A notification says "Number found. You can hang up.", or why it was not. Put to sleep by iOS, the app asks again when it is back.

iOS does not say whether the user took its question. `DialWatch` concludes it: a call, or the app at the back, is a yes; the app in front
again for 1.5 s without a call is a no, and the button is back. Without a mobile network the screen says so then, and not before the
try: apps are not told about SIM or Airplane Mode, and Wi-Fi calling may work without one.

What an iPhone cannot do:
- Hang up by itself, so `hangUpAfter` is not kept. If several phones enable at the same moment, the server
  cannot tell them apart by it, and answers `try_again`.
- See that a call is still open when the server has stopped listening (25 s after the tap, `VERIFY_DETECT_HANG_UP_S` + 10): whoever takes
  longer to answer iOS's question is told to be quicker.
- Put `*31#` in front of the number (iOS refuses such links). With a hidden caller ID the app says to turn on
  Show My Caller ID.
- See its incoming calls, so it cannot confirm the number (`canProve:false`). It stays provisional; Settings
  says "Not confirmed", and why.

**A number another phone holds.** The answer has `waiting:true`: the app shows "Waiting for your other phone",
keeps the socket for the `device` events `moved` and `proven`, and does nothing else. Close reason or code
`claim_refused` → "Your other phone said no". On the holder's side the event `claim` becomes the question "Is … your
new phone?", kept until answered with `POST /me/claims/:id`. A yes gives the other phone everything: number, groups, name, blocks. `added` and `renewed` are shown once.

**Deleted and installed again:** the Keychain still has the old token. The app first gives that device up
(`DELETE /me/device`), or it would hold the number against itself.

## Trying it with a free Apple team

A free team signs for seven days, without Push Notifications and perhaps without App Attest. What that means:

- **Push:** there is no token, so nothing arrives while Bubble is closed or the iPhone is locked. While it is open the socket brings everything,
  and calls ring through CallKit (if CallKit fails, the open app rings and has the sound by itself). A test build without a token keeps the screen on while it is open.
- **Enabling:** without App Attest a server with attestation refuses, and without a phone to call there is no way in at all. A test build can
  "Sign in on a test server": the number is typed, and the server's own code is taken (`POST /verify/start {number}` answers with `devCode`,
  then `POST /verify/check`). Only a server for development does that (`VERIFY_SMS=dev` with `OTP_PROVIDER=dev`); every other one says no. When the
  number is on another phone there, the app lets go again: that phone would be shut out.
- **Bundle id:** it may get an ending. Nothing depends on it, except the app id in an attestation.
- **Server at home:** `BubbleBaseURL` in `Info.plist` may be rewritten before signing. Plain http and ws work for addresses and `.local` names; iOS asks
  for the local network once.
- **Diagnostics:** server, connection, tokens, App Attest, the last call, and the last problems in the system's own words. "Copy" takes all of it.

The build tries this in the simulator against `ci/lan_server.py`: sign in by address over plain http, one message, one call that rings.

## App Attest: what the server must check

The app proves with `DCAppAttestService` that a request comes from this app on a real iPhone. All values are
base64 except the text they are made from.

**Enabling** (`claim` in `/verify/start`; it has **no `number`**, that comes from the call):

```
claim: {challenge, attestation: {kind:"appattest", keyId, attestation}}   first time, or after attestation_needed
claim: {challenge, attestation: {kind:"appattest", keyId, assertion}}     later, with a key the server knows
```

**Answering a claim:** `POST /me/claims/:id {allow, attestation:{kind:"appattest", keyId, assertion}}`. `attestation` is
missing when this phone has no key yet.

`clientDataHash` = SHA-256 of these lines, UTF-8, joined by `\n` (no newline at the end):
- enabling: `bubble-claim`, challenge (the text as received), device id, empty line, `call`
- answer: `bubble-answer`, claim id, `true` or `false`

**`attestation`** is CBOR: `{fmt, attStmt:{x5c, receipt}, authData}`. Check, as Apple's "Validating apps that connect to
your server" describes:
1. `fmt` is `apple-appattest`. `x5c` leads from the first certificate (`credCert`) to the **Apple App Attestation Root CA**
   (pin it; from Apple's certificate authority page), and all are valid now.
2. nonce = SHA-256(`authData` + `clientDataHash`). It equals the octet string in `credCert`'s extension `1.2.840.113635.100.8.2`.
3. SHA-256 of `credCert`'s public key (uncompressed point, 65 bytes) equals `keyId`.
4. `authData`: the first 32 bytes are SHA-256 of the app id `<team id>.<bundle id>` (two server settings: both depend on who
   signs, and signing tools may put an ending behind the bundle id); the counter is 0; the credential id equals `keyId`.
5. `aaguid` is `appattest` + seven zero bytes in production. The sandbox has another one (Apple's pages name both
   `appattestdevelop` and `appattestsandbox`): accept it only with a development switch.
6. Newer systems add `apple_validation_category_01` and `apple_bundle_version_01` to the extensions of `authData`; Apple
   asks to check them when they are there.
7. The challenge is ours, fresh, unused, and was given to this device id.

Then store public key, `keyId` and counter 0 for the device id. A `keyId` that belongs to another device id is refused.

**`assertion`** is CBOR: `{signature, authenticatorData}`. nonce = SHA-256(`authenticatorData` + `clientDataHash`); `signature` is
ECDSA P-256 with SHA-256 over that nonce, by the stored key; the app id hash as above; the counter is larger than the
stored one, which it replaces. For `/verify/start` the challenge has to be fresh here too.

**Answers the app understands:** `attestation_needed` or `bad_challenge` → it makes a new key and tries once more;
`iphone_check_not_set_up` (503) → says that the server is not set up for iPhones; `app_not_accepted` (a good phone, but another copy of the app than
the server knows) and `device_not_trusted` → shows the server's message. Only the last one is about the phone: nothing else may say that it is modified. A server that answers `bad_number` to a claim without a number is asked again
without the claim, so the app works before the server knows App Attest.

**No attestation at all** (`claim` missing): a simulator, a phone that does not support it, or Apple's server is busy.
Whether that is good enough is up to the server; on a public one it should not be.

**What it does not say:** App Attest speaks for the app and the device. Which number the phone has is only known from
the call, and a caller ID can be forged. So for an iPhone the rules for a number that somebody holds stay as they are.

## Call rules for bad moments (contract §5.5)

- Ringing, either way, stops after 60 s. A ringing phone also stops on `call.missed`; a repeated
  `call.end` for a finished call does nothing.
- `call.sdp`, `call.ice` and `call.state` are not stored by the server: an unanswered offer is sent
  again every 6 s, and again when the socket returns. Crossed offers: the caller's counts.
- An accepted call with no media after 30 s fails; media lost for 20 s after an ICE restart fails.
  No countdown runs while media works.
- Both calling each other: the lower number's call wins. The lower number answers `busy` to the other
  call; the higher one accepts and drops its own without sending `cancelled`.
- If the system will not ring (Focus, Do Not Disturb), nothing is sent, so other devices keep ringing.
- A call arriving while busy is answered `busy` and recorded as missed.
- Close code 4000 reconnects with a doubling backoff up to 60 s. Token and device id are
  this-device-only Keychain items.

## Not here

- Recording audio messages.
- The final name. (The icon is in `Bubble/Assets.xcassets`, the same mark as on Android.)
- Bubble profile names of people who are not contacts show in notifications only; lists show the number.
- A photo opens by growing out of its bubble on iOS 18 and later; on 17 it slides up.
- Upload of very large files needs the app to stay open (no background `URLSession`).
- iOS has no Info.plist usage string for notifications; the first-run screen explains before the system prompt.
- `Thread` is called `ChatThread` (Foundation has a `Thread`); the settings protocol is `AppSettings`.
