/// Keep diagnostics separate from recovery. Only fixed, non-sensitive instructions go on the wire.
enum RecoveryReason: String {
    case foregroundReadback = "foreground_readback_required"
    case foregroundExplanation = "foreground_explanation_required"
    case receiptInvalid = "receipt_invalid"
    case targetChanged = "target_changed"
    case staleTarget = "stale_target"
    case authentication = "authentication_required"
    case protectedSurface = "protected_surface"
    case accessibility = "accessibility_required"
    case approvalDenied = "approval_denied"
    case approvalTimeout = "approval_timeout"
    case cancelled
    case partialExecution = "partial_execution"
    case resourceBusy = "resource_busy"
    case unknown

    var protected: Bool { self == .authentication || self == .protectedSurface }

    func forPartialExecution() -> Self {
        switch self {
        case .authentication, .protectedSurface, .accessibility, .approvalDenied, .approvalTimeout, .cancelled: return self
        default: return .partialExecution
        }
    }

    var instruction: (action: String, resume: String, hint: String) {
        switch self {
        case .foregroundReadback:
            return ("inspect", "same_window_observed", "Read the same window with get_app_state without query. Check the prior effect before considering a reversible retry.")
        case .foregroundExplanation:
            return ("correct_request", "distinct_evidence", "Supply distinct expected and observed results only if the readback shows the action failed. Never invent a difference or repeat an uncertain action.")
        case .receiptInvalid, .targetChanged:
            return ("reconcile", "outcome_verified", "Check what happened in the intended window. Never repeat input just to obtain a receipt.")
        case .staleTarget:
            return ("inspect", "fresh_state", "Read the window again with get_app_state and use its current numbers, capture_id and coordinates.")
        case .authentication:
            return ("ask_user", "user_confirmed_then_verify", "Ask the user to authenticate directly in the app. Offer Tutor or pause. Never request secrets in chat. After confirmation, check a non-sensitive success signal.")
        case .protectedSurface:
            return ("ask_user", "user_confirmed_then_verify", "Ask the user to perform this step directly. Offer Tutor or pause. After confirmation, check the outcome outside the protected surface.")
        case .accessibility:
            return ("ask_user", "permission_verified", "Ask the user to enable mac-cu in System Settings > Privacy & Security > Accessibility or pause. Check permission before resuming.")
        case .approvalDenied, .approvalTimeout, .cancelled:
            return ("stop", "none", "Tell the user which task stopped. Do not retry, request approval again or use a workaround.")
        case .partialExecution:
            return ("reconcile", "outcome_verified", "Check completed and uncertain effects before continuing. Never replay the batch.")
        case .resourceBusy:
            return ("inspect", "resource_available", "Wait for the current owner to finish. Check the target again before continuing.")
        case .unknown:
            return ("stop", "none", "Explain what remains unfinished and the reported problem. Do not automatically repeat the action.")
        }
    }
}

struct ToolError: Error {
    let message: String
    let reason: RecoveryReason
    var stale: Bool { reason == .staleTarget }

    init(_ message: String, reason: RecoveryReason = .unknown) {
        self.message = message
        self.reason = reason
    }
}
