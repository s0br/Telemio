import Foundation

struct ReviewContext {
    var review = ReactionReview()
    var undo: [ReactionReview] = []
    var dirty = false

    mutating func change(_ apply: (inout ReactionReview) -> Void) {
        let before = review
        apply(&review)
        if before != review {
            undo.append(before)
            if undo.count > 32 { undo.removeFirst() }
            dirty = true
        }
    }
    mutating func undoLast() {
        guard let last = undo.popLast() else { return }
        review = last
        dirty = true
    }
}
