import Foundation
#if os(macOS)
import AppKit
#endif

/// One thing someone in the meeting agreed to do (plan-080).
public struct MeetingActionItem: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    /// What has to be done, as an imperative sentence.
    public let title: String
    /// Who took it on, as the transcript names them ("You", "Speaker 2", a
    /// name); nil when nobody did.
    public let owner: String?
    /// When it is due, as said in the meeting ("Friday", "end of month");
    /// nil when no date was said.
    public let due: String?
    /// What the transcript says about it: the context someone acting on it
    /// needs (names, numbers, files, decisions).
    public let details: String
    /// Where it was said, `[00:12:34]`; nil when the model gave none.
    public let at: String?

    public init(id: Int, title: String, owner: String?, due: String?, details: String, at: String?) {
        self.id = id
        self.title = title
        self.owner = owner
        self.due = due
        self.details = details
        self.at = at
    }
}

/// Finds the action items of a meeting with the LLM of Settings → LLM, and
/// keeps them next to the transcript (`action-items.json`).
public enum MeetingActionItems {
    /// The file in the meeting folder that holds the items found last.
    public static let fileName = "action-items.json"
    /// The folder in the meeting folder for what Claude is started with.
    public static let claudeFolderName = "action-items"
    /// The longest transcript sent: its end is kept (the last part of a
    /// meeting is where the next steps are usually agreed).
    public static let maxTranscriptCharacters = 200_000

    public static let systemPrompt = """
    You read the transcript of a meeting and list its action items: the concrete things someone agreed, was asked, or offered to do after the meeting.
    Lines look like "[hh:mm:ss] Speaker: text". "You" is the person who recorded the meeting; "Speaker N" are the people on the call. The meeting may be in Greek or English or mix them; write the items in English.
    Leave out: things already done during the meeting, vague wishes nobody took on, and small talk. Merge repeats of the same item.
    For each item give:
    - "title": what has to be done, an imperative sentence of at most 15 words.
    - "owner": who took it on, as the transcript names them ("You", "Speaker 2", or a name said in the meeting); null if nobody did.
    - "due": when it is due, as said ("Friday", "before the release"); null if no time was said.
    - "details": everything in the transcript that someone doing the task without having heard the meeting needs: names, numbers, systems, files, links, decisions, constraints. 1 to 5 sentences.
    - "at": the timestamp of the line where it was agreed, "[hh:mm:ss]"; null if unclear.
    Answer with JSON only, no prose and no code fence: {"items":[{"title":"…","owner":…,"due":…,"details":"…","at":…}]}. When there are none: {"items":[]}.
    """

