import Foundation
import Testing

@Suite("Keyboard symbol layout")
struct KeyboardSymbolLayoutTests {
    @Test func numbersPageMatchesFamiliarIOSSymbolRows() {
        let rows = ["1234567890", "-/:;()$&@\"", ".,?!'"]
        #expect(KeyboardSymbolPage.numbers.rows == rows.map { $0.map(String.init) })
    }

    @Test func alternateSymbolsPageIncludesStandardSecondarySymbols() {
        let rows = ["[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'"]
        #expect(KeyboardSymbolPage.symbols.rows == rows.map { $0.map(String.init) })
    }

    @Test func symbolPagesToggleBetweenNativeLabels() {
        #expect(KeyboardSymbolPage.numbers.switchTitle == "#+=")
        #expect(KeyboardSymbolPage.numbers.next == .symbols)
        #expect(KeyboardSymbolPage.symbols.switchTitle == "123")
        #expect(KeyboardSymbolPage.symbols.next == .numbers)
    }

}
