//////////////////////////////////////////////////////////////////////////////////
//
// B L I N K
//
// Copyright (C) 2016-2023 Blink Mobile Shell Project
//
// This file is part of Blink.
//
// Blink is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Blink is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Blink. If not, see <http://www.gnu.org/licenses/>.
//
// In addition, Blink is also subject to certain additional terms under
// GNU GPL version 3 section 7.
//
// You should have received a copy of these additional terms immediately
// following the terms and conditions of the GNU General Public License
// which accompanied the Blink Source Code. If not, see
// <http://www.github.com/blinksh/blink>.
//
////////////////////////////////////////////////////////////////////////////////

import Combine
import Foundation
import BlinkSnippets
import UIKit
import SwiftUI

class SearchModel: ObservableObject {
  weak var rootCtrl: UIViewController? = nil
  weak var inputView: UIView? = nil

  var fuzzyResults = FuzzyAccumulator(query: "")
  var searchResults = SearchAccumulator(query: "")
  var fuzzyCancelable: AnyCancellable? = nil
  var searchCancelable: AnyCancellable? = nil

  public var snippetContext: (any SnippetContext)? = nil

  var isFuzzyMode: Bool {
    self.searchResults.query.isEmpty
  }

  @Published var displayResults = [Snippet]() {
    didSet {
      if displayResults.isEmpty {
        self.selectedSnippetIdx = nil
      } else {
        self.selectedSnippetIdx = 0
      }
    }
  }

  @Published var selectedSnippetIdx: Int?

  @Published var currentSnippetName = ""
  @Published var editingSnippet: Snippet? = nil
  @Published var editingMode: TextViewEditingMode = .template
  @Published var newSnippetPresented = false
  @Published var indexProgress: SnippetsLocations.RefreshProgress = .none
  @Published var isPinnedMode = false
  @Published var languageMode: LanguageMode = .shell
  // When false, the editor won't persist scratch's language mode to BLKDefaults.
  // Used by the forced "Prompt" scratch entry point so it doesn't clobber the
  // remembered mode of the plain scratch (⌘⇧.) entry point.
  var persistsScratchLanguageMode = true
  // True when scratch was opened directly into the editor (no snippets browser
  // behind it). On close we then tear down the whole controller and return to the
  // terminal, instead of focusing the now-hidden snippets search field.
  var scratchStandalone = false
  let defaultShellOutputFormatter = ShellOutputFormatter.lineBySemicolon

  let snippetsLocations: SnippetsLocations
  // Stored Index snapshot to search.
  var index: [Snippet] = []
  var indexFetchCancellable: Cancellable? = nil
  var indexProgressCancellable: Cancellable? = nil

  @Published private(set) var mode: SearchMode
  @Published private(set) var input: String {
    didSet {
      let splits = input.split(separator: " ", maxSplits: 1)
      guard
        self.mode != .general,
        let fuzzyQuery = splits.first
      else {
        self.fuzzyCancelable = nil
        self.searchCancelable = nil
        self.displayResults = []
        self.fuzzyResults.clear()
        self.searchResults.clear()
        return
      }
      var filterQuery = ""

      if splits.count == 2 {
        filterQuery = String(splits[1]).trimmingCharacters(in: .whitespacesAndNewlines)
      }

      let fQuery = String(fuzzyQuery)
//      fQuery.removeFirst()

      fuzzySearch(fQuery, filterQuery)
    }
  }



  init() throws {
    self.mode = .general
    self.input = ""

    self.snippetsLocations = try SnippetsLocations()

    self.indexFetchCancellable = self.snippetsLocations
      .indexPublisher
      // Refresh should happen on main thread, bc this is publishing changes.
      .receive(on: DispatchQueue.main)
      .sink(
      // Handle errors
      receiveCompletion: { _ in },
      receiveValue: { snippets in
        self.index = snippets
        self.input = { self.input }()
      })

    self.indexProgressCancellable = self.snippetsLocations
      .indexProgressPublisher
      .receive(on: DispatchQueue.main)
      .assign(to: \.indexProgress, on: self)
  }

  func updateWith(text: String) {
    self.mode = .insert
    self.input = text

//    if text.hasPrefix("<") {
//      self.mode = .insert
//    } else if text.hasPrefix("@") {
//      self.mode = .host
//    } else if text.hasPrefix("$") {
//      self.mode = .prompt
//    } else if text.hasPrefix(">") {
//      self.mode = .command
//    } else if text.hasPrefix("?") {
//      self.mode = .help
//    } else if text.hasPrefix("!") {
//      self.mode = .history
//    } else {
//      self.mode = .general
//    }

  }

