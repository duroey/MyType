import XCTest
@testable import Type4Me
@testable import Type4MeIntelliSenseCore

final class CorrectionDiffAnalyzerTests: XCTestCase {
    func testEnglishWordCorrection() throws {
        let baseline = "Please use ghosty today"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: try range(of: "ghosty", in: baseline),
            current: "Please use Ghostty today"
        )
        XCTAssertEqual(result, .candidate(wrongText: "ghosty", correctedText: "Ghostty"))
    }

    func testEnglishInsertionDeletionAndTranspositionCorrections() throws {
        let cases = [
            ("Ghotty", "Ghostty"),
            ("Ghosttyy", "Ghostty"),
            ("Ghsotty", "Ghostty"),
            ("openai", "OpenAI"),
        ]
        for (wrong, corrected) in cases {
            let baseline = "Please use \(wrong) today"
            let result = CorrectionDiffAnalyzer.analyze(
                baseline: baseline,
                injectedRange: try range(of: wrong, in: baseline),
                current: "Please use \(corrected) today"
            )
            XCTAssertEqual(
                result,
                .candidate(wrongText: wrong, correctedText: corrected),
                "failed case \(wrong) → \(corrected)"
            )
        }
    }

    func testLatinCapitalizationStopsAtChineseAndEmojiBoundaries() async {
        for (original, edited) in [
            ("我的typeless", "我的Typeless"),
            ("typeless输入", "Typeless输入"),
            ("使用typeless输入", "使用Typeless输入"),
            ("🙂typeless👩‍💻", "🙂Typeless👩‍💻"),
        ] {
            let direct = CorrectionDiffAnalyzer.analyze(
                baseline: original,
                injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
                current: edited
            )
            XCTAssertEqual(direct, .candidate(wrongText: "typeless", correctedText: "Typeless"))
            let immediate = await ImmediateCorrectionAnalyzer.analyze(
                original: original, edited: edited, confirmedMappings: []
            )
            XCTAssertEqual(immediate, .candidate(wrongText: "typeless", correctedText: "Typeless"))
        }
    }

    func testLatinEdgeSpellingCorrectionCanTouchChineseBoundary() {
        for (wrong, corrected) in [
            ("ypeless", "typeless"),
            ("typele", "typeles"),
            ("typeles", "typeless"),
            ("typelessx", "typeless"),
            ("xtypeless", "typeless"),
        ] {
            let original = "🙂使用\(wrong)输入"
            let edited = "🙂使用\(corrected)输入"
            let result = CorrectionDiffAnalyzer.analyze(
                baseline: original,
                injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
                current: edited
            )
            XCTAssertEqual(result, .candidate(wrongText: wrong, correctedText: corrected))
        }
    }

    func testCompleteLatinWordInsertionAndDeletionBetweenChineseRemainRejected() {
        for (original, edited) in [
            ("开始输入", "开始typeless输入"),
            ("开始typeless输入", "开始输入"),
            ("🙂开始输入👩‍💻", "🙂开始typeless输入👩‍💻"),
            ("🙂开始typeless输入👩‍💻", "🙂开始输入👩‍💻"),
        ] {
            let result = CorrectionDiffAnalyzer.analyze(
                baseline: original,
                injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
                current: edited
            )
            XCTAssertEqual(result, .rejected(.pureInsertionOrDeletion))
        }
    }

    func testSpaceCorrectionExpandsToWords() throws {
        let baseline = "Use Open AI here"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: try range(of: "Open AI", in: baseline),
            current: "Use OpenAI here"
        )
        XCTAssertEqual(result, .candidate(wrongText: "Open AI", correctedText: "OpenAI"))
    }

    func testInsertedBrandPunctuationExpandsToWord() throws {
        let baseline = "Try Nextjs now"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: try range(of: "Nextjs", in: baseline),
            current: "Try Next.js now"
        )
        XCTAssertEqual(result, .candidate(wrongText: "Nextjs", correctedText: "Next.js"))
    }

    func testMixedChineseLatinReplacementKeepsExactTokenPair() {
        let original = "明天早上还要跟杰瑞开会"
        let edited = "明天早上还要跟Jerry开会"

        let result = CorrectionDiffAnalyzer.analyze(
            baseline: original,
            injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
            current: edited
        )

        XCTAssertEqual(result, .candidate(wrongText: "杰瑞", correctedText: "Jerry"))
    }

    func testReverseMixedLatinChineseReplacementKeepsExactTokenPair() {
        let original = "明天早上还要跟Jerry开会"
        let edited = "明天早上还要跟杰瑞开会"

        let result = CorrectionDiffAnalyzer.analyze(
            baseline: original,
            injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
            current: edited
        )

        XCTAssertEqual(result, .candidate(wrongText: "Jerry", correctedText: "杰瑞"))
    }

    func testSingleHanMixedScriptReplacementRemainsAmbiguous() {
        let original = "跟杰开会"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: original,
            injectedRange: NSRange(original.startIndex..<original.endIndex, in: original),
            current: "跟J开会"
        )

        XCTAssertEqual(result, .rejected(.ambiguousCJKReplacement))
    }

    func testTechnicalTokenBoundaryRejectsMixedSentenceButAcceptsIndividualTokens() {
        XCTAssertFalse(TechnicalTokenBoundaryResolver.isSingleStableToken(
            "明天早上还要跟Jerry开会"
        ))
        XCTAssertTrue(TechnicalTokenBoundaryResolver.isSingleStableToken("杰瑞"))
        XCTAssertTrue(TechnicalTokenBoundaryResolver.isSingleStableToken("Jerry"))
        XCTAssertTrue(TechnicalTokenBoundaryResolver.isSingleStableToken("Next.js"))
        XCTAssertTrue(TechnicalTokenBoundaryResolver.isSingleStableToken("Open AI"))
    }

    func testImmediateMixedScriptCorrectionUsesChineseBoundaryValidation() async {
        let segmenter = MixedScriptAgreeingSegmenter()

        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "明天早上还要跟杰瑞开会",
            edited: "明天早上还要跟Jerry开会",
            chineseSegmenter: segmenter
        )

        XCTAssertEqual(result, .candidate(wrongText: "杰瑞", correctedText: "Jerry"))
        let segmenterCallCount = await segmenter.callCount()
        XCTAssertEqual(segmenterCallCount, 1)
    }

    func testImmediateTechnicalSpellingLearnsCapitalizationAndInternalSpace() async {
        for (wrong, corrected) in [("claude", "Claude"), ("Open AI", "OpenAI")] {
            let result = await ImmediateCorrectionAnalyzer.analyze(
                original: "Use \(wrong) today", edited: "Use \(corrected) today", confirmedMappings: []
            )
            XCTAssertEqual(result, .candidate(wrongText: wrong, correctedText: corrected))
        }
    }

    func testImmediateSpellingExceptionStillRejectsSentenceStyleAndUnrelatedWords() async {
        for (original, edited) in [
            ("hello.", "hello!"), ("好的", "好的！"), ("use apple", "use Microsoft"),
            ("use foo-bar", "use foo bar"), ("use foo.bar", "use foobar"),
        ] {
            let result = await ImmediateCorrectionAnalyzer.analyze(
                original: original, edited: edited, confirmedMappings: []
            )
            if case .candidate = result { XCTFail("A style or semantic edit must not become a word correction") }
        }
    }

    func testImmediateMixedScriptCorrectionRejectsDisputedChineseBoundary() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "明天早上还要跟杰瑞开会",
            edited: "明天早上还要跟Jerry开会",
            chineseSegmenter: MixedScriptDisagreeingSegmenter()
        )

        XCTAssertEqual(result, .rejected(.invalidCandidate))
    }

    func testImmediateMixedScriptCorrectionFallsBackToNativeTokenizer() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "明天早上还要跟杰瑞开会",
            edited: "明天早上还要跟Jerry开会",
            chineseSegmenter: NaturalLanguageChineseWordSegmenter()
        )

        XCTAssertEqual(result, .candidate(wrongText: "杰瑞", correctedText: "Jerry"))
    }

    func testSingleChineseCharacterCorrectionIsRejectedAsAmbiguous() throws {
        let baseline = "我们使用阶越星辰模型"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: NSRange(baseline.startIndex..<baseline.endIndex, in: baseline),
            current: "我们使用阶跃星辰模型"
        )
        XCTAssertEqual(result, .rejected(.ambiguousCJKReplacement))
    }

    func testMultiCharacterChineseReplacementKeepsExactDiff() throws {
        let baseline = "这个问题和一个人的加好程度其实是有关系的"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: NSRange(baseline.startIndex..<baseline.endIndex, in: baseline),
            current: "这个问题和一个人的佳豪程度其实是有关系的"
        )
        XCTAssertEqual(result, .candidate(wrongText: "加好", correctedText: "佳豪"))
    }

    func testUnrelatedTypingOutsideInjectionDoesNotHideCorrection() throws {
        let baseline = "prefix ghosty suffix"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: try range(of: "ghosty", in: baseline),
            current: "new prefix Ghostty suffix tail"
        )
        XCTAssertEqual(result, .candidate(wrongText: "ghosty", correctedText: "Ghostty"))
    }

    func testMultipleCorrectionsInsideInjectionAreRejected() {
        let baseline = "ghosty and Nextjs"
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: baseline,
            injectedRange: NSRange(baseline.startIndex..<baseline.endIndex, in: baseline),
            current: "Ghostty and Next.js"
        )
        XCTAssertEqual(result, .rejected(.multipleChanges))
    }

    func testPureWordInsertionAndDeletionAreRejected() {
        let insertion = CorrectionDiffAnalyzer.analyze(
            baseline: "Open model",
            injectedRange: NSRange(location: 0, length: 10),
            current: "Open AI model"
        )
        if case .candidate = insertion { XCTFail("Pure insertion must not become a candidate") }

        let deletion = CorrectionDiffAnalyzer.analyze(
            baseline: "Open AI model",
            injectedRange: NSRange(location: 0, length: 13),
            current: "Open model"
        )
        if case .candidate = deletion { XCTFail("Pure deletion must not become a candidate") }
    }

    func testPurePunctuationReplacementIsRejected() {
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: "hello.",
            injectedRange: NSRange(location: 0, length: 6),
            current: "hello!"
        )
        XCTAssertEqual(result, .rejected(.invalidCandidate))
    }

    func testNumericFactChangeIsNotAnImmediateCorrection() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "版本 3",
            edited: "版本 4"
        )

        XCTAssertEqual(result, .rejected(.invalidCandidate))
    }

    func testImmediateChineseHomophoneCorrectionHasHighAffinity() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "这个人的加好程度很高",
            edited: "这个人的佳豪程度很高",
            confirmedMappings: []
        )

        XCTAssertEqual(result, .candidate(wrongText: "加好", correctedText: "佳豪"))
    }

    func testImmediateUnrelatedChineseEditIsHistoryOnly() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "今天吃苹果",
            edited: "今天吃微软",
            confirmedMappings: []
        )

        XCTAssertEqual(result, .rejected(.lowAffinity))
    }

    func testImmediateUnrelatedMixedScriptEditIsHistoryOnly() async {
        let result = await ImmediateCorrectionAnalyzer.analyze(
            original: "今天吃苹果",
            edited: "今天吃Microsoft",
            chineseSegmenter: NaturalLanguageChineseWordSegmenter(),
            confirmedMappings: []
        )

        XCTAssertEqual(result, .rejected(.lowAffinity))
    }

    func testSensitiveAndOverlongCandidatesAreRejected() {
        let emailBaseline = "wrong@example.com"
        let emailResult = CorrectionDiffAnalyzer.analyze(
            baseline: emailBaseline,
            injectedRange: NSRange(emailBaseline.startIndex..<emailBaseline.endIndex, in: emailBaseline),
            current: "right@example.com"
        )
        XCTAssertEqual(emailResult, .rejected(.sensitiveContent))

        let longWrong = String(repeating: "a", count: 65)
        let longCorrect = String(repeating: "a", count: 64) + "b"
        let longResult = CorrectionDiffAnalyzer.analyze(
            baseline: longWrong,
            injectedRange: NSRange(longWrong.startIndex..<longWrong.endIndex, in: longWrong),
            current: longCorrect
        )
        XCTAssertEqual(longResult, .rejected(.invalidCandidate))
    }

    private func range(of substring: String, in text: String) throws -> NSRange {
        guard let range = text.range(of: substring) else {
            throw NSError(domain: "CorrectionDiffAnalyzerTests", code: 1)
        }
        return NSRange(range, in: text)
    }
}

