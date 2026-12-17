# OpenSpeak

Hold **fn** anywhere on macOS, speak, and let go: the text is typed wherever your cursor is (text fields, editors, terminals, browsers).

<p align="center"><img src="docs/dictation.png" width="520" alt="The dictation pill: live waveform with words appearing as you speak"></p>

<p align="center"><img src="docs/ask-claude.png" width="520" alt="Asking Claude: a spoken question and the streamed answer in the reply card"></p>

A small pill at the bottom of the screen shows what's happening:

| Pill | Meaning |
| --- | --- |
| still, dim bars | fn is down, mic is starting. Wait. |
| bars bounce once, then move | mic is live. Talk. Your words show up next to the waveform. |
| words dim | you let go; the final text is being inserted |
| yellow ! | something needs attention (usually a permission) |

**Settings…** in the menu bar menu (⌘,) can move the island to the top center or any corner; it grows away from the edges it's placed against.

With Bluetooth headphones (AirPods, …) the mic switches them into call mode, which plays louder at the same volume. OpenSpeak notices the switch and sets the call volume to a fraction of what you were listening at (70% by default; **Volume while the mic is on** in Settings). Your normal volume isn't touched, and macOS remembers the call volume, so after the first time there's no jump at all. A double press keeps the mic open between its two presses, since restarting it while AirPods are still switching leaves it silent.

Pressing another key while holding fn (fn+arrow, fn+F-keys, etc.) cancels dictation, so fn shortcuts still work. A tap shorter than 0.3 s with no speech is ignored.

## Ask Claude or Muse

Tap **fn**, then press and hold it again within 0.4 s: what you say goes to an AI provider instead of being typed. When you let go, the island opens into a card with your question and the answer streaming in. There are two providers, each with its own color:

| Provider | Color | Runs |
| --- | --- | --- |
| Claude | orange | the `claude` CLI (Claude Code) |
| Muse | blue | Muse Ember 1.1 through the `opencode` CLI (`opencode/muse-ember-1.1-free`) |

- **Triple-press fn** to switch between them; the choice sticks (it's also in Settings, and the menu bar menu says which is selected). Everything else works the same for both: threads, follow-ups, reply cards, compaction. Each keeps its own threads, so they never see each other's conversations.
- If OpenCode Zen's endpoint fails, Muse asks again through OpenRouter (`openrouter/meta/muse-ember-1.1:free`) and stays on OpenRouter for the next 10 minutes before trying Zen again; the card says "Trying OpenRouter" while it switches. This needs `OPENROUTER_API_KEY`, in OpenSpeak's environment or set with `launchctl setenv`. If OpenRouter fails five times before answering, the card shows the error.
- **Double-click fn** (two quick taps) to open a prompt that stays open. It listens hands-free, or **start typing** and the mic turns off, so speech and typing never mix (words already heard stay, to edit). **Return** (or fn) sends it, **Escape** closes it; Backspace, ⌥Backspace, ⌘Backspace and ⌘V work. While it's open, keys go to the prompt, not the app you're in. It closes by itself after 12 s with nothing said or typed.
- Both run headless in `~/workspace` with permissions bypassed (`--permission-mode bypassPermissions` for Claude, `--auto` for OpenCode), so they can write and edit files and run commands anywhere you can, without asking. They're told to ask instead of acting when a request that would change things looks misheard.
- **Settings…** in the menu bar menu (⌘,) chooses how prompts are grouped into threads, for both providers: always continue one thread (kept across restarts), continue only if the last exchange was within 10 minutes (the default), or start a new thread every time. It also has a button per provider to start a fresh thread. A second setting, **Reply card**, chooses what a double press shows: the waveform pill, or the selected provider's last reply card (only if it answered in the last 10 minutes, or always, which needs threads that always continue) so you can read it while you answer. It only affects what's on screen, and is unavailable while every prompt starts a new thread. Threads are ordinary sessions: `claude --resume` or `opencode` from `~/workspace` lists them.
- With threads that always continue, a thread whose context passes 256k tokens is compacted once you've been quiet for 20 minutes, never in the middle of a back-and-forth (Claude with `/compact`; Muse through OpenCode's local server, started for a moment). That's still inside the hour the provider keeps the thread in its prompt cache, so the summary is cheap and your next prompt starts from it instead of the whole history. Asking something while it's compacting stops the compaction (the thread is left as it was) and it's retried after the next quiet spell. If the cache has already gone cold (the Mac slept, say), it's skipped. Both numbers can be changed: `defaults write com.samiareski.openspeak claudeCompactAbove -int 200000` and `… claudeCompactIdleSeconds -float 900`.
- A quick tap of fn opens macOS's emoji picker by default. To stop that, set System Settings › Keyboard › "Press 🌐 key to" to "Do Nothing".
- To answer while a card is open, double-press again (hold to speak, or double-click to speak or type). The card stays put: its top line shows a small waveform and your words, so questions in the answer stay readable. When you send, the old answer dims until the new one streams in. Switching provider over a card swaps it for the pill, since that card belongs to the other provider's thread.
- Hover over the card to scroll it and keep it open. Click it, or tap fn, to dismiss it (a tap closes it after a 0.4 s pause, in case a second press follows). Otherwise it folds away by itself after enough time to read it.
- Dismissing the card doesn't stop the reply: it keeps working in the background, and the card comes back by itself when the answer is done (unless the island is busy with something else). Double-press fn while it's still working to bring back its live card and listen for a follow-up; a follow-up sent before it finishes interrupts it. Claude and Muse can each be working on a reply at the same time.

