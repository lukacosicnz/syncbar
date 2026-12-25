import Foundation
import SyncCore

/// An error for the window it happened in: what went wrong and, if the source knows, what to do about it.
struct InlineFailure: Equatable {
    var message: String
    var suggestion: String?

    init(message: String, suggestion: String? = nil) {
        self.message = message
        self.suggestion = suggestion
    }

    init(_ error: any Error) {
        let described = error as? any LocalizedError
        self.init(message: described?.errorDescription ?? error.localizedDescription, suggestion: described?.recoverySuggestion)
    }
}

extension AppModel {
    enum Outcome: Equatable {
        case done
        case cancelled
        case failed(InlineFailure)
    }

    /// `perform`, for a window that reports the failure itself: takes it out of the model again, so that the
    /// menu bar panel doesn't repeat what is already on screen. What the panel had to say before stays there.
    func attempt(_ activity: Activity, failureTitle: String, _ action: @Sendable (any SyncService) async throws -> Void) async -> Outcome {
        let earlier = failure
        if await perform(activity, failureTitle: failureTitle, action) { return .done }
        guard let failure, failure.id != earlier?.id else { return .cancelled }
        self.failure = earlier
        return .failed(InlineFailure(message: failure.title, suggestion: failure.message))
    }
}
