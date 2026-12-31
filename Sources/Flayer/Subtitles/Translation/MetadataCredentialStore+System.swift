// Construct the platform store on the credential-backend side of the adapter.
// Metadata lookup itself needs only the credential protocol and remains injectable.
extension MetadataCredentialStore {
    static func system(service: String) -> Self {
        Self(TranslationCredentialStore(service: service))
    }
}
