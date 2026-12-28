import Foundation
import Testing
@testable import QuietCastCore

/// Every format string, in every language, against the arguments it is given.
///
/// **A plural form that drops its number takes the next argument's place.**
/// Arabic says "one track" with no numeral, and "two tracks" likewise, so
/// those two forms of `%lld tracks · %@` were written without the `%lld`.
/// `String(format:)` hands unnumbered specifiers their arguments in order, so
/// the `%@` that had been second became first, read the *count* as an object
/// pointer, and the process died. Measured on 2026-10-02 with the catalogue as
/// compiled: SIGSEGV for a count of 1 and of 2, fine for 0, 3, 11 and 100. An
/// Arabic listener with one episode downloaded could not open the Downloads
/// tab at all.
///
/// The rule: **a form that keeps fewer specifiers than its source must number
/// the ones it keeps** (`%2$@`). `tools/l10n/apply.py` numbers them when it
/// writes the catalogue and `verify.py` refuses anything else. This suite is
/// the same check made against what was actually compiled into the two
/// bundles, and then the thing itself: every plural, formatted, for every
/// count that picks a different form.
///
/// It does not assert any wording, in any language. It asserts that the
/// arguments arrive.
@Suite("Every format string is handed the right arguments, in every language")
struct FormatArgumentTests {

    /// One `%…` that consumes an argument.
    struct Specifier: Equatable {
        /// 1-based, when it was written `%2$@`. `nil` when it was not, and so
        /// takes whichever argument comes next.
        var position: Int?
        /// `@`, `lld`, `f` and so on.
        var kind: String
    }

    private static let pattern = try? NSRegularExpression(pattern: #"%%|%(?:(\d+)\$)?(@|lld|ld|d|f|\.\d+f)"#)

    static func specifiers(in text: String) -> [Specifier] {
        guard let pattern else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: whole).compactMap { match in
            // `%%` is a percent sign, not an argument.
            guard let kindRange = Range(match.range(at: 2), in: text) else { return nil }
            let position = Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
            return Specifier(position: position, kind: String(text[kindRange]))
        }
    }

    /// Which argument each specifier in `value` reads, or why it cannot be
    /// told. The key is the source: its specifiers, in order, are the
    /// arguments the call site passes.
    static func binding(of value: String, against key: String) -> Result<[Int: String], Problem> {
        let source = specifiers(in: key).map(\.kind)
        let found = specifiers(in: value)
        let numbered = found.filter { $0.position != nil }

        guard numbered.isEmpty || numbered.count == found.count else {
            return .failure(Problem("mixes numbered and unnumbered specifiers"))
        }
        if numbered.isEmpty, found.count < source.count, found.map(\.kind) != Array(source.prefix(found.count)) {
            // The case that crashed. Unnumbered, so bound in order, and the
            // order is no longer the source's.
            return .failure(Problem(
                "keeps \(found.map { "%" + $0.kind }) of \(source.map { "%" + $0 }) without numbering them, so each reads the wrong argument"
            ))
        }

        var bound: [Int: String] = [:]
        for (index, specifier) in found.enumerated() {
            let position = specifier.position ?? index + 1
            guard position >= 1, position <= source.count else {
                return .failure(Problem("reads argument \(position), and only \(source.count) are passed"))
            }
            guard source[position - 1] == specifier.kind else {
                return .failure(Problem(
                    "reads argument \(position) as %\(specifier.kind), and it is passed as %\(source[position - 1])"
                ))
            }
            bound[position] = specifier.kind
        }
        return .success(bound)
    }

    struct Problem: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: - The catalogues, as compiled

    private static let forms = ["zero", "one", "two", "few", "many", "other"]

    /// Both bundles. The app's is `Bundle.main` because this test bundle is
    /// hosted in the app.
    private static var bundles: [(name: String, bundle: Bundle)] {
        [("the app", Bundle.main), ("Core", CoreStrings.bundle)]
    }

    private static func languages(in bundle: Bundle) -> [String] {
        bundle.localizations.filter { $0 != "Base" }.sorted()
    }

    private static func table(_ type: String, in bundle: Bundle, language: String) -> [String: Any] {
        guard let url = bundle.url(
            forResource: "Localizable",
            withExtension: type,
            subdirectory: nil,
            localization: language
        ) else { return [:] }
        return (NSDictionary(contentsOf: url) as? [String: Any]) ?? [:]
    }

    /// Every plural form of every plural string: `[form: text]`.
    private static func pluralForms(of entry: Any) -> [String: String] {
        guard let entry = entry as? [String: Any] else { return [:] }
        var found: [String: String] = [:]
        for case let variable as [String: Any] in entry.values {
            for form in forms {
                if let text = variable[form] as? String { found[form] = text }
            }
        }
        return found
    }

    /// Without this, a run that could not find the catalogues would pass by
    /// checking nothing.
    @Test("Both bundles carry every language, plurals included")
    func catalogsAreThere() {
        for (name, bundle) in Self.bundles {
            let languages = Self.languages(in: bundle)
            for required in ["de", "en", "es", "fr", "it", "nl", "pt-BR", "tr"] {
                #expect(languages.contains(required), "\(name) has no \(required)")
            }
            #expect(!Self.table("stringsdict", in: bundle, language: "fr").isEmpty, "\(name) has no French plurals")
            #expect(!languages.contains("ar"), "\(name) still carries Arabic, which QuietCast is not made in")
        }
    }

