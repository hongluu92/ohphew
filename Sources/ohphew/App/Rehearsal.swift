// Drives the real window from a script and photographs it. Debug builds only.
#if TESTHOOKS
import AppKit
import SwiftUI

extension AppDelegate {
    /// OHPHEW_REHEARSE="protect:DIR run:SCRIPT alarm:a.png panelundo shot:b.png undo quit": uses the app's own buttons and draws it to files.
    func rehearse() {
        guard let script = ProcessInfo.processInfo.environment["OHPHEW_REHEARSE"] else { return }
        NSStatusBar.system.removeStatusItem(status)  // not to be mistaken for the real app; isVisible would be remembered, also for the real one
        /// Asks the window server, which also draws the toolbar and materials. An app may do that for its own windows without permission.
        func photo(_ w: NSWindow?, _ file: String) {
            typealias Take = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let w, let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
                  let image = unsafeBitCast(f, to: Take.self)(.null, 1 << 3, UInt32(w.windowNumber), 1 << 0 | 1 << 4)?.takeRetainedValue() else { print("no photo for \(file)"); return }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        func draw(_ w: NSWindow?, _ file: String) {
            guard let view = w?.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { print("nothing to draw for \(file)"); return }
            // The window's own background is not part of its content, so paint it first.
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            view.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill(); view.bounds.fill() }
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        Task {
            for step in script.split(separator: ";").map(String.init) {
                try? await Task.sleep(for: .seconds(1))
                while model.busy != nil { try? await Task.sleep(for: .seconds(0.05)) }
                let part = step.split(separator: ":", maxSplits: 1).map(String.init), arg = part.count > 1 ? part[1] : ""
                switch part[0] {
                case "protect": model.protect([arg]); while model.files == 0 { try? await Task.sleep(for: .seconds(0.05)) }
                case "run": let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", arg]; try? p.run()
                case "alarm": for _ in 0..<200 where panel == nil { try? await Task.sleep(for: .seconds(0.05)) }; try? await Task.sleep(for: .seconds(0.5)); draw(panel, arg)
                case "panelundo": (panel?.contentView as? NSHostingView<AlarmView>)?.rootView.undo()
                case "mine": (panel?.contentView as? NSHostingView<AlarmView>)?.rootView.close(); print("asked:", (panel?.contentView as? NSHostingView<StopView>)?.rootView.folder ?? "nothing")
                case "space": print("space:", spacePanel == nil ? "none" : "shown", model.free == nil ? "enough" : "low", model.trimmed == nil ? "kept" : "trimmed"); if !arg.isEmpty { draw(spacePanel, arg) }
                case "seen": spacePanel?.close(); spacePanel = nil; model.seenTrimmed()
                case "stop": (panel?.contentView as? NSHostingView<StopView>)?.rootView.stop()
                case "keep": (panel?.contentView as? NSHostingView<StopView>)?.rootView.keep()
                case "again": model.protectAgain(arg)
                case "moments": for _ in 0..<1200 where model.moments.count < Int(arg)! { try? await Task.sleep(for: .seconds(0.05)) }
                case "ready": for _ in 0..<1200 where model.changing || !model.ready { try? await Task.sleep(for: .seconds(0.05)) }
                case "panel": print("panel:", panel == nil ? "none" : "shown")
                case "everything": model.restore()
                case "undo": model.undoRestore()
                case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                case "gaps": model.newest?.cloudOnly = 3; model.newest?.skipped = ["/private.key"]; model.startsAtLogin = false
                case "folders": model.showFolders = arg != "off"; try? await Task.sleep(for: .seconds(0.6))
                case "add": model.add([arg])
                case "remove": model.remove(arg)
                case "sheet": for _ in 0..<200 where window.attachedSheet == nil { try? await Task.sleep(for: .seconds(0.05)) }; photo(window.attachedSheet, arg)
                case "pause": pause(); while model.changing { try? await Task.sleep(for: .seconds(0.05)) }
                case "status": while model.changing { try? await Task.sleep(for: .seconds(0.05)) }; print(model.config.folders.map(lastName), model.error ?? "ok")
                case "state": print("state:", window.title, "|", window.subtitle, "|", model.moments.count, "|", bar?.items.first { $0.itemIdentifier.rawValue == "status" }?.toolTip?.prefix(24) ?? "")
                case "size": let p = arg.split(separator: "x").compactMap { Double($0) }; window.setContentSize(NSSize(width: p[0], height: p[1]))
                case "return": if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { _ = window.performKeyEquivalent(with: e); window.sendEvent(e) }
                case "menus":
                    for m in NSApp.mainMenu!.items { m.submenu!.update(); print(m.submenu!.title, m.submenu!.items.filter { !$0.isSeparatorItem }.map { "\($0.title)\($0.isEnabled ? "" : " (off)")" }) }
                case "old":
                    guard let c = model.lines.first(where: { lastName($0.change.path) == arg })?.change else { print("no line \(arg)"); break }
                    model.showOld(c)
                    for _ in 0..<100 where model.preview == nil && model.error == nil { try? await Task.sleep(for: .seconds(0.05)) }
                    try? await Task.sleep(for: .seconds(1))
                    print("old \(arg):", model.previews.count, model.preview.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "none", model.error ?? "", "panel:", NSApp.windows.contains { $0.className.contains("QLPreview") && $0.isVisible })
                    model.preview = nil
                case "pick": model.selected = Set(model.moments.prefix(Int(arg)!).map(\.id))
                case "shot": photo(window, arg)
                case "sidebar": NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: window.contentViewController, from: nil)
                case "front": open()
                case "expand": model.expanded = Set(model.groups.map(\.id))
                case "check": model.chosen = [0]
                default: print("unknown step \(step)")
                }
            }
            NSApp.terminate(nil)
        }
    }
}
#endif
