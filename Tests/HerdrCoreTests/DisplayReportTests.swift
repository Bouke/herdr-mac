import Foundation
import Testing
@testable import HerdrCore

@Test func colourCellAndSchemeRepliesAreTakenOut() {
    var data = Data("a\u{1b}]11;rgb:fafa/fafa/fafa\u{1b}\\b\u{1b}]10;rgb:1e1e/1e1e/1e1e\u{07}\u{1b}[6;34;16t\u{1b}[?997;2nc".utf8)
    let reports = DisplayReport.extract(from: &data)
    #expect(reports == [.color(11, "#fafafa"), .color(10, "#1e1e1e"), .cell(width: 16, height: 34), .scheme(dark: false)])
    #expect(data == Data("abc".utf8), "keys around the replies stay, in order")
}

@Test func otherEscapesStayForTheProgram() {
    let keys = Data("\u{1b}[A\u{1b}[I\u{1b}]52;c;aGk=\u{1b}\\\u{1b}[?997;3n\u{1b}".utf8)
    var data = keys
    #expect(DisplayReport.extract(from: &data).isEmpty)
    #expect(data == keys)
}

@Test func shortChannelsScaleToBytes() {
    var data = Data("\u{1b}]12;rgb:f/8/0\u{1b}\\".utf8)
    #expect(DisplayReport.extract(from: &data) == [.color(12, "#ff8800")])
}

@Test func factsAreToldInHerdrAppsShape() {
    var facts = DisplayFacts()
    facts.apply(.color(11, "#fafafa"))
    #expect(facts.json == nil, "not before both colours are known")
    facts.apply(.color(10, "#1e1e1e"))
    facts.apply(.cell(width: 16, height: 34))
    #expect(facts.json == ["fg": "#1e1e1e", "bg": "#fafafa", "cursor": "#1e1e1e", "cell": [16, 34]])
}
