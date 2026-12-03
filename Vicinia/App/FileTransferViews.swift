// Vicinia — file copy controls of a live session: the system document picker,
// the transfer list, the Mac selection action and the name-conflict choice.
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system document picker, in copy mode: the system hands the app its own
/// temporary copies (also of provider files), valid only inside the callback.
struct FileSendPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var parent: FileSendPicker
        init(_ parent: FileSendPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onPick(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.onCancel() }
    }
}

/// This device's kind, for the wording of copies and of the Files location.
@MainActor private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

/// Direction, name, progress, status and cancellation of every transfer, and the
/// choice for a received file whose name is taken (resolved here while this list
/// is shown). Sending presents the picker over this list, so neither presentation
/// waits on the other.
struct FileTransferList: View {
    let files: FileTransfers
    /// The picker's callback: the system copies exist only until it returns.
    let onPick: ([URL]) -> Void
    let onDone: () -> Void
    @State private var pickerShown = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if files.transfers.isEmpty {
                        Text("No transfers yet.").foregroundStyle(.secondary)
                    }
                    ForEach(files.transfers) { transfer in
                        FileTransferRow(transfer: transfer,
                                        conflict: files.conflict?.id == transfer.id ? files.conflict : nil,
                                        onCancel: { files.cancel(transfer.id) },
                                        onResolve: { files.resolveConflict($0) })
                    }
                } footer: {
                    Text(isPad ? "Files sent go to the Mac's Desktop. Files received are in Files › On My iPad › Vicinia › Download."
                               : "Files sent go to the Mac's Desktop. Files received are in Files › On My iPhone › Vicinia › Download.")
                }
            }
            .navigationTitle("Transfers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear Finished") { files.clearFinished() }
                        .disabled(!files.transfers.contains(where: \.isFinished))
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Send Files to Mac Desktop…") { pickerShown = true }
                        .disabled(!files.isAuthorized || files.macAccepts == false)
                }
            }
            .sheet(isPresented: $pickerShown) {
                FileSendPicker(onPick: { urls in
                    pickerShown = false
                    onPick(urls)
                }, onCancel: { pickerShown = false })
                .ignoresSafeArea()
            }
        }
    }
}

private struct FileTransferRow: View {
    let transfer: FileTransfer
    /// The pending choice for this transfer's received file, if any.
    let conflict: FileTransfers.Conflict?
    let onCancel: () -> Void
    let onResolve: (CollisionChoice?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: transfer.direction == .toMac ? "arrow.up.doc" : "arrow.down.doc")
                        .accessibilityLabel(transfer.direction == .toMac ? Text("To the Mac") : Text("From the Mac"))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(transfer.name).lineLimit(1).truncationMode(.middle)
                        if transfer.state == .active || transfer.state == .finishing {
                            if let total = transfer.total, total > 0 {
                                ProgressView(value: Double(min(transfer.transferred, total)), total: Double(total))
                            } else {
                                ProgressView()              // total not known yet
                            }
                        }
                        Text(transfer.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if !transfer.isFinished && transfer.state != .deciding {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("Cancel \(transfer.name)"))
                }
            }
            if let conflict {
                // The same choice as the session's alert, available while this list covers it.
                HStack(spacing: 16) {
                    Button("Keep Both") { onResolve(.keepBoth) }
                    if conflict.canReplace {
                        Button("Replace", role: .destructive) { onResolve(.replace) }
                    }
                    Button("Don't Save", role: .cancel) { onResolve(nil) }
                }
                .buttonStyle(.borderless)
                .font(.callout)
            }
        }
    }
}

/// The files of the Mac's latest drag, offered for an explicit copy to this device.
struct MacSelectionChip: View {
    let items: [DragWire.Item]
    let onCopy: () -> Void
    let onDismiss: () -> Void

    private var title: String {
        switch (items.count == 1, isPad) {
        case (true, true): String(localized: "Copy “\(items[0].name)” to iPad")
        case (true, false): String(localized: "Copy “\(items[0].name)” to iPhone")
        case (false, true): String(localized: "Copy \(items.count) items to iPad")
        case (false, false): String(localized: "Copy \(items.count) items to iPhone")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onCopy) {
                Label(title, systemImage: "arrow.down.doc").lineLimit(1).truncationMode(.middle)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark").accessibilityLabel(Text("Dismiss"))
            }
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding()
    }
}

extension FileTransfers {
    /// One line about the transfer in progress, for the session's notices.
    var activeSummary: String? {
        guard let transfer = transfers.first(where: { $0.state == .active || $0.state == .finishing }) else { return nil }
        let percent = transfer.total.flatMap { $0 > 0 ? " \(Int(Double(min(transfer.transferred, $0)) / Double($0) * 100))%" : nil } ?? ""
        return "\(transfer.name)\(percent) — \(transfer.status)"
    }
}
