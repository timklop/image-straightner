import SwiftUI

struct ContentView: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            EditorCanvasContainer()
                .overlay {
                    if let message = model.busyMessage, !model.hasImage || message == "Opening…" {
                        BusyIndicator(message: message)
                    }
                }
            StatusBar()
        }
        .frame(minWidth: 560, minHeight: 420)
        .inspector(isPresented: $model.showInspector) {
            InspectorView()
                .inspectorColumnWidth(min: 260, ideal: 320, max: 720)
        }
        .toolbar { MainToolbar() }
        .navigationTitle(model.windowTitle)
        .navigationSubtitle(model.windowSubtitle)
        .alert(model.alert?.title ?? "", isPresented: Binding(
            get: { model.alert != nil },
            set: { if !$0 { model.alert = nil } }
        )) {
            Button("OK") { model.alert = nil }
        } message: {
            Text(model.alert?.message ?? "")
        }
    }
}

private struct MainToolbar: ToolbarContent {
    @Environment(EditorModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .navigation) {
            Button {
                model.presentOpenPanel()
            } label: {
                Label("Open", systemImage: "photo.badge.plus")
            }
            .help("Open a photo (⌘O)")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            ControlGroup {
                Button {
                    model.rotateResultCounterclockwise()
                } label: {
                    Label("Rotate Left", systemImage: "rotate.left")
                }
                .help("Rotate the result left (⌘L)")
                Button {
                    model.rotateResultClockwise()
                } label: {
                    Label("Rotate Right", systemImage: "rotate.right")
                }
                .help("Rotate the result right (⌘R)")
            } label: {
                Label("Rotate", systemImage: "rotate.right")
            }
            .disabled(!model.hasImage)

            Button {
                model.resetGrid()
            } label: {
                Label("Reset Grid", systemImage: "arrow.counterclockwise")
            }
            .help("Put the grid back in its starting position")
            .disabled(!model.hasImage)

            Toggle(isOn: $model.showCrosshair) {
                Label("Crosshair", systemImage: "plus.viewfinder")
            }
            .help("Show a crosshair that follows the pointer (⌘')")

            Button {
                model.presentExportPanel()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export the straightened photo (⌘E)")
            .disabled(!model.canExport)
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show or hide the preview and settings")
        }
    }
}

private struct StatusBar: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 16) {
            if let source = model.source {
                Text(verbatim: "\(Int(source.pixelSize.width)) × \(Int(source.pixelSize.height)) px")
                PointerReadout(status: model.status)
            } else {
                Text("No photo open")
            }
            Spacer(minLength: 8)
            if let message = model.busyMessage {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(message)
                }
            }
            if model.hasImage {
                ZoomControl(status: model.status)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct PointerReadout: View {
    let status: CanvasStatus

    var body: some View {
        if let p = status.cursor {
            Text(verbatim: "X \(Int(p.x.rounded(.down)))   Y \(Int(p.y.rounded(.down)))")
        }
    }
}

private struct ZoomControl: View {
    let status: CanvasStatus
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 2) {
            Button { model.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out (⌘−)")
            Menu {
                Button("Zoom to Fit") { model.zoomToFit() }
                Button("Actual Size") { model.zoomToActualSize() }
                Divider()
                ForEach([0.25, 0.5, 1, 2, 4, 8], id: \.self) { level in
                    Button("\(Int(level * 100))%") { model.canvas?.setZoom(deviceScale: level) }
                }
            } label: {
                Text("\(Int((status.zoom * 100).rounded()))%")
                    .frame(minWidth: 44)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Button { model.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in (⌘+)")
        }
        .buttonStyle(.borderless)
    }
}

private struct BusyIndicator: View {
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.large)
            Text(message).foregroundStyle(.secondary)
        }
        .padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .allowsHitTesting(false)
    }
}