    @Test("No plural form reads an argument that is not the one it was written for")
    func pluralFormsBindTheirArguments() {
        var checked = 0
        for (name, bundle) in Self.bundles {
            for language in Self.languages(in: bundle) {
                for (key, entry) in Self.table("stringsdict", in: bundle, language: language) {
                    for (form, text) in Self.pluralForms(of: entry) {
                        checked += 1
                        if case let .failure(problem) = Self.binding(of: text, against: key) {
                            Issue.record("\(name) [\(language)/\(form)] \(key): “\(text)” \(problem)")
                        }
                    }
                }
            }
        }
        #expect(checked > 0)
    }

    /// A translation that is not a plural may reorder its arguments, with
    /// numbers, but may not lose or invent one.
    @Test("No translation drops, invents or retypes an argument")
    func translationsKeepTheirArguments() {
        var checked = 0
        for (name, bundle) in Self.bundles {
            for language in Self.languages(in: bundle) {
                for (key, value) in Self.table("strings", in: bundle, language: language) {
                    guard let text = value as? String else { continue }
                    let expected = Self.specifiers(in: key).count
                    guard expected > 0 else { continue }
                    checked += 1
                    switch Self.binding(of: text, against: key) {
                    case let .failure(problem):
                        Issue.record("\(name) [\(language)] \(key): “\(text)” \(problem)")
                    case let .success(bound):
                        #expect(
                            bound.count == expected,
                            "\(name) [\(language)] \(key): “\(text)” uses \(bound.count) of \(expected) arguments"
                        )
                    }
                }
            }
        }
        #expect(checked > 0)
    }

    /// The thing itself. Every plural string in every language, formatted for
    /// a count from each plural category, with a marker in place of every
    /// string argument; each marker has to come out the other side.
    ///
    /// A form the test above has already refused is skipped here rather than
    /// formatted, because formatting it is the crash.
    @Test("Every plural formats, for every count that picks a different form")
    func pluralsFormat() {
        var formatted = 0
        for (name, bundle) in Self.bundles {
            for language in Self.languages(in: bundle) {
                guard let path = bundle.path(forResource: language, ofType: "lproj"),
                      let localised = Bundle(path: path) else { continue }
                let locale = Locale(identifier: language)

                for (key, entry) in Self.table("stringsdict", in: bundle, language: language) {
                    let forms = Self.pluralForms(of: entry)
                    let bindings = forms.values.map { Self.binding(of: $0, against: key) }
                    var kept: Set<Int>?
                    var sound = true
                    for binding in bindings {
                        guard case let .success(bound) = binding else { sound = false; break }
                        kept = kept.map { $0.intersection(bound.keys) } ?? Set(bound.keys)
                    }
                    guard sound, let kept else { continue }

                    let source = Self.specifiers(in: key).map(\.kind)
                    let format = localised.localizedString(forKey: key, value: nil, table: "Localizable")

                    // 0, 1 and 2 are categories of their own in Arabic; 3 is
                    // "few", 11 is "many", 100 is "other".
                    for count in [0, 1, 2, 3, 11, 100] {
                        var arguments: [any CVarArg] = []
                        var markers: [Int: String] = [:]
                        for (index, kind) in source.enumerated() {
                            switch kind {
                            case "@":
                                let marker = "<arg\(index + 1)>"
                                markers[index + 1] = marker
                                arguments.append(marker as NSString)
                            case "lld", "ld", "d":
                                arguments.append(Int64(count))
                            default:
                                arguments.append(Double(count))
                            }
                        }
                        let text = String(format: format, locale: locale, arguments: arguments)
                        formatted += 1
                        for (position, marker) in markers where kept.contains(position) {
                            #expect(
                                text.contains(marker),
                                "\(name) [\(language)] \(key) for \(count): “\(text)” lost argument \(position)"
                            )
                        }
                    }
                }
            }
        }
        #expect(formatted > 0)
    }

    // MARK: - The rule itself

    @Test("A form that drops the number without numbering the rest is refused")
    func refusesTheFormThatCrashed() {
        let result = Self.binding(of: "مقطع واحد · %@", against: "%lld tracks · %@")
        guard case .failure = result else {
            Issue.record("accepted a form whose %@ would read the count")
            return
        }
    }

    @Test("The same form, numbered, is accepted and reads the second argument")
    func acceptsTheNumberedForm() {
        let result = Self.binding(of: "مقطع واحد · %2$@", against: "%lld tracks · %@")
        guard case let .success(bound) = result else {
            Issue.record("refused a correctly numbered form")
            return
        }
        #expect(bound == [2: "@"])
    }

    @Test("A form may drop its only argument, or its last ones")
    func droppingTheTailIsFine() {
        guard case .success = Self.binding(of: "كتاب واحد", against: "%lld books") else {
            Issue.record("refused a form that drops its only argument")
            return
        }
        guard case .success = Self.binding(of: "%lld Titel", against: "%lld tracks · %@") else {
            Issue.record("refused a form that keeps a prefix of its arguments")
            return
        }
    }

    @Test("Reordering with numbers is accepted; reordering without them is not")
    func reordering() {
        guard case .success = Self.binding(of: "%2$@ · %1$lld", against: "%lld tracks · %@") else {
            Issue.record("refused a numbered reordering")
            return
        }
        guard case .failure = Self.binding(of: "%@ · %lld", against: "%lld tracks · %@") else {
            Issue.record("accepted an unnumbered reordering")
            return
        }
    }

    @Test("A percent sign is not an argument")
    func percentSigns() {
        #expect(Self.specifiers(in: "%lld%% through").map(\.kind) == ["lld"])
        guard case .success = Self.binding(of: "%lld%% gehört", against: "%lld%% through") else {
            Issue.record("refused a translation with a literal percent sign")
            return
        }
    }
}
