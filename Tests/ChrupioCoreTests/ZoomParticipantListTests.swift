import ApplicationServices
@testable import ChrupioCore
import XCTest

/// Synthetic Accessibility trees shaped like Zoom's participant panel. Not a recording of a live localized call.
final class ZoomParticipantListTests: XCTestCase {
    private typealias Element = ZoomMonitor.Element

    private func text(_ value: String) -> Element { Element(role: kAXStaticTextRole as String, value: value) }
    private func button(_ title: String) -> Element { Element(role: kAXButtonRole as String, title: title) }
    private func group(_ children: [Element]) -> Element { Element(role: kAXGroupRole as String, children: children) }
    /// A row as Zoom builds it: the label is a static text inside a cell.
    private func row(_ label: String) -> Element {
        Element(role: kAXRowRole as String, children: [Element(role: kAXCellRole as String, children: [text(label)])])
    }
    private func outline(_ rows: [Element], label: String = "") -> Element {
        Element(role: kAXOutlineRole as String, label: label, children: rows)
    }
    private func window(_ title: String, _ children: [Element]) -> Element {
        Element(role: kAXWindowRole as String, title: title, children: children)
    }

    private func read(_ root: Element, isCallWindow: Bool = true, localNames: [String] = []) -> (names: [String], selfName: String?) {
        ZoomMonitor.participants(in: [(root: root, isCallWindow: isCallWindow)], localNames: localNames)
    }

    func testEnglishPanelIsReadByItsTitle() {
        let panel = window("Participants (3)", [
            Element(role: kAXTextFieldRole as String, title: "Search"),
            outline([
                row("Anna Nowak (Host, me), Computer audio muted, Video off"),
                row("Bob Stone (Guest), Video on"),
                row("Waiting Room (1)"),
                row("Chen Wei, Computer audio unmuted"),
            ]),
            button("Invite"), button("Mute All"),
        ])
        let found = read(panel, isCallWindow: false)
        XCTAssertEqual(found.names, ["Anna Nowak", "Bob Stone", "Chen Wei"])
        XCTAssertEqual(found.selfName, "Anna Nowak")
    }

    /// German Zoom: nothing is titled "Participants", the self marker is "ich" and the section headers are German.
    func testGermanPanelIsReadByItsShape() {
        let chat = Element(role: kAXTableRole as String, children: [
            row("Bob Schmidt, Hallo zusammen, 10:02"), row("Chen Wei, Moin, 10:03"),
        ])
        let panel = outline([
            row("Teilnehmer (3)"),
            row("Anna Nowak (Host, ich), Computeraudio stummgeschaltet, Video aus"),
            row("Bob Schmidt (Gast), Video an"),
            row("Warteraum (1)"),
            row("Chen Wei, Computeraudio stummgeschaltet"),
            Element(role: kAXRowRole as String, children: [button("Einladen")]),
        ])
        let call = window("Zoom-Meeting", [
            group([text("Anna Nowak"), text("Bob Schmidt")]),
            group([text("Teilnehmer (3)"), panel, button("Einladen"), button("Alle stummschalten")]),
            chat,
        ])
        let found = read(call)
        XCTAssertEqual(found.names, ["Anna Nowak", "Bob Schmidt", "Chen Wei"])
        XCTAssertEqual(found.selfName, "Anna Nowak")
    }

    func testListsOutsideACallWindowAreNotReadByShape() {
        let contacts = window("Zoom Workplace", [outline([row("Anna Nowak (ich)"), row("Bob Schmidt")])])
        let found = read(contacts, isCallWindow: false)
        XCTAssertEqual(found.names, [])
        XCTAssertNil(found.selfName)
    }

    /// Without any marker the list is still known by the local user's own name on its first row.
    func testLocalUsersNameMarksTheListAndTheSelfRow() {
        let call = window("Spotkanie Zoom", [
            outline([row("Łukasz Żurek, dźwięk wyciszony"), row("Bob Schmidt, wideo włączone")]),
            outline([row("Ogólne"), row("Wideo"), row("Dźwięk")]),
        ])
        let found = read(call, localNames: ["Jan Kowalski", "Lukasz Zurek"])
        XCTAssertEqual(found.names, ["Łukasz Żurek", "Bob Schmidt"])
        XCTAssertEqual(found.selfName, "Łukasz Żurek")
        XCTAssertEqual(read(call).names, [], "no marker and no known name: not taken for a participant list")
        let found2 = read(call, localNames: ["Bob Schmidt"])
        XCTAssertEqual(found2.names, [], "Zoom lists the local user first; a name further down is another list")
        XCTAssertNil(found2.selfName)
    }

    /// Zoom shows the waiting room above the people in the meeting: the local user then opens the second section.
    func testLocalUserMayOpenALaterSectionOfTheList() {
        let call = window("Zoom-Meeting", [outline([
            row("Warteraum (1)"),
            row("Dana Lee (Gast)"),
            row("Im Meeting (2)"),
            row("Anna Nowak (Host, ich), Computeraudio stummgeschaltet, Video aus"),
            row("Bob Schmidt (Gast), Video an"),
        ])])
        let found = read(call)
        XCTAssertEqual(found.names, ["Dana Lee", "Anna Nowak", "Bob Schmidt"])
        XCTAssertEqual(found.selfName, "Anna Nowak")
    }

