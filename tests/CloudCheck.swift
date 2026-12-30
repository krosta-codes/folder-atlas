// sources: Cloud.swift
import Foundation
@main struct CloudCheck {
    static func main() {
        for mask in 0..<32 {
            let eligible = CloudCopy.canOffload(ubiquitous: mask & 1 != 0, uploaded: mask & 2 != 0,
                current: mask & 4 != 0, busy: mask & 8 != 0, conflicts: mask & 16 != 0)
            precondition(eligible == (mask == 7))
        }
        precondition(CloudCopy(URL(fileURLWithPath: "/private/tmp/not-an-icloud-copy")) == nil)
        print("PASS all 32 iCloud state combinations and non-cloud rejection, no real offload")
    }
}
