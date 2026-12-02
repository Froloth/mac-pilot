import AppKit
import UniformTypeIdentifiers

final class SimulatorPreparationWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                        NSTextFieldDelegate, NSSearchFieldDelegate, NSTabViewDelegate {
    typealias BackendFactory = SimulatorBackendFactory
    private enum Btn { case refresh, start, create, download, `import`, cancel, retry, empty, log }
    private enum Lbl { case runtimeCount, installedRuntime, empty, deviceCount, nameHint, selName, selState, selUsage, selRuntime, details, runtimeDetails, status }
    private struct OpResult {
        let inventory: SimulatorPreparationInventory, selected: String?, message: String
        init(_ inv: SimulatorPreparationInventory, selected: String? = nil, _ msg: String) { (inventory, self.selected, message) = (inv, selected, msg) }
    }
    private static let runtimePlaceholder = "런타임을 선택하면 식별자와 호환 정보를 표시합니다."

    private let runner: SimulatorPreparationRunner
    private let table = NSTableView(), runtimeTable = NSTableView(), tabs = NSTabView()
    private let search = NSSearchField(), name = NSTextField(), log = NSTextView(), progress = NSProgressIndicator()
    private let deviceFilter = PreparationPopupButton(), runtime = PreparationPopupButton(), deviceType = PreparationPopupButton(), platform = PreparationPopupButton()
    private var buttons: [Btn: NSButton] = [:], labels: [Lbl: NSTextField] = [:]
    private var window: NSWindow?, deviceScroll: NSScrollView?, logScroll: NSScrollView?, emptyGroup: NSStackView?
    private(set) var inventory = SimulatorPreparationInventory.empty
    private var visibleDevices: [PreparedSimulatorDevice] = [], operation: SimulatorPreparationTask?, selectedID: String?, generation = 0
    private var loaded = false, updatingTable = false, choosingInstallation = false, automaticRefresh = false

    init(backendFactory: @escaping BackendFactory, claims: @escaping () -> [String: String], openLCD: @escaping SimulatorOpenLCD) {
        self.runner = SimulatorPreparationRunner(backendFactory: backendFactory, claims: claims, openLCD: openLCD); super.init()
    }
    var isVisible: Bool { window?.isVisible == true }
    private func btn(_ id: Btn) -> NSButton { buttons[id]! }
    private func lbl(_ id: Lbl) -> NSTextField { labels[id]! }
    private var currentFilter: SimulatorPreparationFilter { SimulatorPreparationFilter(rawValue: deviceFilter.indexOfSelectedItem) ?? .all }
    private var chosenRuntime: String { runtime.selectedItem?.representedObject as? String ?? "" }

    func show() {
        precondition(Thread.isMainThread)
        if window == nil { build() }
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        if operation == nil { refresh() }
    }
    func boardChanged() {
        guard isVisible, operation == nil, !choosingInstallation, tabs.selectedTabViewItem?.identifier as? String == "devices",
              !(window?.firstResponder is NSTextView) else { return }
        refresh(silent: true)
    }

