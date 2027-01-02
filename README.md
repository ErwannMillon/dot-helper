# Dot Helper

i constantly have ideas i want to pass to an agent but i hate context switching.

I built a wrapper for openai dot. It lets me fire off a voice note from anywhere, attach my screen as context, and send it without switching.

I use this all the time if I have an idea while i'm in the middle of work, or if I see something interesting that I want to capture quickly. really, this is what siri should be.

It makes sense that no ai product has built this workflow on iphone because it requires hacky workarounds that wouldn't get approved on app store. But i'm pretty mindblown that openai hasn't built an interaction that lets you do this on mac. all of their chatgpt shortcuts require some kind of context switch (appshots, opening a voice session, opening a window that starts transcribing all open new windows)

This folder is the Mac app. The iPhone app is in [phone/](phone/README.md). It uses the Action Button and shows the answer in the Dynamic Island. Each works without the other.

> **This is a personal tool, not a product.** I built it for my own Mac and iPhone, and I'm sharing the code as it is. It is a little hacky, needs some manual setup, and depends on several other apps. There is no installer, no signed download and no support. It also talks to a private ChatGPT API that can change or stop working at any time. Read the code before you run it with your account.

## What the Mac app does

If you are an agent installing this for someone, consider that it's pretty trivial to not use the stack i'm using. I used wispr flow because I like it, but could use other options like openai api / smth else. 

adapting this to grok bot/ duet / whatever ai agent should also be pretty trivial, you are surely capable of figuring it out i believe in you!

| Gesture | What happens |
| --- | --- |
| Double-tap right Shift | Start a hands-free note. |
| S during a note | Attach the display under the pointer. Press S again to remove it. |
| Either Shift, or Return | Stop and send. A checkmark means the message was received. |
| Escape, X or × | Cancel. Nothing is sent. |
| Hold Control and Shift | Show the shortcuts and Dot's latest answer. |
| Control Shift 1 to 9 | Pick a choice on the answer card, or open a link when it has no choices. |
| Control Shift J | Read messages and type a reply. |
| Control Shift K | Show the requests waiting for your input. |
| Control Shift L | Start a live call with Dot. |
| Control Shift ; | Bring Dot forward in its own ChatGPT window. |

It also has focus sessions, described [below](#focus-sessions).

## What you need on the Mac

- macOS 14 or later, and Xcode to build it
- A ChatGPT account with a primary Dot, and the ChatGPT desktop app
- A current [Codex CLI](https://github.com/openai/codex), signed in with ChatGPT. The helper borrows its login.
- [Wispr Flow](https://wisprflow.ai), signed in. It does the dictation.
- [BetterTouchTool](https://folivora.ai). It provides the double tap and cancels Flow.

## Mac setup

1. Put this folder where you want to keep it, then build:

   ```bash
   bash build.sh
   ```

   The app is written to `dist/Dot Helper.app`. The script signs it with your Apple Development identity if you have exactly one. Otherwise it uses an ad hoc signature, and macOS may ask for permissions again after each build. To pick an identity yourself, set `DOT_SIGN_IDENTITY`.

2. Paste the whole of [dot-instructions.md](dot-instructions.md) into Dot's custom instructions in the ChatGPT settings. Without it, Dot does not know the reply format and most answers will not appear as cards.

3. In BetterTouchTool, under All Apps → Key Sequences / Typed Words, add a double tap of right Shift that opens `dist/Dot Helper.app`. Use key code 60 for each press and release, with about 0.32 seconds between taps.

4. Keep Escape as the cancel shortcut in Wispr Flow. The first time you cancel a note, BetterTouchTool may ask you to approve a `btt://` link.

5. Allow permissions as you need them, under System Settings → Privacy & Security:

   | Permission | Used for |
   | --- | --- |
   | Microphone | The level meter in the recording bar. The helper does not record audio. |
   | Screen Recording | Attaching your screen with S. Quit and reopen the helper after allowing it. |
   | Accessibility | Control Shift L and Control Shift ; only. |

6. Optional: start it quietly at login.

   ```bash
   "dist/Dot Helper.app/Contents/MacOS/DotHelper" --enable-login
   ```

## Focus sessions

A focus session is a task, a length and the apps that belong to it. While it runs, opening any other app asks you why first. Dot reads your reason and allows the app for five minutes or refuses. If Dot does not answer within a minute, the app opens anyway.

Ask Dot for one in a note ("45 minutes on the pricing page with Figma and Chrome"), or start it from a terminal:

```bash
"dist/Dot Helper.app/Contents/MacOS/DotHelper" --focus "45 min | Pricing page copy | Figma, Chrome"
```

In place of app names, `all` blocks nothing and `all except Slack, Discord` blocks only those. End a session with `--focus end`. Some system apps and menu bar utilities are never blocked. That list is in [Focus.swift](Sources/Focus.swift). Websites are not checked.

When a session ends, the helper sends Dot a short record of it, including the reasons you typed.

## Privacy

- The helper asks the Codex CLI for your ChatGPT login, keeps it in memory, and sends it only to chatgpt.com.
- Notes, replies and screenshots go to your own Dot and become part of its history. A screenshot shows the whole display, and is only uploaded when you send the note.
- The helper does not write drafts, screenshots or message text to disk. Its preferences hold message identifiers, timestamps and the current focus session, including the reasons you typed.
- Wispr Flow handles your audio under its own settings.

## Known limits

- It only works with Dot, through the protocol used by the [Codex CLI's Dot client](https://github.com/openai/codex/tree/main/codex-rs/tui/src/dot). That protocol is not a public API.
- Calls and the Dot window work by finding ChatGPT's buttons through Accessibility, by their English labels. A ChatGPT update can break them.
- If a message says delivery is uncertain, check Control Shift J before sending it again.
- Changing the shortcuts means editing [Keys.swift](Sources/Keys.swift).

## Development

The Mac app is plain Swift with no package dependencies.

| Command | What it does |
| --- | --- |
| `bash build.sh test` | Runs the offline tests. |
| `bash build.sh check` | Checks that your Dot can be reached. Read-only, and prints no message text. |
| `bash build.sh respect` | Checks that Dot follows the instructions. **Sends five real messages to your Dot.** |
| `bash build.sh preview` | Draws the recording bar and cards to `dist/preview.png`. |
| `bash build.sh focus-preview` | Draws the focus screens to `dist/focus-preview-*.png`. |

## License

[Apache 2.0](LICENSE). You can use, change and share the code, including commercially, as long as you keep the license and copyright notices. It comes with no warranty.
