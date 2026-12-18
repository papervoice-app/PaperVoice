import Annotations
import PaperModel
import PencilKit
import SwiftUI
import UIKit

struct NoteEditorSheet: View {
    let excerpt: String
    let paper: Paper?
    let initialAnnotation: Annotation
    let onSave: (Annotation) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedColor: AnnotationColor
    @State private var isUnderline: Bool
    @State private var noteText: String
    @State private var drawing: PKDrawing
    @State private var tags: [String]
    @State private var issue: IssueInfo?
    @State private var newTagText: String = ""
    @State private var showSketchPad: Bool
    @State private var pencilOnlyInput: Bool = false
    @State private var showToolPicker: Bool = true
    @State private var canvasResetToken = UUID()

    init(
        excerpt: String,
        paper: Paper? = nil,
        annotation: Annotation,
        onSave: @escaping (Annotation) -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        self.excerpt = excerpt
        self.paper = paper
        self.initialAnnotation = annotation
        self.onSave = onSave
        self.onDelete = onDelete

        self._selectedColor = State(initialValue: annotation.kind.color)
        self._isUnderline = State(initialValue: annotation.kind.isUnderline)
        self._noteText = State(initialValue: annotation.note ?? "")
        if let data = annotation.drawingData, let parsed = try? PKDrawing(data: data) {
            self._drawing = State(initialValue: parsed)
            self._showSketchPad = State(initialValue: !parsed.bounds.isEmpty)
        } else {
            self._drawing = State(initialValue: PKDrawing())
            self._showSketchPad = State(initialValue: false)
        }
        self._tags = State(initialValue: annotation.tags)
        self._issue = State(initialValue: annotation.issue)
    }