final class CorrectionAffinityAnalyzerTests: XCTestCase {
    func testLatinSpellingCorrectionsHaveHighAffinity() {
        for (wrong, corrected) in [
            ("Ghotty", "Ghostty"),
            ("Ghsotty", "Ghostty"),
            ("Open AI", "OpenAI"),
        ] {
            let result = CorrectionAffinityAnalyzer.evaluate(wrong: wrong, corrected: corrected)
            XCTAssertTrue(result.isHighConfidence, "failed case \(wrong) → \(corrected)")
            XCTAssertEqual(result.reason, .orthographic)
        }
    }

    func testUnrelatedLatinWordsHaveLowAffinity() {
        let result = CorrectionAffinityAnalyzer.evaluate(wrong: "apple", corrected: "Microsoft")

        XCTAssertFalse(result.isHighConfidence)
        XCTAssertEqual(result.reason, .unrelated)
    }

    func testChineseHomophoneHasHighAffinity() {
        let result = CorrectionAffinityAnalyzer.evaluate(wrong: "加好", corrected: "佳豪")

        XCTAssertTrue(result.isHighConfidence)
        XCTAssertEqual(result.reason, .chineseHomophone)
    }

    func testUnrelatedChineseWordsHaveLowAffinity() {
        let result = CorrectionAffinityAnalyzer.evaluate(wrong: "苹果", corrected: "微软")

        XCTAssertFalse(result.isHighConfidence)
        XCTAssertEqual(result.reason, .unrelated)
    }

    func testChineseEnglishTransliterationsHaveHighAffinity() {
        for (wrong, corrected) in [("杰瑞", "Jerry"), ("阿卡迪亚", "Arcadia")] {
            let result = CorrectionAffinityAnalyzer.evaluate(wrong: wrong, corrected: corrected)
            XCTAssertTrue(result.isHighConfidence, "failed case \(wrong) → \(corrected)")
            XCTAssertEqual(result.reason, .transliteration)
        }
    }

    func testUnrelatedChineseEnglishPairHasLowAffinity() {
        let result = CorrectionAffinityAnalyzer.evaluate(wrong: "苹果", corrected: "Microsoft")

        XCTAssertFalse(result.isHighConfidence)
        XCTAssertEqual(result.reason, .unrelated)
    }

    func testConfirmedMappingOverridesAffinityHeuristics() {
        let result = CorrectionAffinityAnalyzer.evaluate(
            wrong: "苹果",
            corrected: "Microsoft",
            confirmedMappings: [CorrectionMapping(trigger: "苹果", replacement: "Microsoft")]
        )

        XCTAssertTrue(result.isHighConfidence)
        XCTAssertEqual(result.reason, .confirmedMapping)
    }
}

private actor MixedScriptAgreeingSegmenter: ChineseWordSegmenting {
    private var calls = 0

    func tokenSpans(in text: String) -> [ChineseTokenSpan] {
        calls += 1
        guard let range = text.range(of: "杰瑞") else { return [] }
        return [
            ChineseTokenSpan(range: range, source: .jiebaAccurate),
            ChineseTokenSpan(range: range, source: .naturalLanguage),
        ]
    }

    func callCount() -> Int { calls }
}