  func insertRawSnippet() {
    // The snippet should only be selectable if the content is already there,
    // as it has already been part of a search and cached.
    guard let snippet = currentSelection,
          let content = try? snippet.content
    else {
      return
    }

    sendContentToReceiver(content: content)
  }

  func copyRawSnippet() {
    guard let snippet = currentSelection,
          let content = try? snippet.content
    else {
      return
    }

    UIPasteboard.general.string = content
    self.close()
  }

  func openScratch(forcePromptMode: Bool = false) {
    let snippet = Snippet.scratch()
    self.editingMode = .code
    // Opened straight into the editor — nothing to return to but the terminal.
    self.scratchStandalone = true

    if forcePromptMode {
      // Prompt mode: enable iOS text assistance + dictation for composing
      // natural-language prompts. Left unpinned so the sheet dismisses on send and
      // you drop back to the terminal to watch the response (tap Pin to stay open).
      // Don't persist this choice over the plain scratch entry point's mode.
      self.languageMode = .prompt
      self.persistsScratchLanguageMode = false
    } else {
      self.persistsScratchLanguageMode = true
      // Restore saved language mode for scratch
      if let savedMode = LanguageMode(rawValue: BLKDefaults.scratchLanguageMode()) {
        self.languageMode = savedMode
      }
    }

    self.currentSnippetName = snippet.fuzzyIndex
    self.editingSnippet = snippet

    let textView = TextViewBuilder.createForSnippetEditing()
    let editorCtrl = EditorViewController(textView: textView, model: self)
    let navCtrl = UINavigationController(rootViewController: editorCtrl)
    navCtrl.modalPresentationStyle = .pageSheet
    navCtrl.isModalInPresentation = isPinnedMode

    if let sheetCtrl = navCtrl.sheetPresentationController {
      if KBTracker.shared.isHardwareKB {
        sheetCtrl.detents = [
          .custom(resolver: { context in 120 }),
          .medium(),
          .large()
        ]
      } else {
        sheetCtrl.detents = [.custom(resolver: { context in 120 }), .large()]
      }
      sheetCtrl.largestUndimmedDetentIdentifier = .large
      sheetCtrl.prefersGrabberVisible = true
    }
    rootCtrl?.present(navCtrl, animated: false)
  }

  func editSelectionOrCreate() {
    let snippet: Snippet

    // Scratch mode
    if currentSelection == nil {
      if self.input.isEmpty {
        snippet = Snippet.scratch()
        self.editingMode = .code

        if let savedMode = LanguageMode(rawValue: BLKDefaults.scratchLanguageMode()) {
          self.languageMode = savedMode
        }
      } else {
        openNewSnippet()
        return
      }
    } else {
      snippet = currentSelection!
      self.editingMode = .template
      // Current snippets always use shell mode
      self.languageMode = .shell
    }

    self.currentSnippetName = snippet.fuzzyIndex
    self.editingSnippet = snippet

    let textView = TextViewBuilder.createForSnippetEditing()
    let editorCtrl = EditorViewController(textView: textView, model: self)
    let navCtrl = UINavigationController(rootViewController: editorCtrl)
    navCtrl.modalPresentationStyle = .pageSheet
    navCtrl.isModalInPresentation = isPinnedMode

    if let sheetCtrl = navCtrl.sheetPresentationController {
      if KBTracker.shared.isHardwareKB {
        sheetCtrl.detents = [
          .custom(resolver: { context in 120 }),
          .medium(),
          .large()
        ]
      } else {
        sheetCtrl.detents = [.custom(resolver: { context in 120 }), .large()]
      }
      sheetCtrl.largestUndimmedDetentIdentifier = .large
      sheetCtrl.prefersGrabberVisible = true
    }
    rootCtrl?.present(navCtrl, animated: false)

  }

  func openNewSnippet() {
    self.newSnippetPresented = true

    let textView = TextViewBuilder.createForSnippetEditing()
    let editorCtrl = NewSnippetViewController(textView: textView, model: self)
    let navCtrl = UINavigationController(rootViewController: editorCtrl)
    navCtrl.modalPresentationStyle = .pageSheet
    navCtrl.isModalInPresentation = isPinnedMode

    if let sheetCtrl = navCtrl.sheetPresentationController {
      if KBTracker.shared.isHardwareKB {
        sheetCtrl.detents = [
          .custom(resolver: { context in 120 }),
          .medium(),
          .large()
        ]
      } else {
        sheetCtrl.detents = [.custom(resolver: { context in 120 }), .large()]
      }
      sheetCtrl.largestUndimmedDetentIdentifier = .large
      sheetCtrl.prefersGrabberVisible = true
    }
    rootCtrl?.present(navCtrl, animated: true)

  }

