import SwiftUI
import UserNotifications
import XCTest
import AFKCore
import AFKHost

@MainActor final class DecisionViewTests: XCTestCase {
    func testABannerOffersExactlyTheAnswers() {
        let choice = Decision(id: "c", kind: .choice, title: "When?", detail: "Why", options: ["Now", "Later"], source: "Lead")
        let category = Notifier.category(for: choice)
        XCTAssertEqual(category.actions.map(\.title), ["Now", "Later"]); XCTAssertEqual(category.identifier, "c")
        XCTAssertTrue(category.actions.allSatisfy { $0.options.contains(.authenticationRequired) }, "A locked Mac asks first")
        XCTAssertEqual(Notifier.answer(from: category.actions[1].identifier, to: choice), ["Later"])
        XCTAssertNil(Notifier.answer(from: "answer:9", to: choice)); XCTAssertNil(Notifier.answer(from: UNNotificationDefaultActionIdentifier, to: choice))
        let yesNo = Decision(kind: .yesNo, title: "Merge?", source: "Lead")
        XCTAssertEqual(Notifier.answer(from: Notifier.category(for: yesNo).actions[1].identifier, to: yesNo), ["no"])
        let several = Decision(kind: .multiple, title: "Which?", options: ["a", "b"], source: "Lead")
        XCTAssertTrue(Notifier.category(for: several).actions.isEmpty)
        let one = Notifier.content(for: [choice], sound: true)
        XCTAssertEqual([one.title, one.subtitle, one.body, one.categoryIdentifier], ["When?", "Lead", "Why", "c"]); XCTAssertNotNil(one.sound)
        XCTAssertNil(Notifier.content(for: [choice], sound: false).sound)
        XCTAssertNil(Notifier.content(for: [Decision(kind: .notice, title: "Done", source: "Lead")], sound: true).sound, "News never makes noise")
        XCTAssertEqual(Notifier.content(for: [choice, yesNo], sound: true).body, "When?\nMerge?")
    }

    func testEveryKindOfQuestionDraws() throws {
        _ = NSApplication.shared
        for kind in [Decision.Kind.yesNo, .ok, .choice, .multiple] {
            var item = Decision(kind: kind, title: "Merge PR #42?", detail: "CI is green.", options: ["One", "Two"], source: "Reviews")
            item.link = "https://github.com/acme/api/pull/42"; item.recommended = item.options.first
            let view = NSHostingView(rootView: DecisionCard(decision: item, answer: { _ in }, dismiss: {}).frame(width: 330))
            XCTAssertGreaterThan(view.fittingSize.height, 90, kind.rawValue); XCTAssertEqual(view.fittingSize.width, 330)
        }
    }
}
