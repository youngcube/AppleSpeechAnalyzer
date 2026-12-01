import AppKit
import UniformTypeIdentifiers

@MainActor
final class MainViewController: NSViewController, NSUserInterfaceValidations {
    private let analyzer = SpeechRecognitionService()
    private var selectedFileURL: URL?
    private var latestResult: AnalysisResult?
    private var analysisTask: Task<Void, Never>?
    private var localeTask: Task<Void, Never>?
    private var activeRecognitionID: UUID?
    private let engines = RecognitionEngine.allCases
    private var locales: [Locale] = []
    private var isCancelling = false
    private var partialTranscript = ""

    private let filePathField: NSTextField = {
        let field = NSTextField(labelWithString: "尚未选择文件")
        field.isSelectable = true
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }()
    private let chooseButton = NSButton(title: "选择文件…", target: nil, action: nil)
    private let enginePopup = NSPopUpButton()
    private let languagePopup = NSPopUpButton()
    private let formatPopup = NSPopUpButton()
    private let recognizeButton = NSButton(title: "开始识别", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消识别", target: nil, action: nil)
    private let exportButton = NSButton(title: "导出…", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "正在加载支持的语言…")
    private let resultSummary = NSTextField(labelWithString: "等待识别")
    private let progressIndicator = NSProgressIndicator()
    private let resultTextView: NSTextView = {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 16, height: 14)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("识别结果")
        return textView
    }()

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 800))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildInterface()
        chooseButton.target = self
        chooseButton.action = #selector(selectFile(_:))
        recognizeButton.target = self
        recognizeButton.action = #selector(startRecognition(_:))
        recognizeButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelRecognition(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        exportButton.target = self
        exportButton.action = #selector(exportResult(_:))
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged(_:))
        enginePopup.addItems(withTitles: engines.map(\.displayName))
        if let savedRaw = UserDefaults.standard.string(forKey: "recognitionEngine"),
           let savedEngine = RecognitionEngine(rawValue: savedRaw),
           let index = engines.firstIndex(of: savedEngine) {
            enginePopup.selectItem(at: index)
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))
        languagePopup.addItem(withTitle: "正在加载…")
        formatPopup.addItems(withTitles: ["SRT 字幕（.srt）", "纯文本 · 每行一条（.txt）"])
        updateControls()
        loadLanguages()
    }

    deinit {
        analysisTask?.cancel()
        localeTask?.cancel()
    }

    private func buildInterface() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 20
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)

        let header = NSStackView()
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 5
        let title = NSTextField(labelWithString: "语音转文字")
        title.font = .systemFont(ofSize: 25, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "选择音频或视频文件，识别语音并导出字幕或逐行文本。")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        header.addArrangedSubview(title)
        header.addArrangedSubview(subtitle)
        root.addArrangedSubview(header)

        let fileRow = makeRow(title: "识别文件", controls: [filePathField, chooseButton])
        let engineRow = makeRow(title: "识别引擎", controls: [NSView(), enginePopup])
        let languageRow = makeRow(title: "识别语言", controls: [NSView(), languagePopup])
        let settings = makeSection(title: "识别设置", rows: [fileRow, engineRow, languageRow])
        root.addArrangedSubview(settings)
        settings.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        languagePopup.widthAnchor.constraint(equalToConstant: 280).isActive = true
        enginePopup.widthAnchor.constraint(equalTo: languagePopup.widthAnchor).isActive = true
        enginePopup.setAccessibilityLabel("识别引擎")
        languagePopup.setAccessibilityLabel("识别语言")
        filePathField.setAccessibilityLabel("识别文件路径")
        chooseButton.setContentHuggingPriority(.required, for: .horizontal)

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [progressIndicator, statusLabel, NSView(), cancelButton, recognizeButton])
        actions.spacing = 10
        actions.alignment = .centerY
        root.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        recognizeButton.bezelStyle = .rounded
        recognizeButton.bezelColor = .controlAccentColor
        recognizeButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        actions.setVisibilityPriority(.notVisible, for: cancelButton)

        let resultSection = NSStackView()
        resultSection.orientation = .vertical
        resultSection.alignment = .leading
        resultSection.spacing = 10
        let resultHeading = NSTextField(labelWithString: "识别结果")
        resultHeading.font = .systemFont(ofSize: 14, weight: .semibold)
        resultSummary.font = .systemFont(ofSize: 12)
        resultSummary.textColor = .secondaryLabelColor
        let resultHeader = NSStackView(views: [resultHeading, NSView(), resultSummary])
        resultSection.addArrangedSubview(resultHeader)
        resultHeader.widthAnchor.constraint(equalTo: resultSection.widthAnchor).isActive = true

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 10
        scrollView.layer?.masksToBounds = true
        scrollView.documentView = resultTextView
        resultSection.addArrangedSubview(scrollView)
        root.addArrangedSubview(resultSection)
        NSLayoutConstraint.activate([
            resultSection.widthAnchor.constraint(equalTo: root.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: resultSection.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 200)
        ])
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        resultSection.setContentHuggingPriority(.defaultLow, for: .vertical)

        let exportRow = makeRow(title: "文件格式", controls: [NSView(), formatPopup])
        let exportSection = makeSection(title: "导出设置", rows: [exportRow])
        root.addArrangedSubview(exportSection)
        exportSection.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        formatPopup.widthAnchor.constraint(equalTo: languagePopup.widthAnchor).isActive = true
        formatPopup.setAccessibilityLabel("导出格式")

        let hint = NSTextField(labelWithString: "SRT 包含时间戳；纯文本每行一条，不含时间戳。")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        exportButton.bezelStyle = .rounded
        exportButton.controlSize = .large
        let footer = NSStackView(views: [hint, NSView(), exportButton])
        footer.spacing = 12
        footer.alignment = .centerY
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        exportButton.setContentHuggingPriority(.required, for: .horizontal)

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28),
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -24)
        ])
    }

    private func makeSection(title: String, rows: [NSView]) -> NSStackView {
        let section = NSStackView()
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 10
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        section.addArrangedSubview(label)

        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 1
        box.borderColor = .separatorColor.withAlphaComponent(0.4)
        box.fillColor = .controlBackgroundColor
        box.cornerRadius = 10
        box.contentViewMargins = .zero
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(stack)
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                stack.addArrangedSubview(separator)
                separator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
                stack.setCustomSpacing(0, after: separator)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        section.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        if let content = box.contentView {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        return section
    }

    private func makeRow(title: String, controls: [NSView]) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let row = NSStackView(views: [label] + controls)
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return row
    }

    private var selectedEngine: RecognitionEngine {
        let index = enginePopup.indexOfSelectedItem
        return engines.indices.contains(index) ? engines[index] : .dictation
    }

    private func loadLanguages() {
        localeTask?.cancel()
        let engine = selectedEngine
        locales = []
        languagePopup.removeAllItems()
        languagePopup.addItem(withTitle: "正在加载…")
        if analysisTask == nil {
            statusLabel.stringValue = "正在加载支持的语言…"
        }
        updateControls()
        localeTask = Task { [weak self] in
            let supported = await SpeechRecognitionService.supportedLocales(for: engine)
            guard !Task.isCancelled, let self else { return }
            locales = supported.sorted { self.languageTitle($0).localizedStandardCompare(self.languageTitle($1)) == .orderedAscending }
            languagePopup.removeAllItems()
            if locales.isEmpty {
                languagePopup.addItem(withTitle: "无可用语言")
            } else {
                languagePopup.addItems(withTitles: locales.map(languageTitle))
                let preferred = Locale(identifier: UserDefaults.standard.string(forKey: "recognitionLocale") ?? "zh-CN")
                if let index = locales.firstIndex(where: { $0.language.languageCode == preferred.language.languageCode && $0.region == preferred.region })
                    ?? locales.firstIndex(where: { $0.language.languageCode == preferred.language.languageCode }) {
                    languagePopup.selectItem(at: index)
                }
            }
            if analysisTask == nil {
                if locales.isEmpty {
                    statusLabel.stringValue = "当前引擎在这台 Mac 暂无可用的识别语言"
                } else {
                    statusLabel.stringValue = selectedFileURL == nil ? "请选择要识别的文件" : "已选择文件，可以开始识别"
                }
            }
            updateControls()
            localeTask = nil
        }
    }

    private func languageTitle(_ locale: Locale) -> String {
        let identifier = locale.identifier(.bcp47)
        let name = Locale(identifier: "zh-Hans").localizedString(forIdentifier: identifier) ?? identifier
        return "\(name)（\(identifier)）"
    }

    @objc private func engineChanged(_ sender: Any?) {
        UserDefaults.standard.set(selectedEngine.rawValue, forKey: "recognitionEngine")
        loadLanguages()
    }

    @objc private func languageChanged(_ sender: Any?) {
        guard locales.indices.contains(languagePopup.indexOfSelectedItem) else { return }
        UserDefaults.standard.set(locales[languagePopup.indexOfSelectedItem].identifier, forKey: "recognitionLocale")
    }

    @objc func selectFile(_ sender: Any?) {
        guard analysisTask == nil, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要识别的文件"
        panel.message = "选择音频或含有音轨的视频文件（如 MP4、MOV）。"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio, .movie]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.selectedFileURL = url
            self.filePathField.stringValue = url.lastPathComponent
            self.filePathField.toolTip = url.path
            self.filePathField.textColor = .labelColor
            self.latestResult = nil
            self.resultTextView.string = ""
            self.resultSummary.stringValue = "等待识别"
            self.statusLabel.stringValue = "已选择文件，可以开始识别"
            self.updateControls()
        }
    }

    @objc private func startRecognition(_ sender: Any?) {
        guard analysisTask == nil, let url = selectedFileURL,
              locales.indices.contains(languagePopup.indexOfSelectedItem) else { return }
        let engine = selectedEngine
        let locale = locales[languagePopup.indexOfSelectedItem].identifier
        let runID = UUID()
        activeRecognitionID = runID
        latestResult = nil
        partialTranscript = ""
        resultTextView.string = ""
        resultSummary.stringValue = "识别中…"
        statusLabel.stringValue = "正在准备识别…"
        analysisTask = Task { [weak self] in
            guard let self else { return }
            defer {
                analysisTask = nil
                activeRecognitionID = nil
                isCancelling = false
                updateControls()
            }
            do {
                let result = try await analyzer.analyze(
                    audioURL: url,
                    requestedLocaleIdentifier: locale,
                    engine: engine
                ) { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.receive(event, runID: runID)
                    }
                }
                try Task.checkCancellation()
                latestResult = result
                resultTextView.string = try TranscriptExporter.content(result, format: .plainText)
                let count = TranscriptExporter.cues(for: result).count
                resultSummary.stringValue = "\(count) 条 · \(result.locale) · \(engine.shortDisplayName)"
                statusLabel.stringValue = "识别完成，可以导出结果"
            } catch {
                if Task.isCancelled || error is CancellationError {
                    statusLabel.stringValue = "已取消识别"
                    resultSummary.stringValue = "已取消 · 结果不完整"
                } else {
                    statusLabel.stringValue = "识别失败，请检查文件和语言后重试"
                    resultSummary.stringValue = "识别失败"
                    showError(title: "识别失败", message: error.localizedDescription)
                }
            }
        }
        updateControls()
    }

    private func receive(_ event: RecognitionEvent, runID: UUID) {
        guard activeRecognitionID == runID, !isCancelling else { return }
        switch event {
        case .preparingAudio: statusLabel.stringValue = "正在读取文件中的音频…"
        case .downloadingAssets: statusLabel.stringValue = "首次使用该语言，正在下载识别资源…"
        case .recognizing: statusLabel.stringValue = "正在识别…"
        case let .fragment(text):
            TranscriptText.append(&partialTranscript, text)
            resultTextView.string = partialTranscript
        }
    }

    @objc func cancelRecognition(_ sender: Any?) {
        guard analysisTask != nil, !isCancelling else { return }
        isCancelling = true
        statusLabel.stringValue = "正在取消…"
        analysisTask?.cancel()
        updateControls()
    }

    @objc func exportResult(_ sender: Any?) {
        guard analysisTask == nil, let result = latestResult,
              let inputURL = selectedFileURL, let window = view.window else { return }
        let format: TranscriptFormat = formatPopup.indexOfSelectedItem == 0 ? .srt : .plainText
        let panel = NSSavePanel()
        panel.title = "导出识别结果"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = format == .srt ? [UTType(filenameExtension: "srt")!] : [.plainText]
        panel.nameFieldStringValue = inputURL.deletingPathExtension().lastPathComponent + "." + format.rawValue
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                try TranscriptExporter.write(result, to: url, format: format)
                self.statusLabel.stringValue = "已导出：\(url.lastPathComponent)"
            } catch {
                self.showError(title: "导出失败", message: error.localizedDescription)
            }
        }
    }

    private func updateControls() {
        let busy = analysisTask != nil
        chooseButton.isEnabled = !busy
        enginePopup.isEnabled = !busy
        languagePopup.isEnabled = !busy && !locales.isEmpty
        formatPopup.isEnabled = !busy
        recognizeButton.isEnabled = !busy && selectedFileURL != nil && !locales.isEmpty
        exportButton.isEnabled = !busy && latestResult != nil
        cancelButton.isEnabled = busy && !isCancelling
        if let stack = cancelButton.superview as? NSStackView {
            stack.setVisibilityPriority(busy ? .mustHold : .notVisible, for: cancelButton)
        }
        if busy { progressIndicator.startAnimation(nil) } else { progressIndicator.stopAnimation(nil) }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(selectFile(_:)): return analysisTask == nil
        case #selector(exportResult(_:)): return analysisTask == nil && latestResult != nil
        default: return true
        }
    }

    private func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        guard let window = view.window else { return }
        alert.beginSheetModal(for: window)
    }
}
