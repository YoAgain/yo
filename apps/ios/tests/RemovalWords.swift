import Foundation

enum ProductLanguage { case english }
enum ProductProblem { case failed, openOtherDevice }
enum ProductText {
  case openOtherDevice
  var english: String { "Open Yo on Your Other Device" }
}
func productProblemText(problem: ProductProblem, lang: ProductLanguage) -> String {
  problem == .failed ? "Something Went Wrong" : ProductText.openOtherDevice.english
}
struct YoRemoval { let name: String }
struct YoRemovalFailed {
  let removal: YoRemoval
  let problem: ProductProblem?
}

nonisolated(unsafe) var table: [String: String] = [:]
func tr(_ key: String, _ name: String = "") -> String {
  (table[key] ?? key).replacingOccurrences(of: "%1$@", with: name).replacingOccurrences(of: "%@", with: name)
}

func check(_ ok: Bool, _ what: String) {
  if !ok { print("FAILED \(what)"); exit(1) }
}
func words(_ problem: ProductProblem?, banner: Bool = false) -> String {
  RemovedDevices.words(YoRemovalFailed(removal: YoRemoval(name: "TABLET"), problem: problem), banner: banner)
}

let line = /^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";$/
var said = Set<String>()
for path in [nil] + CommandLine.arguments.dropFirst().map(Optional.some) {
  let code = path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "en"
  table = [:]
  for text in try path.map({ try String(contentsOfFile: $0, encoding: .utf8) })?.split(separator: "\n") ?? [] {
    if let found = text.wholeMatch(of: line) { table[String(found.1)] = String(found.2) }
  }
  check(words(nil) == tr("%@ wasn’t removed", "TABLET"), "\(code): why is not known")
  check(words(.failed) == words(nil) + ": Something Went Wrong", "\(code): \(words(.failed))")
  let told = words(.openOtherDevice)
  check(told.contains("TABLET") && !told.contains("%"), "\(code): \(told)")
  // Open Yo there and try again, and what to do with that one gone: sentences, in this language.
  let sentences = told.split { ".。".contains($0) }.count
  // The banner has one line.
  let short = words(.openOtherDevice, banner: true)
  check(short == words(nil) + ": " + tr("Open Yo on Your Other Device") && short.count < 80, "\(code): \(short)")
  check(sentences >= 3 && said.insert(told).inserted, "\(code) does not say what to do: \(told)")
}
print("removal-words: ok")
