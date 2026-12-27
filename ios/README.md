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
  Calling/                  WebRTC media, CallKit + PushKit, video views
  Onboarding.swift          enabling with one call, "Waiting for your other phone", permissions
  Messages / Thread/ / Details / Calls / Contacts / Keypad / CallView / Settings
  Shared.swift              colours, avatar (`PlaceholderPicture` is the one place for its artwork), motion, dates
  SystemViews.swift         camera, contact editor, Safari wrappers
Packages/BubbleCore/        no UIKit; `swift test` runs both test targets
  Sources/BubbleCore/       models, the protocols, E.164, screen logic, fakes + sample data
  Sources/BubbleNet/        the real engine
    Wire, Socket, API       CONTRACT.md: frames, one WebSocket (ping, rid, store-then-ack, backoff), REST
    BubbleClient            enabling, my other devices, Keychain token, network changes, push tokens
    AppAttest               shows the server that this is our app on a real iPhone
    LocalStore              SQLite through GRDB
    LocalThreadStore        conversations, events, the outgoing queue
    Files                   attachment cache; streaming with the auth header
    DeviceContactsStore     the address book
    CallEngine              the call state machine (WebRTC and CallKit behind two protocols)
```

`BubbleNet` is a module of the `BubbleCore` package (not its own directory) because CI tests only
that package. It can move out when the workflow runs a second `swift test`.

**Why GRDB, not SwiftData:** an event is acknowledged to the server only after it is stored, and
GRDB's write returns once the transaction is committed. Its records are our own value types (no
context-bound model classes across tasks), and it runs under `swift test` on the build machine.

**WebRTC:** `stasel/WebRTC` 159.0.0, a maintained binary of Google's source.

## Building

There is no Mac in the loop: `.github/workflows/ios.yml` runs on every push to `main` and `ios*`
branches (package tests, simulator build, unsigned `Bubble.ipa` artifact). On a Mac:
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
| `BUBBLE_TEST_BUILD` | `NO`; the workflow sets `YES` unless `release` is ticked | `YES` = "Look around with sample data" on the first screen and in Settings. |

On sample data the contact editor is still the real one: pressing Done saves that sample card
into the phone's Contacts.

## Needed before it works on a phone

| What | Where |
|---|---|
| Apple developer team | signing; the `.ipa` from CI is unsigned |
| Bundle id `dev.marobotic.bubble` registered with **Push Notifications** | the profile; CallKit and PushKit need no extra entitlement |
| Signing for `WebRTC.framework` | embedded binary; re-signing must include it |
| APNs key (`.p8`), its key id, the team id | the **server**: `PUSH_APNS_KEY_FILE`, `PUSH_APNS_KEY_ID`, `PUSH_APNS_TEAM_ID`, `PUSH_APNS_BUNDLE_ID`. The same key sends message pushes and VoIP pushes (topic `<bundle id>.voip`) |
| App Attest | nothing to add for a first try: without the entitlement a development-signed app uses Apple's sandbox. See below |
| A TURN server | the server: `TURN_URLS`, `TURN_SECRET`. Without it calls fail between many mobile networks |

Without push keys everything works while the app is open; nothing arrives when it is closed.
The app says `sandbox: true` to the server when its provisioning profile is a development one.

## How it behaves

- The socket is up while the app is in front, during a call, and briefly for a `wake` push or a
  notification action. In the background it is closed (contract §5), after the queue is flushed.
- Messages are written locally first and survive relaunch. They go in order per conversation and
  become "Not Delivered" only when the server refuses; losing the connection just leaves them "Sending".
- Video streams while it downloads; a video is not kept in the cache by viewing it.
- A 401 returns to "Enable" and keeps the history; "Turn off Bubble" deletes it.
- A number without Bubble: "Send as SMS · costs money" opens the phone's own Messages, which asks once
  more. Nothing is ever sent as SMS by itself.

## Enabling

Nobody types a number or a code. iOS tells no app its own number, so the network has to: the phone
places one call that nobody answers, and the server learns the caller ID.

1. `GET /verify/methods`: without `detect` and a `gateway`, the screen says "Bubble can't be enabled on
   iPhone right now." and nothing else.
2. Tap: `POST /verify/challenge`, then `POST /verify/start {platform:"ios", method:"detect", canProve:false, device, claim}`.
3. iOS asks whether to call the gateway's number (`tel:`). Meanwhile the app holds `GET /verify/wait`, also
   from the background while the call is in front, and is signed in when the call arrives. The user hangs up.

What an iPhone cannot do:
- Hang up by itself, so `hangUpAfter` is not kept. If several phones enable at the same moment, the server
  cannot tell them apart by it, and answers `try_again`.
- Put `*31#` in front of the number (iOS refuses such links). With a hidden caller ID the app says to turn on
  Show My Caller ID.
- See its incoming calls, so it cannot confirm the number (`canProve:false`). It stays provisional; Settings
  says "Not confirmed", and why.

**A number another phone holds.** The answer has `waiting:true`: the app shows "Waiting for your other phone",
keeps the socket for the `device` events `moved` and `proven`, and does nothing else. Close reason or code
`claim_refused` → "Your other phone said no". On the holder's side the event `claim` becomes the question "Your
number is being enabled on …. Move it there?", kept until answered with `POST /me/claims/:id`. `added` and `renewed` are shown once.

**Deleted and installed again:** the Keychain still has the old token. The app first gives that device up
(`DELETE /me/device`), or it would hold the number against itself.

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
4. `authData`: the first 32 bytes are SHA-256 of the app id `<team id>.dev.marobotic.bubble` (a server setting: the team id
   depends on who signs); the counter is 0; the credential id equals `keyId`.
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
`device_not_trusted` → shows the message. A server that answers `bad_number` to a claim without a number is asked again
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
- App icon and final name.
- Bubble profile names of people who are not contacts show in notifications only; lists show the number.
- A photo opens by growing out of its bubble on iOS 18 and later; on 17 it slides up.
- Upload of very large files needs the app to stay open (no background `URLSession`).
- iOS has no Info.plist usage string for notifications; the first-run screen explains before the system prompt.
- `Thread` is called `ChatThread` (Foundation has a `Thread`); the settings protocol is `AppSettings`.