private struct MixedScriptDisagreeingSegmenter: ChineseWordSegmenting {
    func tokenSpans(in text: String) async -> [ChineseTokenSpan] {
        guard let range = text.range(of: "杰瑞") else { return [] }
        return [ChineseTokenSpan(range: range, source: .naturalLanguage)]
            + text.range(of: "明天").map {
                [ChineseTokenSpan(range: $0, source: .jiebaAccurate)]
            }.orEmpty
    }
}

private extension Optional where Wrapped == [ChineseTokenSpan] {
    var orEmpty: [ChineseTokenSpan] { self ?? [] }
}

final class CorrectionLearningStoreTests: XCTestCase {
    func testAutomaticLearningWritesAKnownWordOnlyOnceAcrossAppsAndSpellings() throws {
        let persistence = FakeCorrectionPersistence(hotwords: ["Existing"])
        let store = CorrectionLearningStore(persistence: persistence)
        let known = CorrectionCandidate(
            wrongText: "existin", correctedText: "EXISTING", sourceRecordID: "first",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference, observedInASR: true
        )
        let new = CorrectionCandidate(
            wrongText: "ghosty", correctedText: "Ghostty", sourceRecordID: "second",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference, observedInASR: true
        )
        let repeated = CorrectionCandidate(
            wrongText: "ghostie", correctedText: "ghostty", sourceRecordID: "third",
            bundleIdentifier: "com.example.browser", learningScope: .contextualReference, observedInASR: true
        )

        XCTAssertNil(try store.learn(known, onlyNewVocabulary: true))
        XCTAssertNotNil(try store.learn(new, onlyNewVocabulary: true))
        XCTAssertNil(try store.learn(repeated, onlyNewVocabulary: true))
        XCTAssertEqual(persistence.hotwords, ["Ghostty", "Existing"])
        XCTAssertEqual(persistence.references.map(\.wrongText), [""])
        XCTAssertTrue(persistence.references.first?.isVocabularyOnly == true)
        XCTAssertEqual(persistence.hotwordSaveCount, 1)
        XCTAssertEqual(persistence.referenceSaveCount, 1)
    }

