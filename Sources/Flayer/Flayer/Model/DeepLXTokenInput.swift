import SwiftUI

/// Keeps a draft tied to the validated origin for which it was entered.
struct DeepLXTokenInput {
    private(set) var address: String
    private let account: String?
    private let hasStoredToken: Bool
    private var text: String?

    init() {
        address = ""
        account = nil
        hasStoredToken = false
    }

    @MainActor
    init(address: String, service: FlayerTranslationController) {
        self.address = address
        let endpoint = DeepLXConfiguration.validatedEndpoint(address)
        account = endpoint.flatMap { DeepLXConfiguration.tokenAccount(for: $0) }
        hasStoredToken = !FlayerUITestEnvironment.requested
            && (endpoint.map { service.hasDeepLXToken(endpoint: $0) } ?? false)
    }

    @MainActor
    mutating func updateAddress(_ address: String, service: FlayerTranslationController) {
        if matchesOrigin(of: address) {
            self.address = address
        } else {
            self = DeepLXTokenInput(address: address, service: service)
        }
    }

    private func matchesOrigin(of address: String) -> Bool {
        guard let account, let endpoint = DeepLXConfiguration.validatedEndpoint(address) else { return false }
        return DeepLXConfiguration.tokenAccount(for: endpoint) == account
    }

    @MainActor
    func fieldText(for address: String) -> String {
        guard matchesOrigin(of: address) else { return "" }
        return text ?? (hasStoredToken ? OpenAICompatibleSettingsModel.storedMask : "")
    }

    mutating func setText(_ text: String, for address: String) {
        guard matchesOrigin(of: address) else { return }
        self.text = text
    }

    @MainActor
    func typedToken(for address: String) -> String? {
        guard matchesOrigin(of: address), var text else { return nil }
        let mask = OpenAICompatibleSettingsModel.storedMask
        if hasStoredToken, text.hasPrefix(mask) { text.removeFirst(mask.count) }
        guard !text.isEmpty, !text.contains("•") else { return nil }
        return text
    }
}

extension Binding where Value == DeepLXTokenInput {
    @MainActor
    func deepLXTokenText(for address: String) -> Binding<String> {
        Binding<String>(get: { wrappedValue.fieldText(for: address) },
                        set: { wrappedValue.setText($0, for: address) })
    }
}
