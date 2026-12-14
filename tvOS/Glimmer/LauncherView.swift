// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine
import SwiftUI

@MainActor
struct LauncherView: View {
    let model: LauncherModel
    @State private var addPCRequested = false

    var body: some View {
        HStack(spacing: 0) {
            pcColumn
                .frame(width: 340)
                .padding(24)
            Divider()
            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $addPCRequested) {
            AddPCView { model.select(address: $0) }
        }
        .overlay {
            if let pairing = model.pairing {
                PairingView(prompt: pairing) { model.dismissPairing() }
            }
        }
        .fullScreenCover(item: streamBinding) { launch in
            StreamView(launch: launch, onDismiss: { model.endStream() })
        }
    }

    private var pcColumn: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if !model.savedPCs.isEmpty {
                    ColumnHeader("Your PCs")
                    ForEach(model.savedPCs) { pc in
                        MenuRow(title: pc.name, selected: model.selection?.id == pc.id) {
                            model.select(pc)
                        }
                    }
                }
                if !model.discovered.isEmpty {
                    ColumnHeader("On your network")
                    ForEach(model.discovered) { host in
                        MenuRow(title: host.displayName) { model.select(host) }
                    }
                }
                if model.discoveryDenied {
                    Text("Allow local network access in Settings to find PCs automatically.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                MenuRow(title: "Add PC…") { addPCRequested = true }
                    .disabled(!model.storageAvailable)
            }
            .focusSection()
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
        }
        // Focused rows lift with a shadow; keep the scroll bounds from clipping it.
        .scrollClipDisabled()
    }

    @ViewBuilder
    private var detailColumn: some View {
        if model.busy {
            ProgressView(model.selectedName.map { "Connecting to \($0)…" } ?? "Connecting…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = model.message {
            Text(message)
                .font(.title2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.selected != nil {
            appsColumn
        } else {
            Text("Pick a PC to see its apps.")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var appsColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.selectedName ?? "")
                .font(.title)
            if model.apps.isEmpty {
                Text("No apps are shared by this PC.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(model.apps) { app in
                            AppRow(title: app.name) { model.start(app) }
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .scrollClipDisabled()
            }
            if let selection = model.selection {
                forgetControl(selection)
            }
        }
    }

    @ViewBuilder
    private func forgetControl(_ selection: SavedPC) -> some View {
        Button("Forget \(selection.name)", role: .destructive) { model.requestForget(selection) }
            .buttonBorderShape(.roundedRectangle)
            .confirmationDialog("Forget \(selection.name)?", isPresented: forgetPrompted,
                                titleVisibility: .visible) {
                Button("Forget PC", role: .destructive) {
                    if let pending = model.pendingForget { model.confirmForget(pending) }
                }
                Button("Cancel", role: .cancel) { model.cancelForget() }
            }
        if let failure = model.forgetFailure {
            Text(failure)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    private var streamBinding: Binding<StreamLaunch?> {
        Binding(get: { model.stream }, set: { _ in model.endStream() })
    }

    private var forgetPrompted: Binding<Bool> {
        Binding(get: { model.pendingForget != nil },
                set: { prompted in if !prompted { model.cancelForget() } })
    }
}

private struct ColumnHeader: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.secondary)
            .padding(.top, 6)
    }
}

private struct MenuRow: View {
    let title: String
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.callout)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .buttonBorderShape(.roundedRectangle)
    }
}

private struct AppRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.body)
                .lineLimit(1)
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .buttonBorderShape(.roundedRectangle)
    }
}