    func testSubmittedReplacementTeachesOnlyAContextualWordAndCanBeUndone() throws {
        let persistence = FakeCorrectionPersistence(hotwords: ["Manual"])
        let store = CorrectionLearningStore(persistence: persistence)
        let candidate = CorrectionCandidate(
            wrongText: "清洗", correctedText: "钝化", sourceRecordID: "id",
            bundleIdentifier: "editor", learningScope: .vocabularyOnly, observedInASR: true
        )
        let receipt = try XCTUnwrap(store.learn(candidate, onlyNewVocabulary: true))
        let snapshot = ProperNounPromptReferences.Snapshot(
            references: persistence.references, hotwords: persistence.hotwords
        )
        XCTAssertTrue(persistence.mappings.isEmpty)
        XCTAssertEqual(persistence.references.map(\.wrongText), [""])
        XCTAssertEqual(snapshot.globalHotwords, ["Manual"])
        XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
            in: snapshot, nearbyText: "", global: snapshot.globalHotwords, bundleIdentifier: "editor"
        ), ["钝化", "Manual"])
        for (app, context) in [("editor", "清洗零件"), ("browser", "")] {
            XCTAssertEqual(ProperNounPromptReferences.asrHotwords(
                in: snapshot, nearbyText: context, global: snapshot.globalHotwords, bundleIdentifier: app
            ), ["Manual"])
        }
        XCTAssertTrue(ProperNounPromptReferences.offlineASRReferences(in: snapshot, bundleIdentifier: "editor").isEmpty)
        XCTAssertNil(ProperNounPromptReferences.data(text: "清洗零件", snapshot: snapshot, nearbyText: "钝化"))
        try store.undo(receipt)
        XCTAssertEqual(persistence.hotwords, ["Manual"])
        XCTAssertTrue(persistence.references.isEmpty)
    }

    func testAutomaticVocabularyRequiresASREvidenceAndRespectsManualCorrections() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        func candidate(_ observed: Bool) -> CorrectionCandidate {
            CorrectionCandidate(
                wrongText: "复合", correctedText: "复核", sourceRecordID: "id",
                bundleIdentifier: "editor", learningScope: .vocabularyOnly, observedInASR: observed
            )
        }
        XCTAssertNil(try store.learn(candidate(false), onlyNewVocabulary: true))
        persistence.appMappings = [.init(trigger: "复合", replacement: "符合")]
        XCTAssertThrowsError(try store.learn(candidate(true), onlyNewVocabulary: true))
        XCTAssertTrue(persistence.hotwords.isEmpty)
        XCTAssertTrue(persistence.references.isEmpty)
    }

    func testAutomaticLearningRejectsAQuestionBeforeWriting() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let candidate = CorrectionCandidate(
            wrongText: "模型是啥", correctedText: "模型是什么", sourceRecordID: "question",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference, observedInASR: true
        )

        XCTAssertNil(try store.learn(candidate, onlyNewVocabulary: true))
        XCTAssertTrue(persistence.hotwords.isEmpty)
        XCTAssertTrue(persistence.references.isEmpty)
    }

    func testAConfirmedASREditCanExtendAnEarlierPolishingReference() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let earlier = CorrectionCandidate(
            wrongText: "Sean", correctedText: "Shawn", sourceRecordID: "polish",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference, observedInASR: false
        )
        let later = CorrectionCandidate(
            wrongText: "Sean", correctedText: "Shawn", sourceRecordID: "asr",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference, observedInASR: true
        )
        let firstReceipt = try XCTUnwrap(store.learn(earlier))
        let laterReceipt = try XCTUnwrap(store.learn(later))
        XCTAssertNil(try store.learn(later))
        XCTAssertEqual(persistence.references.compactMap { $0.contextualUse?.observedInASR }, [false, true])
        XCTAssertTrue(persistence.references.allSatisfy { $0.contextualUse?.scopesHotword == true })

        try store.undo(firstReceipt)
        XCTAssertEqual(persistence.hotwords, ["Shawn"])
        try store.undo(laterReceipt)
        XCTAssertEqual(persistence.hotwords, [])
    }

    func testProperNameCorrectionCreatesASRHotwordAndContextReferenceOnly() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let correction = CorrectionCandidate(
            wrongText: "加号", correctedText: "佳豪", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference
        )
        let receipt = try XCTUnwrap(store.learn(correction))
        XCTAssertEqual(persistence.hotwords, ["佳豪"])
        XCTAssertEqual(persistence.references.map(\.wrongText), ["加号"])
        XCTAssertEqual(persistence.references.map(\.correctedText), ["佳豪"])
        XCTAssertEqual(persistence.mappings, [])
        XCTAssertEqual(persistence.mappingSaveCount, 0)
        XCTAssertNil(try store.learn(correction))

        try store.undo(receipt)
        XCTAssertEqual(persistence.hotwords, [])
        XCTAssertEqual(persistence.references, [])
    }

    func testAddedNameCreatesOnlyHotword() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let addition = CorrectionCandidate(
            wrongText: "", correctedText: "Claude Code", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )
        let receipt = try XCTUnwrap(store.learn(addition))
        XCTAssertEqual(persistence.hotwords, ["Claude Code"])
        XCTAssertEqual(persistence.references, [])
        XCTAssertEqual(persistence.mappingSaveCount, 0)
        XCTAssertEqual(persistence.referenceSaveCount, 0)
        try store.undo(receipt)
        XCTAssertEqual(persistence.hotwords, [])
    }

    func testFailedReferenceWriteRestoresHotwords() {
        let persistence = FakeCorrectionPersistence(hotwords: ["ExistingName"])
        persistence.failReferenceSave = true
        let correction = CorrectionCandidate(
            wrongText: "ghosty", correctedText: "Ghostty", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference
        )
        XCTAssertThrowsError(try CorrectionLearningStore(persistence: persistence).learn(correction))
        XCTAssertEqual(persistence.hotwords, ["ExistingName"])
        XCTAssertEqual(persistence.references, [])
        XCTAssertEqual(persistence.mappings, [])
    }

    func testUndoKeepsReferenceRecreatedByAnotherOperation() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let correction = CorrectionCandidate(
            wrongText: "ghosty", correctedText: "Ghostty", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference
        )
        let receipt = try XCTUnwrap(store.learn(correction))
        let other = LearnedCorrectionReference(wrongText: "ghosty", correctedText: "Ghostty",
                                               bundleIdentifier: "com.example.editor")
        persistence.references = [other]
        try store.undo(receipt)
        XCTAssertEqual(persistence.references, [other])
        XCTAssertEqual(persistence.hotwords, ["Ghostty"])
    }

    func testReferenceCapacityDoesNotEvictOrPartiallyLearn() {
        let persistence = FakeCorrectionPersistence()
        let existing = LearnedCorrectionReference(wrongText: "ghosty", correctedText: "Ghostty", bundleIdentifier: "test")
        persistence.references = [existing]
        var config = ProperNounReferenceConfiguration()
        config.maximumStoredReferences = 1
        let correction = CorrectionCandidate(
            wrongText: "Code X", correctedText: "Codex", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .contextualReference
        )
        XCTAssertThrowsError(try CorrectionLearningStore(persistence: persistence, configuration: config).learn(correction))
        XCTAssertEqual(persistence.hotwords, [])
        XCTAssertEqual(persistence.references, [existing])
    }

    /// A distant spelling can teach the corrected hotword without a global replacement.
    func testVocabularyOnlyLearningPreservesExistingMappingsAndCanBeUndone() throws {
        let manual = CorrectionMapping(trigger: "tablets", replacement: "平板电脑")
        let persistence = FakeCorrectionPersistence(mappings: [manual])
        let store = CorrectionLearningStore(persistence: persistence)
        let word = CorrectionCandidate(
            wrongText: "tablets", correctedText: "typeless", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )

        let receipt = try XCTUnwrap(store.learn(word))
        XCTAssertEqual(persistence.hotwords, ["typeless"])
        XCTAssertEqual(persistence.mappings, [manual])
        XCTAssertNil(receipt.addedMapping)
        XCTAssertEqual(persistence.mappingSaveCount, 0)

        try store.undo(receipt)
        XCTAssertTrue(persistence.hotwords.isEmpty)
        XCTAssertEqual(persistence.mappings, [manual])
    }

    /// Repeating a known word does not manufacture a replacement or undo ownership.
    func testKnownVocabularyOnlyCandidateHasNoNewReceipt() throws {
        let persistence = FakeCorrectionPersistence(hotwords: ["typeless"])
        let store = CorrectionLearningStore(persistence: persistence)
        let word = CorrectionCandidate(
            wrongText: "tablets", correctedText: "typeless", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )

        XCTAssertNil(try store.learn(word))
        XCTAssertTrue(persistence.mappings.isEmpty)
        XCTAssertEqual(persistence.hotwordSaveCount, 0)
        XCTAssertEqual(persistence.mappingSaveCount, 0)
    }

    func testLearnsHotwordAndMappingTogether() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        try store.learn(candidate(wrong: "ghosty", corrected: "Ghostty"))

        XCTAssertEqual(persistence.hotwords, ["Ghostty"])
        XCTAssertEqual(
            persistence.mappings,
            [CorrectionMapping(trigger: "ghosty", replacement: "Ghostty")]
        )
    }

    func testAutomaticLearningPreservesConflictingManualMapping() throws {
        let persistence = FakeCorrectionPersistence(
            hotwords: ["GHOSTTY"],
            mappings: [CorrectionMapping(trigger: "Ghosty", replacement: "Old")]
        )
        let store = CorrectionLearningStore(persistence: persistence)
        XCTAssertThrowsError(try store.learn(candidate(wrong: "ghosty", corrected: "Ghostty")))
        XCTAssertEqual(persistence.hotwords, ["GHOSTTY"])
        XCTAssertEqual(
            persistence.mappings,
            [CorrectionMapping(trigger: "Ghosty", replacement: "Old")]
        )
        XCTAssertEqual(persistence.hotwordSaveCount, 0)
        XCTAssertEqual(persistence.mappingSaveCount, 0)
    }

    func testAutomaticLearningRespectsFlexibleAndAppSpecificManualRules() throws {
        for appSpecific in [false, true] {
            let persistence = FakeCorrectionPersistence()
            let rule = CorrectionMapping(trigger: "g h o s t y", replacement: "Manual")
            if appSpecific { persistence.appMappings = [rule] }
            else { persistence.mappings = [rule] }
            XCTAssertThrowsError(try CorrectionLearningStore(persistence: persistence).learn(
                candidate(wrong: "Ghosty", corrected: "Ghostty")
            ))
            XCTAssertTrue(persistence.hotwords.isEmpty)
            XCTAssertEqual(persistence.mappingSaveCount, 0)
        }
    }

    func testUndoRemovesOnlyThisLearningAndRetainsUnrelatedManualEdits() throws {
        let persistence = FakeCorrectionPersistence(hotwords: ["Existing"])
        let store = CorrectionLearningStore(persistence: persistence)
        let receipt = try XCTUnwrap(store.learn(candidate(wrong: "ghosty", corrected: "Ghostty")))
        XCTAssertEqual(persistence.hotwords, ["Ghostty", "Existing"])
        let manual = CorrectionMapping(trigger: "Manual", replacement: "Keep")
        persistence.mappings.append(manual)
        persistence.hotwords.append("Keep")

        try store.undo(receipt)
        try store.undo(receipt)

        XCTAssertEqual(persistence.hotwords, ["Existing", "Keep"])
        XCTAssertEqual(persistence.mappings, [manual])
    }

    func testUndoPreservesPreexistingWordAndManuallyChangedRule() throws {
        let persistence = FakeCorrectionPersistence(hotwords: ["GHOSTTY"])
        let store = CorrectionLearningStore(persistence: persistence)
        let receipt = try XCTUnwrap(store.learn(candidate(wrong: "ghosty", corrected: "Ghostty")))
        persistence.mappings = [CorrectionMapping(trigger: "ghosty", replacement: "Manual")]

        try store.undo(receipt)

        XCTAssertEqual(persistence.hotwords, ["GHOSTTY"])
        XCTAssertEqual(persistence.mappings, [CorrectionMapping(trigger: "ghosty", replacement: "Manual")])
    }

    func testEquivalentExistingRuleDoesNotBecomeUndoOwned() throws {
        let persistence = FakeCorrectionPersistence(
            hotwords: ["Ghostty"],
            mappings: [CorrectionMapping(trigger: "Ghosty", replacement: "Ghostty")]
        )
        XCTAssertNil(try CorrectionLearningStore(persistence: persistence).learn(
            candidate(wrong: "ghosty", corrected: "Ghostty")
        ))
        XCTAssertEqual(persistence.hotwordSaveCount, 0)
        XCTAssertEqual(persistence.mappingSaveCount, 0)
    }

    func testManualDeleteAndReaddPreservesTheReconfirmedRule() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        let receipt = try XCTUnwrap(store.learn(candidate(wrong: "ghosty", corrected: "Ghostty")))
        persistence.manualMappingRevision = UUID()

        try store.undo(receipt)

        XCTAssertEqual(persistence.mappings, [CorrectionMapping(trigger: "ghosty", replacement: "Ghostty")])
        XCTAssertEqual(persistence.hotwords, ["Ghostty"])
    }

    func testUnreadableVocabularyStopsBeforeAnyWrite() {
        let persistence = FakeCorrectionPersistence()
        persistence.failRead = true
        XCTAssertThrowsError(try CorrectionLearningStore(persistence: persistence).learn(
            candidate(wrong: "ghosty", corrected: "Ghostty")
        ))
        XCTAssertEqual(persistence.hotwordSaveCount, 0)
        XCTAssertEqual(persistence.mappingSaveCount, 0)
    }

    func testMappingFailureRollsBackHotwords() {
        let persistence = FakeCorrectionPersistence()
        persistence.failMappingSave = true
        let store = CorrectionLearningStore(persistence: persistence)

        XCTAssertThrowsError(try store.learn(candidate(wrong: "ghosty", corrected: "Ghostty")))
        XCTAssertEqual(persistence.hotwords, [])
        XCTAssertEqual(persistence.mappings, [])
    }

    private func candidate(wrong: String, corrected: String) -> CorrectionCandidate {
        CorrectionCandidate(
            wrongText: wrong,
            correctedText: corrected,
            sourceRecordID: "record",
            bundleIdentifier: "com.example.editor"
        )
    }
}

