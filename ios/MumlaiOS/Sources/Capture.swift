#if MUMLA_SCREENSHOTS
import SwiftData
import SwiftUI
import UIKit

enum CaptureScreen: String, CaseIterable {
    case transcripts
    case transcriptsRecording = "transcripts-recording"
    case transcriptsUntranscribed = "transcripts-untranscribed"
    case dictating
    case transcript
    case dictionary
    case dictionarySuggestions = "dictionary-suggestions"
    case dictionarySuggestionsLarge = "dictionary-suggestions-large"
    case search
    case account
    case proOffer = "pro-offer"
    case onboardingEnable = "onboarding-enable"
    case onboardingDictate = "onboarding-dictate"
    case keyboardStart = "keyboard-start"
    case keyboardIdle = "keyboard-idle"
    case keyboard
    case keyboardProcessing = "keyboard-processing"
    case keyboardError = "keyboard-error"

    var title: String {
        switch self {
        case .transcripts: "Transcripts"
        case .transcriptsRecording: "Transcripts · Recording"
        case .transcriptsUntranscribed: "Transcripts · Not Transcribed"
        case .dictating: "Now Dictating"
        case .transcript: "Transcript"
        case .dictionary: "Dictionary"
        case .dictionarySuggestions: "Dictionary · Suggestions"
        case .dictionarySuggestionsLarge: "Dictionary · Suggestions, Large Text"
        case .search: "Search"
        case .account: "Account"
        case .proOffer: "Mumla Pro Offer"
        case .onboardingEnable: "Onboarding · Enable"
        case .onboardingDictate: "Onboarding · Dictate"
        case .keyboardStart: "Keyboard composite · Start Session"
        case .keyboardIdle: "Keyboard composite · Idle"
        case .keyboard: "Keyboard composite · Recording"
        case .keyboardProcessing: "Keyboard composite · Processing"
        case .keyboardError: "Keyboard composite · Error"
        }
    }

    static func style(_ appearance: String?) throws -> UIUserInterfaceStyle {
        switch appearance {
        case "light": .light
        case "dark", nil: .dark
        default: throw CaptureError("unknown appearance \(appearance!)")
        }
    }

    static func named(_ list: String?) throws -> [CaptureScreen] {
        guard let list else {
            return allCases
        }
        let screens = try list.split(separator: ",", omittingEmptySubsequences: false).map { id in
            guard let screen = CaptureScreen(rawValue: String(id)) else {
                throw CaptureError("there is no screen \"\(id)\"; the screens are \(allCases.map(\.rawValue).joined(separator: ", "))")
            }
            return screen
        }
        guard Set(screens).count == screens.count else {
            throw CaptureError("\(list) names a screen more than once")
        }
        return screens
    }
}

struct CaptureView: View {
    let coordinator: DictationCoordinator
    let pro: ProStore
    @State private var screen: CaptureScreen?
    @State private var appeared = AsyncStream.makeStream(of: CaptureScreen.self)
    @State private var cleared = AsyncStream.makeStream(of: Void.self)

    var body: some View {
        Group {
            switch screen {
            case .keyboard:
                KeyboardScene(scenario: .recording)
            case .keyboardStart:
                KeyboardScene(scenario: .start)
            case .keyboardIdle:
                KeyboardScene(scenario: .idle)
            case .keyboardProcessing:
                KeyboardScene(scenario: .processing)
            case .keyboardError:
                KeyboardScene(scenario: .error)
            case .transcripts, .transcriptsRecording, .transcriptsUntranscribed, .dictating, .transcript, .dictionary, .dictionarySuggestions, .dictionarySuggestionsLarge,
                 .search, .account:
                ContentView()
            case .proOffer:
                ProOfferView(previewToken: UUID())
            case .onboardingEnable:
                OnboardingView(coordinator: coordinator, capturePhase: .enable)
            case .onboardingDictate:
                OnboardingView(coordinator: coordinator, capturePhase: .dictate)
            case nil:
                Color.clear.onAppear { cleared.continuation.yield(()) }
            }
        }
        .onAppear {
            if let screen { appeared.continuation.yield(screen) }
        }
        .id(screen)
        .environment(coordinator)
        .environment(pro)
        .modelContainer(coordinator.dataStore.container)
        .task {
            do {
                try await capture()
                exit(0)
            } catch {
                if let error = error as? CaptureError {
                    print("capture failed: \(error)")
                } else {
                    print("capture failed: \(DiagnosticError(error).metadata)")
                }
                exit(1)
            }
        }
    }

