import Foundation

public struct SchoolNotification: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var body: String?
    public var date: Date?
    public var fullText: String?
    public var sender: String?

    public init(id: String, title: String, body: String? = nil, date: Date? = nil, fullText: String? = nil, sender: String? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.date = date
        self.fullText = fullText
        self.sender = sender
    }
}