    /// The request for `transcript` (lines as `MeetingTranscriptFormat.englishLine`).
    public static func request(transcript: String, meetingName: String) -> String {
        var text = transcript
        var note = ""
        if text.count > maxTranscriptCharacters {
            text = String(text.suffix(maxTranscriptCharacters))
            if let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            note = "(The beginning of the meeting is left out: the transcript is long.)\n"
        }
        let name = meetingName.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        Meeting: \(name.isEmpty ? "(no name)" : name)
        \(note)Transcript:
        \(text)
        """
    }

    /// The items in the model's answer. Tolerates a code fence and text
    /// around the JSON object; numbers the items from 1.
    public static func parse(_ answer: String) throws -> [MeetingActionItem] {
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end else {
            throw UntypeError.invalidConfiguration("The model's answer has no JSON object (\(answer.count) characters)")
        }
        struct Answer: Decodable {
            struct Item: Decodable {
                let title: String?
                let owner: String?
                let due: String?
                let details: String?
                let at: String?
            }
            let items: [Item]
        }
        let decoded: Answer
        do {
            decoded = try JSONDecoder().decode(Answer.self, from: Data(answer[start...end].utf8))
        } catch {
            throw UntypeError.invalidConfiguration("The model's answer is not the expected JSON: \(error.localizedDescription)")
        }
        func clean(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty || trimmed.lowercased() == "null" ? nil : trimmed
        }
        var items: [MeetingActionItem] = []
        for item in decoded.items {
            guard let title = clean(item.title) else {
                continue
            }
            items.append(MeetingActionItem(
                id: items.count + 1,
                title: title,
                owner: clean(item.owner),
                due: clean(item.due),
                details: clean(item.details) ?? "",
                at: clean(item.at)
            ))
        }
        return items
    }

    /// Asks `model` (built with `systemPrompt`) for the items of `transcript`.
    public static func extract(transcript: String, meetingName: String, model: TextRefining) async throws -> [MeetingActionItem] {
        try parse(try await model.refine(request(transcript: transcript, meetingName: meetingName)))
    }

    public static func save(_ items: [MeetingActionItem], in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(items).write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    /// The items saved in `folder`; empty when there are none.
    public static func load(from folder: URL) -> [MeetingActionItem] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)) else {
            return []
        }
        return (try? JSONDecoder().decode([MeetingActionItem].self, from: data)) ?? []
    }
}

/// Starts Claude Code in a Terminal window on one action item (plan-080).
///
/// It writes the prompt and a `.command` script into
/// `<meeting>/action-items/` and opens the script: Terminal runs it in a new
/// window, in the meeting folder (so Claude can read the transcript and the
/// attachments), through the user's login shell (so `claude` is found as in
/// any terminal). The session is interactive: Claude asks before acting,
/// as it does in any terminal.
public enum ClaudeActionLauncher {
    /// The prompt Claude starts with.
    public static func prompt(for item: MeetingActionItem, meetingName: String, transcriptFiles: [String]) -> String {
        var lines = [
            "An action item came out of the meeting \"\(meetingName)\". Help me get it done.",
            "",
            "Action item: \(item.title)",
        ]
        if let owner = item.owner {
            lines.append("Owner: \(owner)")
        }
        if let due = item.due {
            lines.append("Due: \(due)")
        }
        if let at = item.at {
            lines.append("Agreed at: \(at) in the transcript")
        }
        if !item.details.isEmpty {
            lines.append("Context: \(item.details)")
        }
        lines.append("")
        if transcriptFiles.isEmpty {
            lines.append("You are in the meeting's folder; the transcript and the attachments are here.")
        } else {
            lines.append("You are in the meeting's folder. The transcript: \(transcriptFiles.joined(separator: ", ")); attachments are under attachments/.")
        }
        lines.append(contentsOf: [
            "",
            "First read what the transcript says around that point, then tell me in a few lines how you will do it, and do it.",
            "Ask me before anything that leaves this computer or cannot be undone (sending messages or email, pushing, creating tickets, deleting), and before working outside this folder.",
        ])
        return lines.joined(separator: "\n")
    }

    /// The `.command` script: into the meeting folder, then Claude with the
    /// prompt file.
    public static func script(folder: URL, promptFile: URL) -> String {
        """
        #!/bin/zsh -l
        # Written by untype (meeting action items, plan-080).
        cd \(shellQuoted(folder.path)) || exit 1
        if ! command -v claude >/dev/null 2>&1; then
          echo "Claude Code (claude) is not on the PATH of your login shell."
          echo "Install it: https://docs.claude.com/en/docs/claude-code"
          read -k 1 "?Press a key to close."
          exit 1
        fi
        exec claude "$(cat \(shellQuoted(promptFile.path)))"

        """
    }

    /// `value` as one word for zsh, in single quotes.
    public static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The transcript files of the meeting folder, by name.
    public static func transcriptFiles(in folder: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(MeetingFileNames.mainTranscriptSuffix) || $0.hasSuffix(".segments.jsonl") }.sorted()
    }

    /// Writes the prompt and the script for `item`; returns the script.
    @discardableResult
    public static func prepare(_ item: MeetingActionItem, meetingName: String, folder: URL) throws -> URL {
        let directory = folder.appendingPathComponent(MeetingActionItems.claudeFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let promptFile = directory.appendingPathComponent("item-\(item.id).prompt.md")
        let scriptFile = directory.appendingPathComponent("item-\(item.id).command")
        let text = prompt(for: item, meetingName: meetingName, transcriptFiles: transcriptFiles(in: folder))
        try text.write(to: promptFile, atomically: true, encoding: .utf8)
        try script(folder: folder, promptFile: promptFile).write(to: scriptFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)
        return scriptFile
    }

    #if os(macOS)
    /// Prepares `item` and opens it in a new Terminal window.
    @MainActor
    public static func launch(_ item: MeetingActionItem, meetingName: String, folder: URL) throws {
        let scriptFile = try prepare(item, meetingName: meetingName, folder: folder)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw UntypeError.invalidConfiguration("Terminal was not found")
        }
        NSWorkspace.shared.open([scriptFile], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
    #endif
}
