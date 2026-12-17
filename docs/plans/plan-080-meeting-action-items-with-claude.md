# Plan 080 - Meeting action items, each handed to Claude Code

Date: 2026-12-17. Status: implemented on macOS; unit-tested; not installed, not yet used in a recording.

## Request

User request: in the meeting recorder, a tool that finds the action items of the meeting, and for each one a button that starts Claude in a window to act on it. "Make all the assumptions necessary."

## Assumptions

- **"Claude" is Claude Code**, the CLI (`claude`), already installed and signed in on the Mac; it is found on the PATH of the user's login shell, as in any terminal. Nothing is installed by untype.
- **"A window" is a new Terminal window** running an interactive Claude Code session. The user watches it and can stop it; Claude asks before acting, as in any terminal. A headless run (`claude -p`) was ruled out: it would act unseen.
- **The session starts in the meeting folder**, so Claude can read the transcript and the attachments; the prompt tells it to ask before working outside that folder or doing anything that leaves the Mac or cannot be undone.
- **The items are found with the LLM of Settings → LLM** (the one Refine, Translate and Ask use, with Ask's timeout and output cap), not with the meeting assistant's agent: it is one call, needs no helper process, and works on every provider untype already supports. No new setting.
- **The transcript read is the one the transcription window holds** (both sides, as the Copy button gives it, `MeetingTranscriptFormat.englishLine`): it works during the recording and after it ends, until the next one. At most the last 200 000 characters are sent.
- The items are **saved** as `action-items.json` in the meeting folder; the prompt and script of each launch go to `action-items/item-N.prompt.md` and `item-N.command` (kept, so a session can be started again from Finder).

## What the user gets

- Transcription window → **Action items** (checklist button, next to Ask). The first time it opens for a meeting, it reads the transcript at once; **Find again** reads it again (the meeting goes on).
- Each item: what to do, owner, due date, the time it was said, the context from the transcript, and **Do with Claude**: a Terminal window opens with Claude Code started on that item.

## How

- `MeetingActionItems.swift`:
  - `MeetingActionItem` (Codable): id, title, owner, due, details, at.
  - `MeetingActionItems`: `systemPrompt` (JSON-only answer), `request(transcript:meetingName:)` (keeps the end of a long transcript, from a line start), `parse` (tolerates a code fence and prose around the object; drops items without a title; "null" strings → nil), `extract(transcript:meetingName:model:)` over any `TextRefining`, `save` / `load`.
  - `ClaudeActionLauncher`: `prompt(for:meetingName:transcriptFiles:)`, `script(folder:promptFile:)` (`#!/bin/zsh -l`; `cd` into the folder; a message if `claude` is missing; `exec claude "$(cat <prompt file>)"`, every path single-quoted for the shell, the prompt passed as one argument so its text is never run), `prepare` (writes both files, the script 0755), `launch` (opens the script with Terminal through `NSWorkspace`; no Apple Events permission needed).
- `MeetingActionItemsView.swift`: `MeetingActionItemsModel` (items, finding, note, launched; `onFind` / `onLaunch`) and the sheet `MeetingActionItemsView`.
- `TranscriptionWindow.swift`: the button and the sheet; `UntypeTranscriptionWindowController` takes the model.
- `NativeUntypeUILauncher.swift`: `UntypeUIModel.actionItems`, `findActionItems()` (the LLM from `meetingOptions().llm`, `LLMRefinerFactory.makeAsker` with the action-items prompt; events log counts and the provider, never text), `launchClaude(on:)`; the items are reset when a recording starts.
- Not touched: the recorder, push-to-talk, focused-input delivery, the assistant.

Also in this change: `MeetingRecorder.swift:1141` no longer compiles with Swift 6.3 (`ambiguous use of 'init(name:priority:operation:)'`, a `Task` created as the last expression of `MainActor.assumeIsolated`); its type is now written out. Same behaviour.

## Verified

- `swift build`; `swift test`: 570/570 (11 new in `MeetingActionItemsTests`: parsing, a fenced answer, no items, no JSON, the request, a long transcript, save/load, the prompt, shell quoting of a hostile folder name, the files written, the model's state).
- The generated script run by zsh with a stand-in `claude`, in a folder named `It's "done" $(touch PWNED)` and a prompt containing `$(…)`: it ran in that folder, `claude` got the prompt as one argument, nothing was executed.

## Not verified

- In the installed app: the button and sheet, a real LLM answer on a real meeting, Terminal opening the script (first use may ask to confirm opening a `.command` file), Claude Code starting with the prompt.
- Push-to-talk and `focused_input.ok=true` after installing (as after every install; nothing in their path changed).

## Limits

- macOS only. Needs Claude Code installed; Terminal only (not iTerm or others).
- The items are as good as the transcript and the model; nothing is checked against the calendar or the attendees.
- What Claude does is up to the session the user watches; untype does not follow it or mark items done.
- The transcript goes to the LLM provider of Settings → LLM, and the item's context to Claude.