    private func build() {
        let h = max(540, min(700, (NSScreen.main?.visibleFrame.height ?? 900) - 100))
        let w = PreparationManagerWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: h),
                                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "시뮬레이터 관리 (mac-cu)"; w.isReleasedWhenClosed = false; w.delegate = self
        w.autorecalculatesKeyViewLoop = false; w.minSize = NSSize(width: 700, height: 480)
        func heading(_ text: String, size: CGFloat = 13) -> NSTextField { let f = NSTextField(labelWithString: text); f.font = .boldSystemFont(ofSize: size); return f }
        func stack(_ views: [NSView], axis: NSUserInterfaceLayoutOrientation = .vertical, spacing: CGFloat = 8,
                   align: NSLayoutConstraint.Attribute? = nil, fill: Bool = false) -> NSStackView {
            let s = NSStackView(views: views); s.orientation = axis; s.spacing = spacing
            if axis == .vertical { s.alignment = align ?? .leading } else if let align { s.alignment = align }
            if fill { views.forEach { $0.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true } }
            return s
        }
        func pin(_ child: NSView, to parent: NSView, inset: CGFloat = 0) {
            child.translatesAutoresizingMaskIntoConstraints = false; parent.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
                child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
                child.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
                child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
            ])
        }
        func scroll(_ doc: NSView, height: CGFloat? = nil, horiz: Bool = false, border: NSBorderType = .bezelBorder) -> NSScrollView {
            let s = NSScrollView(); s.documentView = doc; s.hasVerticalScroller = true; s.hasHorizontalScroller = horiz; s.borderType = border
            if let height { s.heightAnchor.constraint(equalToConstant: height).isActive = true }
            return s
        }
        func page(_ views: [NSView]) -> NSScrollView {
            let doc = SimulatorPreparationDocumentView(); doc.translatesAutoresizingMaskIntoConstraints = false
            pin(stack(views, spacing: 14, fill: true), to: doc, inset: 16)
            let s = scroll(doc, border: .noBorder); s.autohidesScrollers = true
            doc.widthAnchor.constraint(equalTo: s.contentView.widthAnchor).isActive = true; return s
        }
        func card(_ views: [NSView]) -> NSBox {
            let b = NSBox(); b.boxType = .custom; b.borderWidth = 1; b.cornerRadius = 10
            b.borderColor = .separatorColor; b.contentViewMargins = NSSize(width: 16, height: 16)
            pin(stack(views, spacing: 12, fill: true), to: b.contentView!); return b
        }
        func tableScroll(_ t: NSTableView, _ cols: [(String, String, CGFloat)], rowHeight: CGFloat, height: CGFloat, fontSize: CGFloat?, a11y: String) -> NSScrollView {
            for (id, title, width) in cols {
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); col.title = title; col.width = width
                if let cell = col.dataCell as? NSTextFieldCell { cell.wraps = true; cell.usesSingleLineMode = false; if let fontSize { cell.font = .systemFont(ofSize: fontSize) } }
                t.addTableColumn(col)
            }
            t.delegate = self; t.dataSource = self; t.rowHeight = rowHeight; t.setAccessibilityLabel(a11y)
            return scroll(t, height: height, horiz: true)
        }
        func chain(_ views: [NSView]) {
            for i in 0..<(views.count - 1) {
                views[i].nextKeyView = views[i + 1]
                if let p = views[i] as? PreparationPopupButton { p.tabPrevious = i > 0 ? views[i - 1] : nil; p.tabNext = views[i + 1] }
            }
        }
        for (id, title, action) in [
            (Btn.refresh, "새로고침", #selector(refreshClicked)), (.start, "실행 및 LCD 열기", #selector(startClicked)),
            (.create, "기기 생성", #selector(createClicked)), (.download, "런타임 다운로드…", #selector(downloadClicked)),
            (.import, "DMG 가져오기…", #selector(importClicked)), (.cancel, "작업 취소", #selector(cancelClicked)),
            (.retry, "목록 다시 읽기", #selector(refreshClicked)), (.empty, "목록 다시 읽기", #selector(emptyActionClicked)),
        ] { buttons[id] = NSButton(title: title, target: self, action: action) }
        buttons[.log] = NSButton(checkboxWithTitle: "상세 로그", target: self, action: #selector(toggleLog))
        btn(.retry).isHidden = true
        for id in [Btn.start, .create] { btn(id).controlSize = .large; btn(id).bezelStyle = .rounded }
        labels[.runtimeCount] = NSTextField(labelWithString: "목록 확인 전"); labels[.deviceCount] = NSTextField(labelWithString: "")
        for (id, text, size, weight, a11y) in [
            (Lbl.installedRuntime, Self.runtimePlaceholder, 12.0, NSFont.Weight.regular, nil), (.empty, "기기 목록 확인 전입니다.", 13, .regular, "기기 목록 상태"),
            (.nameHint, "", 12, .regular, "기기 이름 안내"), (.selName, "기기를 선택하세요", 19, .bold, "선택한 기기 이름"),
            (.selState, "", 13, .semibold, "선택한 기기 상태"), (.selUsage, "", 13, .regular, "선택한 기기 사용 기록"),
            (.selRuntime, "", 13, .regular, "선택한 기기 OS"), (.details, "기기를 선택하세요.", 10.5, .regular, "선택한 기기 식별자"),
            (.runtimeDetails, "", 12, .regular, nil), (.status, "Xcode 목록을 읽기 전입니다.", 12, .regular, "시뮬레이터 준비 상태"),
        ] {
            let f = NSTextField(wrappingLabelWithString: text)
            f.font = id == .details ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
            if let a11y { f.setAccessibilityLabel(a11y) }
            labels[id] = f
        }
        lbl(.details).textColor = .secondaryLabelColor
        progress.style = .spinning; progress.controlSize = .small; progress.isDisplayedWhenStopped = false
        search.placeholderString = "기기 이름, UDID, OS 검색"; search.setAccessibilityLabel("시뮬레이터 기기 검색")
        search.delegate = self; search.target = self; search.action = #selector(filterChanged)
        search.sendsSearchStringImmediately = true; search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for (popup, items, action, a11y) in [
            (deviceFilter, SimulatorPreparationFilter.allCases.map(\.title), #selector(filterChanged) as Selector?, "시뮬레이터 상태 필터"),
            (runtime, [], #selector(runtimeChanged) as Selector?, "새 기기 런타임"), (deviceType, [], nil, "새 기기 유형"),
            (platform, SimulatorPreparationInventory.supportedPlatforms, nil, "다운로드 플랫폼"),
        ] {
            if !items.isEmpty { popup.addItems(withTitles: items) }
            if let action { popup.target = self; popup.action = action }
            popup.setAccessibilityLabel(a11y)
        }
        name.placeholderString = "새 기기 이름"; name.setAccessibilityLabel("새 기기 이름"); name.delegate = self
        log.isEditable = false; log.isSelectable = true; log.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        log.textContainerInset = NSSize(width: 8, height: 8); log.autoresizingMask = [.width]
        log.textContainer?.widthTracksTextView = true; log.setAccessibilityLabel("시뮬레이터 준비 로그")
        let dScroll = tableScroll(table, [("device", "기기", 180), ("runtime", "OS", 100), ("state", "상태 · 사용 기록", 160)], rowHeight: 42, height: 250, fontSize: 11, a11y: "설치된 시뮬레이터 기기")
        let lScroll = scroll(log, height: 90); lScroll.isHidden = true
        let emptyStack = stack([lbl(.empty), btn(.empty)], spacing: 12)
        (deviceScroll, logScroll, emptyGroup) = (dScroll, lScroll, emptyStack)
        let selectedCard = card([heading("선택한 기기"), lbl(.selName), lbl(.selState), heading("사용 기록"), lbl(.selUsage), heading("런타임"), lbl(.selRuntime), lbl(.details), btn(.start)])
        selectedCard.widthAnchor.constraint(equalToConstant: 270).isActive = true
        let deviceList = stack([dScroll, emptyStack], fill: true); deviceList.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let devicesRow = stack([deviceList, selectedCard], axis: .horizontal, spacing: 16, align: .top); devicesRow.distribution = .fill
        deviceList.widthAnchor.constraint(equalTo: devicesRow.widthAnchor, constant: -286).isActive = true
        let devicePage = page([stack([search, deviceFilter, lbl(.deviceCount)], axis: .horizontal), devicesRow])
        let creationPage = page([card([heading("새 기기"), heading("기기 이름"), name, lbl(.nameHint), heading("OS 런타임"), runtime,
            heading("기기 모델"), deviceType, lbl(.runtimeDetails), btn(.create), NSButton(title: "런타임 관리", target: self, action: #selector(showRuntimeTab))])])
        let note = NSTextField(wrappingLabelWithString: "런타임은 시뮬레이터 OS입니다. 다운로드는 수 GB와 여유 공간이 필요할 수 있습니다.")
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        let help = NSButton(title: "Xcode 설치 안내", target: self, action: #selector(xcodeHelp))
        let rtScroll = tableScroll(runtimeTable, [("name", "런타임 · 빌드", 240), ("availability", "상태", 100), ("support", "호환 기기", 170)], rowHeight: 44, height: 180, fontSize: nil, a11y: "설치된 시뮬레이터 런타임")
        let runtimePage = page([card([heading("설치된 런타임"), lbl(.runtimeCount), rtScroll, lbl(.installedRuntime)]),
                                card([heading("런타임 추가"), stack([platform, btn(.download), btn(.import)], axis: .horizontal), note, help])])
        tabs.delegate = self; tabs.setAccessibilityLabel("시뮬레이터 관리 작업")
        for (id, title, view) in [("devices", "기기", devicePage), ("create", "새 기기", creationPage), ("runtimes", "런타임", runtimePage)] {
            let item = NSTabViewItem(identifier: id); item.label = title; item.view = view; tabs.addTabViewItem(item)
        }
        w.switchTask = { [weak self] prev in
            guard let self, let sel = self.tabs.selectedTabViewItem else { return }
            let n = self.tabs.numberOfTabViewItems
            self.tabs.selectTabViewItem(at: (self.tabs.indexOfTabViewItem(sel) + (prev ? n - 1 : 1)) % n)
        }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = stack([heading("시뮬레이터", size: 20), spacer, btn(.refresh)], axis: .horizontal)
        let footer = stack([stack([progress, btn(.cancel), btn(.retry), btn(.log)], axis: .horizontal), lbl(.status), lScroll])
        [lbl(.status), lScroll].forEach { $0.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true }
        pin(stack([header, tabs, footer], spacing: 14, fill: true), to: w.contentView!, inset: 18)
        tabs.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true; tabs.setContentHuggingPriority(.defaultLow, for: .vertical)
        w.initialFirstResponder = search
        chain([search, deviceFilter, table, btn(.start), btn(.refresh), tabs])
        chain([name, runtime, deviceType, btn(.create), tabs])
        chain([runtimeTable, platform, btn(.download), btn(.import), help, tabs])
        w.center(); window = w; updateControls()
    }

    private func selectRow(_ t: NSTableView, index: Int?) {
        if let index { t.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) } else { t.deselectAll(nil) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { tableView === runtimeTable ? inventory.runtimes.count : visibleDevices.count }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        if tableView === runtimeTable {
            guard inventory.runtimes.indices.contains(row) else { return nil }
            let rt = inventory.runtimes[row]
            return switch tableColumn?.identifier.rawValue {
            case "name": "\(rt.name)\n\(rt.build)"
            case "availability": rt.available ? "✓ 사용 가능" : "! 사용 불가"
            default: {
                if let s = rt.supportedTypes { return s.count == 1 ? (inventory.types.first { $0.id == s.first }?.name ?? s.first) : "\(s.count)개 기기" }
                let types = inventory.compatibleTypes(for: rt.id)
                return types.count == 1 ? types[0].name : (types.isEmpty ? "정보 없음" : "\(types.count)개 기기")
            }()
            }
        }
        guard visibleDevices.indices.contains(row) else { return nil }
        let dev = visibleDevices[row]
        return switch tableColumn?.identifier.rawValue {
        case "device": dev.name
        case "runtime": inventory.runtimes.first { $0.id == dev.runtimeID }?.name ?? dev.runtimeID
        default: "\(dev.stateTitle)\(dev.available ? "" : " · 사용 불가")\n\(runner.claims()[dev.id].map { "사용: \($0)" } ?? "사용 기록 없음")"
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === runtimeTable {
            let r = runtimeTable.selectedRow
            lbl(.installedRuntime).stringValue = inventory.runtimes.indices.contains(r) ? inventory.runtimes[r].title : Self.runtimePlaceholder; return
        }
        guard !updatingTable else { return }
        selectedID = visibleDevices.indices.contains(table.selectedRow) ? visibleDevices[table.selectedRow].id : nil; updateControls()
    }

    @objc private func emptyActionClicked() {
        if !loaded { refresh() } else if inventory.devices.isEmpty { tabs.selectTabViewItem(at: 1) }
        else { search.stringValue = ""; deviceFilter.selectItem(at: 0); filterChanged(); window?.makeFirstResponder(search) }
    }
    @objc private func showRuntimeTab() { tabs.selectTabViewItem(at: 2) }
    @objc private func toggleLog() { logScroll?.isHidden = btn(.log).state != .on }
    @objc private func filterChanged() { rebuildDevices(); updateControls() }
    @objc private func refreshClicked() { refresh() }
    @objc private func xcodeHelp() { NSWorkspace.shared.open(URL(string: "https://developer.apple.com/xcode/")!) }
    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        let targets: [String: NSView] = ["devices": search, "create": name, "runtimes": runtimeTable]
        guard let id = tabViewItem?.identifier as? String, let view = targets[id] else { return }
        tabs.nextKeyView = view; window?.makeFirstResponder(view)
    }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === search { filterChanged() } else { updateControls() }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == NSSelectorFromString("insertTab:") {
            if control === name { runtime.nextKeyView = deviceType; deviceType.nextKeyView = btn(.create); return window?.makeFirstResponder(runtime) == true }
            if control === search { deviceFilter.nextKeyView = table; return window?.makeFirstResponder(deviceFilter) == true }
        }
        if commandSelector == NSSelectorFromString("insertBacktab:"), control === name || control === search { return window?.makeFirstResponder(tabs) == true }
        if commandSelector == NSSelectorFromString("insertNewline:"), control === name, btn(.create).isEnabled { btn(.create).performClick(nil); return true }
        return false
    }

    private func rebuildDevices() {
        visibleDevices = inventory.devices.filter { $0.matches(query: search.stringValue, filter: currentFilter) }
        lbl(.deviceCount).stringValue = loaded ? "\(visibleDevices.count) / \(inventory.devices.count)대" : "목록 확인 전"
        updatingTable = true; table.reloadData()
        let idx = visibleDevices.firstIndex { $0.id == selectedID }
        if idx == nil { selectedID = nil }
        selectRow(table, index: idx); updatingTable = false; updateEmptyState()
    }
    private func updateEmptyState() {
        deviceScroll?.isHidden = visibleDevices.isEmpty; emptyGroup?.isHidden = !visibleDevices.isEmpty
        guard let action = buttons[.empty] else { return }
        let (msg, title) = !loaded ? (operation == nil ? "기기 목록 확인 전입니다." : "기기 목록을 읽는 중…", "목록 다시 읽기")
            : inventory.devices.isEmpty ? ("아직 기기가 없습니다. 설치된 런타임으로 새 기기를 만드세요.", "새 기기 만들기")
            : ("검색 조건에 맞는 기기가 없습니다.", "검색 조건 초기화")
        lbl(.empty).stringValue = msg; action.title = title; action.isEnabled = operation == nil
    }
    private func repopulate(_ popup: NSPopUpButton, items: [(String, String)]) {
        let prev = popup.selectedItem?.representedObject as? String; popup.removeAllItems()
        for (title, id) in items { popup.addItem(withTitle: title); popup.lastItem?.representedObject = id }
        if let match = popup.itemArray.first(where: { $0.representedObject as? String == prev }) { popup.select(match) }
    }
    private func apply(_ inventory: SimulatorPreparationInventory, selected: String? = nil) {
        let prevRt = self.inventory.runtimes.indices.contains(runtimeTable.selectedRow) ? self.inventory.runtimes[runtimeTable.selectedRow].id : nil
        self.inventory = inventory; loaded = true; selectedID = selected ?? selectedID
        if let selected, let dev = inventory.devices.first(where: { $0.id == selected }), !dev.matches(query: search.stringValue, filter: currentFilter) {
            search.stringValue = ""; deviceFilter.selectItem(at: 0)
        }
        rebuildDevices(); runtimeTable.reloadData()
        let rtIdx = inventory.runtimes.firstIndex { $0.id == prevRt }
        selectRow(runtimeTable, index: rtIdx)
        if rtIdx == nil { lbl(.installedRuntime).stringValue = Self.runtimePlaceholder }
        lbl(.runtimeCount).stringValue = "\(inventory.runtimes.count)개 · 사용 가능 \(inventory.runtimes.filter(\.available).count)개"
        repopulate(runtime, items: inventory.runtimes.filter(\.available).map { ($0.title, $0.id) })
        runtimeChanged(); if selected != nil { tabs.selectTabViewItem(at: 0) }
    }
    @objc private func runtimeChanged() {
        repopulate(deviceType, items: inventory.compatibleTypes(for: chosenRuntime).map { ("\($0.name) · \($0.id)", $0.id) })
        lbl(.runtimeDetails).stringValue = chosenRuntime.isEmpty ? "사용 가능한 런타임이 없습니다. 런타임 관리에서 추가하세요."
            : deviceType.numberOfItems == 0 ? "이 Xcode에서 생성 가능한 기기 유형이 없습니다.\n\(chosenRuntime)" : "지원 기기 \(deviceType.numberOfItems)개 · \(chosenRuntime)"
        updateControls()
    }
    private func updateControls() {
        guard window != nil else { return }
        let idle = operation == nil, dev = inventory.devices.first { $0.id == selectedID }, owner = dev.flatMap { runner.claims()[$0.id] }
        let start = btn(.start), create = btn(.create), cancel = btn(.cancel)
        start.isEnabled = idle && dev?.canStart == true && owner == nil
        start.title = dev?.booted == true ? "LCD 열기" : dev?.state == "Booting" ? "부팅 대기 및 LCD 열기" : "실행 및 LCD 열기"
        lbl(.selName).stringValue = dev.map { "✓ \($0.name)" } ?? "기기를 선택하세요"
        lbl(.selState).stringValue = dev.map { "\($0.booted ? "●" : "○") \($0.stateTitle)\($0.available ? "" : " · 사용 불가")" } ?? ""
        lbl(.selState).textColor = dev?.available == false ? .systemRed : dev?.booted == true ? .systemGreen : .secondaryLabelColor
        lbl(.selUsage).stringValue = dev == nil ? "—" : owner.map { "사용: \($0)\n해당 세션과 확인한 뒤 실행하세요." } ?? "사용 기록 없음"
        lbl(.selUsage).textColor = owner == nil ? .labelColor : .systemOrange
        lbl(.selRuntime).stringValue = dev.flatMap { d in inventory.runtimes.first { $0.id == d.runtimeID }.map { "\($0.name) · \($0.build)" } } ?? (dev?.runtime ?? "—")
        lbl(.details).stringValue = dev.map { "UDID\n\($0.id)\n\n런타임 ID\n\($0.runtimeID)" } ?? "목록에서 대상을 선택하면 식별자를 표시합니다."
        cancel.isEnabled = !idle && !automaticRefresh; cancel.isHidden = idle || automaticRefresh
        let validName = (try? SimulatorPreparationBackend.deviceName(name.stringValue)) != nil
        create.isEnabled = idle && deviceType.selectedItem != nil && validName
        for b in [start, create] { b.bezelColor = b.isEnabled ? .controlAccentColor : nil; b.contentTintColor = b.isEnabled ? .selectedControlTextColor : nil }
        lbl(.nameHint).stringValue = validName ? "생성 후 목록에서 새 기기를 선택합니다. 실행은 별도로 누르세요." : "기기 이름은 1~80자로 입력하세요. 제어 문자와 첫 글자 -는 사용할 수 없습니다."
        lbl(.nameHint).textColor = validName || name.stringValue.isEmpty ? .secondaryLabelColor : .systemRed
        ([btn(.refresh), btn(.retry), btn(.download), btn(.import), runtime, deviceType, platform, name, table, search, deviceFilter] as [NSControl]).forEach { $0.isEnabled = idle }
        updateEmptyState()
    }

    private func run(_ title: String, operationName: String = "목록 확인", silent: Bool = false,
                     work: @escaping (SimulatorPreparationBackend, SimulatorPreparationTask) throws -> OpResult) {
        guard operation == nil else { return }
        let task = SimulatorPreparationTask(); operation = task; generation += 1; let token = generation; automaticRefresh = silent
        if !silent { lbl(.status).stringValue = title; log.string = ""; btn(.retry).isHidden = true; progress.startAnimation(nil) }
        updateControls()
        task.onOutput = { [weak self, weak task] out in DispatchQueue.main.async {
            guard let self, let task, self.generation == token, self.operation === task else { return }
            self.log.string = String((self.log.string + out).suffix(12_000)); self.log.scrollToEndOfDocument(nil)
        } }
        runner.runAsync(task: task, work: work) { [weak self] result in
            guard let self, self.generation == token, self.operation === task else { return }
            let prev = self.lbl(.status).stringValue; self.operation = nil; self.progress.stopAnimation(nil)
            if task.isCancelled {
                self.lbl(.status).stringValue = "작업이 취소되었습니다. 이미 준비한 항목은 유지합니다. 목록을 새로고침하세요."
                self.btn(.retry).isHidden = false; self.updateControls(); return
            }
            switch result {
            case .success(let v): self.apply(v.inventory, selected: v.selected); if !silent { self.lbl(.status).stringValue = v.message }
            case .failure(let err):
                let tail = self.inventory.devices.isEmpty ? "" : "\n목록은 마지막 확인값입니다. 새로고침으로 다시 확인하세요."
                self.lbl(.status).stringValue = "실패 · \(operationName)\n\(String(err.localizedDescription.prefix(180)))\(tail)"
                self.log.string += "\n" + err.localizedDescription; self.btn(.retry).isHidden = false
            }
            self.updateControls()
            if self.lbl(.status).stringValue != prev { NSAccessibility.post(element: self.lbl(.status), notification: .valueChanged) }
        }
    }
    private func refresh(silent: Bool = false) {
        run("Xcode의 시뮬레이터 목록을 읽는 중…", silent: silent) { b, _ in
            let inv = try b.inventory(); return OpResult(inv, "목록 확인 완료 · 기기 \(inv.devices.count)대 · 런타임 \(inv.runtimes.count)개")
        }
    }
    @objc private func startClicked() {
        guard let id = selectedID else { return }; let runner = self.runner
        run("선택한 기기의 실행 상태를 확인하는 중…", operationName: "기기 실행 및 LCD 열기") { b, t in
            OpResult(try runner.bootAndOpenLCD(id, task: t, backend: b), selected: id, "선택한 기기의 LCD 창을 열었습니다.")
        }
    }
    @objc private func createClicked() {
        let devName = name.stringValue, rt = chosenRuntime, type = deviceType.selectedItem?.representedObject as? String ?? ""
        run("기기를 생성하는 중…", operationName: "기기 생성") { b, _ in
            let (id, inv) = try b.create(name: devName, typeID: type, runtimeID: rt)
            return OpResult(inv, selected: id, "기기 생성 확인 완료. 선택한 기기를 실행하면 LCD가 열립니다.")
        }
    }
    private func withInstallModal(returningTo source: Btn, _ body: () -> Void) {
        guard operation == nil else { return }; choosingInstallation = true
        defer { choosingInstallation = false; window?.makeFirstResponder(operation == nil ? btn(source) : btn(.cancel)) }
        body()
    }
    @objc private func downloadClicked() {
        guard let target = platform.titleOfSelectedItem else { return }
        withInstallModal(returningTo: .download) {
            let alert = NSAlert(); alert.messageText = "\(target) 런타임을 다운로드하고 설치할까요?"
            alert.informativeText = "Xcode가 제공하는 런타임을 설치합니다. 수 GB의 다운로드와 여유 공간이 필요할 수 있습니다. Xcode의 라이선스·로그인·권한 요구 사항이 적용됩니다."
            alert.addButton(withTitle: "다운로드 및 설치"); alert.addButton(withTitle: "취소")
            alert.buttons[0].keyEquivalent = ""; alert.buttons[1].keyEquivalent = "\r"; alert.window.initialFirstResponder = alert.buttons[1]
            guard alert.runModal() == .alertFirstButtonReturn, isVisible else { return }
            run("\(target) 런타임 다운로드·설치 중…", operationName: "\(target) 런타임 설치") { b, _ in
                OpResult(try b.installRuntime(platform: target), "설치 명령 완료 · 사용 가능한 \(target) 런타임을 목록에서 확인했습니다.")
            }
        }
    }
    @objc private func importClicked() {
        withInstallModal(returningTo: .import) {
            let panel = NSOpenPanel(); panel.allowedContentTypes = [.diskImage]; panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false; panel.message = "Apple 시뮬레이터 런타임 DMG를 선택하세요."; panel.prompt = "가져오기 및 설치"
            guard panel.runModal() == .OK, let image = panel.url, isVisible else { return }
            run("런타임 DMG를 가져오는 중…", operationName: "런타임 DMG 가져오기") { b, _ in
                OpResult(try b.installRuntime(platform: "iOS", image: image), "새로 사용 가능한 런타임을 목록에서 확인했습니다.")
            }
        }
    }
    @objc private func cancelClicked() {
        operation?.cancel(); lbl(.status).stringValue = "작업을 취소하는 중… 이미 준비한 항목은 유지합니다."; btn(.cancel).isEnabled = false
    }
    func windowWillClose(_ notification: Notification) { if operation != nil { cancelClicked() } }
}

private final class SimulatorPreparationDocumentView: NSView { override var isFlipped: Bool { true } }
private final class PreparationManagerWindow: NSWindow {
    var switchTask: ((Bool) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48, event.modifierFlags.contains(.control),
           event.modifierFlags.intersection([.command, .option]).isEmpty, let switchTask {
            switchTask(event.modifierFlags.contains(.shift)); return
        }
        super.sendEvent(event)
    }
}
private final class PreparationPopupButton: NSPopUpButton {
    weak var tabNext: NSView?, tabPrevious: NSView?
    convenience init() { self.init(frame: .zero, pullsDown: false) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48 && event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let target = event.modifierFlags.contains(.shift) ? tabPrevious : tabNext,
           window?.makeFirstResponder(target) == true { return }
        super.keyDown(with: event)
    }
}
