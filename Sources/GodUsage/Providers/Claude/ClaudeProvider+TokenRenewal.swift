import Foundation

/// The guarded token renewal `fetchLiveUsage` and the reset claim share (see `ClaudeTokenRenewal`).
extension ClaudeProvider {
    /// The renewal error for a lapsed credential, named after the app that owns it.
    func renewalError(for state: ClaudeCredentialState) -> ClaudeAuthError {
        state.source == .desktop ? .desktopTokenExpired : .loginRenewalRequired
    }

    /// One guarded renewal attempt for this credential's store, with a per-store cooldown after a
    /// failed attempt so a revoked chain isn't retried every cycle. The renewal's blocking work
    /// (keychain reads, a possible helper subprocess) runs off the main actor.
    func renewToken(for state: ClaudeCredentialState) async -> ClaudeOAuth? {
        let key: String
        switch state.source {
        case .keychainCurrentUser(let service): key = "keychain:\(service)"
        case .file: key = "file"
        case .keychainLegacy, .desktop, .environment: return nil
        }
        if let until = tokenRenewalCooldownUntil[key], now() < until {
            return nil
        }
        let renewal = tokenRenewal
        let path = authStore.renewalCredentialsPath()
        let outcome = await Task.detached(priority: .utility) {
            await renewal.renew(state: state, credentialsFilePath: path)
        }.value
        switch outcome {
        case .renewed(let oauth), .adopted(let oauth):
            tokenRenewalCooldownUntil[key] = nil
            return oauth
        case .skipped:
            return nil
        case .attemptFailed:
            tokenRenewalCooldownUntil[key] = now().addingTimeInterval(ClaudeTokenRenewal.attemptCooldown)
            return nil
        }
    }
}