  @objc func sendContentToReceiver(content: String) {
    // NOTE Atm it is all shell content, at one point we should have different types.
    sendContentToReceiver(content: content, shellOutputFormatter: defaultShellOutputFormatter)
  }

  func sendContentToReceiver(content: String, shellOutputFormatter: ShellOutputFormatter) {
    let formatted = shellOutputFormatter.format(content)
    self.snippetContext?.providerSnippetReceiver()?.receive(formatted)
    cleanupAfterSend()
  }

  func sendPromptContentToReceiver(content: String) {
    let formatted = ShellOutputFormatter.raw.format(content)
    let receiver = self.snippetContext?.providerSnippetReceiver()
    // Paste the body (bracketed when the remote supports it) so embedded newlines
    // stay literal; the submit Enter trails separately, outside the paste brackets.
    receiver?.receiveAsPaste(formatted)

    // The submit Enter must land as a *separate* input event, not coalesced with the
    // paste — otherwise TUIs like Claude Code treat it as the paste's trailing newline
    // and ignore it (you'd have to press Enter again). Multi-line content is collapsed
    // into a "[Pasted text]" chip and needs a longer gap to settle, so scale the delay
    // up when the body contains line breaks.
    let isMultiline = formatted.contains("\n") || formatted.contains("\r")
    let submitDelay = isMultiline ? 0.5 : 0.1
    DispatchQueue.main.asyncAfter(deadline: .now() + submitDelay) {
      receiver?.receive("\r")
      self.cleanupAfterSend()
    }
  }

  private func cleanupAfterSend() {
    if editingSnippet?.name == "scratch" {
      clearScratchDraft(for: languageMode)
    }
    if isPinnedMode {
      self.input = ""
    } else {
      self.editingSnippet = nil
      self.input = ""
      self.snippetContext?.dismissSnippetsController()
    }
  }

  func close() {
    self.snippetContext?.dismissSnippetsController()
  }

  @objc func closeEditor() {
    if editingSnippet?.name == "scratch" {
      clearScratchDraft(for: languageMode)
    }
    self.editingSnippet = nil
    self.newSnippetPresented = false
    let standalone = scratchStandalone
    self.rootCtrl?.presentedViewController?.dismiss(animated: true) {
      if standalone {
        // No snippets browser behind the editor — dismiss everything and hand
        // focus back to the terminal.
        self.snippetContext?.dismissSnippetsController()
      } else {
        self.focusOnInput()
      }
    }
  }

  func focusOnInput() {
    _ = self.inputView?.becomeFirstResponder()
  }

  func saveSnippet(newContent: String) throws {
    guard let snippet = self.editingSnippet else {
      return
    }

    try self.snippetsLocations.saveSnippet(folder: snippet.folder, name: snippet.name, content: newContent)
  }

  func deleteSnippet() throws {
    guard let snippet = editingSnippet else {
      return
    }

    try self.snippetsLocations.deleteSnippet(snippet: snippet)

    self.displayResults = []
    self.searchResults.clear()
    self.fuzzyResults.clear()
    self.input = ""
    self.editingSnippet = nil
  }

  func renameSnippet(newCategory: String, newName: String, newContent: String) throws {
    guard let snippet = self.editingSnippet else {
      return
    }
    let newSnippet = try
        self.snippetsLocations.renameSnippet(snippet: snippet, folder: newCategory, name: newName, content: newContent)
    self.displayResults = []
    self.searchResults.clear()
    self.fuzzyResults.clear()
    self.input = ""
    self.editingSnippet = newSnippet
  }

  func cleanString(str: String?) -> String {
    (str ?? "").lowercased()
      .replacingOccurrences(of: " ", with: "-")
      .replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ".", with: "-")
      .replacingOccurrences(of: "~", with: "-")
      .replacingOccurrences(of: "\\", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func refreshIndex() {
    self.snippetsLocations.refreshIndex(forceUpdate: true)
  }

  // MARK: Scratch draft persistence
  // Crash-safety net for the scratch/prompt compose box: persists the in-progress
  // buffer so a crash mid-typing doesn't lose it. Scoped per language mode so a
  // prompt-mode draft never bleeds into shell mode or vice versa.

  private func scratchDraftKey(for mode: LanguageMode) -> String {
    "scratchDraft.\(mode.rawValue)"
  }

  func loadScratchDraft(for mode: LanguageMode) -> String? {
    UserDefaults.standard.string(forKey: scratchDraftKey(for: mode))
  }

  func saveScratchDraft(_ text: String, for mode: LanguageMode) {
    let key = scratchDraftKey(for: mode)
    if text.isEmpty {
      UserDefaults.standard.removeObject(forKey: key)
    } else {
      UserDefaults.standard.set(text, forKey: key)
    }
  }

  func clearScratchDraft(for mode: LanguageMode) {
    UserDefaults.standard.removeObject(forKey: scratchDraftKey(for: mode))
  }
}

public protocol SnippetReceiver {
  func receive(_ content: String)
  // Send a body of text as a paste, so the terminal can wrap it in bracketed-paste
  // markers when the remote supports them (keeping multi-line content from being
  // read as separate lines/submits). Defaults to a plain `receive`.
  func receiveAsPaste(_ content: String)
}

public extension SnippetReceiver {
  func receiveAsPaste(_ content: String) {
    receive(content)
  }
}

public protocol SnippetContext {
  func presentSnippetsController()
  func dismissSnippetsController()
  func providerSnippetReceiver() -> (any SnippetReceiver)?
}

extension TermDevice: SnippetReceiver {
  public func receive(_ content: String) {
    if self.rawMode {
      self.write(inDirectly: content)
    } else {
      self.view?.paste(content)
    }
  }

