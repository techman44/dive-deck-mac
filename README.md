# Dive Deck for Mac

Dive Deck is an independent, open-source Mac assistant inspired by [OpenAI’s Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac). Give it a task by voice or text, watch it work across apps and correct a step as it goes. You choose the model, including one running on your Mac.

**[Download Dive Deck 0.3.0 for Mac (.dmg)](https://github.com/techman44/dive-deck-mac/releases/download/v0.3.0/DiveDeck-0.3.0-universal.dmg)** · macOS 14+ · Apple silicon and Intel · [Release notes and checksum](https://github.com/techman44/dive-deck-mac/releases/tag/v0.3.0)

[![macOS checks](https://github.com/techman44/dive-deck-mac/actions/workflows/mac.yml/badge.svg)](https://github.com/techman44/dive-deck-mac/actions/workflows/mac.yml)
[![License MIT](https://img.shields.io/badge/license-MIT-64e6ba.svg)](LICENSE)

> Open Forecast Reader and read the temperature, conditions and wind speed in its Today window. Write all three in the blank note in Practice Notebook. Then circle the temperature in the note.

[![Dive Deck copying a sample forecast into a second app and circling the temperature](docs/media/demo.gif)](https://raw.githubusercontent.com/techman44/dive-deck-mac/main/docs/media/demo.mp4)

**[Watch the full-resolution demo](https://raw.githubusercontent.com/techman44/dive-deck-mac/main/docs/media/demo.mp4)** · [Full screenshot](docs/media/task.png) · [Gallery](docs/GALLERY.md) · [Configuration](mac/README.md) · [Privacy](SECURITY.md)

The recording uses two sample Mac apps included in this repo. The weather values are fictional. The video is cropped to the demo windows and Dive Deck overlays. There is no audio.

## Install and set up

Open the [disk image](https://github.com/techman44/dive-deck-mac/releases/download/v0.3.0/DiveDeck-0.3.0-universal.dmg), drag **Dive Deck** into **Applications**, eject the disk image and open the app from Applications. The download is signed and notarized. You’ll need access to a model for AI tasks.

1. Click the mint double chevrons in the menu bar and open **Live tuning**. Choose a **Task model** and configure [your provider](mac/README.md#choose-a-task-model).
2. Enable **Accessibility** for Dive Deck to read and operate Mac controls. Allow **Screen Recording** for visual tasks. Microphone and Speech Recognition are needed for voice input.
3. Choose **Act** beside **Mac tasks** in Live tuning and leave **Use model** on. Check that the button reads **Run task**. Press **Control–Space** to type, or speak while the microphone is on. No wake phrase is required.

**Stay nearby while Act is enabled.** Actions run automatically. Speech from another person or a speaker can start a task. Screen preview and the microphone start with permission by default. The menu’s gear changes those defaults. Repeated video sharing and spoken replies start off. An individual task can still send a window image and visible text to your chosen model. [Review the data flows](SECURITY.md) before using real accounts or documents.

<details>
<summary>Build from source or try the sample apps</summary>

Use a current Swift toolchain from Xcode or Command Line Tools. Development and testing take place on Apple silicon.

```sh
git clone https://github.com/techman44/dive-deck-mac.git
cd dive-deck-mac
"./mac/Launch Dive Deck.command"
```

Already installed the DMG? Skip the launch command. Run `./mac/demo.sh` from this repo to open a forecast and an empty, temporary notebook. Submit the quoted request above in Dive Deck. The forecast is drawn as an image, so use a vision-capable model.

</details>

## Follow a task

<table>
<tr><td width="43%" valign="top"><img src="docs/media/menu.png" alt="Menu bar controls with Act selected" width="345"></td>
<td valign="top"><img src="docs/media/checklist.png" alt="Task checklist showing two verified steps, one in progress and one pending" width="390"></td></tr>
</table>

- **Watch** reports local information. **Guide** can point out a control. **Act** runs the model-driven workflow or local commands when the model is off.
- **Task checklist** shows what has been verified and what still needs work. Click the step in the floating panel or the checklist in Live tuning. A button press by itself proves only that input was sent.
- **Timed pauses** let you ask for a delay between steps. Try “Write the note, wait six seconds, then circle the temperature.” The Mac measures the wait and stays ready for corrections.
- **Keep talking** or press **Control–Space** while Dive Deck works. Change one step, such as “Use the other window instead”, or add a follow-up, such as “Then write a summary”. Dive Deck keeps the rest of the checklist. If you change the wording just after it types, it can revise its own unchanged draft during that task. It cannot recall a submission or undo a click.
- **Revise a live checklist** by saying “Skip step three, check the other window first, then finish the rest.” Dive Deck can interrupt a slow model call, insert or remove steps and change their order. Open **Task redirected** in the live log to compare the two plans.
- **Action pointer** moves to a control before an interaction and pulses on dispatch. The gear menu can turn it off. When the target changes during pointer travel, Dive Deck checks the new state before acting.
- **Live log → Transcript** shows numbered phrases with start and end times. Click a trace number to see what Dive Deck did with those words. Click any event for its details.
- **Mute** stops listening while work continues. Say “stop” or click **Cancel task** to cancel the current task and queued requests. **Stop all** ends the session.
- **Keep going** can resume an interrupted task during the same session. The app can carry recent context across voice and typed requests. **Forget conversation** clears it.
- **[Task memory](mac/README.md#find-an-earlier-task)** lets you look up the exact wording, corrections and checklist for a past task. Press **⌘Y** to search or choose which task to use next. History lasts until quit by default. Longer retention is encrypted on this Mac.

[![Task memory with a spoken correction to the third step of a verified task](docs/media/memory.png)](docs/media/memory.png)

## Connect a model

Choose **OpenAI-compatible** for a server on this Mac or a remote endpoint. Enter the base URL, such as `http://localhost:8000/v1`, and the model ID your server provides. Qwen is one example. Dive Deck also supports eligible ChatGPT accounts, OpenAI API keys and Anthropic API keys.

The optional **Jev** decision model advises on recovery. It can use your task server, a TypeSafe key or a separate gateway.

![Live tuning with provider selection and the optional decision model](docs/media/tuning.png)

## What to expect

Dive Deck is experimental. It uses macOS Accessibility, window snapshots, OCR and a bounded set of desktop actions. It can switch apps, inspect menus, follow routine prompts, enter text into supported empty fields and highlight a result. Apps with custom controls, changing windows or poor accessibility support can still need your help. Protected prompts and ambiguous actions can stop a task. A model can make mistakes even after an outcome check.

[Developer guide](CONTRIBUTING.md) · [Nine desktop scenarios](docs/DESKTOP-SCENARIOS.md) · [Security reporting](SECURITY.md#report-a-problem)

## License

[MIT](LICENSE). Use, modify and share Dive Deck, including in commercial projects. Keep the copyright and license notice with copies or substantial portions. Model providers have their own terms.

Dive Deck is developed independently and has no affiliation with OpenAI.
