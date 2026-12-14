import Foundation
/// Saving stages a fresh generation before the matching Review JSON points to it.
protocol HistoryContract: Sendable {
    func stage(_ review: ReactionReview, source: String) throws -> String
    func read(source: String, generation: String) throws -> ReactionReview
    func prune(source: String, keeping generation: String?) throws
}
