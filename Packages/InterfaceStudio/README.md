# Interface Studio

This local Swift package supports SwiftUI and AppKit on macOS 14 and later. Add this directory as a local SwiftPM dependency and link the InterfaceStudio product. For an independent build, vendor the package without its .build cache. Folder Atlas uses the same sources as a static library in build.sh.

## SwiftUI

```swift
import SwiftUI
import InterfaceStudio

struct Home: View {
    var body: some View {
        VStack {
            StudioText("home.title", "Overview").font(.title)
            Button("Refresh") { /* existing action */ }
                .studioElement("home.refresh", "Refresh button")
        }
        .studioRoot("Home")
    }
}
```

Attach `.commands { StudioCommands() }` to the window scene. Pass a closure to StudioCommands to bring the inspector window forward when needed. For a popover, attach `.studioRoot("Menu bar", satellite: true) { openWindow(id: "main") }`. The main window hosts the inspector. Use InterfaceStudio.shared.toggle() for a Settings entry and .pick() for a shortcut.

Use StudioText for editable static copy. Tag other controls with studioElement to enable styling and notes. Register stable IDs independent of user content. Keep root modifiers outside the elements they track. The smallest registered element at the pointer wins. Choose the parent from the inspector list when needed.

## AppKit

Retain the bridge for the lifetime of the app. Register controls after constructing them. Add the Developer submenu after registration.

```swift
import AppKit
import InterfaceStudio

@MainActor final class AppTools {
    let inspector = StudioAppKit()
    func install(button: NSButton, item: NSMenuItem, menu: NSMenu) {
        inspector.register(button, id: "home.start", label: "Start button",
                           screen: "Home", buttonTitle: "Start")
        inspector.register(item, id: "menu.settings", title: "Settings…", screen: "Menu")
        menu.addItem(inspector.developerMenu())
    }
}
```

The AppKit picker uses an app-local event monitor. Native menu items support title changes and notes from the Developer submenu. Registered NSViews use opacity and layer transforms to preserve constraints. Padding scales content inward on native views. Only opt static titles into editing.

## Data and review

The inspector starts disabled. Save style keeps a local override across launches. Undo and redo retain up to 30 changes in memory. Reset all styles leaves notes untouched.

Review data lives under the app's Application Support directory in the bundle ID folder at InterfaceStudio/review.json. The file contains user-entered text, source locations, screen names and saved styles. Exclude credentials, private paths, live user content and destructive confirmation controls. A corrupt file is preserved and further writes are blocked.

Copy AI brief puts unresolved comments, instructions and saved styles on the clipboard. The app does not execute instructions, send requests or edit source. Verify the element ID before acting on a line reference. After implementing a change in source, reset the corresponding local style and resolve its instruction.

## Verification

Run swift build from this directory. Folder Atlas tests/StudioCheck.swift covers nested picking, reversible styles, comments, AI briefs, native title changes, persistence, invalid data and offscreen panel rendering. For each adopting app verify menu access, picking without invoking actions, local overrides across launches and normal behavior when the inspector exits.
