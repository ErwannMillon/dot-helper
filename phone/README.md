# Dot Phone

The iPhone version of Dot Helper. Hold the Action Button, talk, hold it again. The note goes to your OpenAI Dot and the answer appears in the Dynamic Island, while you stay in the app you were using.

> **This is an experiment I use on my own phone, not a finished app.** You build and install it yourself with Xcode. It has a lot of test settings, and it talks to a private ChatGPT API that can change or stop working at any time.

| Gesture | What happens |
| --- | --- |
| Hold the Action Button | Start a note. Hold it again to stop and send. |
| Double-tap the back of the phone | Add a screenshot to the note you are recording. |
| Long-press the island while recording | Show **Cancel** and **Send**. |
| Tap a choice on the answer | Send it to Dot as your reply. |
| Tap the card anywhere else | Open the conversation in the ChatGPT app. |

It runs on its own. There is no server, and it does not need the Mac app once it is installed.

## What you need

- An iPhone with an Action Button, on iOS 26 or later. I have only used it on an iPhone 16 Pro with iOS 27.
- Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An Apple developer team. A free one works, but the app stops opening after 7 days and has to be installed again.
- A ChatGPT account with a primary Dot, and the ChatGPT app on the phone
- An OpenAI API key, used only to transcribe your notes. OpenAI bills you for that separately.

## Build and install

Run these from this folder.

1. Set your Apple team and a bundle ID of your own:

   ```bash
   cp signing.env.example signing.env
   ```

   Then edit `signing.env`. It is ignored by git.

2. Connect and unlock the iPhone, then build and install:

   ```bash
   ./build.sh release
   ```

   ```bash
   ./build.sh install release
   ```

If more than one iPhone is available, set `DEVICE=<udid>`. `xcrun devicectl list devices` shows the IDs.

## Set up the phone

1. Paste [dot-instructions.md](../dot-instructions.md) into Dot's custom instructions in the ChatGPT settings, if you haven't already.
2. Open Dot Phone and tap the gear. Under **Status**, tap **Allow the microphone** and check that Live Activities are on.
3. Under **Account**, tap **Sign in with ChatGPT** and follow the steps. If device-code sign-in is not enabled, turn it on in ChatGPT's security settings. Then paste your OpenAI API key and tap **Save key**. Without both, notes get a fake answer and nothing is sent.
4. In the iPhone's Settings → Action Button, swipe to **Controls** and choose **Dot Note**.
5. Set **Note → Screenshot** in Dot Phone to **On demand**, then add the double tap below.

### Double tap for a screenshot

In the Shortcuts app, make a new shortcut called **Dot Screenshot** with these actions:

1. **Dot Screenshot Wanted**
2. **If**: choose the **Dot Screenshot Wanted** result, then **has any value**
3. **Take Screenshot**, inside the If
4. **Attach Screenshot to Dot Note**, inside the If. Set **Screenshot** to the Take Screenshot result, and **Note** to the Dot Screenshot Wanted result.
5. **End If**. Delete the **Otherwise** branch.

Turn off **Show When Run** wherever it is offered. Run the shortcut once to clear any first-use prompt. Then choose it in Settings → Accessibility → Touch → Back Tap → Double Tap. It does nothing when you are not recording.

### A screenshot with every note

To take a screenshot at the start of each note instead, make a second shortcut called **Dot Note + Screenshot**. Use the same steps, with **Toggle Dot Note** in place of **Dot Screenshot Wanted**. Put that shortcut on the Action Button, and set **Note → Screenshot** to **Every note**.

Do not use the ready-made **Dot Toggle Only** shortcut for this. It never takes a screenshot.

### Generating the shortcuts

[generate.py](Shortcut/generate.py) can make both shortcut files for you to AirDrop. They contain your team and bundle ID, so they are not included here. It needs a Debug build first:

```bash
./build.sh build
```

```bash
python3 Shortcut/generate.py --sign
```

## Waiting for the answer

iOS usually lets the app run for only about 30 seconds after you stop recording. If Dot takes longer, the card goes stale and offers **Check reply**. The app's settings, under **Waiting for Dot**, have other ways to wait:

| Mode | How it keeps going | What to expect |
| --- | --- | --- |
| Just wait (a, b) | It doesn't. | About 30 seconds. |
| Keep the microphone open (c) | The microphone stays on and the sound is discarded. | The most reliable. The orange dot stays on. |
| Background location (d) | Coarse location updates. No position is stored. | Experimental. Needs Always location access. |
| Silent audio (e) | Plays silence. | Experimental. |
| Wake by notifications (f) | The app sends itself silent notifications for up to an hour. | Experimental. Needs the automation below. |

### Setting up wake by notifications

1. In Dot Phone, under **Experiments → Fake answers and old tests**, tap **Ask for notification permission (f)**.
2. In the iPhone's Settings → Apps → Dot Phone → Notifications, leave only **Notification Center** on, and turn sounds off.
3. In Shortcuts → Automation, add **When I receive a notification** for **Dot Phone**, with the title **DotWake**. Set it to run immediately, and allow it to run when the phone is locked.
4. Make **Check Dot Replies** its only action.

## Privacy

- Your ChatGPT sign-in and OpenAI key are kept in the iPhone's Keychain, on this device only.
- The recording goes to OpenAI for transcription. The text and screenshot go to your own Dot and become part of its history.
- The last five recordings and screenshots stay in the app's folder, along with a log. **The log contains what you said and the choices you tapped.** You can see all of it in the Files app. Read the log before you share it.
- The last 20 notes and answers are kept on the phone. **Settings → Status → Clear the note history** removes them.

## Known limits

- A plain tap on the small island always opens an app. iOS does not allow anything else. By default Dot Phone passes you on to ChatGPT.
- Buttons on the card do not work while the phone is locked.
- iOS can stop the app at any time. A note that was not sent is saved and tried again on your next note.

## Development

| Command | What it does |
| --- | --- |
| `./build.sh check` | Compiles without signing. |
| `./build.sh build` | Makes a signed Debug build. |
| `./build.sh release` | Makes a signed Release build. |
| `./build.sh install` | Installs the Debug build. Add `release` for the Release one. |
| `./build.sh log` | Copies the app's log off the phone and prints it. |
| `./build.sh ps` | Shows whether the app is running on the phone. |

The Xcode project is generated from [project.yml](project.yml) on every build, so change that file instead of the project.

| Path | Contents |
| --- | --- |
| `App/` | Recording, transcription, sign-in, sending, settings and the home screen |
| `LiveActivity/` | The Dynamic Island and Lock Screen cards, and the Dot Note control |
| `Shared/` | What both of those use |
| `Shortcut/` | The shortcut generator |
