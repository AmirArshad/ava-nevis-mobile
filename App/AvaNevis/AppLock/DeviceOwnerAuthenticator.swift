import LocalAuthentication

enum AuthenticationMethod: Hashable, Sendable {
    /// "Face ID", "Touch ID" or "Optic ID".
    case biometrics(name: String)
    case passcodeOnly
    /// The device has no passcode.
    case none
}

enum AuthenticationPolicy: Hashable, Sendable {
    case biometrics
    case biometricsOrPasscode
}

enum AuthenticationOutcome: Hashable, Sendable {
    case success
    case cancelled
    case failed
    /// This way is not available now, or the user asked for the passcode.
    case unavailable
}

@MainActor
protocol DeviceOwnerAuthenticating {
    /// Never shows a prompt.
    func method() -> AuthenticationMethod
    /// Shows the system's prompt.
    func authenticate(with policy: AuthenticationPolicy, reason: String) async -> AuthenticationOutcome
}

/// The real prompt. NOT PROVEN: neither tests nor an unattended simulator can
/// answer it, so nothing here has run.
struct DeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
    func method() -> AuthenticationMethod {
        let context = LAContext()
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            switch context.biometryType {
            case .touchID: return .biometrics(name: "Touch ID")
            case .opticID: return .biometrics(name: "Optic ID")
            default: return .biometrics(name: "Face ID")
            }
        }
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) ? .passcodeOnly : .none
    }

    func authenticate(with policy: AuthenticationPolicy, reason: String) async -> AuthenticationOutcome {
        // A new context each time, so an earlier success is never reused.
        let context = LAContext()
        let systemPolicy: LAPolicy = policy == .biometrics
            ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        do {
            return try await context.evaluatePolicy(systemPolicy, localizedReason: reason) ? .success : .failed
        } catch let error as LAError {
            return Self.outcome(for: error.code)
        } catch {
            return .failed
        }
    }

    static func outcome(for code: LAError.Code) -> AuthenticationOutcome {
        switch code {
        case .userCancel, .appCancel, .systemCancel: .cancelled
        case .userFallback, .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout, .passcodeNotSet: .unavailable
        default: .failed
        }
    }
}
