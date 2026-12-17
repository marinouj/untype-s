import Foundation
import Testing
@testable import UntypeCore

private final class CannedModel: TextRefining {
    let answer: String
    private(set) var asked: [String] = []

    init(_ answer: String) {
        self.answer = answer
    }

    func refine(_ text: String) async throws -> String {
        asked.append(text)
        return answer
    }
}

private func scratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("untype-action-items-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private let item = MeetingActionItem(
    id: 2,
    title: "Send the reconciliation report to finance",
    owner: "You",
    due: "Friday",
    details: "Georgios needs the November figures; the file is recon-11.xlsx.",
    at: "[00:12:34]"
)

@Test func parsesTheItemsOfTheAnswer() throws {
    let items = try MeetingActionItems.parse("""
    {"items":[
      {"title":"Send the report","owner":"You","due":"Friday","details":"November figures.","at":"[00:12:34]"},
      {"title":"Book the room","owner":null,"due":null,"details":"","at":null}
    ]}
    """)
    #expect(items == [
        MeetingActionItem(id: 1, title: "Send the report", owner: "You", due: "Friday", details: "November figures.", at: "[00:12:34]"),
        MeetingActionItem(id: 2, title: "Book the room", owner: nil, due: nil, details: "", at: nil),
    ])
}

@Test func parsesAFencedAnswerAndSkipsItemsWithoutATitle() throws {
    let items = try MeetingActionItems.parse("""
    Here they are:
    ```json
    {"items":[{"title":"  ","details":"x"},{"title":"Fix the login bug","owner":"Speaker 2","due":"null"}]}
    ```
    """)
    #expect(items.count == 1)
    #expect(items[0].id == 1)
    #expect(items[0].title == "Fix the login bug")
    #expect(items[0].due == nil)
    #expect(items[0].details == "")
}

@Test func anEmptyListIsNoItems() throws {
    #expect(try MeetingActionItems.parse(#"{"items":[]}"#).isEmpty)
}

@Test func anAnswerWithoutJSONFailsWithoutRepeatingIt() {
    do {
        _ = try MeetingActionItems.parse("Secret plans for the merger.")
        Issue.record("expected an error")
    } catch {
        #expect(!error.localizedDescription.contains("merger"))
    }
}

@Test func extractSendsTheTranscriptAndTheName() async throws {
    let model = CannedModel(#"{"items":[{"title":"Call the vendor","details":"About the licence."}]}"#)
    let items = try await MeetingActionItems.extract(
        transcript: "[00:00:07] You: I'll call the vendor about the licence.",
        meetingName: "Licences · Maria",
        model: model
    )
    #expect(items.map(\.title) == ["Call the vendor"])
    #expect(model.asked.count == 1)
    #expect(model.asked[0].contains("Meeting: Licences · Maria"))
    #expect(model.asked[0].contains("[00:00:07] You: I'll call the vendor about the licence."))
}

@Test func aLongTranscriptKeepsItsEndFromALineStart() {
    let line = "[00:00:01] You: " + String(repeating: "a", count: 84) + "\n"
    let transcript = String(repeating: line, count: MeetingActionItems.maxTranscriptCharacters / line.count + 10) + "[01:00:00] You: the last line"
    let request = MeetingActionItems.request(transcript: transcript, meetingName: "")
    #expect(request.contains("(no name)"))
    #expect(request.contains("The beginning of the meeting is left out"))
    #expect(request.hasSuffix("[01:00:00] You: the last line"))
    let body = request.components(separatedBy: "Transcript:\n")[1]
    #expect(body.hasPrefix("[00:00:01] You: "))
    #expect(body.count <= MeetingActionItems.maxTranscriptCharacters)
}

@Test func itemsAreSavedAndLoadedInTheMeetingFolder() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(MeetingActionItems.load(from: folder).isEmpty)
    try MeetingActionItems.save([item], in: folder)
    #expect(MeetingActionItems.load(from: folder) == [item])
}

@Test func thePromptCarriesTheItemAndTheRules() {
    let prompt = ClaudeActionLauncher.prompt(for: item, meetingName: "Recon · Georgios", transcriptFiles: ["recording-2026-12-17-10-00.transcript.txt"])
    #expect(prompt.contains("meeting \"Recon · Georgios\""))
    #expect(prompt.contains("Action item: Send the reconciliation report to finance"))
    #expect(prompt.contains("Owner: You"))
    #expect(prompt.contains("Due: Friday"))
    #expect(prompt.contains("Agreed at: [00:12:34]"))
    #expect(prompt.contains("recon-11.xlsx"))
    #expect(prompt.contains("recording-2026-12-17-10-00.transcript.txt"))
    #expect(prompt.contains("Ask me before anything that leaves this computer"))
}

@Test func theScriptQuotesPathsForTheShell() {
    let folder = URL(fileURLWithPath: "/Users/me/Recordings/It's · \"done\" $(rm -rf ~)")
    let script = ClaudeActionLauncher.script(folder: folder, promptFile: folder.appendingPathComponent("action-items/item-1.prompt.md"))
    #expect(script.hasPrefix("#!/bin/zsh -l\n"))
    #expect(script.contains(#"cd '/Users/me/Recordings/It'\''s · "done" $(rm -rf ~)' || exit 1"#))
    #expect(script.contains(#"exec claude "$(cat '/Users/me/Recordings/It'\''s · "done" $(rm -rf ~)/action-items/item-1.prompt.md')""#))
}

@Test func prepareWritesAnExecutableScriptAndThePrompt() throws {
    let folder = try scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try "".write(to: folder.appendingPathComponent("recording-2026-12-17-10-00.transcript.txt"), atomically: true, encoding: .utf8)
    try "".write(to: folder.appendingPathComponent("recording-2026-12-17-10-00.mic.m4a"), atomically: true, encoding: .utf8)
    let script = try ClaudeActionLauncher.prepare(item, meetingName: "Recon", folder: folder)
    #expect(script.lastPathComponent == "item-2.command")
    #expect(script.deletingLastPathComponent().lastPathComponent == MeetingActionItems.claudeFolderName)
    #expect(FileManager.default.isExecutableFile(atPath: script.path))
    let prompt = try String(contentsOf: script.deletingLastPathComponent().appendingPathComponent("item-2.prompt.md"), encoding: .utf8)
    #expect(prompt.contains("recording-2026-12-17-10-00.transcript.txt"))
    #expect(!prompt.contains(".mic.m4a"))
}

#if os(macOS)
@MainActor
@Test func theModelAsksOnceAndShowsWhatWasFound() {
    let model = MeetingActionItemsModel()
    var finds = 0
    model.onFind = { finds += 1 }
    model.find()
    model.find()
    #expect(finds == 1)
    #expect(model.isFinding)
    model.finished([item])
    #expect(!model.isFinding)
    #expect(model.searched)
    #expect(model.items == [item])
    model.noteLaunch(item, error: nil)
    #expect(model.launched == [2])
    model.finished([])
    #expect(model.note == "No action items in the transcript so far.")
    #expect(model.launched.isEmpty)
    let before = model.generation
    model.reset()
    #expect(model.generation == before + 1)
    #expect(!model.searched)
    #expect(model.items.isEmpty)
}
#endif