final class CorrectionLearningEligibilityTests: XCTestCase {
    func testPostInjectionPlanGatesCrossModeAndSensitiveSessions() {
        var settings = IntelliSenseSettings()
        settings.expressionLearningEnabled = true

        let normal = PostInjectionLearningPlan.resolve(
            settings: settings,
            modeID: ProcessingMode.intelliSenseId,
            startedModeID: ProcessingMode.intelliSenseId,
            isCrossModeFallback: false,
            aborted: false,
            guardRejected: false,
            contextAvailability: .full,
            targetBundleIdentifier: "com.example.editor"
        )
        XCTAssertTrue(normal.correctionEnabled)
        XCTAssertTrue(normal.expressionLearningEnabled)

        let crossMode = PostInjectionLearningPlan.resolve(
            settings: settings,
            modeID: ProcessingMode.intelliSenseId,
            startedModeID: ProcessingMode.directId,
            isCrossModeFallback: true,
            aborted: false,
            guardRejected: false,
            contextAvailability: nil,
            targetBundleIdentifier: "com.example.editor"
        )
        XCTAssertTrue(crossMode.correctionEnabled)
        XCTAssertFalse(crossMode.expressionLearningEnabled)

        for availability in [ContextAvailability.sensitive, .blacklisted] {
            let blocked = PostInjectionLearningPlan.resolve(
                settings: settings,
                modeID: ProcessingMode.intelliSenseId,
                startedModeID: ProcessingMode.intelliSenseId,
                isCrossModeFallback: false,
                aborted: false,
                guardRejected: false,
                contextAvailability: availability,
                targetBundleIdentifier: "com.example.editor"
            )
            XCTAssertFalse(blocked.shouldTrackInjection)
        }
    }

    @MainActor
    func testCancellingWithoutAnObservationDoesNotCreateAnimatedPanel() {
        let coordinator = CorrectionLearningCoordinator()

        XCTAssertFalse(coordinator.isPanelControllerLoaded)

        coordinator.cancelObservation()

        XCTAssertFalse(coordinator.isPanelControllerLoaded)
    }

    @MainActor
    func testOrdinaryDictationAndPolishingShareLearning() {
        XCTAssertTrue(CorrectionLearningCoordinator.supports(modeID: ProcessingMode.intelliSenseId))
        XCTAssertTrue(CorrectionLearningCoordinator.supports(modeID: ProcessingMode.directId))
        XCTAssertTrue(CorrectionLearningCoordinator.supports(modeID: ProcessingMode.smartDirectId))
        XCTAssertTrue(CorrectionLearningCoordinator.supports(modeID: ProcessingMode.formalWritingId))
        XCTAssertFalse(CorrectionLearningCoordinator.supports(modeID: ProcessingMode.translateId))
        XCTAssertFalse(CorrectionLearningCoordinator.supports(modeID: UUID()))
    }

    func testSharedModesNeverEnableExpressionLearningAndFailClosedWithoutPolicy() {
        for modeID in [ProcessingMode.directId, ProcessingMode.smartDirectId, ProcessingMode.formalWritingId] {
            for available in [true, false] {
                var settings = available ? IntelliSenseSettings() : .unavailablePrivacyPolicy
                settings.expressionLearningEnabled = true
                let plan = PostInjectionLearningPlan.resolve(
                    settings: settings, modeID: modeID,
                    startedModeID: ProcessingMode.intelliSenseId,
                    isCrossModeFallback: false, aborted: false, guardRejected: false,
                    contextAvailability: nil, targetBundleIdentifier: "com.example.editor"
                )
                XCTAssertEqual(plan.correctionEnabled, available)
                XCTAssertFalse(plan.expressionLearningEnabled)
            }
        }
    }

    func testUserEditObservationTimingMatchesDesign() {
        let timing = UserEditObservationTiming.production
        XCTAssertEqual(timing.observationTimeout, .seconds(60))
        XCTAssertEqual(timing.stableWindow, .seconds(3))
        XCTAssertEqual(timing.readRetryDelay, .milliseconds(100))
        XCTAssertEqual(timing.resolverBudget, .milliseconds(10))
        XCTAssertEqual(timing.evidenceDecayHalfLifeDays, 90)
    }

    func testEditingAnotherWordDoesNotRetractACorrectLearnedWord() {
        let baseline = "Use Typeless for my projeect."
        XCTAssertTrue(PostInjectionLearningCoordinator.retainsLearnedWord(
            "Typeless", learnedText: baseline, currentText: "Use Typeless for my project.",
            budget: .seconds(1)
        ))
        XCTAssertFalse(PostInjectionLearningCoordinator.retainsLearnedWord(
            "Typeless", learnedText: baseline, currentText: "Use Typeles for my projeect.",
            budget: .seconds(1)
        ))
    }
}

