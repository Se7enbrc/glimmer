// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  PasteTextTests.swift
//
//  Paste as text: what the clipboard becomes before it is typed into the PC,
//  and the chord that asks for it.
//

import GlimmerEngine
import AppKit
import Testing
@testable import Glimmer

struct PasteTextTests {

    @Test func windowsLineEndingsTypeOneNewline() {
        #expect(PasteText.prepared("one\r\ntwo\r\n") == "one\ntwo\n")
        #expect(PasteText.prepared("keep\nthis") == "keep\nthis")
    }

    @Test func passwordsLinksAndAccentsPassUnchanged() {
        let text = "p@ss w\u{F6}rd \u{1F511} https://example.com/?a=1&b=2"
        #expect(PasteText.prepared(text) == text)
    }

    /// A two-byte character that would cross the cap is left out whole.
    @Test func longTextIsCutAtACharacterBoundary() {
        let head = String(repeating: "a", count: PasteText.maxBytes - 1)
        let prepared = PasteText.prepared(head + "\u{E9}tail")
        #expect(prepared == head)
    }

    @Test func chordIsTwoKeysAndCollidesWithNoDefault() {
        let chord = HotkeyChord.defaultPasteText
        #expect(chord.ctrl && !chord.alt && !chord.shift && !chord.cmd)
        #expect(chord.keyChar == "v")
        let defaults: [HotkeyChord] = [.defaultQuit, .defaultStats, .defaultBookmark, .defaultReleasePointer, .defaultMiniPlayer]
        #expect(!defaults.contains(chord))
        #expect(PasteText.chord == chord)
    }
}

@MainActor
struct PasteTextProviderTests {
    private func key(_ keyCode: Int, mods: NSEvent.ModifierFlags, chars: String = "v") throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 1,
            windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars,
            isARepeat: false, keyCode: UInt16(keyCode)))
    }

    @Test func providerDefaultsToControlV() {
        #expect(InputForwarder().pasteTextHotkeyProvider() == .defaultPasteText)
    }

    @Test func keyDownMatchesTheProviderChordNotTheDefault() throws {
        let forwarder = InputForwarder()
        let backend = InputRecordingBackend()
        forwarder.setBackend(backend)
        forwarder.isReady = true
        forwarder.modifiersNeedResync = false
        let view = StreamInputView()
        view.delegate = forwarder
        forwarder.pasteTextHotkeyProvider = {
            HotkeyChord(ctrl: true, alt: true, shift: false, cmd: false, keyChar: "v")
        }
        // Old default now forwards as a physical key.
        view.keyDown(with: try key(9, mods: [.control]))
        let wireV = VKScanCode(vk: 0x56).wireCode
        let down = Int8(StreamProtocol.KEY_ACTION_DOWN)
        let vDowns = backend.keyboard.filter { $0.keyCode == wireV && $0.action == down }.count
        #expect(vDowns == 1)
        // Remapped chord is consumed for paste, not forwarded.
        view.keyDown(with: try key(9, mods: [.control, .option], chars: "v"))
        // Paste may release the held V, but must not press it again.
        #expect(backend.keyboard.filter { $0.keyCode == wireV && $0.action == down }.count == 1)
    }
}