    private func capture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["MUMLA_CAPTURE"].map({ URL(filePath: $0) }) else {
            throw CaptureError("MUMLA_CAPTURE names no output directory")
        }
        let screens = try CaptureScreen.named(env["MUMLA_CAPTURE_SCREENS"])
        let style = try CaptureScreen.style(env["MUMLA_CAPTURE_APPEARANCE"])
        UIView.setAnimationsEnabled(false)
        try CaptureFixture.seed(coordinator)
        let window = try await keyWindow()
        var shown = appeared.stream.makeAsyncIterator()
        var blank = cleared.stream.makeAsyncIterator()
        _ = await blank.next(isolation: #isolation)
        let jpgDirectory = directory.appending(path: "jpg", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: jpgDirectory, withIntermediateDirectories: true)

        window.overrideUserInterfaceStyle = style
        let captured = try await withThrowingTaskGroup(of: (CaptureScreen, UIImage).self) { group in
            for next in screens {
                try CaptureFixture.configure(coordinator, for: next)
                window.traitOverrides.preferredContentSizeCategory = next == .dictionarySuggestionsLarge ? .accessibilityLarge : .large
                screen = next
                guard await shown.next(isolation: #isolation) == next else {
                    throw CaptureError("the \(next.rawValue) screen did not appear")
                }
                if next == .transcript {
                    coordinator.transcriptsPath = [.transcript(try CaptureFixture.transcriptWithAudio(in: coordinator))]
                    try await settle(window, screen: next)
                }
                try await settle(window, screen: next)
                let image = try await screenshot(next, in: directory)
                group.addTask { (next, try await CaptureFiles.write(image, named: next.rawValue, into: jpgDirectory)) }
                screen = nil
                _ = await blank.next(isolation: #isolation)
                try await settle(window, screen: next)
            }
            var images: [CaptureScreen: UIImage] = [:]
            for try await (screen, image) in group {
                images[screen] = image
            }
            return screens.map { (screen: $0, image: images[$0]!) }
        }

        let sheet = try composeContactSheet(captured)
        try sheet.write(to: directory.appending(path: "sheet.jpg"), options: .atomic)
        try JSONEncoder().encode(screens.map(\.rawValue)).write(to: directory.appending(path: "manifest.json"), options: .atomic)
    }

    private func keyWindow() async throws -> UIWindow {
        while true {
            let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            if let window = scene?.keyWindow {
                return window
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func settle(_ window: UIWindow, screen: CaptureScreen) async throws {
        var previous = try await drawnFrame(of: window)
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(33))
            let next = try await drawnFrame(of: window)
            if next == previous {
                return
            }
            previous = next
        }
        throw CaptureError("the \(screen.rawValue) screen did not settle")
    }

    private func screenshot(_ screen: CaptureScreen, in directory: URL) async throws -> UIImage {
        let file = directory.appending(path: "\(screen.rawValue).png")
        try Data(screen.rawValue.utf8).write(to: directory.appending(path: "ready"), options: .atomic)
        for _ in 0..<15_000 {
            if let image = UIImage(contentsOfFile: file.path()) {
                return image
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CaptureError("the driver took no screenshot of \(screen.rawValue)")
    }

    private func drawnFrame(of window: UIWindow) async throws -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.traitCollection.displayScale
        format.opaque = true
        while true {
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            if complete {
                return image.cgImage?.dataProvider?.data as Data?
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func composeContactSheet(_ items: [(screen: CaptureScreen, image: UIImage)]) throws -> Data {
        let cellHeight: CGFloat = 760
        let first = items[0].image
        let cellWidth = (first.size.width * cellHeight / first.size.height).rounded()
        let columns = min(items.count, 4)
        let rows = (items.count + columns - 1) / columns
        let padding: CGFloat = 36
        let labelHeight: CGFloat = 64
        let sheetSize = CGSize(
            width: padding + CGFloat(columns) * (cellWidth + padding),
            height: padding + CGFloat(rows) * (cellHeight + labelHeight)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: UIColor(white: 0.93, alpha: 1),
        ]
        let sheet = UIGraphicsImageRenderer(size: sheetSize, format: format).image { context in
            UIColor(red: 0.09, green: 0.09, blue: 0.11, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: sheetSize))
            for (index, item) in items.enumerated() {
                let col = index % columns
                let row = index / columns
                let x = padding + CGFloat(col) * (cellWidth + padding)
                let y = padding + CGFloat(row) * (cellHeight + labelHeight)
                item.image.draw(in: CGRect(x: x, y: y, width: cellWidth, height: cellHeight))
                let labelRect = CGRect(x: x + 4, y: y + cellHeight + 14, width: cellWidth - 8, height: labelHeight - 14)
                (item.screen.title as NSString).draw(in: labelRect, withAttributes: attributes)
            }
        }
        guard let jpg = sheet.jpegData(compressionQuality: 0.85) else {
            throw CaptureError("could not encode contact sheet JPEG")
        }
        return jpg
    }
}

nonisolated private enum CaptureFiles {
    @concurrent static func write(_ image: UIImage, named id: String, into directory: URL) async throws -> UIImage {
        let height: CGFloat = 900 / image.scale
        guard let thumbnail = image.preparingThumbnail(of: CGSize(width: image.size.width * height / image.size.height, height: height)),
              let jpeg = thumbnail.jpegData(compressionQuality: 0.82) else {
            throw CaptureError("could not make the \(id) thumbnail")
        }
        try jpeg.write(to: directory.appending(path: "\(id).jpg"), options: .atomic)
        return thumbnail
    }
}

private struct CaptureContent {
    let languages: [String]
    let terms: [String]
    let suggestions: [WordSuggestion]
    let transcripts: [(minutesAgo: Int, durationMs: Int?, bytes: Int?, text: String)]
    let conversation: [(text: String, isOutgoing: Bool)]
    let draft: String

    static let current = Bundle.main.preferredLocalizations.first == "sv" ? swedish : english

    static let english = CaptureContent(
        languages: ["en", "es"],
        terms: ["Saoirse", "Joaquín", "Dr. Okonkwo", "Kubernetes", "Figma", "Bergström"],
        suggestions: [
            WordSuggestion(term: "Zephyrine", heard: ["zeffer een", "sapphire in"], count: 12),
            WordSuggestion(term: "Quillmere", heard: ["quill mirror"], count: 7),
            WordSuggestion(term: "Brannoch Labs", heard: ["brand knock labs", "bran oak labs", "Branagh Labs"], count: 4),
            WordSuggestion(term: "Tovaldsen", heard: ["to vault sen"], count: 3),
        ],
        transcripts: [
            (2, 5400, 68_420, "Running ten minutes late, save me a seat by the window."),
            (24, 6200, 79_104, "Remind Saoirse to send the Figma file before Thursday’s review."),
            (70, 5800, 74_880, "Pick up oat milk, basil, two lemons and something for dessert."),
            (190, nil, nil, "The Kubernetes upgrade went smoothly. Rolling out to production tomorrow morning."),
            (320, nil, nil, "Happy birthday, Joaquín! Hope you get some sun this weekend."),
            (1500, nil, nil, "Notes from the call with Dr. Okonkwo: start the new routine on Monday and check in after two weeks."),
        ],
        conversation: [
            ("How was the flight?", false),
            ("Long, but I slept most of the way.", true),
            ("Are we still on for dinner tonight?", false),
            ("Yes! Table for two at 7.", true),
            ("Perfect. What’s the address again?", false),
        ],
        draft: "It’s the little place on Elm Street, right next to the bakery."
    )

    static let swedish = CaptureContent(
        languages: ["sv", "en"],
        terms: ["Saoirse", "Joaquín", "Dr. Okonkwo", "Kubernetes", "Figma", "Bergström"],
        suggestions: [
            WordSuggestion(term: "Zephyrine", heard: ["seffe rin", "safir in"], count: 12),
            WordSuggestion(term: "Quillmere", heard: ["kvill mer"], count: 7),
            WordSuggestion(term: "Brannoch Labs", heard: ["brannock labb", "brand och labb", "bra nock labs"], count: 4),
            WordSuggestion(term: "Tovaldsen", heard: ["två valsen"], count: 3),
        ],
        transcripts: [
            (2, 5400, 68_420, "Jag är tio minuter sen, spara en plats vid fönstret åt mig."),
            (24, 6200, 79_104, "Påminn Saoirse om att skicka Figma-filen före granskningen på torsdag."),
            (70, 5800, 74_880, "Köp havremjölk, basilika, två citroner och något till efterrätt."),
            (190, nil, nil, "Kubernetes-uppgraderingen gick smidigt. Vi rullar ut i produktion i morgon bitti."),
            (320, nil, nil, "Grattis på födelsedagen, Joaquín! Hoppas du får lite sol i helgen."),
            (1500, nil, nil, "Anteckningar från samtalet med Dr. Okonkwo: börja med den nya rutinen på måndag och stäm av om två veckor."),
        ],
        conversation: [
            ("Hur var flyget?", false),
            ("Långt, men jag sov nästan hela vägen.", true),
            ("Blir det middag i kväll?", false),
            ("Ja! Bord för två klockan sju.", true),
            ("Perfekt. Vad var adressen nu igen?", false),
        ],
        draft: "Det är det lilla stället på Storgatan, precis bredvid bageriet."
    )
}

private enum CaptureFixture {
    static func seed(_ coordinator: DictationCoordinator) throws {
        let content = CaptureContent.current
        coordinator.access.preview("available")
        coordinator.settings.languages = Array(content.languages.prefix(1))
        for language in content.languages.dropFirst() {
            coordinator.settings.addSpokenLanguage(language)
        }
        for term in content.terms {
            coordinator.dataStore.addVocabularyTerm(term)
        }
        let context = coordinator.dataStore.container.mainContext
        for transcript in content.transcripts.reversed() {
            let createdAt = Date.now - Double(transcript.minutesAgo * 60)
            var recordingID: UUID?
            if let durationMs = transcript.durationMs, let bytes = transcript.bytes {
                let id = UUID()
                let info = AudioRecordingInfo(
                    id: id,
                    createdAt: createdAt,
                    providerRawValue: TranscriptionProviderType.dictation.rawValue,
                    providerDisplayName: TranscriptionProviderType.dictationDisplayName,
                    deviceName: "iPhone",
                    source: "ios/keyboard",
                    durationMilliseconds: durationMs,
                    byteCount: bytes,
                    sha256: String(repeating: "a", count: 64),
                    fileType: .caf
                )
                context.insert(try AudioRecording(info: info, uploaded: true))
                recordingID = id
            }
            try coordinator.dataStore.record(
                text: transcript.text,
                audioRecordingID: recordingID,
                createdAt: createdAt
            )
        }
        try context.save()
        let newest = FetchDescriptor<HistoryEntry>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        if let entry = try context.fetch(newest).first {
            coordinator.copy(entry)
        }
    }

    static func configure(_ coordinator: DictationCoordinator, for screen: CaptureScreen) throws {
        try showUntranscribedRecording(screen == .transcriptsUntranscribed, in: coordinator)
        let suggests = screen == .dictionarySuggestions || screen == .dictionarySuggestionsLarge
        try coordinator.dataStore.wordSuggestions.replace(with: suggests ? CaptureContent.current.suggestions : [])
        coordinator.transcriptsPath = []
        coordinator.selectedTab = switch screen {
        case .dictionary, .dictionarySuggestions, .dictionarySuggestionsLarge: .dictionary
        case .search: .search
        default: .transcripts
        }
        coordinator.presentedSheet = switch screen {
        case .dictating: .dictation
        case .account: .account
        default: nil
        }
        switch screen {
        case .transcriptsRecording, .dictating:
            coordinator.access.preview("low")
            coordinator.setCapturePhase(.recording)
        default:
            coordinator.access.preview("available")
            coordinator.setCapturePhase(.idle)
        }
    }

    private static let untranscribedRecordingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!

    private static func showUntranscribedRecording(_ shows: Bool, in coordinator: DictationCoordinator) throws {
        let context = coordinator.dataStore.container.mainContext
        let id = untranscribedRecordingID
        if let recording = try context.fetch(FetchDescriptor<AudioRecording>(predicate: #Predicate { $0.id == id })).first {
            recording.isHidden = !shows
        } else if shows {
            let info = AudioRecordingInfo(
                id: id, createdAt: .now - 10 * 60,
                providerRawValue: TranscriptionProviderType.dictation.rawValue,
                providerDisplayName: TranscriptionProviderType.dictationDisplayName,
                deviceName: "iPhone", source: "ios/keyboard", durationMilliseconds: 4_200, byteCount: 52_000,
                sha256: String(repeating: "b", count: 64), fileType: .caf
            )
            context.insert(try AudioRecording(info: info, uploaded: true))
        }
        try context.save()
    }

    static func transcriptWithAudio(in coordinator: DictationCoordinator) throws -> UUID {
        let newest = FetchDescriptor<HistoryEntry>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        guard let entry = try coordinator.dataStore.container.mainContext.fetch(newest).dropFirst().first(where: { $0.audioRecordingID != nil }) else {
            throw CaptureError("the fixture has no transcript with audio")
        }
        return entry.id
    }
}

private struct KeyboardScene: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var bridge: KeyboardBridgeClient

    init(scenario: KeyboardPreviewScenario) {
        let client = KeyboardBridgeClient(sharedDefaults: nil)
        client.applyPreviewSnapshot(scenario.snapshot)
        _bridge = State(initialValue: client)
    }

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader()
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                ForEach(Array(CaptureContent.current.conversation.enumerated()), id: \.offset) { _, message in
                    Bubble(text: message.text, isOutgoing: message.isOutgoing)
                }
            }
            .padding(.horizontal, 12)
            ComposeField(text: CaptureContent.current.draft)
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 8)
            keyboard
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var dockBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.17, green: 0.17, blue: 0.18)
            : Color(red: 0.82, green: 0.84, blue: 0.86)
    }

    private var dockForeground: Color {
        colorScheme == .dark
            ? Color(white: 0.72)
            : Color(white: 0.32)
    }

    private var keyboard: some View {
        VStack(spacing: 0) {
            KeyboardRootView(bridge: bridge, actions: KeyboardActions(
                insert: { _ in },
                deleteBackward: {},
                nextKeyboard: {},
                dismissKeyboard: {},
                playKeyFeedback: { _ in },
                playControlFeedback: { _ in },
                setDictationTextureActive: { _ in },
                playDictationStartFeedback: {},
                playDictationStopFeedback: {},
                prepareForStartSessionLaunch: { nil },
                insertHeldResult: {}
            ))
            .frame(height: 256)
            HStack {
                Image(systemName: "globe")
                Spacer()
                Image(systemName: "mic")
            }
            .font(.system(size: 24))
            .foregroundStyle(dockForeground)
            .padding(.horizontal, 30)
            .frame(height: 30)
            .padding(.bottom, 4)
        }
        .padding(.top, 6)
        .background(dockBackground, ignoresSafeAreaEdges: .bottom)
    }
}

private struct ConversationHeader: View {
    var body: some View {
        HStack(alignment: .top) {
            glassCircle("chevron.left")
            Spacer()
            VStack(spacing: 6) {
                Text("A")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.52)], startPoint: .top, endPoint: .bottom), in: .circle)
                Text("Alex")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(uiColor: .secondarySystemBackground), in: .capsule)
            }
            Spacer()
            glassCircle("video")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func glassCircle(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 44, height: 44)
            .background(Color(uiColor: .secondarySystemBackground), in: .circle)
    }
}

private struct Bubble: View {
    let text: String
    let isOutgoing: Bool

    var body: some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(isOutgoing ? .white : .primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(isOutgoing ? Color.blue : Color(uiColor: .systemGray5), in: .rect(cornerRadius: 19))
            .frame(maxWidth: 290, alignment: isOutgoing ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
    }
}

private struct ComposeField: View {
    let text: String

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 38, height: 38)
                .background(Color(uiColor: .secondarySystemBackground), in: .circle)
            Text("\(text)\(Text("|").foregroundStyle(.blue))")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .overlay(RoundedRectangle(cornerRadius: 19).stroke(Color(uiColor: .systemGray4)))
        }
    }
}

nonisolated private struct CaptureError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
#endif
