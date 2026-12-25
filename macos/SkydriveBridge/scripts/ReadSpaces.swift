// Read-only snapshot. These private symbols can change between macOS releases.
// Return no display if unavailable. Never infer current Space from cached preferences.
import Foundation
import CoreGraphics

guard let lib = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
      let connection = dlsym(lib, "CGSMainConnectionID"),
      let copyDisplays = dlsym(lib, "CGSCopyManagedDisplaySpaces") else { exit(1) }
let id = unsafeBitCast(connection, to: (@convention(c) () -> UInt32).self)()
let copy = unsafeBitCast(copyDisplays, to: (@convention(c) (UInt32) -> Unmanaged<CFArray>?).self)
guard let displays = copy(id)?.takeRetainedValue() as? [[String: Any]] else { exit(1) }
var result = [[String: Any]]()
for display in displays {
    guard let current = display["Current Space"] as? [String: Any],
          let active = current["ManagedSpaceID"] as? NSNumber,
          let spaces = display["Spaces"] as? [[String: Any]] else { exit(1) }
    let rows = spaces.map { $0.filter { ["ManagedSpaceID", "type"].contains($0.key) } }
    result.append(["Current Space": ["ManagedSpaceID": active], "Spaces": rows])
}
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
