import AppKit
import SwiftUI

@MainActor
struct CreateScreen: View {
    @ObservedObject var store: CreateStore
    @State private var optionsExpanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Create").font(.title2.weight(.semibold))
                        Text("Creating pauses earning on this Mac while it runs.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    MalibuSegmentedPicker("Target", selection: $store.target) {
                        ForEach(CreateTarget.allCases) { target in
                            Text(target.rawValue).tag(target)
                        }
                    }
                    .frame(maxWidth: 230)
                    .accessibilityIdentifier("malibu.create.target-picker")
                }

                if store.target == .malibuNetwork {
                    ShellPanel {
                        ContentUnavailableView(
                            "Image generation is not on Malibu Network yet",
                            systemImage: "network.slash",
                            description: Text("Malibu Network currently routes text models only. Generate images privately on This Mac.")
                        )
                        HStack {
                            Spacer()
                            Button("Switch to This Mac") {
                                store.target = .thisMac
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("malibu.create.switch-to-local")
                            Spacer()
                        }
                    }
                    .accessibilityIdentifier("malibu.create.network-unavailable")
                } else {
                    if let reason = store.unavailableReason {
                        ShellPanel {
                            Label("Create unavailable", systemImage: "exclamationmark.circle")
                            Text(reason).foregroundStyle(.secondary)
                            Button("Retry") { Task { await store.refresh(port: ProviderConfig.readHTTPPort()) } }
                        }.accessibilityIdentifier("malibu.create.unavailable")
                    } else if let status = store.status, !status.modelInstalled, status.phase == .idle {
                        downloadBanner(status: status)
                    }

                    ShellPanel {
                        Text("Describe your image").font(.headline)
                        TextEditor(text: $store.prompt).frame(minHeight: 90, maxHeight: 160)
                            .padding(4)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(MalibuDesign.hairline))
                            .accessibilityLabel("Image prompt").accessibilityIdentifier("malibu.create.prompt")
                        HStack {
                            Picker("Size", selection: $store.size) {
                                Text("512 × 512").tag("512x512")
                                if store.status?.supportsLargeImages == true {
                                    Text("1024 × 1024").tag("1024x1024")
                                }
                            }.fixedSize()
                            Spacer()
                        }
                        if store.status?.supportsLargeImages == false {
                            Text("1024 × 1024 requires at least 32 GB of memory.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        DisclosureGroup("Options", isExpanded: $optionsExpanded) {
                            VStack(alignment: .leading, spacing: 10) {
                                Stepper("Steps: \(store.steps)", value: $store.steps, in: 1...4)
                                    .fixedSize()
                                TextField("Seed (optional)", text: $store.seed).frame(maxWidth: 300)
                                    .accessibilityIdentifier("malibu.create.seed")
                            }
                            .padding(.top, 6)
                        }
                        .accessibilityIdentifier("malibu.create.options")
                        HStack {
                            Button("Generate") { store.generate() }.disabled(!store.canGenerate)
                                .keyboardShortcut(.return, modifiers: .command)
                                .accessibilityIdentifier("malibu.create.generate")
                            if store.isRunning || store.status?.phase.busy == true {
                                Button("Stop") { Task { await store.cancel() } }
                                    .accessibilityIdentifier("malibu.create.stop")
                            }
                        }
                    }
                    if let status = store.status {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(status.phase.label)
                            if status.phase == .downloading {
                                if let progress = status.progress { ProgressView(value: progress) }
                                else { ProgressView().controlSize(.small) }
                                if let size = status.downloadLabel { Text(size).font(.caption).foregroundStyle(.secondary) }
                            } else if status.phase.busy { ProgressView().controlSize(.small) }
                        }.accessibilityIdentifier("malibu.create.status")
                    }
                    if let notice = store.notice { Text(notice).foregroundStyle(.secondary).textSelection(.enabled) }
                }

                Text("Gallery").font(.headline)
                Text("Saved to Pictures/Malibu").font(.caption).foregroundStyle(.secondary)
                if store.images.isEmpty {
                    MalibuEmptyState(systemImage: "photo.on.rectangle", message: "Your images will appear here.")
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), alignment: .top)], alignment: .leading, spacing: 18) {
                    ForEach(store.images) { image in
                        VStack(alignment: .leading, spacing: 8) {
                            if let preview = NSImage(contentsOf: image.url) {
                                Image(nsImage: preview).resizable().scaledToFit()
                                    .frame(maxHeight: 300).accessibilityLabel("Generated image")
                            }
                            HStack {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([image.url]) }
                                Button("Copy") {
                                    if let bitmap = NSImage(contentsOf: image.url) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.writeObjects([bitmap])
                                    }
                                }
                            }.font(.caption)
                        }
                    }
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("malibu.create.screen")
        .sheet(isPresented: $store.showingDownloadConfirm) {
            if let status = store.status {
                CreateDownloadConfirmSheet(store: store, status: status)
            }
        }
        .task {
            while !Task.isCancelled {
                await store.refresh(port: ProviderConfig.readHTTPPort())
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func downloadBanner(status: CreateStatus) -> some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: status.modelSizeBytes, countStyle: .file)
        let etaText = CreateStore.estimatedDownloadTimeText(bytes: status.modelSizeBytes)
        let freeText = CreateStore.availableDiskBytes().map {
            "Free space: \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))"
        }
        return ShellPanel {
            Label("Image model not downloaded yet", systemImage: "arrow.down.circle")
                .font(.headline)
            Text("Generating your first image will download \(status.modelName) (\(sizeText), 13 files) to This Mac.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text(etaText)
                if let freeText { Text("· \(freeText)") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("malibu.create.download-banner")
    }
}

@MainActor
private struct CreateDownloadConfirmSheet: View {
    @ObservedObject var store: CreateStore
    let status: CreateStatus

    var body: some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: status.modelSizeBytes, countStyle: .file)
        let freeBytes = CreateStore.availableDiskBytes()
        let lowDisk = freeBytes.map { $0 < status.modelSizeBytes + 2_000_000_000 } ?? false

        return VStack(alignment: .leading, spacing: 14) {
            Text("Download image model?")
                .font(.title3.weight(.semibold))
            Text("Malibu needs to download \(status.modelName) before creating your first image.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Download size: \(sizeText) (13 files)")
                Text(CreateStore.estimatedDownloadTimeText(bytes: status.modelSizeBytes))
                if let freeBytes {
                    Text("Available disk space: \(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file))")
                        .foregroundStyle(lowDisk ? .orange : .secondary)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if lowDisk {
                Text("Low free disk space detected. Free up at least 9 GB before continuing.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { store.showingDownloadConfirm = false }
                    .keyboardShortcut(.cancelAction)
                Button("Download & Generate") { store.confirmDownloadAndGenerate() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("malibu.create.confirm-download")
            }
        }
        .padding(20)
        .frame(width: 440)
        .accessibilityIdentifier("malibu.create.download-confirm")
    }
}
