# Folder Atlas

Read ../app-standard/STANDARD.md. Use a separate git worktree per parallel worker. App.swift owns SwiftUI navigation and scan lifetime. AtlasStyle.swift contains the sidebar, illustrations, gradients and section styling. Scan.swift owns traversal and ranking. StorageMap.swift renders the segments. Glyph.swift uses the sibling app-icons renderer. Review.swift and ReviewPane.swift integrate Rules.swift, Duplicates.swift and SafeTrash.swift. All tests under tests/ use synthetic fixtures. Trash tests inject a fake move. Never automate a move against the production binary.

Preferences.swift provides Settings and local update checks. Version.swift handles numeric comparisons. VERSION is the sole version source. Run sh build.sh then python3 ../app-standard/check.py . and python3 ../app-standard/check.py --conventions . and git diff --check. Confirm map drill-down, Back and Largest files using synthetic folders. Never test cleanup on personal data. ATLAS_FIXTURE is a UI test build flag only and requires a synthetic path argument. The regular app defaults to Scan My Mac with an optional picker. ScanView.swift renders progress. Never point automated scanning tests at the real startup disk.

The command line tools may lack SwiftUI State macros. Keep ObservableObject for the current toolchain. Ignore generated bundles, checks and .build.
