import Foundation
import Testing

@testable import GdayMeetings

struct PeopleNameIndexTests {
    private func person(_ name: String) -> PeopleNameRecord { .init(id: UUID(), name: name) }
    private func resolve(_ text: String, _ people: [PeopleNameRecord], frequent: Set<String> = [])
        -> PeopleNameResolution
    {
        PeopleNameIndex(people: people).resolve(text)
    }

    @Test func recordsSharingTheExactNameFormOneIdentifiedSet() {
        let first = person("Zora Vale")
        let duplicate = person("zora  vale")
        for query in ["Zora Vale budget", "Vale Zora budget", "zora vale's budget"] {
            let result = resolve(query, [first, duplicate])
            #expect(Set(result.confident.map(\.personID)) == [first.id, duplicate.id])
            #expect(result.confident.allSatisfy { $0.score == 1 })
            #expect(result.residualQuery == "budget")
            #expect(result.unambiguousPeople == [first.id, duplicate.id])
        }
        // A different name competing for the same word keeps every record a suggestion.
        let other = person("Zora Reed")
        let shared = resolve("Zora talked about the budget", [first, duplicate, other])
        #expect(shared.unambiguousPeople.isEmpty)
        #expect(shared.residualQuery == "Zora talked about the budget")
    }
    @Test func multiWordAndUncasedNamesLeaveTheContentQuery() {
        let zora = person("Zora Vale")
        let mira = person("Mira Lane")
        #expect(
            resolve("Zora Vale and Mira Lane talk about search", [zora, mira]).residualQuery == "talk about search")
        #expect(resolve("budget with Zora Vale.", [zora]).residualQuery == "budget")
        #expect(resolve(".NET support with Zora Vale", [zora]).residualQuery == ".NET support")
        #expect(resolve("明哲预算", [person("Mingzhe Lin")]).residualQuery == "预算")
    }
    @Test func singleWordNamesBoostButStayInTheContentQuery() {
        let may = person("May")
        let grace = person("Grace")
        for (query, owner) in [
            ("May release date", may), ("Grace period", grace), ("Grace reviewed the launch", grace),
        ] {
            let result = resolve(query, [may, grace])
            #expect(result.unambiguousPeople == [owner.id])
            #expect(result.residualQuery == query)
        }
    }
    @Test func queriesWithoutRemovedNamesKeepTheirExactText() {
        let people = [person("Zora Vale"), person("Mira Lane")]
        for query in ["C++", ".NET support", "and roadmap", "budget, with notes;", "Zora's C++ notes"] {
            #expect(resolve(query, people).residualQuery == query)
        }
    }
    @Test func wholeNameSuppressesConflictingShorterNameButNotAnotherMention() {
        let full = person("Zora Vale")
        let first = person("Zora")
        let surname = person("Mira Vale")
        let result = resolve("Zora Vale budget", [full, first, surname])
        #expect(result.confident.map(\.personID) == [full.id])
        #expect(!result.candidates.contains { $0.personID == first.id || $0.personID == surname.id })
        let separate = resolve("Zora Vale and Zora budget", [full, first])
        #expect(Set(separate.confident.map(\.personID)) == [full.id, first.id])
    }
    @Test func exactMatchesDoNotNeedContextualNameDetection() {
        let person = person("Bo Wang")
        for query in ["alex wang", "budget wang", "wang budget", "Bo Wang budget"] {
            let result = resolve(query, [person])
            #expect(result.unambiguousPeople == [person.id])
            #expect(result.residualQuery == (query == "Bo Wang budget" ? "budget" : query))
        }
    }
    @Test func prefixAndShortSpellingStaySuggestions() {
        let alex = person("Alexander")
        let john = person("John")
        #expect(resolve("alex", [alex]).candidates.first?.score == 0.9)
        let spelling = resolve("Jon", [john])
        #expect(spelling.candidates.first?.kind == .spelling)
        #expect(spelling.candidates.first?.score == 0.6)
        #expect(spelling.confident.isEmpty)
        #expect(spelling.residualQuery == "Jon")
    }
    @Test func pinyinNamesAndInitialsExpandOnlyToInitialsRecords() {
        let full = person("Mingzhe Lin")
        let initials = person("HL")
        #expect(resolve("明哲预算", [full]).confident.first?.personID == full.id)
        for phrase in ["Li Hong", "Hong Li", "李红", "hl's update"] {
            let result = resolve(phrase, [initials])
            #expect(result.confident.first?.personID == initials.id)
            #expect(result.confident.first?.score ?? 0 >= 0.95)
        }
        let ordinary = person("Hale")
        #expect(resolve("Hong Li", [ordinary]).confident.isEmpty)
    }
    @Test func oneChineseCharacterMatchingOneNameWordStaysASuggestion() {
        let wei = person("Wei Dai")
        // 待 reads "dai" in pinyin; a to-do search must not identify the person.
        let todo = resolve("roadmap 待办事项", [wei])
        #expect(todo.confident.isEmpty)
        #expect(todo.unambiguousPeople.isEmpty)
        // The full Chinese name and typed Latin words still identify the record.
        #expect(resolve("戴伟的预算", [wei]).confident.first?.personID == wei.id)
        #expect(resolve("dai budget", [wei]).confident.first?.personID == wei.id)
    }
    @Test func fullNameWinsOverInitialsExpansionAndSegmentsPreventCrossingSyllables() {
        let full = person("Lena Zhao")
        let initials = person("LZ")
        let unrelated = person("MJ")
        #expect(resolve("Lena Zhao", [full, initials]).confident.map(\.personID) == [full.id])
        #expect(resolve("宇明讲了计划", [unrelated]).confident.isEmpty)
    }
    @Test func commonWordsCanMatchPeopleWithoutRewritingTheQuery() {
        let grace = person("Grace")
        let result = resolve("grace period", [grace])
        #expect(result.unambiguousPeople == [grace.id])
        #expect(result.residualQuery == "grace period")
    }
    @Test func sharedFirstNameDoesNotBoostEitherPerson() {
        let first = person("Zora Vale")
        let second = person("Zora Reed")
        #expect(resolve("Zora discussed the plan", [first, second]).unambiguousPeople.isEmpty)
        #expect(resolve("Zora Vale discussed the plan", [first, second]).unambiguousPeople == [first.id])
    }
    @Test func spansReferToOriginalUTF16AndUncertainWordsRemainInTopic() throws {
        let name = person("Zora Vale")
        let prefix = person("Alexander")
        let query = "😀 Zora Vale and alex budget"
        let result = resolve(query, [name, prefix])
        let found = try #require(result.confident.first)
        #expect((query as NSString).substring(with: found.span) == "Zora Vale")
        #expect(found.matchedPhrase == "Zora Vale")
        #expect(result.residualQuery == "😀 alex budget")
        #expect(resolve("Zora Vale", [name]).residualQuery == "Zora Vale")
    }
    @Test func indexRebuildsOnlyWhenNamesChangeAndRemovesDeletedPeople() async throws {
        let resolver = PeopleNameResolver()
        let old = person("Zora Vale")
        await resolver.update([old])
        await resolver.update([old])
        #expect(await resolver.rebuildCount == 1)
        let changed = PeopleNameRecord(id: old.id, name: "Nora Vale")
        await resolver.update([changed])
        #expect(await resolver.rebuildCount == 2)
        #expect(try await resolver.resolve("Nora Vale", people: [changed]).confident.first?.name == "Nora Vale")
        #expect(try await resolver.resolve("Nora Vale", people: []).candidates.isEmpty)
    }
}
