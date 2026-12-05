import AppKit
import SwiftUI

struct ProjectBrowser: View {
    @ObservedObject var editor: EditorModel
    let disabled: Bool
    let newProject: () -> Void
    let openProject: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Projects").font(.system(size: 21, weight: .semibold))
                Spacer()
                if editor.busy {
                    ProgressView().controlSize(.small).accessibilityLabel(editor.status)
                }
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 264), spacing: 16)],
                          alignment: .leading, spacing: 16) {
                    newProjectCard
                    ForEach(editor.projects) { project in
                        Button { openProject(project.id) } label: {
                            card(project)
                        }
                        .buttonStyle(.plain)
                        .help(project.name)
                    }
                }
                .disabled(editor.busy || disabled)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .font(.system(size: 12))
    }

    private var newProjectCard: some View {
        Button(action: newProject) {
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
        .help("New Project (⌘N)")
    }

    private func card(_ project: ProjectSummary) -> some View {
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
            Text(project.updatedAt.formatted(.dateTime.locale(Locale(identifier: "en_US")).month(.abbreviated)
                .day().year().hour().minute()))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private func tile<Artwork: View, Title: View>(@ViewBuilder artwork: @escaping (CGSize) -> Artwork,
                                                  @ViewBuilder title: () -> Title) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                artwork(geometry.size).frame(width: geometry.size.width, height: geometry.size.height)
            }
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .background(Color.black.opacity(0.55))
            VStack(alignment: .leading, spacing: 4) {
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