final class CorrectionLearningLedgerTests: XCTestCase {
    /// Mixed ASR repairs save one word, retain its checkpoint, and remain independently undoable.
    func testMixedNameRepairSavesVocabularyAndRetractsOnlyWhenTheNameChanges() throws {
        let original = "🙂 Antigra 没什么问题，状态暂不可用"
        let edited = "🙂 antigravity，状态暂不可用"
        let candidate = CorrectionCandidate(
            wrongText: "", correctedText: "antigravity", sourceRecordID: "mixed-repair",
            bundleIdentifier: "test", learningScope: .vocabularyOnly
        )
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: original)
        let entry = try XCTUnwrap(ledger.prepare(candidate, observedText: edited))
        XCTAssertEqual((edited as NSString).substring(with: entry.learnedRange), "antigravity")
        let receipt = try XCTUnwrap(store.learn(candidate))
        ledger.record(entry, receipt: receipt)
        XCTAssertEqual(ledger.comparisonText, edited)
        XCTAssertEqual(persistence.hotwords, ["antigravity"])
        XCTAssertTrue(persistence.mappings.isEmpty)
        XCTAssertTrue(persistence.references.isEmpty)
        XCTAssertNil(try store.learn(candidate))
        XCTAssertNil(ledger.prepare(candidate, observedText: edited))
        XCTAssertTrue(ledger.supersededEntries(
            currentText: "🙂 antigravity，状态可用", budget: .seconds(1)
        ).isEmpty)
        XCTAssertTrue(ledger.supersededEntries(
            currentText: "👩‍💻 antigravity，状态可用", budget: .seconds(1)
        ).isEmpty)
        XCTAssertEqual(ledger.supersededEntries(
            currentText: "🙂 Antigravity，状态暂不可用", budget: .seconds(1)
        ).map(\.id), [entry.id])
        XCTAssertEqual(ledger.supersededEntries(
            currentText: "🙂 状态暂不可用", budget: .seconds(1)
        ).map(\.id), [entry.id])
        try store.undo(receipt)
        ledger.clearReceipt(receipt)
        XCTAssertTrue(persistence.hotwords.isEmpty)
        XCTAssertEqual(ledger.comparisonText, edited)
        XCTAssertNil(ledger.entries.first?.receipt)
    }

    /// Only the vocabulary-only path may checkpoint unrelated edits around a confirmed name.
    func testMixedNameRepairKeepsExistingReplacementAndReferenceGuards() {
        let original = "今天用 Antigra，不行"
        let edited = "明天用 antigravity，行"
        for scope in [CorrectionLearningScope.replacementRule, .contextualReference] {
            let candidate = CorrectionCandidate(
                wrongText: "Antigra", correctedText: "antigravity", sourceRecordID: "mixed-repair",
                bundleIdentifier: "test", learningScope: scope
            )
            XCTAssertNil(CorrectionLearningLedger(originalText: original).prepare(candidate, observedText: edited))
        }
        let candidate = CorrectionCandidate(
            wrongText: "", correctedText: "antigravity", sourceRecordID: "mixed-repair",
            bundleIdentifier: "test", learningScope: .vocabularyOnly
        )
        XCTAssertNil(CorrectionLearningLedger(originalText: "今天用 antigravity，不行").prepare(
            candidate, observedText: edited
        ))
    }

    /// A later disjoint name repair preserves the earlier word's checkpoint and ownership.
    func testMixedNameRepairAfterAnIndependentCorrection() throws {
        let original = "用 ghosty，然后用 Antigra，不行"
        let firstText = "用 Ghostty，然后用 Antigra，不行"
        var ledger = CorrectionLearningLedger(originalText: original)
        let first = try XCTUnwrap(ledger.prepare(
            candidate(wrong: "ghosty", corrected: "Ghostty"), observedText: firstText
        ))
        ledger.record(first, receipt: nil)
        let name = CorrectionCandidate(
            wrongText: "", correctedText: "antigravity", sourceRecordID: "mixed-repair",
            bundleIdentifier: "test", learningScope: .vocabularyOnly
        )
        XCTAssertNil(ledger.prepare(name, observedText: "使用 Ghostty，然后用 antigravity，行"))
        XCTAssertEqual(ledger.entries.map(\.id), [first.id])
        let edited = "用 Ghostty，然后用 antigravity，行"
        let second = try XCTUnwrap(ledger.prepare(name, observedText: edited))
        ledger.record(second, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, edited)
        XCTAssertEqual(ledger.entries.map(\.candidate.correctedText), ["Ghostty", "antigravity"])
    }

    /// Learning a mixed repair never acquires undo ownership of vocabulary that already exists.
    func testMixedNameRepairPreservesPreexistingVocabulary() throws {
        let candidate = CorrectionCandidate(
            wrongText: "", correctedText: "antigravity", sourceRecordID: "mixed-repair",
            bundleIdentifier: "test", learningScope: .vocabularyOnly
        )
        let persistence = FakeCorrectionPersistence()
        persistence.hotwords = ["antigravity"]
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "今天用 Antigra，不行")
        let edited = "明天用 antigravity，行"
        let entry = try XCTUnwrap(ledger.prepare(candidate, observedText: edited))
        let receipt = try store.learn(candidate)
        XCTAssertNil(receipt)
        ledger.record(entry, receipt: receipt)
        XCTAssertEqual(ledger.comparisonText, edited)
        let retracted = ledger.supersededEntries(currentText: "明天用别的，行", budget: .seconds(1))
        XCTAssertEqual(retracted.map(\.id), [entry.id])
        XCTAssertNil(retracted.first?.receipt)
        XCTAssertEqual(persistence.hotwords, ["antigravity"])
    }

    func testAppendedProperNamePassesTheExistingObservationSpanBoundary() throws {
        let original = "今天开会"
        let edited = "今天开会，联系张珊"
        let resolution = InjectedTextResolver.resolve(
            baseline: "前文：" + original + "。其他内容",
            injectedRange: NSRange(location: 3, length: original.utf16.count),
            current: "前文：" + edited + "。其他内容", budget: .seconds(1)
        )
        XCTAssertEqual(resolution.confidence, .exact)
        XCTAssertEqual(resolution.text, edited)
        let observed = try XCTUnwrap(resolution.text)
        let response = #"{"learn":true,"wrong":"","corrected":"张珊","category":"proper_noun"}"#
        XCTAssertEqual(SemanticCorrectionAnalyzer.validateResponse(response, original: original, edited: observed),
                       .candidate(wrongText: "", correctedText: "张珊"))
        let candidate = CorrectionCandidate(wrongText: "", correctedText: "张珊", sourceRecordID: "record",
                                            bundleIdentifier: "test", learningScope: .vocabularyOnly)
        XCTAssertNotNil(CorrectionLearningLedger(originalText: original).prepare(candidate, observedText: observed))
    }

    func testConsecutiveAddedNamesAtTheOriginalEndKeepTheirOrder() throws {
        var ledger = CorrectionLearningLedger(originalText: "今天开会")
        for (name, edited) in [("张珊", "今天开会，找张珊"), ("李四", "今天开会，找张珊和李四")] {
            let addition = CorrectionCandidate(wrongText: "", correctedText: name, sourceRecordID: "record",
                                                bundleIdentifier: "test", learningScope: .vocabularyOnly)
            let entry = try XCTUnwrap(ledger.prepare(addition, observedText: edited))
            ledger.record(entry, receipt: nil)
            XCTAssertEqual(ledger.comparisonText, edited)
        }
    }

    func testDifferentSpellingReferencesShareHotwordOwnershipUntilBothAreRetracted() throws {
        try verifySharedHotwordRetraction(firstWrong: "ghosty", secondWrong: "gosty")
        try verifySharedHotwordRetraction(firstWrong: "Go Sty", secondWrong: "GoSty")
    }

    /// Exercises distinct references without applying deterministic-rule normalization to ownership.
    ///
    /// Args:
    ///   firstWrong: First independently observed misspelling.
    ///   secondWrong: Another misspelling supporting the same ASR hotword.
    private func verifySharedHotwordRetraction(firstWrong: String, secondWrong: String) throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "Use \(firstWrong) and \(secondWrong).")
        for (wrong, edited) in [(firstWrong, "Use Ghostty and \(secondWrong)."), (secondWrong, "Use Ghostty and Ghostty.")] {
            let candidate = CorrectionCandidate(
                wrongText: wrong, correctedText: "Ghostty", sourceRecordID: "record",
                bundleIdentifier: "com.example.editor", learningScope: .contextualReference
            )
            let entry = try XCTUnwrap(ledger.prepare(candidate, observedText: edited))
            ledger.record(entry, receipt: try store.learn(candidate))
        }
        for (position, edited) in ["Use \(firstWrong) and Ghostty.", "Use \(firstWrong) and \(secondWrong)."].enumerated() {
            let entries = ledger.supersededEntries(currentText: edited, budget: .seconds(1))
            let retracted = Set(entries.map(\.id))
            for entry in entries {
                if let receipt = ledger.receiptForRetraction(from: entry, excluding: retracted) {
                    try store.undo(receipt)
                }
                ledger.remove(entry.id)
            }
            XCTAssertEqual(persistence.references.count, 1 - position)
            XCTAssertEqual(persistence.hotwords, position == 0 ? ["Ghostty"] : [])
        }
    }

    func testExtendedNameAndSubsequentCorrectionKeepOriginalAnchors() throws {
        var ledger = CorrectionLearningLedger(originalText: "Use Claude and ghosty.")
        let addition = CorrectionCandidate(wrongText: "", correctedText: "Claude Code", sourceRecordID: "record",
                                            bundleIdentifier: "test", learningScope: .vocabularyOnly)
        let entry = try XCTUnwrap(ledger.prepare(addition, observedText: "Use Claude Code and ghosty."))
        ledger.record(entry, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, "Use Claude Code and ghosty.")
        let next = try XCTUnwrap(ledger.prepare(candidate(wrong: "ghosty", corrected: "Ghostty"),
                                               observedText: "Use Claude Code and Ghostty."))
        ledger.record(next, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, "Use Claude Code and Ghostty.")
        XCTAssertEqual(ledger.supersededEntries(currentText: "Use Claude and Ghostty.", budget: .seconds(1)).map(\.id), [entry.id])
    }

    /// An added name keeps its anchor while surrounding connecting words remain intact.
    func testAddedNameCheckpointAndRetraction() throws {
        var ledger = CorrectionLearningLedger(originalText: "明天开会")
        let candidate = CorrectionCandidate(
            wrongText: "", correctedText: "张珊", sourceRecordID: "addition",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )
        let entry = try XCTUnwrap(ledger.prepare(candidate, observedText: "明天和张珊开会"))
        ledger.record(entry, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, "明天和张珊开会")
        XCTAssertEqual(ledger.supersededEntries(currentText: "明天开会", budget: .seconds(1)).map(\.id), [entry.id])
        ledger.remove(entry.id)
        XCTAssertEqual(ledger.comparisonText, "明天开会")
    }

    func testSecondCorrectionUsesAlreadyLearnedWordAsComparisonBaseline() throws {
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty for my projeect.")
        let first = candidate(wrong: "ghosty", corrected: "Ghostty")
        let firstEntry = try XCTUnwrap(ledger.prepare(first, observedText: "Use Ghostty for my projeect."))
        ledger.record(firstEntry, receipt: nil)

        XCTAssertEqual(ledger.comparisonText, "Use Ghostty for my projeect.")
        let result = CorrectionDiffAnalyzer.analyze(
            baseline: ledger.comparisonText,
            injectedRange: NSRange(ledger.comparisonText.startIndex..<ledger.comparisonText.endIndex, in: ledger.comparisonText),
            current: "Use Ghostty for my project."
        )
        XCTAssertEqual(result, .candidate(wrongText: "projeect", correctedText: "project"))
        let second = try XCTUnwrap(ledger.prepare(candidate(wrong: "projeect", corrected: "project"), observedText: "Use Ghostty for my project."))
        ledger.record(second, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, "Use Ghostty for my project.")
        XCTAssertEqual(ledger.entries.count, 2)
    }

    func testRevertingOneWordKeepsOtherCorrectionAndCannotLearnInverse() throws {
        var ledger = try twoCorrections()
        let current = "Use ghosty for my project."
        let retracted = ledger.supersededEntries(currentText: current, budget: .seconds(1))
        XCTAssertEqual(retracted.map(\.candidate.wrongText), ["ghosty"])
        for entry in retracted { ledger.remove(entry.id) }

        XCTAssertEqual(ledger.comparisonText, current)
        XCTAssertEqual(ledger.entries.map(\.candidate.correctedText), ["project"])
        XCTAssertEqual(CorrectionDiffAnalyzer.analyze(
            baseline: ledger.comparisonText,
            injectedRange: NSRange(location: 0, length: (current as NSString).length), current: current
        ), .rejected(.unchanged))
    }

    func testReeditingLearnedWordComparesAgainstOriginalMisspelling() throws {
        var ledger = try twoCorrections()
        let current = "Use GHOSTTY for my project."
        for entry in ledger.supersededEntries(currentText: current, budget: .seconds(1)) { ledger.remove(entry.id) }
        XCTAssertEqual(ledger.comparisonText, "Use ghosty for my project.")
        let replacement = try XCTUnwrap(ledger.prepare(candidate(wrong: "ghosty", corrected: "GHOSTTY"), observedText: current))
        ledger.record(replacement, receipt: nil)
        XCTAssertEqual(ledger.comparisonText, current)
    }

    func testPreparingOneWordDoesNotAcceptAdditionalEditsOrOverlappingReplacement() throws {
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty for my projeect.")
        XCTAssertNil(ledger.prepare(candidate(wrong: "ghosty", corrected: "Ghostty"), observedText: "Use Ghostty for my project."))
        let entry = try XCTUnwrap(ledger.prepare(candidate(wrong: "ghosty", corrected: "Ghostty"), observedText: "Use Ghostty for my projeect."))
        ledger.record(entry, receipt: nil)
        XCTAssertNil(ledger.prepare(candidate(wrong: "Ghostty", corrected: "GHOSTTY"), observedText: "Use GHOSTTY for my projeect."))
    }

    func testRepeatedWordAndUTF16RangesStayAttachedToTheCorrectOccurrence() throws {
        var ledger = CorrectionLearningLedger(originalText: "🙂 ghosty and ghosty for projeect")
        let entry = try XCTUnwrap(ledger.prepare(candidate(wrong: "ghosty", corrected: "Ghostty"), observedText: "🙂 ghosty and Ghostty for projeect"))
        ledger.record(entry, receipt: nil)
        XCTAssertEqual((ledger.originalText as NSString).substring(with: entry.originalRange), "ghosty")
        XCTAssertEqual(ledger.supersededEntries(currentText: "🙂 other and Ghostty for projeect", budget: .seconds(1)).count, 0)
        XCTAssertEqual(ledger.supersededEntries(currentText: "🙂 ghosty and ghosty for projeect", budget: .seconds(1)).map(\.id), [entry.id])
    }

    func testUndoingOneReceiptDoesNotEraseTheComparisonCheckpoint() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty for my projeect.")
        let first = candidate(wrong: "ghosty", corrected: "Ghostty")
        let entry = try XCTUnwrap(ledger.prepare(first, observedText: "Use Ghostty for my projeect."))
        let receipt = try XCTUnwrap(store.learn(first))
        ledger.record(entry, receipt: receipt)
        try store.undo(receipt)
        ledger.clearReceipt(receipt)

        XCTAssertEqual(ledger.comparisonText, "Use Ghostty for my projeect.")
        XCTAssertNil(ledger.entries.first?.receipt)
        XCTAssertTrue(persistence.mappings.isEmpty)
        XCTAssertNotNil(ledger.prepare(candidate(wrong: "projeect", corrected: "project"), observedText: "Use Ghostty for my project."))
    }

    func testRevertingFirstCorrectionUndoesOnlyItsReceipt() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty for my projeect.")
        let first = candidate(wrong: "ghosty", corrected: "Ghostty")
        let firstEntry = try XCTUnwrap(ledger.prepare(first, observedText: "Use Ghostty for my projeect."))
        ledger.record(firstEntry, receipt: try store.learn(first))
        let second = candidate(wrong: "projeect", corrected: "project")
        let secondEntry = try XCTUnwrap(ledger.prepare(second, observedText: "Use Ghostty for my project."))
        ledger.record(secondEntry, receipt: try store.learn(second))

        for entry in ledger.supersededEntries(currentText: "Use ghosty for my project.", budget: .seconds(1)) {
            if let receipt = entry.receipt { try store.undo(receipt) }
            ledger.remove(entry.id)
        }

        XCTAssertEqual(persistence.mappings, [CorrectionMapping(trigger: "projeect", replacement: "project")])
        XCTAssertEqual(persistence.hotwords, ["project"])
        XCTAssertEqual(ledger.entries.map(\.candidate), [second])
        XCTAssertNotNil(ledger.entries.first?.receipt)
    }

    func testRemainingOccurrenceRetainsOwnershipOfSharedDictionaryRule() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty and ghosty.")
        let word = candidate(wrong: "ghosty", corrected: "Ghostty")
        let first = try XCTUnwrap(ledger.prepare(word, observedText: "Use Ghostty and ghosty."))
        let receipt = try XCTUnwrap(store.learn(word))
        ledger.record(first, receipt: receipt)
        let second = try XCTUnwrap(ledger.prepare(word, observedText: "Use Ghostty and Ghostty."))
        ledger.record(second, receipt: try store.learn(word))
        let retracted = ledger.supersededEntries(currentText: "Use ghosty and Ghostty.", budget: .seconds(1))

        XCTAssertEqual(retracted.map(\.id), [first.id])
        XCTAssertTrue(ledger.transferReceipt(from: try XCTUnwrap(retracted.first), excluding: Set(retracted.map(\.id))))
        ledger.remove(first.id)

        XCTAssertEqual(ledger.entries.first?.receipt, receipt)
        XCTAssertEqual(persistence.mappings, [CorrectionMapping(trigger: "ghosty", replacement: "Ghostty")])
        XCTAssertEqual(ledger.comparisonText, "Use ghosty and Ghostty.")
    }

    func testDifferentWrongWordsShareVocabularyOwnershipUntilBothAreReverted() throws {
        let persistence = FakeCorrectionPersistence()
        let store = CorrectionLearningStore(persistence: persistence)
        var ledger = CorrectionLearningLedger(originalText: "Use tablets and tadless.")
        let first = CorrectionCandidate(
            wrongText: "tablets", correctedText: "typeless", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )
        let firstEntry = try XCTUnwrap(ledger.prepare(first, observedText: "Use typeless and tadless."))
        ledger.record(firstEntry, receipt: try store.learn(first))
        let second = CorrectionCandidate(
            wrongText: "tadless", correctedText: "typeless", sourceRecordID: "record",
            bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
        )
        let secondEntry = try XCTUnwrap(ledger.prepare(second, observedText: "Use typeless and typeless."))
        ledger.record(secondEntry, receipt: try store.learn(second))
        let firstOwned = try XCTUnwrap(ledger.entries.first)

        XCTAssertTrue(ledger.transferReceipt(from: firstOwned, excluding: [firstEntry.id]))
        ledger.remove(firstEntry.id)
        XCTAssertEqual(persistence.hotwords, ["typeless"])
        XCTAssertTrue(persistence.mappings.isEmpty)
        let remaining = try XCTUnwrap(ledger.entries.first?.receipt)
        XCTAssertEqual(remaining.candidate, second)
        XCTAssertEqual(remaining.addedHotword, "typeless")
        XCTAssertNil(remaining.addedMapping)

        try store.undo(remaining)
        ledger.remove(secondEntry.id)
        XCTAssertTrue(persistence.hotwords.isEmpty)
        XCTAssertTrue(persistence.mappings.isEmpty)
        XCTAssertTrue(ledger.entries.isEmpty)
    }

    func testVocabularyOwnershipMergesWithMappingReceiptAndPreservesManualRevision() throws {
        for manuallyReconfirmed in [false, true] {
            let persistence = FakeCorrectionPersistence()
            let store = CorrectionLearningStore(persistence: persistence)
            var ledger = CorrectionLearningLedger(originalText: "Use tablets and typeles.")
            persistence.manualMappingRevision = UUID()
            let vocabulary = CorrectionCandidate(
                wrongText: "tablets", correctedText: "typeless", sourceRecordID: "record",
                bundleIdentifier: "com.example.editor", learningScope: .vocabularyOnly
            )
            let first = try XCTUnwrap(ledger.prepare(vocabulary, observedText: "Use typeless and typeles."))
            let vocabularyReceipt = try XCTUnwrap(store.learn(vocabulary))
            ledger.record(first, receipt: vocabularyReceipt)
            let mappingRevision = UUID()
            persistence.manualMappingRevision = mappingRevision
            let spelling = candidate(wrong: "typeles", corrected: "typeless")
            let second = try XCTUnwrap(ledger.prepare(spelling, observedText: "Use typeless and typeless."))
            let mappingReceipt = try XCTUnwrap(store.learn(spelling))
            ledger.record(second, receipt: mappingReceipt)
            let firstOwned = try XCTUnwrap(ledger.entries.first)

            XCTAssertTrue(ledger.transferReceipt(from: firstOwned, excluding: [first.id]))
            ledger.remove(first.id)
            let merged = try XCTUnwrap(ledger.entries.first?.receipt)
            XCTAssertEqual(merged.candidate, spelling)
            XCTAssertEqual(merged.addedHotword, vocabularyReceipt.addedHotword)
            XCTAssertEqual(merged.hotwordRevision, vocabularyReceipt.hotwordRevision)
            XCTAssertEqual(merged.addedMapping, mappingReceipt.addedMapping)
            XCTAssertEqual(merged.mappingRevision, mappingRevision)
            if manuallyReconfirmed { persistence.manualMappingRevision = UUID() }

            try store.undo(merged)
            ledger.remove(second.id)
            XCTAssertEqual(persistence.hotwords, manuallyReconfirmed ? ["typeless"] : [])
            XCTAssertEqual(persistence.mappings, manuallyReconfirmed
                ? [CorrectionMapping(trigger: "typeles", replacement: "typeless")] : [])
            XCTAssertTrue(ledger.entries.isEmpty)
        }
    }

    private func twoCorrections() throws -> CorrectionLearningLedger {
        var ledger = CorrectionLearningLedger(originalText: "Use ghosty for my projeect.")
        let first = try XCTUnwrap(ledger.prepare(candidate(wrong: "ghosty", corrected: "Ghostty"), observedText: "Use Ghostty for my projeect."))
        ledger.record(first, receipt: nil)
        let second = try XCTUnwrap(ledger.prepare(candidate(wrong: "projeect", corrected: "project"), observedText: "Use Ghostty for my project."))
        ledger.record(second, receipt: nil)
        return ledger
    }

    private func candidate(wrong: String, corrected: String) -> CorrectionCandidate {
        CorrectionCandidate(wrongText: wrong, correctedText: corrected, sourceRecordID: "record", bundleIdentifier: "com.example.editor")
    }
}

