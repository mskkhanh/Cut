import AppKit
import SwiftUI

struct ProjectBrowser: View {
    @ObservedObject var editor: EditorModel
    let disabled: () -> Bool
    let newProject: () -> Void
    let openProject: (UUID) -> Void
    private var rename = State<Rename?>(initialValue: nil)
    private var deletion = State<ProjectDeletion?>(initialValue: nil)

    private struct Rename {
        let id = UUID()
        let project: UUID
        var name: String
        let scrollToCard: Bool
    }

    private var cardsDisabled: Bool { editor.busy || disabled() }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Projects").font(.system(size: 21, weight: .semibold))
                Spacer()
                if editor.busy {
                    ProgressView().controlSize(.small).accessibilityLabel(editor.status)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 264), spacing: 16)],
                              alignment: .leading, spacing: 16) {
                        newProjectCard
                        ForEach(editor.projects) { project in card(project) }
                    }
                    .disabled(cardsDisabled)
                    .onChange(of: rename.wrappedValue?.id) { _, _ in
                        if let edit = rename.wrappedValue, edit.scrollToCard { proxy.scrollTo(edit.project, anchor: .top) }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .font(.system(size: 12))
        .onChange(of: cardsDisabled) { _, disabled in
            if disabled { finishRename(save: false) }
        }
        .alert("Delete “\(deletion.wrappedValue?.name ?? "")”?", isPresented: Binding(
            get: { deletion.wrappedValue != nil }, set: { if !$0 { deletion.wrappedValue = nil } }
        ), presenting: deletion.wrappedValue) { plan in
            Button("Move to Trash", role: .destructive) {
                if !cardsDisabled { editor.deleteProject(plan) }
            }
            .disabled(cardsDisabled)
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(plan.message)
        }
    }

    private var newProjectCard: some View {
        Button {
            guard !cardsDisabled else { return }
            finishRename()
            newProject()
        } label: {
            tile { _ in
                Image(systemName: "plus")
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            } title: {
                Text("New Project").fontWeight(.medium)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New Project")
        .commandHelp(.newProject)
    }

    private func card(_ project: ProjectSummary) -> some View {
        let edit = rename.wrappedValue.flatMap { $0.project == project.id ? $0 : nil }
        return ZStack(alignment: .bottom) {
            openButton(project, editing: edit != nil)
            HStack(spacing: 3) {
                action("Rename", icon: "pencil") { startRename(project.id) }
                action("Duplicate", icon: "plus.square.on.square") { duplicate(project) }
                action("Delete", icon: "trash") { confirmDelete(project) }
            }
            .padding(.trailing, 9)
            .padding(.bottom, 5)
            .frame(maxWidth: .infinity, alignment: .trailing)
            if let edit {
                ProjectNameField(name: edit.name) { name in
                    if rename.wrappedValue?.id == edit.id { rename.wrappedValue?.name = name }
                } finished: { save in
                    if rename.wrappedValue?.id == edit.id { finishRename(save: save) }
                }
                .id(edit.id)
                .frame(height: 18)
                .padding(.horizontal, 9)
                .padding(.bottom, 25)
            }
        }
        .contextMenu {
            Group {
                Button("Open") { open(project) }
                Divider()
                Button("Rename") { startRename(project.id) }
                Button("Duplicate") { duplicate(project) }
                Button("Delete", role: .destructive) { confirmDelete(project) }
            }
            .disabled(cardsDisabled)
        }
    }

    private func openButton(_ project: ProjectSummary, editing: Bool) -> some View {
        Button { open(project) } label: {
            tile { size in
                if let image = NSImage(contentsOf: project.thumbnail) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "film")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(true)
                }
            } title: {
                Text(project.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .opacity(editing ? 0 : 1)
                    .frame(height: 18)
                let format = Date.FormatStyle.dateTime.locale(Locale(identifier: "en_US"))
                    .month(.abbreviated).day().hour().minute()
                let currentYear = Calendar.current.isDate(project.updatedAt, equalTo: .now, toGranularity: .year)
                Text(project.updatedAt.formatted(currentYear ? format : format.year()))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(height: 20)
                    .padding(.trailing, 66)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(project.name)")
        .help(project.name)
    }

    private func action(_ label: String, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func open(_ project: ProjectSummary) {
        guard !cardsDisabled else { return }
        finishRename()
        openProject(project.id)
    }

    private func startRename(_ id: UUID, scrollToCard: Bool = false) {
        guard !cardsDisabled, rename.wrappedValue?.project != id else { return }
        finishRename()
        guard let current = editor.projects.first(where: { $0.id == id }) else { return }
        rename.wrappedValue = Rename(project: current.id, name: current.name, scrollToCard: scrollToCard)
    }

    private func finishRename(save: Bool = true) {
        guard let edit = rename.wrappedValue else { return }
        rename.wrappedValue = nil
        // Leaving an automatic name selected and untouched should keep it automatic.
        if save, editor.projects.first(where: { $0.id == edit.project })?.name != edit.name {
            editor.renameProject(edit.project, to: edit.name)
        }
    }

    private func duplicate(_ project: ProjectSummary) {
        guard !cardsDisabled else { return }
        finishRename()
        Task {
            if let id = await editor.duplicateProject(project.id) {
                startRename(id, scrollToCard: true)
            }
        }
    }

    private func confirmDelete(_ project: ProjectSummary) {
        guard !cardsDisabled else { return }
        finishRename()
        deletion.wrappedValue = editor.projectDeletion(project.id)
    }

    private func tile<Artwork: View, Title: View>(@ViewBuilder artwork: @escaping (CGSize) -> Artwork,
                                                  @ViewBuilder title: () -> Title) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                artwork(geometry.size).frame(width: geometry.size.width, height: geometry.size.height)
            }
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .background(Color.black.opacity(0.55))
            VStack(alignment: .leading, spacing: 0) {
                title()
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        }
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12)) }
        .contentShape(Rectangle())
    }
}

private struct ProjectNameField: NSViewRepresentable {
    let name: String
    let changed: (String) -> Void
    let finished: (Bool) -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: name)
        field.font = .systemFont(ofSize: 12, weight: .medium)
        field.controlSize = .small
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Project name")
        field.delegate = context.coordinator
        DispatchQueue.main.async { [weak field] in
            guard let field, field.window?.makeFirstResponder(field) == true else { return }
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.isEnabled = context.environment.isEnabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        proposal.width.map { CGSize(width: $0, height: 18) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(changed: changed, finished: finished) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let changed: (String) -> Void
        let finished: (Bool) -> Void

        init(changed: @escaping (String) -> Void, finished: @escaping (Bool) -> Void) {
            self.changed = changed
            self.finished = finished
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { changed(field.stringValue) }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { self.finished(true) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                changed(textView.string)
                finished(true)
            case #selector(NSResponder.cancelOperation(_:)):
                finished(false)
            default: return false
            }
            return true
        }
    }
}
