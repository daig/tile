import CoreGraphics
import Foundation

struct GridAssignment: Codable, Equatable {
    let firstRow: Int
    let lastRow: Int
    let firstColumn: Int
    let lastColumn: Int
    let rowCount: Int?
    let columnCount: Int?

    var resolvedRowCount: Int { rowCount ?? 4 }
    var resolvedColumnCount: Int { columnCount ?? 4 }
}

@MainActor
final class TilingStore {
    static let shared = TilingStore()

    private struct Record: Codable {
        let windowID: CGWindowID
        let processIdentifier: pid_t
        let title: String
        let assignment: GridAssignment
        let updatedAt: Date
    }

    private let defaultsKey = "tile.windowAssignments"
    private var records: [Record]

    private init() {
        guard
            let data = UserDefaults.standard.data(forKey: defaultsKey),
            let decoded = try? JSONDecoder().decode([Record].self, from: data)
        else {
            records = []
            return
        }
        records = decoded
    }

    func assignment(for window: WindowTarget) -> GridAssignment? {
        records.last {
            $0.windowID == window.id
                && $0.processIdentifier == window.processIdentifier
        }?.assignment
    }

    func record(
        window: WindowTarget,
        firstRow: Int,
        lastRow: Int,
        firstColumn: Int,
        lastColumn: Int,
        rowCount: Int,
        columnCount: Int
    ) {
        records.removeAll {
            $0.windowID == window.id
                && $0.processIdentifier == window.processIdentifier
        }
        records.append(
            Record(
                windowID: window.id,
                processIdentifier: window.processIdentifier,
                title: window.title,
                assignment: GridAssignment(
                    firstRow: firstRow,
                    lastRow: lastRow,
                    firstColumn: firstColumn,
                    lastColumn: lastColumn,
                    rowCount: rowCount,
                    columnCount: columnCount
                ),
                updatedAt: Date()
            )
        )

        if records.count > 256 {
            records = Array(
                records.sorted { $0.updatedAt > $1.updatedAt }.prefix(256)
            )
        }
        persist()
    }

    func removeAssignment(for window: WindowTarget) {
        records.removeAll {
            $0.windowID == window.id
                && $0.processIdentifier == window.processIdentifier
        }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(records) else {
            return
        }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
