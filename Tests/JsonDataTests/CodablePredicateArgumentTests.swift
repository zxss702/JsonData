import Foundation

import XCTest

@testable import JsonDataCore



private enum CodablePredicateKind: String, Codable {

    case user

    case agent

}



@Model

private final class CodablePredicateRecord {

    var name: String

    var kind: CodablePredicateKind



    init(name: String, kind: CodablePredicateKind) {

        self.name = name

        self.kind = kind

    }

}



final class CodablePredicateArgumentTests: XCTestCase {

    func testCodableEnumArgumentMatchesItsPersistedJSONRepresentation() throws {

        let directory = FileManager.default.temporaryDirectory

            .appendingPathComponent("JsonDataCodablePredicate-\(UUID().uuidString)", isDirectory: true)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: directory) }



        let container = try ModelContainer(

            for: CodablePredicateRecord.self,

            configurations: ModelConfiguration(url: directory.appendingPathComponent("db.sqlite"))

        )

        let context = ModelContext(container)

        context.insert(CodablePredicateRecord(name: "one", kind: .user))

        context.insert(CodablePredicateRecord(name: "two", kind: .user))

        context.insert(CodablePredicateRecord(name: "hidden", kind: .agent))

        try context.save()



        let user = CodablePredicateKind.user

        let descriptor = FetchDescriptor<CodablePredicateRecord>(

            predicate: #Predicate<CodablePredicateRecord> { $0.kind == user }

        )

        let matches = try ModelContext(container).fetch(descriptor)



        XCTAssertEqual(Set(matches.map(\.name)), ["one", "two"])

    }

}
