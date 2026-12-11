import SwiftUI
import CommittoCore

extension AppModel {
    func undo(steps: Int) {
        let label = steps == 1 ? "Undoing" : "Undoing \(steps) steps"
        perform(label, key: "undo", success: nil) { [weak self] r in
            let snap = try await r.undo(steps: steps)
            await MainActor.run {
                self?.ops.post(Notice(kind: .success, title: steps == 1 ? "Undid the last change to history" : "Went back \(steps) steps",
                    suggestion: "Changed your mind? Redo puts the branch and your changes back as they were.",
                    actions: [NoticeAction(title: "Redo") { [weak self] in
                        self?.perform("Redoing", key: "undo", success: "Redone") { try await $0.restore(snap) } }]))
            }
        }
    }
}

struct UndoHistoryMenu: View {
    @Environment(AppModel.self) var model
    @State private var steps: [UndoStep] = []

    var body: some View {
        Menu {
            if steps.isEmpty { Text("Nothing to undo") }
            ForEach(steps.prefix(15)) { s in
                Button { model.undo(steps: s.index + 1) } label: {
                    Text("\(s.index == 0 ? "" : "Back \(s.index + 1) steps: ")Undo \(s.action) “\(s.resultingSubject.prefix(48))” · \(s.date.relative)")
                }
            }
        } label: { Image(systemName: "clock.arrow.circlepath") }
        .help("Undo history: go back several steps at once")
        .task(id: "\(model.current?.id ?? "")#\(model.statusVersion)") {
            steps = (try? await model.current?.undoSteps(limit: 15)) ?? []
        }
    }
}
