import Foundation
import Observation
import SwiftUI

/// The language of Settings (#39). Only Settings is translated: the list, its controls, the camera, sending, sign-up
/// and notifications keep Yo's clear English, and "Yo" is never translated. Each language is one file,
/// Resources/Settings/<code>.strings ("English" = "translation";), and the English is the key itself: a language is
/// added by adding its file, which Look › Language then offers. dev/check-settings-l10n.py checks every key of the
/// Settings sources in every file.
///
/// Auto (the default) follows the iPhone's languages; a fixed choice is kept on this device only (UserDefaults) and
/// applies at once: `tr` reads the table through Observation, so every page on screen draws itself again. Not the
/// system's per-app language (CFBundleLocalizations): that also turns the system's parts of the list (menus,
/// pickers, alerts' buttons) to the language, and takes effect only after a restart.
@MainActor @Observable final class SettingsLanguage {
  static let shared = SettingsLanguage()
  /// The chosen language's code in UserDefaults; none for Auto.
  static let key = "settings.language"

  /// English and every language there is a file for, by code ("de", "pt-BR").
  let available: [String]
  /// The language chosen in Look › Language; nil: Auto.
  var choice: String? {
    didSet {
      UserDefaults.standard.set(choice, forKey: Self.key)
      apply()
    }
  }
  /// The language shown.
  private(set) var code = "en"
  private(set) var locale = Locale(identifier: "en")
  private var table: [String: String] = [:]

  private init() {
    let files = Bundle.main.urls(forResourcesWithExtension: "strings", subdirectory: "Settings") ?? []
    available = ["en"] + files.map { $0.deletingPathExtension().lastPathComponent }.filter { $0 != "en" }.sorted()
    choice = UserDefaults.standard.string(forKey: Self.key).flatMap { available.contains($0) ? $0 : nil }
    apply()
  }

  private func apply() {
    let code = choice ?? Self.automatic(Locale.preferredLanguages, available: available)
    self.code = code
    locale = Locale(identifier: code)
    table = code == "en" ? [:] : Self.load(code)
  }

  /// Auto: the first of the iPhone's languages that Settings has (a region only where the file has one: pt-BR is
  /// Brazilian Portuguese only), else English.
  nonisolated static func automatic(_ preferred: [String], available: [String]) -> String {
    for id in preferred {
      let language = Locale(identifier: id).language
      guard let code = language.languageCode?.identifier else { continue }
      if let region = language.region?.identifier, available.contains("\(code)-\(region)") { return "\(code)-\(region)" }
      if available.contains(code) { return code }
    }
    return "en"
  }

  private static func load(_ code: String) -> [String: String] {
    guard let url = Bundle.main.url(forResource: code, withExtension: "strings", subdirectory: "Settings"),
      let data = try? Data(contentsOf: url),
      let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
    else { return [:] }
    return table
  }

  /// A language's name in that language ("Deutsch", "Français", "日本語").
  nonisolated static func name(_ code: String) -> String {
    let locale = Locale(identifier: code)
    let name = locale.localizedString(forIdentifier: code) ?? code
    return name.prefix(1).uppercased(with: locale) + name.dropFirst()
  }

  func text(_ key: String) -> String {
    guard let value = table[key], !value.isEmpty else { return key }
    return value
  }

  func text(_ key: String, form: String) -> String {
    guard let value = table["\(key)|\(form)"], !value.isEmpty else { return text(key) }
    return value
  }
}

/// An English Settings text kept as a value and translated where it is shown (`tr(value)`): a key for
/// dev/check-settings-l10n.py, the English itself.
func trKey(_ key: String) -> String { key }

/// A Settings text in Settings' language; `key` is the English.
@MainActor func tr(_ key: String) -> String { SettingsLanguage.shared.text(key) }

/// A Settings text with values: `key` is the English with format specifiers ("%@", "%lld"; "%1$@" where a language
/// orders them otherwise).
@MainActor func tr(_ key: String, _ arguments: any CVarArg...) -> String {
  String(format: SettingsLanguage.shared.text(key), locale: SettingsLanguage.shared.locale, arguments: arguments)
}

/// A Settings text that counts: `key` is the English for many, `one` for 1 (both with one "%lld"). A language's other forms
/// are in its file under "key|form" (`pluralForm`), "other" under the key itself.
@MainActor func tr(_ key: String, one: String, count: Int) -> String {
  let language = SettingsLanguage.shared
  let form = pluralForm(count, language.code)
  let text = language.code == "en" ? (form == "one" ? one : key)
    : form == "other" ? language.text(key) : language.text(key, form: form)
  return String(format: text, locale: language.locale, count)
}

extension View {
  /// `problemAlert` in Settings' language.
  func settingsProblemAlert(_ problem: Binding<String?>) -> some View {
    problemAlert(tr("Something Went Wrong"), problem, ok: tr("OK"))
  }
}
