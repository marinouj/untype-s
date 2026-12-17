#if os(macOS)
import AppKit
import SwiftUI

/// The action items of the meeting in the transcription window (plan-080):
/// what was found, whether a search runs, and what to tell the user. The
/// owner of the recorder does the work (`onFind`, `onLaunch`) and answers
/// with `finished` / `failed` / `noteLaunch`.
@MainActor
public final class MeetingActionItemsModel: ObservableObject {
    @Published public private(set) var items: [MeetingActionItem] = []
    @Published public private(set) var isFinding = false
    /// What the last action did, or why it failed.
    @Published public private(set) var note: String?
    /// Whether a search was made for this meeting (to tell "none found"
    /// from "not looked yet").
    @Published public private(set) var searched = false
    /// The items Claude was started on.
    @Published public private(set) var launched: Set<Int> = []
    /// Changes at every reset: a search started before it is out of date.
    public private(set) var generation = 0
    /// Asks the owner to find the items of the meeting.
    public var onFind: (() -> Void)?
    /// Asks the owner to start Claude on an item.
    public var onLaunch: ((MeetingActionItem) -> Void)?

    public init() {}

    public func find() {
        guard !isFinding else {
            return
        }
        isFinding = true
        note = nil
        onFind?()
    }

    public func launch(_ item: MeetingActionItem) {
        onLaunch?(item)
    }

    public func finished(_ found: [MeetingActionItem]) {
        items = found
        isFinding = false
        searched = true
        launched = []
        note = found.isEmpty ? "No action items in the transcript so far." : nil
    }

    public func failed(_ message: String) {
        isFinding = false
        note = message
    }

    public func noteLaunch(_ item: MeetingActionItem, error: String?) {
        if let error {
            note = error
        } else {
            launched.insert(item.id)
            note = "Claude started in a Terminal window on item \(item.id)."
        }
    }

    /// A new recording, or a meeting whose items were saved before.
    public func reset(to saved: [MeetingActionItem] = []) {
        generation += 1
        items = saved
        isFinding = false
        searched = !saved.isEmpty
        launched = []
        note = nil
    }
}

/// The sheet of the transcription window that lists the action items, each
/// with a button that starts Claude Code on it.
struct MeetingActionItemsView: View {
    @ObservedObject var model: MeetingActionItemsModel
    /// Whether there is a transcript to search.
    var hasTranscript: Bool
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Action items")
                    .font(.headline)
                if model.isFinding {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button {
                    model.find()
                } label: {
                    Label(model.searched ? "Find again" : "Find action items", systemImage: "wand.and.stars")
                }
                .disabled(model.isFinding || !hasTranscript)
                .help("Read the transcript so far with the model of Settings → LLM and list what people agreed to do")
                Button("Done", action: close)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if model.items.isEmpty {
                        Text(emptyText)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    }
                    ForEach(model.items) { item in
                        row(item)
                        Divider()
                    }
                }
                .padding(12)
            }
            if let note = model.note {
                Divider()
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 480)
    }

    private var emptyText: String {
        if model.isFinding {
            return "Reading the transcript…"
        }
        if !hasTranscript {
            return "Nothing transcribed yet."
        }
        return model.searched ? "No action items found." : "Find the action items of this meeting from its transcript."
    }

    private func row(_ item: MeetingActionItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .textSelection(.enabled)
                let facts = [item.owner, item.due.map { "due \($0)" }, item.at].compactMap { $0 }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !item.details.isEmpty {
                    Text(item.details)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button {
                model.launch(item)
            } label: {
                Label(model.launched.contains(item.id) ? "Again" : "Do with Claude",
                      systemImage: model.launched.contains(item.id) ? "arrow.clockwise" : "terminal")
            }
            .controlSize(.small)
            .help("Open a Terminal window with Claude Code in the meeting folder, started on this item. Claude reads the transcript, says how it will do it, and asks before anything that leaves the Mac.")
        }
    }
}
#endif
