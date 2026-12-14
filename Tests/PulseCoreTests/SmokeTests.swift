import Testing
@testable import PulseCore

@Test func junkCategoriesHaveTitles() {
    for c in JunkCategory.allCases { #expect(!c.title.isEmpty) }
}
