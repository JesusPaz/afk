import Foundation

/// What an agent in a session is doing. `ready` finished while nobody was looking.
public enum SessionActivity: String, Codable { case idle, working, ready }

public struct SessionInfo: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var running: Bool
    public var owner: String
    public var epoch: UInt64
    public var canControl: Bool?
    public var canTerminate: Bool?
    public var controlExpiresAt: Date?
    public var group: SessionGroup?
    public var context: String?
    public var closing: Bool?
    public var canRemove: Bool?
    /// The Mac profile this session belongs to; absent from hosts that predate profiles.
    public var profile: String?
    /// The group's main session, listed first.
    public var main: Bool?
    public var botID: String?
    public var activity: SessionActivity?
    /// When the current work began, by the Mac's clock.
    public var workingSince: Date?
    /// The command in front in a plain terminal.
    public var job: String?
    public init(id: String, name: String, running: Bool, owner: String, epoch: UInt64) {
        self.id = id; self.name = name; self.running = running; self.owner = owner; self.epoch = epoch
    }
}

public struct Message: Codable {
    public var type: String
    public var clientID: String?
    public var sessionID: String?
    public var epoch: UInt64?
    public var sequence: UInt64?
    public var data: String?
    public var events: [TerminalEvent]?
    public var viewportID: String?
    public var historyRows: [TerminalRow]?
    public var historyStart: UInt64?
    public var historyBefore: UInt64?
    /// Rows a phone accepts per history page; absent means the original 64-row pages.
    public var historyLimit: Int?
    public var requestID: String?
    public var historyOffset: UInt64?
    public var historyLength: UInt64?
    public var historyComplete: Bool?
    public var columns: Int?
    public var rows: Int?
    public var owner: String?
    public var name: String?
    public var sessions: [SessionInfo]?
    public var inputAcknowledgements: Bool?
    public var canCreate: Bool?
    /// Profiles and their groups in Mac order: every one for creators, otherwise only those holding a visible session.
    public var profiles: [ProfileInfo]?
    /// Where a `create` request puts the new session. Both absent means Personal, without a group.
    public var profile: String?
    public var groupID: String?
    public var message: String?
    /// Changes each time the Mac app launches; a session id may then name a new shell.
    public var hostEpoch: String?
    /// Sent only to trusted devices, which may add, change, run and delete scheduled agents.
    public var canManageAgents: Bool?
    public var agents: [ScheduledAgent]?
    public var agent: ScheduledAgent?
    public var agentID: String?
    /// Sent only to trusted devices, like agents.
    public var bots: [Bot]?
    public var bot: Bot?
    public var botID: String?
    /// The Mac's customization, without any command.
    public var look: Look?
    public var actionID: String?
    /// Questions waiting for the person. Sent only to trusted devices, like bots. A `recentDecisions` message
    /// carries the earlier ones and `decisionAlert` those to put in front of the person now.
    public var decisions: [Decision]?
    public var sound: Bool?
    public var decisionID: String?
    /// The chosen options; absent dismisses the question without deciding.
    public var answer: [String]?
    public init(_ type: String, sessionID: String? = nil) { self.type = type; self.sessionID = sessionID }
}

public struct HostIdentity: Codable { public let id: String; public let code: String; public let name: String }
public struct Pairing: Codable { public let secret: String; public let expiresAt: String }
public struct ClientCredentials: Codable {
    public let clientID: String
    public let token: String
    public let host: HostIdentity
}
public struct PairedClient: Codable, Identifiable { public let id: String; public let name: String }

public struct ControlLease {
    public private(set) var owner: String = "local"
    public private(set) var epoch: UInt64 = 1
    private var sequence: UInt64 = 0
    public init() {}
    public mutating func claim(_ client: String) {
        owner = client; epoch += 1; sequence = 0
    }
    public mutating func release(_ client: String) {
        guard owner == client else { return }; claim("")
    }
    public mutating func accept(client: String, epoch: UInt64, sequence: UInt64) -> Bool {
        guard !client.isEmpty, client == owner, epoch == self.epoch, sequence > self.sequence else { return false }
        self.sequence = sequence; return true
    }
}
