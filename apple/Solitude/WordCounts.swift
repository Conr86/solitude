/// Every document's word count, by document ID, and how many words the session
/// has added. A session starts when the app opens, or when the user says so.
struct WordCounts: Equatable {
    private(set) var words: [String: Int] = [:]
    /// Each document's count when the session started.
    private var atStart: [String: Int] = [:]

    /// Words added since the session started, less words cut, over every
    /// document. Never negative: a session spent cutting has written nothing.
    var session: Int {
        max(0, words.reduce(0) { $0 + $1.value - (atStart[$1.key] ?? 0) })
    }

    /// A document's count as it was before this session touched it. Does
    /// nothing if the document has been counted already.
    mutating func found(_ id: String, _ count: Int) {
        guard words[id] == nil else { return }
        words[id] = count
        atStart[id] = count
    }

    mutating func found(_ counts: [String: Int]) {
        for (id, count) in counts { found(id, count) }
    }

    /// A document's count after an edit.
    mutating func changed(_ id: String, _ count: Int) {
        words[id] = count
    }

    mutating func startSession() {
        atStart = words
    }
}
