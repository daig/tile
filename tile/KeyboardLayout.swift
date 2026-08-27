import Carbon

struct GrammarKeys {
    let handles: [Character]
    let columns: [Character]
    let rows: [Character]
    let thirdColumns: [Character]
    let thirdRows: [Character]

    static let columnKeyCodes = [
        UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_S),
        UInt16(kVK_ANSI_D), UInt16(kVK_ANSI_F)
    ]
    static let rowKeyCodes = [
        UInt16(kVK_ANSI_J), UInt16(kVK_ANSI_K),
        UInt16(kVK_ANSI_L), UInt16(kVK_ANSI_Semicolon)
    ]
    static let thirdColumnKeyCodes = [
        UInt16(kVK_ANSI_Q), UInt16(kVK_ANSI_W), UInt16(kVK_ANSI_E)
    ]
    static let thirdRowKeyCodes = [
        UInt16(kVK_ANSI_U), UInt16(kVK_ANSI_I), UInt16(kVK_ANSI_O)
    ]

    static func current() -> GrammarKeys {
        let handleKeyCodes = columnKeyCodes + [
            UInt16(kVK_ANSI_G),
            UInt16(kVK_ANSI_H),
            UInt16(kVK_ANSI_J),
            UInt16(kVK_ANSI_K),
            UInt16(kVK_ANSI_L)
        ]

        return GrammarKeys(
            handles: translated(handleKeyCodes, fallback: Array("ASDFGHJKL")),
            columns: translated(columnKeyCodes, fallback: Array("ASDF")),
            rows: translated(rowKeyCodes, fallback: Array("JKL;")),
            thirdColumns: translated(thirdColumnKeyCodes, fallback: Array("QWE")),
            thirdRows: translated(thirdRowKeyCodes, fallback: Array("UIO"))
        )
    }

    private static func translated(
        _ keyCodes: [UInt16],
        fallback: [Character]
    ) -> [Character] {
        guard
            let source = TISCopyCurrentKeyboardLayoutInputSource()?
                .takeRetainedValue(),
            let property = TISGetInputSourceProperty(
                source,
                kTISPropertyUnicodeKeyLayoutData
            )
        else {
            return fallback
        }

        let data = unsafeBitCast(property, to: CFData.self) as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(
                to: UCKeyboardLayout.self
            ).baseAddress else {
                return fallback
            }

            return zip(keyCodes, fallback).map { keyCode, fallbackCharacter in
                character(
                    for: keyCode,
                    layout: layout
                ) ?? fallbackCharacter
            }
        }
    }

    private static func character(
        for keyCode: UInt16,
        layout: UnsafePointer<UCKeyboardLayout>
    ) -> Character? {
        var deadKeyState: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0

        let status = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDisplay),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            characters.count,
            &length,
            &characters
        )

        guard status == noErr, length > 0 else {
            return nil
        }
        return String(
            utf16CodeUnits: characters,
            count: length
        ).uppercased().first
    }
}