private final class FakeCorrectionPersistence: CorrectionVocabularyPersisting {
    var hotwords: [String]
    var mappings: [CorrectionMapping]
    var appMappings: [CorrectionMapping] = []
    var references: [LearnedCorrectionReference] = []
    var failMappingSave = false
    var failReferenceSave = false
    var failRead = false
    var manualMappingRevision: UUID?
    var hotwordSaveCount = 0
    var mappingSaveCount = 0
    var referenceSaveCount = 0

    init(hotwords: [String] = [], mappings: [CorrectionMapping] = []) {
        self.hotwords = hotwords
        self.mappings = mappings
    }

    func loadHotwords() throws -> [String] {
        if failRead { throw NSError(domain: "FakeCorrectionPersistence", code: 2) }
        return hotwords
    }
    func loadMappings() -> [CorrectionMapping] { mappings }
    func loadReferences() -> [LearnedCorrectionReference] { references }
    func loadAppMappings(bundleIdentifier: String) -> [CorrectionMapping] { appMappings }
    func mappingRevision(_ trigger: String) -> UUID? { manualMappingRevision }

    func saveHotwords(_ words: [String]) throws {
        hotwordSaveCount += 1
        hotwords = words
    }

    func saveMappings(_ mappings: [CorrectionMapping]) throws {
        mappingSaveCount += 1
        if failMappingSave { throw NSError(domain: "FakeCorrectionPersistence", code: 1) }
        self.mappings = mappings
    }

    func saveReferences(_ references: [LearnedCorrectionReference]) throws {
        referenceSaveCount += 1
        if failReferenceSave { throw NSError(domain: "FakeCorrectionPersistence", code: 3) }
        self.references = references
    }
}
