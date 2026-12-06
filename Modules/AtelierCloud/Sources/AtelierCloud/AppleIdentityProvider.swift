import AuthenticationServices
import Foundation

@MainActor
public struct AppleIdentityProvider: AppleIdentityChecking {
    public init() {}

    public static var credentialRevokedNotification: Notification.Name {
        ASAuthorizationAppleIDProvider.credentialRevokedNotification
    }

    /// Use from SignInWithAppleButton's completion; UI/presentation belongs to the app.
    public func identity(from authorization: ASAuthorization) throws -> AppleIdentity {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
            throw CloudFailure.invalidCredential
        }
        return try AppleIdentity(userID: credential.user)
    }

    public func credentialState(for identity: AppleIdentity) async throws -> AppleCredentialState {
        try Task.checkCancellation()
        let state: ASAuthorizationAppleIDProvider.CredentialState
        do {
            state = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: identity.userID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CloudFailure.recoverable(.identityCheck, retryAfter: nil)
        }
        try Task.checkCancellation()
        switch state {
        case .authorized: return .authorized
        case .revoked: return .revoked
        case .notFound: return .notFound
        case .transferred: return .transferred
        @unknown default: throw CloudFailure.recoverable(.identityCheck, retryAfter: nil)
        }
    }
}