  // Route through hterm's paste handler (term_paste -> onPaste_), which wraps the
  // text in bracketed-paste markers when the remote enabled them (e.g. Claude Code).
  // This keeps newlines in a multi-line prompt literal instead of submitting each
  // line. When the remote hasn't enabled bracketed paste, hterm sends it unwrapped,
  // matching the previous behavior. Used by prompt sends regardless of rawMode.
  public func receiveAsPaste(_ content: String) {
    if let view = self.view {
      view.paste(content)
    } else {
      self.receive(content)
    }
  }
}

// MARK: Search

extension SearchModel {
  func fuzzySearch(_ query: String, _ searchQuery: String) {
    guard self.fuzzyResults.query != query
    else {
      self.fuzzyCancelable = nil // <- cancel fuzzy
      return search(query: searchQuery)
    }

    self.searchCancelable = nil

    if query.isEmpty {
      self.fuzzyCancelable = nil
      self.displayResults = []
      self.fuzzyResults.clear()
      self.searchResults.clear()
      return
    }

    let query = query.lowercased()

    self.fuzzyCancelable = fuzzyResults
      .chooseSource(query: query, wideIndex: self.index)
      .fuzzySearch(searchString: query, maxResults: ResultsLimit)
      .subscribe(on: DispatchQueue.global())
      .reduce(FuzzyAccumulator(query: query), FuzzyAccumulator.accumulate(_:_:))
      .receive(on: DispatchQueue.main)
      .sink(
        receiveCompletion: { completion in
        },
        receiveValue: { fuzzyResults in
          self.fuzzyResults = fuzzyResults
          self.search(query: searchQuery)
        })
  }

  func search(query: String) {
    if self.fuzzyResults.isEmpty {
      self.searchCancelable = nil
      self.displayResults = []
      return
    }

    if query.isEmpty {
      self.searchResults.clear()
      self.displayResults = self.fuzzyResults.snippets
      self.searchCancelable = nil
      return
    }

    self.searchCancelable = searchResults
      .chooseSource(query: query, wideIndex: self.fuzzyResults.snippets)
      .publisher
      .subscribe(on: DispatchQueue.global())
      .map { s in (s, Search(content: s.searchableContent, searchString: query)) }
      .reduce(SearchAccumulator(query: query), SearchAccumulator.accumulate(_:_:))
      .receive(on: DispatchQueue.main)
      .sink(
        receiveCompletion: { _ in },
        receiveValue: { res in
          self.searchResults = res
          self.displayResults = res.snippets
        })
  }
}

// MARK: Snippet Selection
var generated: Bool = false

extension SearchModel {
  var currentSelection: Snippet? {
    if let idx = selectedSnippetIdx {
      return displayResults[idx]
    } else {
      return nil
    }

  }

  func onSnippetTap(_ snippet: Snippet) {
    if let index = self.displayResults.firstIndex(of: snippet) {
      self.selectedSnippetIdx = index
      self.editSelectionOrCreate()
    }
  }

  public func selectNextSnippet() {
    guard displayResults.count > 0  else {
      self.selectedSnippetIdx = nil
      return
    }
    guard let idx = self.selectedSnippetIdx else {
      self.selectedSnippetIdx = displayResults.count - 1
      return
    }

    self.selectedSnippetIdx = idx == 0 ? displayResults.count - 1 : idx - 1
  }

  public func selectPrevSnippet() {
    guard displayResults.count > 0  else {
      self.selectedSnippetIdx = nil
      return
    }
    guard let idx = self.selectedSnippetIdx else {
      self.selectedSnippetIdx = 0
      return
    }
    self.selectedSnippetIdx = (idx + 1 ) % displayResults.count
  }
}
