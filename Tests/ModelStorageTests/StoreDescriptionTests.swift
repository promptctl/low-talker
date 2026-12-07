import Foundation
import ModelStorage
import Testing

private enum Part: String, StorePart {
    case weights, companion
    case invalid = ".."
}

private enum Description: String, StoredModel, CaseIterable {
    case empty, repeated, noWeights, unsafePart
    case unsafeModel = "../model"

    var parts: [Part] {
        switch self {
        case .empty: []
        case .repeated: [.weights, .weights]
        case .noWeights: [.companion]
        case .unsafePart: [.weights, .invalid]
        case .unsafeModel: [.weights]
        }
    }
}

@Test(arguments: Description.allCases)
private func invalidDescriptionsCannotCertifyOrOpenFiles(_ description: Description) {
    let store = ModelStore<Description>(directory: URL.temporaryDirectory.appending(component: UUID().uuidString))
    #expect(throws: ModelStoreError<Description>.invalidDescription(model: description, parts: description.parts)) {
        try store.presence(of: description)
    }
}
