import SwiftUI

/// The sidebar: the moments when something changed.
struct TimelineView: View {
    @ObservedObject var model: Model
    var body: some View {
        if model.moments.isEmpty, model.waiting { Color.clear } else if model.moments.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "clock").font(.system(size: 30)).foregroundStyle(.secondary)
                Text("Nothing has changed yet").quiet()
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { scroll in List(selection: $model.selected) {
                ForEach(model.days, id: \.day) { d in
                    Section { ForEach(d.moments) { row($0) } } header: { Text(model.name(ofDay: d.day)).quiet() }
                }
            }.listStyle(.sidebar)
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in model.objectWillChange.send() }  // today becomes yesterday
                // A new moment is added above what is on screen, so bring it into view.
                .onChange(of: model.moments.first?.id) { top in
                    if let top, model.moments.prefix(3).contains(where: { model.selected.contains($0.id) }) { DispatchQueue.main.async { scroll.scrollTo(top, anchor: .top) } }
                }
                .onChange(of: model.selected) { now in if now.count == 1, let id = now.first { DispatchQueue.main.async { scroll.scrollTo(id) } } } }
        }
    }

    func row(_ m: Checkpoint) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(m.summary).fontWeight(.semibold).lineLimit(2).foregroundStyle(.primary.opacity(0.9))  // plain text fades too much in a window that is not in front
                Spacer()
                if model.restored[m.id] == nil, m.alarming { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel(m.manyDeleted ? "Many files deleted" : "Many files overwritten") }
            }
            Text(model.time(m, day: false) + (m.byUndo ? " · you restored" : m.whilePaused == true ? " · while paused" : "")).font(.callout).quiet()
            Text(m.names.joined(separator: ", ")).font(.caption).quiet().lineLimit(1)
            if let all = model.restored[m.id] {
                HStack(spacing: 4) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text(all ? "Restored" : "Partly restored").quiet() }.font(.caption)
            } else if let c = m.culprit { Text(c.words).font(.caption).quiet().lineLimit(2)
            } else if m.alarming, !m.agents.isEmpty { Text(m.agents.joined(separator: ", ") + " running").font(.caption).quiet().lineLimit(2) }
        }.padding(.vertical, 3).help(m.summary + (m.culprit.map { "\n\($0.words)" } ?? "") + (m.agents.isEmpty ? "" : "\n\(m.agents.joined(separator: ", ")) running at the time. macOS does not reveal which app made a change."))
    }
}
