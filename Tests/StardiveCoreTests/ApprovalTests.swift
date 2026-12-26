import Foundation
import Testing
@testable import StardiveCore

struct ApprovalTests {
    let scripts = TemporaryPath()
    let request = ConnectorRequest(connector: Connector(name: "Notion"), reason: "search your notes", asked: Date(timeIntervalSince1970: 0))

    @Test func confidentAnswersApplyAndUnsureOnesPassThrough() {
        #expect(ApprovalOutcome.from(ApprovalVerdict(.once, confidence: 0.9), onCall: false) == .grant(.once))
        #expect(ApprovalOutcome.from(ApprovalVerdict(.session, confidence: 0.8), onCall: false) == .grant(.session))
        #expect(ApprovalOutcome.from(ApprovalVerdict(.session, confidence: 0.79), onCall: false) == .passThrough)
        #expect(ApprovalOutcome.from(ApprovalVerdict(.no, confidence: 0.95), onCall: false) == .grant(.no))
        #expect(ApprovalOutcome.from(ApprovalVerdict(.notAnAnswer, confidence: 0.99), onCall: false) == .passThrough)
    }

    @Test func alwaysBecomesThisSessionAndCallsNeedAClick() {
        #expect(ApprovalOutcome.from(ApprovalVerdict(.always, confidence: 0.95), onCall: false) == .grantSessionAskClick)
        #expect(ApprovalOutcome.from(ApprovalVerdict(.once, confidence: 0.95), onCall: true) == .clickNeeded)
        #expect(ApprovalOutcome.from(ApprovalVerdict(.always, confidence: 0.95), onCall: true) == .clickNeeded)
        #expect(ApprovalOutcome.from(ApprovalVerdict(.no, confidence: 0.95), onCall: true) == .grant(.no))
    }

    @Test func onlyStrictJSONParses() {
        #expect(ApprovalVerdict.parse(#"{"decision": "session", "confidence": 0.92, "quote": "this session"}"#) == ApprovalVerdict(.session, confidence: 0.92, quote: "this session"))
        #expect(ApprovalVerdict.parse("Sure! ```json\n{\"decision\": \"no\", \"confidence\": 1, \"quote\": \"no\"}\n```")?.decision == .no)
        #expect(ApprovalVerdict.parse(#"{"decision": "forever", "confidence": 0.9, "quote": ""}"#) == nil)
        #expect(ApprovalVerdict.parse(#"{"decision": "once", "confidence": 1.5, "quote": ""}"#) == nil)
        #expect(ApprovalVerdict.parse(#"{"decision": "once", "confidence": 0.9}"#) == nil)
        #expect(ApprovalVerdict.parse("I think the user means once.") == nil)
    }

    func fake(_ script: String, timeout: TimeInterval = 5) throws -> ClaudeApprovalClassifier {
        try FileManager.default.createDirectory(at: scripts.url, withIntermediateDirectories: true)
        let url = scripts.url.appending(path: "fake-claude-\(UUID().uuidString)")
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return ClaudeApprovalClassifier(timeout: timeout, executable: url.path)
    }

    @Test func theClassifiersReplyIsReadFromClaudesJSON() async throws {
        let classifier = try fake(#"echo '{"type":"result","result":"{\"decision\": \"session\", \"confidence\": 0.9, \"quote\": \"this session\"}"}'"#)
        let (verdict, reply) = await classifier.classify(request, utterance: "this session")
        #expect(verdict == ApprovalVerdict(.session, confidence: 0.9, quote: "this session"))
        #expect(reply?["type"] == "result")
    }

    @Test func garbageOrSilenceIsNotAnAnswer() async throws {
        let garbage = try fake("echo 'not json at all'")
        #expect(await garbage.classify(request, utterance: "yes").0 == .undecided)
        let slow = try fake("sleep 10", timeout: 0.3)
        let start = Date()
        #expect(await slow.classify(request, utterance: "yes").0 == .undecided)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(await ClaudeApprovalClassifier(executable: "/nonexistent/claude").classify(request, utterance: "yes").0 == .undecided)
    }

    @Test func theCallIsAFreshToollessSonnet() {
        let args = ClaudeApprovalClassifier.arguments(model: "sonnet", message: "m")
        #expect(args[args.firstIndex(of: "--model")! + 1] == "sonnet")
        #expect(args[args.firstIndex(of: "--tools")! + 1] == "")
        #expect(args.contains("--strict-mcp-config") && args.contains("--no-session-persistence"))
        #expect(args[args.firstIndex(of: "--mcp-config")! + 1] == #"{"mcpServers":{}}"#)
        #expect(args[args.firstIndex(of: "--setting-sources")! + 1] == "project")
        #expect(args.last == "m")
        #expect(ClaudeApprovalClassifier.message(request, utterance: #"say "always""#) == "Request: Stardive wants Notion to search your notes.\nWhat the user said: \"say \\\"always\\\"\"")
    }
}
