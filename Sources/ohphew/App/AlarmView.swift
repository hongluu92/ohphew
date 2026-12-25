import SwiftUI

/// "132 files were just deleted" (or overwritten) in the corner of the screen. A plain panel, so it needs no notification permission.
struct AlarmView: View {
    let moment: Checkpoint, undo: () -> Void, show: () -> Void, close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: moment.manyDeleted ? "trash.circle.fill" : "pencil.circle.fill").font(.system(size: 34)).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(moment.manyDeleted ? "\(moment.lost ?? moment.deleted) files were just deleted" : "\(moment.rewritten ?? moment.edited ?? 0) files were just overwritten").font(.headline)
                    Text(moment.names.joined(separator: ", ")).font(.callout).quiet().lineLimit(1)
                }
            }
            if let c = moment.culprit {
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.likely ? "Likely \(c.agent)" : "\(c.agent) was running").font(.callout.weight(.semibold))
                    Text(c.short).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("Restore reverses everything that changed \(moment.span), including your own edits: \(moment.summary). Later work is kept.").font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("It Was Me", action: close); Spacer()
                Button("Show", action: show)
                // Drawn by hand: a system button would be grey because this panel never takes the keyboard.
                Button(action: undo) { Label("Restore", systemImage: "arrow.uturn.backward").fontWeight(.semibold).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 5).background(Color.accentColor, in: Capsule()) }.buttonStyle(.plain)
            }
        }.padding(16).frame(width: 360).ignoresSafeArea()
    }
}

/// Before old history has to go, so that there is time to do something about it.
struct SpaceView: View {
    let free: Int64, manage: () -> Void, close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.exclamationmark").font(.system(size: 28)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Your disk is almost full").font(.headline)
                    Text("\(Model.size(free)) free").font(.callout).quiet()
                }
            }
            Text(Model.spaceMeaning).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Later", action: close); Button("Free Up Space…", action: manage) }
        }.padding(16).frame(width: 360).ignoresSafeArea()
    }
}

/// Asked after "It Was Me" for the same folder a second time.
struct StopView: View {
    let folder: String, stop: () -> Void, keep: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "shield.slash").font(.system(size: 28)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Model.stopQuestion(folder)).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(pretty(folder)).font(.callout).quiet().lineLimit(1).truncationMode(.middle)
                }
            }
            Text(Model.stopMeaning).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Stop Protecting", action: stop); Button("Keep Protecting", action: keep) }
        }.padding(16).frame(width: 360).ignoresSafeArea()
    }
}

extension Checkpoint {
    /// "from 14:02 to 14:05"; with seconds when that is the same minute.
    var span: String {
        let start = since ?? time, day = Calendar.current.isDate(start, inSameDayAs: time)
        let show = { (d: Date, s: Date.FormatStyle.TimeStyle) in d.formatted(date: day ? .omitted : .abbreviated, time: s) }
        let short = (show(start, .shortened), show(time, .shortened))
        return short.0 == short.1 ? "from \(show(start, .standard)) to \(show(time, .standard))" : "from \(short.0) to \(short.1)"
    }
}
