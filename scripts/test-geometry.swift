import Foundation
import CoreGraphics

@main
struct GeometryTests {
    static func main() {
        var failures = 0
        var checks = 0
        func check(_ condition: Bool, _ name: String) {
            checks += 1
            if condition { print("PASS: " + name) }
            else { failures += 1; print("FAIL: " + name) }
        }
        let wide = CGRect(x: 0, y: 0, width: 3840, height: 1600)
        let below = CGRect(x: 939, y: 1600, width: 1920, height: 1080)
        let right = CGRect(x: 3840, y: -223, width: 1440, height: 2560)
        check(RelocationGeometry.target(frame: wide, others: [below, right], edge: .bottom, preferred: 1920)
              == CGPoint(x: 3349.5, y: 1599), "avoids partially covered bottom edge")
        check(RelocationGeometry.target(frame: wide, others: [], edge: .bottom, preferred: 1920)
              == CGPoint(x: 1920, y: 1599), "preserves exposed preferred position")
        check(RelocationGeometry.target(frame: wide, others: [CGRect(x: 0, y: 1600, width: 3840, height: 100)],
              edge: .bottom, preferred: 1920) == nil, "rejects fully blocked bottom edge")
        check(RelocationGeometry.target(frame: wide, others: [right], edge: .right, preferred: 800)
              == nil, "rejects fully blocked right edge")
        check(RelocationGeometry.target(frame: wide, others: [below], edge: .left, preferred: 800)
              == CGPoint(x: 1, y: 800), "uses exposed left edge")
        let overlapping = CGRect(x: 500, y: 1600, width: 1500, height: 100)
        check(RelocationGeometry.target(frame: wide, others: [below, overlapping], edge: .bottom, preferred: 1920)
              == CGPoint(x: 3349.5, y: 1599), "subtracts overlapping neighbors")
        check(RelocationGeometry.target(frame: wide, others: [], edge: .bottom, preferred: 1)
              == CGPoint(x: 1920, y: 1599), "avoids corner trigger")

        // This Mac's actual four-display layout (CoreGraphics logical points).
        let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let msi = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let laptop = CGRect(x: 1920, y: 1080, width: 1512, height: 982)
        check(RelocationGeometry.target(frame: primary, others: [left, msi, laptop], edge: .bottom, preferred: 960)
              == CGPoint(x: 960, y: 1079), "primary display remains reachable on this Mac")
        let msiTarget = RelocationGeometry.target(frame: msi, others: [primary, left, laptop], edge: .bottom, preferred: 2880)
        check(msiTarget == CGPoint(x: 3636, y: 1079), "MSI uses exposed edge beside this MacBook")
        check(RelocationGeometry.target(frame: laptop, others: [primary, left, msi], edge: .bottom, preferred: 2676)
              == CGPoint(x: 2676, y: 2061), "built-in display bottom remains reachable")
        print("\(checks - failures)/\(checks) geometry checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
