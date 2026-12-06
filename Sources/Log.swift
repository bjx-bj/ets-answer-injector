import Foundation
import SwiftUI

/// Very small append-only logger that the UI observes.
final class Log: ObservableObject {
    static let shared = Log()

    @Published private(set) var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)"
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > 3000 { self.lines.removeFirst(1000) }
        }
        NSLog("[ets-injector] %@", message)
    }

    func clear() {
        DispatchQueue.main.async { self.lines.removeAll() }
    }
}

func log(_ message: String) { Log.shared.add(message) }

func logf(_ format: String, _ args: CVarArg...) {
    Log.shared.add(String(format: format, arguments: args))
}
