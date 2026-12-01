import SwiftUI

struct InspectorView: View {
    @AppStorage("previewHeight") private var previewHeight: Double = 320

    var body: some View {
        GeometryReader { proxy in
            let maximum = max(160, proxy.size.height - 180)
            VStack(spacing: 0) {
                PreviewSection()
                    .frame(height: min(max(previewHeight, 140), maximum))
                PreviewResizeHandle(height: $previewHeight, range: 140...maximum)
                SettingsForm()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            OutputActions()
        }
    }
}

/// A divider that can be dragged to make the preview taller or shorter.
private struct PreviewResizeHandle: View {
    @Binding var height: Double
    let range: ClosedRange<Double>
    @State private var startHeight: Double?
    @State private var isHovering = false

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != isHovering else { return }
                        isHovering = inside
                        inside ? NSCursor.resizeUpDown.push() : NSCursor.pop()
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startHeight ?? min(max(height, range.lowerBound), range.upperBound)
                                startHeight = start
                                height = min(max(start + value.translation.height, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in startHeight = nil }
                    )
            }
            .zIndex(1)
    }
}

private struct PreviewSection: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        Group {
            if model.hasImage {
                PreviewCanvas(
                    model: model,
                    image: model.preview,
                    outputSize: model.geometry?.size ?? .zero,
                    gridRect: model.outputArea == .wholeImage ? model.geometry?.gridRect : nil,
                    showCrosshair: model.showCrosshair,
                    crosshairColor: model.crosshairColor
                )
                .overlay {
                    if !model.isQuadValid {
                        Label("Corners cross over", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .padding(8)
                            .background(.regularMaterial, in: .rect(cornerRadius: 8))
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Preview", systemImage: "rectangle.dashed")
                } description: {
                    Text("The straightened photo appears here.")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

private struct SettingsForm: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Result") {
                Picker("Proportions", selection: $model.aspectMode) {
                    ForEach(AspectRatioMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .help("Automatic recovers the real proportions from the perspective. Grid Edges uses the grid’s longest sides.")

                if model.aspectMode == .custom {
                    LabeledContent("Width × Height") {
                        HStack(spacing: 4) {
                            TextField("Width", value: $model.customAspectWidth, format: .number.precision(.fractionLength(0...3)))
                                .frame(width: 54)
                            Text("×").foregroundStyle(.secondary)
                            TextField("Height", value: $model.customAspectHeight, format: .number.precision(.fractionLength(0...3)))
                                .frame(width: 54)
                            Button {
                                swap(&model.customAspectWidth, &model.customAspectHeight)
                            } label: {
                                Image(systemName: "arrow.left.arrow.right")
                            }
                            .buttonStyle(.borderless)
                            .help("Swap width and height")
                        }
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                    }
                }

                Picker("Area", selection: $model.outputArea) {
                    ForEach(OutputArea.allCases) { area in
                        Text(area.title).tag(area)
                    }
                }
                .help("Grid Only crops to the grid. Entire Photo keeps everything around it.")

                LabeledContent("Size") {
                    Text(sizeDescription).monospacedDigit()
                }
                LabeledContent("Ratio") {
                    Text(ratioDescription).monospacedDigit()
                }
            }
            .disabled(!model.hasImage)

            Section("Guides") {
                Picker("Grid", selection: $model.gridDivisions) {
                    Text("None").tag(1)
                    ForEach([2, 3, 4, 6, 8, 10, 12, 16, 20], id: \.self) { n in
                        Text("\(n) × \(n)").tag(n)
                    }
                }
                Toggle("Extend Edges", isOn: $model.extendEdges)
                    .help("Continue the grid’s sides across the photo to line them up with long building edges.")
                Toggle("Dim Outside Grid", isOn: $model.dimOutside)
                Toggle("Crosshair", isOn: $model.showCrosshair)
                ColorPicker("Crosshair Color", selection: Binding(
                    get: { Color(nsColor: model.crosshairColor) },
                    set: { model.crosshairColor = NSColor($0) }
                ), supportsOpacity: false)
                .disabled(!model.showCrosshair)
            }
        }
        .formStyle(.grouped)
    }

    private var sizeDescription: String {
        guard let size = model.geometry?.size else { return "—" }
        return "\(Int(size.width)) × \(Int(size.height)) px"
    }

    private var ratioDescription: String {
        guard model.geometry != nil else { return "—" }
        let a = model.aspect
        return a >= 1 ? String(format: "%.3f : 1", a) : String(format: "1 : %.3f", 1 / a)
    }
}

private struct OutputActions: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack {
            Button("Copy") { model.copyResult() }
                .help("Copy the straightened image (⇧⌘C)")
            Spacer()
            Button("Export…") { model.presentExportPanel() }
                .buttonStyle(.borderedProminent)
                .help("Save the straightened image (⌘E)")
        }
        .controlSize(.large)
        .disabled(!model.canExport)
        .padding(12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