    var body: some View {
        NavigationStack {
            Form {
                if !excerpt.isEmpty {
                    Section("Excerpt") {
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(selectedColor.swatchColor)
                                .frame(width: 4)
                            AnnotationExcerptView(
                                annotation: initialAnnotation,
                                paper: paper,
                                fallbackText: excerpt,
                                font: .callout,
                                fontSize: 16,
                                secondary: true,
                                lineLimit: 5
                            )
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { issue != nil },
                        set: { issue = $0 ? (issue ?? IssueInfo()) : nil }
                    )) {
                        Label("Issue to fix", systemImage: "exclamationmark.bubble")
                    }
                    if let issue {
                        Toggle(isOn: Binding(
                            get: { issue.status == .resolved },
                            set: { self.issue = IssueInfo(status: $0 ? .resolved : .open, resolvedAt: $0 ? .now : nil) }
                        )) {
                            Label("Resolved", systemImage: "checkmark.circle")
                        }
                    }
                } footer: {
                    Text("Issues are listed under Issues in Notes and can be exported as a checklist.")
                }

                Section("Style") {
                    Picker("Appearance", selection: $isUnderline) {
                        Text("Highlight").tag(false)
                        Text("Underline").tag(true)
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 14) {
                        ForEach(AnnotationColor.allCases) { color in
                            let isSelected = color == selectedColor
                            Button {
                                selectedColor = color
                            } label: {
                                Circle()
                                    .fill(color.swatchColor)
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(.primary.opacity(isSelected ? 0.85 : 0.15), lineWidth: isSelected ? 2.5 : 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(color.displayName)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                Section("Note") {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 110)
                        .accessibilityLabel("Annotation note")
                }

                Section {
                    if showSketchPad {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Toggle("Apple Pencil Only", isOn: $pencilOnlyInput)
                                    .font(.caption)
                                    .toggleStyle(.switch)
                                Spacer()
                                Button("Clear", role: .destructive) {
                                    drawing = PKDrawing()
                                    canvasResetToken = UUID()
                                }
                                .font(.caption.weight(.medium))
                                .disabled(drawing.bounds.isEmpty)
                            }

                            PencilKitCanvasView(
                                drawing: $drawing,
                                pencilOnly: pencilOnlyInput,
                                showToolPicker: showToolPicker
                            )
                            .id(canvasResetToken)
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            withAnimation { showSketchPad = true }
                        } label: {
                            Label("Add Handwritten Note", systemImage: "pencil.tip.crop.circle.badge.plus")
                        }
                    }
                } header: {
                    HStack {
                        Text("Handwritten Sketch")
                        Spacer()
                        if showSketchPad {
                            Button(showToolPicker ? "Hide Tools" : "Show Tools") {
                                showToolPicker.toggle()
                            }
                            .font(.caption)
                        }
                    }
                }

                Section("Tags") {
                    if !tags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(tags, id: \.self) { tag in
                                    HStack(spacing: 4) {
                                        Text("#\(tag)")
                                            .font(.caption.weight(.medium))
                                        Button {
                                            tags.removeAll { $0 == tag }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Remove tag \(tag)")
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.quaternary, in: Capsule())
                                }
                            }
                        }
                    }

                    HStack {
                        TextField("Add tag (e.g. method, theorem)", text: $newTagText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit(addTag)
                        Button("Add", action: addTag)
                            .disabled(cleanNewTag.isEmpty)
                    }
                }

                if let onDelete {
                    Section {
                        Button("Delete Annotation", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .macFormLayout()
            .navigationTitle("Edit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        commitAndDismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var cleanNewTag: String {
        newTagText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    }

    private func addTag() {
        let tag = cleanNewTag
        guard !tag.isEmpty else { return }
        if !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            tags.append(tag)
        }
        newTagText = ""
    }

    private func commitAndDismiss() {
        var updated = initialAnnotation
        updated.kind = isUnderline ? .underline(selectedColor) : .highlight(selectedColor)
        let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.note = trimmedNote.isEmpty ? nil : trimmedNote
        updated.drawingData = drawing.bounds.isEmpty ? nil : drawing.dataRepresentation()
        updated.tags = tags
        updated.issue = issue
        updated.updatedAt = .now
        onSave(updated)
        dismiss()
    }
}

/// SwiftUI wrapper around `PKCanvasView` + `PKToolPicker` for handwritten notes.
struct PencilKitCanvasView: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var pencilOnly: Bool = false
    var showToolPicker: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(drawing: $drawing)
    }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.delegate = context.coordinator
        canvas.drawing = drawing
        canvas.backgroundColor = .secondarySystemBackground
        canvas.isOpaque = false
        canvas.drawingPolicy = pencilOnly ? .pencilOnly : .anyInput

        let picker = PKToolPicker()
        context.coordinator.toolPicker = picker
        picker.addObserver(canvas)
        picker.setVisible(showToolPicker, forFirstResponder: canvas)
        if showToolPicker {
            DispatchQueue.main.async {
                canvas.becomeFirstResponder()
            }
        }
        return canvas
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {
        let desiredPolicy: PKCanvasViewDrawingPolicy = pencilOnly ? .pencilOnly : .anyInput
        if uiView.drawingPolicy != desiredPolicy {
            uiView.drawingPolicy = desiredPolicy
        }
        if uiView.drawing.dataRepresentation() != drawing.dataRepresentation() {
            context.coordinator.isUpdatingFromSwiftUI = true
            uiView.drawing = drawing
            context.coordinator.isUpdatingFromSwiftUI = false
        }
        if let picker = context.coordinator.toolPicker {
            picker.setVisible(showToolPicker, forFirstResponder: uiView)
            if showToolPicker && !uiView.isFirstResponder {
                uiView.becomeFirstResponder()
            } else if !showToolPicker && uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate {
        @Binding var drawing: PKDrawing
        var toolPicker: PKToolPicker?
        var isUpdatingFromSwiftUI = false

        init(drawing: Binding<PKDrawing>) {
            _drawing = drawing
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isUpdatingFromSwiftUI else { return }
            drawing = canvasView.drawing
        }
    }
}