## Build & install

No Xcode? Install the latest prebuilt app (macOS 26+) with one line:

```sh
curl -fsSL https://raw.githubusercontent.com/efsmert/openspeak/master/scripts/install-remote.sh | bash
```

To build it yourself:

Requires macOS 26+ and Xcode (or Xcode-beta) in /Applications. SpeechAnalyzer needs the macOS 26+ SDK, which the standalone Command Line Tools don't have. The build script points `DEVELOPER_DIR` at Xcode by itself; `xcode-select` is left alone.

```bash
make install    # build, copy to ~/Applications, start it and keep it running
make run        # build and launch the dev copy from ./build (pauses the agent)
make uninstall  # stop it and remove the app + LaunchAgent
make            # just build build/OpenSpeak.app
```

`make install` also loads a LaunchAgent (`~/Library/LaunchAgents/com.samiareski.openspeak.plist`). It starts OpenSpeak at login and relaunches it within a few seconds if it crashes or is killed. Choosing **Quit** from the menu exits cleanly and keeps it closed until the next login (or `make install`). Logs go to `~/Library/Logs/OpenSpeak.log`.

The build is signed with your "Apple Development" certificate when one is in the keychain (override with `SIGN_IDENTITY=...`). A stable signature means macOS remembers the permissions across rebuilds.

On first launch, allow **Microphone**, **Speech Recognition**, and **Accessibility** (System Settings → Privacy & Security). The menu bar icon (waveform) shows a badge and "Allow …" items until all three are granted.

## How it works

- `FnKeyMonitor`: Quartz event tap for fn. It swallows the fn event so macOS doesn't also open the emoji picker or switch input source. If that still happens, set System Settings → Keyboard → "Press 🌐 key to" → **Do Nothing**.
- `AudioCapture`: AVAudioEngine runs only while fn is held, so the mic indicator is otherwise off. The pill turns red on the first real audio buffer.
- `Transcription`: Apple's `SpeechAnalyzer` + `SpeechTranscriber`, fully on-device, with live (volatile) results while you talk. The language model downloads automatically the first time (progress shows in the menu). A pre-warmed analyzer is kept ready so fn doesn't wait on model loading.
- `SpeechSession`: fallback to the older `SFSpeechRecognizer`, used while the model downloads or for languages SpeechTranscriber doesn't support.
- Language follows the system locale; override with `defaults write com.samiareski.openspeak localeIdentifier en-US`. The menu shows which engine is active.
- `TextInserter`: pastes with ⌘V, then restores your previous clipboard.
- `HUD`: non-activating, click-through panel, so focus never leaves the app you're typing in.

`OpenSpeak --hud-demo` plays the pill through its states with fake audio, for design work; `--hud-demo-claude` plays a prompt exchange (add `--muse` for Muse's colors, `--long` for a reply that overflows the card).

## Possible next steps

- Language picker in the menu, option to prefer the built-in mic over Bluetooth headsets.
