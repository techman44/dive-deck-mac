# Set up Dive Deck

[Overview](../README.md) · [Screenshots](../docs/GALLERY.md) · [Security and data handling](../SECURITY.md)

## Install Dive Deck

On macOS 14 or later, [download the universal DMG](https://github.com/techman44/dive-deck-mac/releases/download/v0.3.0/DiveDeck-0.3.0-universal.dmg) for Apple silicon and Intel. Open it and drag **Dive Deck** to **Applications**. Eject the disk image and open Dive Deck from Applications. You can use this copy without Xcode.

To check the download, save `SHA256SUMS.txt` from the [same release](https://github.com/techman44/dive-deck-mac/releases/tag/v0.3.0) in the folder with the DMG. In Terminal, change to that folder and run `shasum -a 256 -c SHA256SUMS.txt`. The DMG should report `OK`.

If you used a development build, quit that copy first. macOS may ask you to grant permissions again when the app’s signing identity changes.

Click the mint double chevrons in the menu bar. **Live tuning** also opens at launch and with **⌘,** in Dive Deck. Closing the window keeps the menu and session running. **⌘L** opens Live log. Use **Quit** to exit.

### Optional source build

On a Mac running macOS 14 or later, install a current Xcode or Command Line Tools with Swift. If `xcrun --find swift` fails, run `xcode-select --install` and finish the installer. From the repository root run `"./mac/Launch Dive Deck.command"`. You can also open that command in Finder. It builds the Swift package in release mode, signs a local app and opens `mac/.build/DiveDeck.app`. Keep using that same copy.

## Choose a task model

In **Live tuning → Task model**, choose a provider. A model that follows structured instructions and understands screenshots works best. Model availability, quotas and cost depend on the provider. A task often makes several requests.

| Choice | Configuration | Suggested starting point |
| --- | --- | --- |
| OpenAI-compatible | Start your own server or use an existing one. Enter `http://localhost:8000/v1` or a remote base like `https://models.example/v1`. Enter a key only if required. Click **List models** or enter the served ID. | A fast model with vision and structured output, such as [Qwen/Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B) if your server supports it |
| ChatGPT plan | Click **Continue with ChatGPT**, check the browser address and consent screen, then choose an available model. | A lightweight model from the account list |
| OpenAI API key | Use an OpenAI API key. API usage is billed separately from ChatGPT. | [gpt-6-luna](https://developers.openai.com/api/docs/models/gpt-6-luna) |
| Anthropic API key | Use an Anthropic Console key. Dive Deck calls the [Messages API](https://platform.claude.com/docs/en/api/messages/create). | [claude-haiku-5-5](https://platform.claude.com/docs/en/models/overview) |

No model weights or inference server are bundled. The example `.example` domain is a placeholder. On a compatible server, the base path normally ends in `/v1`. Dive Deck uses `/models` and `/chat/completions` below it. **Qwen fast planning** requests short structured steps with thinking disabled on supporting servers. It can be enabled for a custom Qwen alias. Turn it off if your server rejects those options.

Enter keys only in secure fields. The key icon can import one UTF-8 task key from a file. The original file stays where you put it. Wait for **Saved in Keychain**. **Forget key** removes the stored credential for the current endpoint. Switching provider or URL does not delete other credentials. Use HTTPS for remote servers.

### ChatGPT accounts

Eligible users can authorize [ChatGPT plan usage for local open-source apps](https://developers.openai.com/siwc/token-sharing-open-source). Dive Deck opens a browser and receives the result on a temporary `127.0.0.1` callback. Keep the app running until the browser finishes. No developer secret is needed. Use the account menu to add another account, refresh models, sign in again or sign out. Plan limits and credit use apply. Review [ChatGPT usage](https://chatgpt.com/settings/usage).

A successful browser login is only part of the setup. Check that the app lists models and can finish a test request. Account eligibility or a blocked local callback can stop sign-in. The API key option remains available. Anthropic’s [third-party authentication policy](https://code.claude.com/docs/en/legal-and-compliance#usage-policy) calls for API credentials in this kind of app.

### Optional Jev recovery

Expand **Decision model · Jev** directly below Task model and switch it on. The task model still plans and performs the work. Jev can suggest waiting, inspecting or replanning after a problem.

| Connection | Endpoint and credential |
| --- | --- |
| Use task server | Available for OpenAI-compatible servers supporting `/decisions`. Reuses the task server key on that server. Default ID `typesafe/jev-latest`. |
| TypeSafe Jev | Uses [TypeSafe System One](https://docs.typesafe.ai/api/system-one) at `https://api.typesafe.ai/v1/systemone`. Enter your own **Jev API key**. Default ID `jev-latest`. |
| Separate gateway | Enter the compatible gateway’s HTTPS base including the version, for example `https://decisions.example/v1`, and a separate key if needed. The route is `/decisions`. |

Use your actual model alias if it differs. Click **Test decision**. The test sends a fictional blocked step and shows the route and latency. A successful test confirms the decision path only. **Forget Jev key** deletes the independent key for the selected endpoint. A missing or unreachable decision service leaves recovery to the task planner. For a fully local setup keep Jev off or use a local gateway.

## Mac permissions and controls

In **System Settings → Privacy & Security**, grant the installed copy of Dive Deck only what you use.

| Permission | Purpose |
| --- | --- |
| Accessibility | Inspect controls, focus fields and send supported actions. Use **Mac controls** in Live tuning to inspect the previous app locally. |
| Screen Recording or Screen & System Audio Recording | Local main-display preview and visual tasks. Window snapshots can reach the chosen model. Dive Deck does not request system audio for this preview. |
| Microphone and Speech Recognition | On-device transcription on supported Macs and languages. You can use typed tasks without either permission. |
| Local Network | May be requested when connecting to a server on your network. |

**Control–Space** focuses the task field. If macOS already uses it to change input sources, open Controls from the menu or use **⇧⌘D** in Dive Deck. The gear menu controls **Microphone at launch**, **Screen at launch**, **Show action pointer**, **Use model** and **Speak replies** where supported.

The mode menu beside **Mac tasks** controls both voice and typed requests. Choose **Act** and turn on **Use model** to run multi-step tasks. The button reads **Run task**. **Watch** and **Guide** offer local commands. For a first check, open the sample apps with `./mac/demo.sh`, use the [example request](../README.md), and check for 19°C, partly cloudy and 27 km/h in the new note. Keep the target window visible and avoid typing into it during the task. The notebook keeps its text only until you close the sample app.

Click the checklist in Live tuning or the step number in the floating panel. A filled check means Dive Deck found supporting evidence. A clock means the result still needs checking. The log records the reason for a retry or stop. A model’s assessment can be wrong, especially for visually similar states.

**Mute** keeps the listening bar available for unmute. To cancel work, click **Cancel** or say “stop” while listening. Use **Stop all** on the floating panel or **Stop session** in the menu to stop the inputs and task. The temporary action pointer and highlight clear automatically. Repeated screen descriptions require a compatible video model and a separate opt-in. Spoken replies default off and require a compatible speech route.

## Talk while a task is running

In **Act** with **Use model** on, leave the microphone on. Speak normally and pause for about two seconds between requests. You can also click **Finish** to end a phrase. There is no wake phrase. To type an update, press **Control–Space**, enter your correction and press Return. Press Esc to leave the draft and continue without sending it. If the correction field is empty, a spoken correction lets the task continue. If you have already typed something, Dive Deck keeps the text and waits for Return or Esc before its next action.

- To change the plan, try “Skip the upload, check the total first and keep the rest.” A correction can interrupt a slow model request, a screen read or a wait. Dive Deck sends the current checklist, step status, recent action types, retry counts and new instruction to the task model. It checks the proposed changes, keeps evidence for unchanged steps and inspects the current window again. Click **Task redirected** in **Live log** to compare the old and new lists.
- Use “skip this step” to remove one outcome or “stop” to cancel everything. A click or write that already reached an app cannot be recalled. If the model cannot interpret the edit, Dive Deck pauses before sending more input.
- If the target is wrong, try “No, use the other window.” When Dive Deck detects new words it can hold the next action, check the correction against the active request and plan again. An action already sent might still finish.
- If a draft has just appeared, try “Use a sentence instead of a list. Keep the rest the same.” During the same task Dive Deck can revise the text it entered in a blank document. It checks the same app, window, field and exact previous text. If you edited that text, it leaves your version alone. A retry after the task stops needs a fresh target.
- For a timed pause, say “After writing the note, wait six seconds, then circle the temperature.” Look for a separate wait step in the checklist. Dive Deck measures the interval on your Mac and shows **Time elapsed**. You can change the length or cancel during the countdown. Revising the draft starts a fresh wait after the new text, while a queued follow-up keeps the original timer. The timer supports explicit English durations up to 30 minutes. “Wait for me” pauses the task for your input.
- For a follow-up, try “Then write a report about what you found.” New tasks run in order. The model can mistake conversation for a command. Check the result and keep private conversations out of earshot.
- A plan can contain up to twelve milestones. Corrections retain unaffected steps and their evidence. If a prerequisite is blocked, later requests wait. Restore the missing window or handle the prompt and say “keep going” to retry. An unqualified “try now” after a blocked task restores its checklist, including where to pause and how many presses have already been sent. During a task with a “wait for me” instruction, Dive Deck checks the stopping point between button presses. Use **Discard** to remove waiting follow-ups.
- The action pointer shows the intended control before a click or text entry. Keyboard shortcuts and app launches may have no visible target. If the current window changes, the app checks it again before sending input. “Use the window behind” relies on a uniquely identifiable overlapping window.
- Open **Live log → Transcript** to see each phrase once. The latest recognition replaces earlier wording. Times are local and marked approximate if speech timing is unavailable. Click the trace number to see the decision and resulting actions. Use **Clear** to erase the in-memory log.
- Saying “stop” cancels the task and all queued speech. Muting discards unfinished speech and leaves submitted work in progress. Typing a new task while idle or playing an optional spoken reply pauses recognition temporarily. During a running task, you can speak while typing an update.

![A numbered transcript with two spoken follow-ups and a partial phrase](../docs/media/transcript.png)

## Find an earlier task

Open **Memory** in Live tuning, select **Task memory** under the menu bar gear, or press **⌘Y** when Dive Deck is active. The left column lists tasks for the current connection. Pick one to see the request, voice times, accepted corrections, checklist, earlier attempts and last response.

[![A voice correction to step three and a completed checklist](../docs/media/memory.png)](../docs/media/memory.png)

1. Choose **Keep tasks**. The default is **Until I quit**. Select **7 days**, **30 days** or **Until I delete it** to save new tasks in an encrypted database on this Mac. Earlier session-only conversations remain in RAM. The retention setting applies across connections.
2. Search **Related** for a topic, app, `blocked tasks`, `yesterday`, `last week` or a date such as `2026-07-02`. Dates refer to the last update in local time. Related search uses words and, when available, local English semantic models. **Exact phrase** matches a continuous phrase with case and accents ignored.
3. Try “What did we decide about the forecast yesterday?” **Recall related tasks** lets a relevant, limited excerpt go to your task model. To choose the source yourself, turn off that switch, select a task, click **Use for next request**, then say or type your question. The selected task is shown beside the request field. **Remove** cancels the selection.
4. For an interrupted task still in the current session, fix the issue and say “Keep going”. After a restart, select the earlier task and state what to finish, such as “Check the note again and finish the missing steps. Leave the existing text alone.” A saved checklist is historical context. Dive Deck must inspect the current app again. It will not reopen or replay a task on launch.

**Forget task** removes the selected record and clears working context. **Forget conversation** removes the active conversation, including turns older than the model’s recent window. **Erase all** covers every connection on this Mac. To remove local log entries, also use **Live log → Clear**. See [how task history is stored](../SECURITY.md#task-memory).

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Menu icon hidden | Open Dive Deck from Finder, then use **Controls** in Live tuning. A crowded menu bar or camera cutout can hide status items. |
| A permission is already checked | Quit other builds and reopen the same app. If the build identity changed, use the minus and plus controls for the affected entry to select the current app, then reopen it. A consistent signing identity helps across rebuilds. |
| The button says **Run locally** | Select **Act** in Live tuning or the menu bar, then turn on **Use model**. Wait for the active task to finish or cancel it before changing the mode. |
| No response to speech | Check the microphone switch and the receiving-audio indicator. Verify the selected input and on-device Dictation language. Use **Finish** to submit what was heard or edit an incomplete draft. |
| The task stopped | Open **Live log**, click the event, and select its trace. Restore the original window or handle a protected prompt, then say or type “keep going”. Check for a completed action before asking for another attempt. |
| A window image is unavailable | Bring the target forward and separate overlapping windows. Named controls may still work. The app does not broaden a failed window capture to a desktop screenshot. |
| The model list is empty | Check the API base, authorization, served model ID and HTTPS certificate. A compatible server may support chat without model discovery. |
| History appears empty | Check the connection, API key or signed-in account, then clear the search field. **Until I quit** leaves no new records on disk. A different key on the same server uses separate history. |
| Task memory is locked | Unlock the login Keychain and reopen the same signed app. A missing encryption key cannot recover old entries. If you want to discard them, **Erase all** works without reading their contents. |
| Provider settings are locked | Finish the active task and stop repeated screen descriptions before changing providers. |

For build scripts, tests and source layout see [Contributing](../CONTRIBUTING.md).
