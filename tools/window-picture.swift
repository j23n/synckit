// Prints the window number of a process, for `screencapture -l`.
import CoreGraphics
import Foundation

let process = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 0
let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let mine = windows.filter { $0[kCGWindowOwnerPID as String] as? Int == process && $0[kCGWindowLayer as String] as? Int == 0 }
let largest = mine.max { height($0) < height($1) }
func height(_ window: [String: Any]) -> Double { (window[kCGWindowBounds as String] as? [String: Double])?["Height"] ?? 0 }
guard let number = largest?[kCGWindowNumber as String] as? Int else { exit(1) }
print(number)
