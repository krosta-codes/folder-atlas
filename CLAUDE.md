# Folder Atlas

Read ../app-standard/STANDARD.md. Use a separate git worktree per parallel worker. App.swift owns SwiftUI navigation and scan lifetime. Scan.swift owns traversal and ranking. StorageMap.swift renders the segments. Glyph.swift uses the sibling app-icons renderer. tests/Check.swift works only on temporary synthetic fixtures.

Run sh build.sh then python3 ../app-standard/check.py . and git diff --check. Confirm map drill-down, Back and Largest files using synthetic folders. Never test cleanup on personal data. ATLAS_FIXTURE is a UI test build flag only and requires a synthetic path argument. The regular app opens a picker.

The command line tools may lack SwiftUI State macros. Keep ObservableObject for the current toolchain. Ignore generated bundles, checks and .build.
