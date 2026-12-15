import SwiftUI
import UIKit

/// `UIActivityViewController` with a completion callback. `ShareLink` cannot
/// tell when sharing ends, and exported files must be deleted right after.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension View {
    /// Shares exported files and deletes their temporary folder as soon as the
    /// sheet closes, whether the user shared, cancelled, or swiped it away.
    func exportShareSheet(_ files: Binding<ExportedFiles?>) -> some View {
        sheet(item: files) { exported in
            ActivityShareSheet(items: exported.files) {
                SessionExporter.remove(exported.directory)
                files.wrappedValue = nil
            }
            .ignoresSafeArea()
            // Covers a swipe-down, which does not call the activity completion.
            .onDisappear { SessionExporter.remove(exported.directory) }
        }
    }

    /// Asks "Include sensitive values?" before an export. Masked is the first,
    /// non-destructive choice; including secrets is an explicit opt-in.
    func sensitiveExportPrompt<Action>(
        _ pending: Binding<Action?>,
        perform: @escaping (Action, Bool) -> Void
    ) -> some View {
        confirmationDialog(
            "export.sensitive.title",
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { if !$0 { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { action in
            Button("export.sensitive.mask") { perform(action, false) }
            Button("export.sensitive.include", role: .destructive) { perform(action, true) }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("export.sensitive.message")
        }
    }
}
