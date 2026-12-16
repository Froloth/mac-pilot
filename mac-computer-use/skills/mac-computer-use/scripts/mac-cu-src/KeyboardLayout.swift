// Character -> virtual key code for the user's current keyboard layout. Virtual key codes are key positions, not
// letters: on AZERTY code 0 types "q", so sending US-ANSI codes blindly can turn cmd+a into cmd+q. The table covers the
// base, Shift, Option and Shift+Option layers, borrows Latin keys from the ASCII-capable layout when the current one
// is not Latin (Korean, Japanese, Cyrillic), and falls back to US-ANSI when no layout data is available.
// TIS calls run on the main thread only; lookups read the cached table from any thread.
import Carbon
import Foundation

struct ResolvedKey: Equatable { let code: CGKeyCode, extraFlags: CGEventFlags }

/// US-ANSI positions: the fallback when the system offers no Unicode layout data.
let usANSILayoutKeys: [Character: ResolvedKey] = {
    let base = Array("asdfhgzxcv·bqweryt123465=97-80]ou[ip·lj'k;\\,/nm.··`"), shifted = Array("ASDFHGZXCV·BQWERYT!@#$^%+(&_*)}OU{IP·LJ\"K:|<?NM>··~")
    var keys: [Character: ResolvedKey] = [" ": ResolvedKey(code: 49, extraFlags: [])]
    for (code, (b, s)) in zip(base, shifted).enumerated() where b != "·" {
        keys[b] = ResolvedKey(code: CGKeyCode(code), extraFlags: []); keys[s] = ResolvedKey(code: CGKeyCode(code), extraFlags: .maskShift)
    }
    return keys
}()

/// Builds the table from `kTISPropertyUnicodeKeyLayoutData` bytes. Main keyboard keys are scanned layer by layer before
/// keypad and extended keys, so a keypad key never shadows shifted punctuation. Dead keys and control or private-use
/// output are skipped. Characters the layout cannot type come from `fallback`.
func buildLayoutKeyMap(from layoutData: Data, keyboardType: UInt32 = UInt32(LMGetKbdType()), fallback: [Character: ResolvedKey] = [:]) -> [Character: ResolvedKey] {
    let shift = UInt32((shiftKey >> 8) & 0xff), option = UInt32((optionKey >> 8) & 0xff)
    let layers: [(UInt32, CGEventFlags)] = [(0, []), (shift, .maskShift), (option, .maskAlternate), (shift | option, [.maskShift, .maskAlternate])]
    var map: [Character: ResolvedKey] = [:]
    layoutData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard raw.count >= MemoryLayout<UCKeyboardLayout>.size, let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
        for codes in [Array(0...50) + [93, 94], Array(65...126)] as [[UInt16]] {
            for (modifiers, flags) in layers {
                for code in codes {
                    var dead: UInt32 = 0, length = 0, chars = [UniChar](repeating: 0, count: 4)
                    guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, keyboardType, 0, &dead, chars.count, &length, &chars) == noErr,
                          dead == 0, length > 0 else { continue }
                    let text = String(utf16CodeUnits: chars, count: length)
                    guard text.count == 1, let ch = text.first, let u = text.unicodeScalars.first, u.value >= 0x20, u.value != 0x7f,
                          !(0xE000...0xF8FF).contains(u.value), map[ch] == nil else { continue }
                    map[ch] = ResolvedKey(code: CGKeyCode(code), extraFlags: flags)
                }
            }
        }
    }
    return map.merging(fallback) { current, _ in current }
}

final class KeyboardLayoutCache {
    static let shared = KeyboardLayoutCache()
    private let lock = NSLock()
    private var map: [Character: ResolvedKey] = [:], layoutID = "", sourceKey = "", ready = false, observer: NSObjectProtocol?

    /// Rebuilds the table when the selected layout changed. Main thread only (TIS asserts it).
    func refresh() {
        dispatchPrecondition(condition: .onQueue(.main))
        if observer == nil {
            observer = DistributedNotificationCenter.default().addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                                                                           object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        }
        let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(), asciiSource = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        let id = current.flatMap { stringProperty($0, kTISPropertyInputSourceID) } ?? ""
        let key = id + "|" + (asciiSource.flatMap { stringProperty($0, kTISPropertyInputSourceID) } ?? "")
        if lock.withLock({ ready && key == sourceKey }) { return }
        let ascii = asciiSource.flatMap(layoutData).map { buildLayoutKeyMap(from: $0) } ?? [:]
        // A non-Latin layout (Hangul, Kana, Cyrillic) may still reach Latin letters through Option or other layers, but
        // shortcuts and Latin text use the ASCII-capable layout's keys, so that layout leads and the current one fills in.
        let latin = current.flatMap { boolProperty($0, kTISPropertyInputSourceIsASCIICapable) } ?? true
        let own = current.flatMap(layoutData).map { buildLayoutKeyMap(from: $0) } ?? [:]
        let table = latin ? own.merging(ascii) { mine, _ in mine } : ascii.merging(own) { mine, _ in mine }
        // US-ANSI only when the system has no usable layout data; otherwise a missing character stays unresolved rather
        // than typing whatever sits at its US position on this layout.
        lock.withLock { (map, layoutID, sourceKey, ready) = (table.isEmpty ? usANSILayoutKeys : table, id, key, true) }
    }

    func resolve(_ character: Character) -> ResolvedKey? {
        if !lock.withLock({ ready }) { Thread.isMainThread ? refresh() : DispatchQueue.main.sync { refresh() } }
        return lock.withLock { map[character] }
    }

    var currentLayoutID: String { lock.withLock { layoutID } }

    private func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        TISGetInputSourceProperty(source, key).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
    }
    private func boolProperty(_ source: TISInputSource, _ key: CFString) -> Bool? {
        TISGetInputSourceProperty(source, key).map { CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque($0).takeUnretainedValue()) }
    }
    private func layoutData(_ source: TISInputSource) -> Data? {
        TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData).map { Unmanaged<CFData>.fromOpaque($0).takeUnretainedValue() as Data }
    }
}

/// Key code and layer modifiers that type `character` on the current layout, or the US-ANSI position when the layout
/// is unknown. Safe from any thread; the first call off the main thread waits for the main thread to build the table.
func resolveLayoutKey(for character: Character) -> ResolvedKey? { KeyboardLayoutCache.shared.resolve(character) }