    /// With the participant panel closed, the chat is the only list in the call window. It has the local user's
    /// own messages in it, but it is not the attendee list.
    func testAChatListIsNotTakenForTheParticipants() {
        let timed = Element(role: kAXTableRole as String, children: [
            row("Anna Nowak, Hallo zusammen, 10:02"), row("Bob Schmidt, Moin, 10:03"), row("Chen Wei, Guten Morgen, 10:04"),
        ])
        let untimed = Element(role: kAXTableRole as String, children: [
            row("Anna Nowak (ich), Hallo zusammen"), row("Bob Schmidt, Moin"), row("Anna Nowak (ich), Wer fehlt noch"),
        ])
        let sentences = Element(role: kAXListRole as String, children: [
            row("Anna Nowak (ich), Können wir bitte pünktlich um zehn Uhr anfangen?"), row("Bob Schmidt, Ja."),
        ])
        for chat in [timed, untimed, sentences] {
            let found = read(window("Zoom-Meeting", [group([text("Anna Nowak")]), chat]), localNames: ["Anna Nowak"])
            XCTAssertEqual(found.names, [])
            XCTAssertNil(found.selfName)
        }
        // Next to the participant panel a longer chat does not replace it.
        let panel = outline([row("Anna Nowak (Host, ich), Video aus"), row("Bob Schmidt (Gast), Video an")])
        let found = read(window("Zoom-Meeting", [panel, timed]), localNames: ["Anna Nowak"])
        XCTAssertEqual(found.names, ["Anna Nowak", "Bob Schmidt"])
        XCTAssertEqual(found.selfName, "Anna Nowak")
    }

    /// The people waiting to be let in are a list of their own in some layouts: its first row is a guest, never
    /// the local user, whatever its bracket says.
    func testAWaitingRoomListIsNotTakenForTheParticipants() {
        let admit = Element(role: kAXRowRole as String, children: [button("Zulassen")])
        let waiting = outline([row("Chen Wei (Gast)"), admit, row("Dana Lee"), admit, row("Eve Adams (Extern)"), admit])
        let alone = read(window("Zoom-Meeting", [group([text("Warteraum (3)"), waiting, button("Alle zulassen")])]),
                         localNames: ["Anna Nowak"])
        XCTAssertEqual(alone.names, [])
        XCTAssertNil(alone.selfName, "a waiting guest is not the local user")
        // Longer than the participant list, and still not the attendees.
        let panel = outline([row("Anna Nowak (Host, ich), Video aus"), row("Bob Schmidt (Gast), Video an")])
        let found = read(window("Zoom-Meeting", [waiting, panel]))
        XCTAssertEqual(found.names, ["Anna Nowak", "Bob Schmidt"])
        XCTAssertEqual(found.selfName, "Anna Nowak")
    }

    /// The names set in Settings are looked for besides the macOS account's name; none are set by default.
    func testAdditionalLocalNamesAreUsedToFindTheLocalUser() {
        XCTAssertEqual(ZoomMonitor.additionalLocalNames, [])
        XCTAssertEqual(ZoomMonitor.localUserNames(account: "Account Name"), ["Account Name"])
        ZoomMonitor.additionalLocalNames = ["Łukasz Żurek", " "]
        defer { ZoomMonitor.additionalLocalNames = [] }
        XCTAssertEqual(ZoomMonitor.localUserNames(account: "Account Name"), ["Account Name", "Łukasz Żurek"])
        let call = window("Spotkanie Zoom", [outline([row("Łukasz Żurek, dźwięk wyciszony"), row("Bob Schmidt, wideo włączone")])])
        XCTAssertEqual(read(call, localNames: ZoomMonitor.localUserNames(account: "Account Name")).selfName, "Łukasz Żurek")
    }

    func testAnEnglishRoleAloneDoesNotMarkTheLocalUser() {
        let panel = window("Participants (2)", [outline([row("Bob Stone (Host), Video on"), row("Chen Wei (Guest)")])])
        let found = read(panel)
        XCTAssertEqual(found.names, ["Bob Stone", "Chen Wei"])
        XCTAssertNil(found.selfName)
    }

    func testRowsThatAreNotPeople() {
        XCTAssertNil(ZoomMonitor.parseRow("Poczekalnia (2)"), "a section header with a count, in any language")
        XCTAssertNil(ZoomMonitor.parseRow("10:02"))
        XCTAssertNil(ZoomMonitor.parseRow("Dies ist eine Nachricht an alle Teilnehmer des Meetings"))
        XCTAssertEqual(ZoomMonitor.parseRow("Anna Nowak (Gospodarz, ja), dźwięk wyciszony")?.marker, "Gospodarz, ja")
        XCTAssertEqual(ZoomMonitor.parseRow("Anna Nowak (Gospodarz, ja), dźwięk wyciszony")?.isMe, false)
        XCTAssertNil(ZoomMonitor.parseRow("Chen Wei, muted (phone)")?.marker, "only a bracket right after the name is a marker")
        XCTAssertEqual(ZoomMonitor.parseRow("Anna Nowak (Gospodarz, ja), dźwięk wyciszony, wideo wyłączone")?.hasState, true)
        XCTAssertEqual(ZoomMonitor.parseRow("Chen Wei (Gast)")?.hasState, false)
        XCTAssertEqual(ZoomMonitor.parseRow("Bob Schmidt, Moin, 10:03")?.isMessage, true)
        XCTAssertEqual(ZoomMonitor.parseRow("Bob Schmidt, Video an")?.isMessage, false)
    }
}
