// Run by share-sheet.sh, which adds the app's own ShareModel: the other app's pictures, the App Group and iOS stood in for.
import Foundation
import YoCore

func check(_ ok: Bool, _ what: @autoclosure () -> String, line: Int = #line) { if !ok { fatalError("line \(line): \(what())") } }

// The other app

enum UTType {
  case image, movie
  var identifier: String { "\(self)" }
}
final class UIImage { func jpegData(compressionQuality: Double) -> Data? { nil } }

/// A photo or video of the other app: here at once, only as a picture in memory, hanging in iCloud, or not to be had.
final class NSItemProvider: @unchecked Sendable {
  enum How { case file, memory, hangs, none }
  let name: String, how: How, type: UTType
  init(_ name: String, _ how: How, _ type: UTType = .image) { (self.name, self.how, self.type) = (name, how, type) }
  func hasItemConformingToTypeIdentifier(_ asked: String) -> Bool { asked == type.identifier }
  func canLoadObject(ofClass: Any.Type) -> Bool { false }
  func loadObject(ofClass: Any.Type, completionHandler: @escaping @Sendable (Any?, Error?) -> Void) -> Progress { Progress(totalUnitCount: 1) }
  @discardableResult
  func loadFileRepresentation(
    for type: UTType, openInPlace: Bool, completionHandler: @escaping @Sendable (URL?, Bool, Error?) -> Void
  ) -> Progress {
    if how != .hangs {
      DispatchQueue.global().async { [self] in
        guard how == .file else { return completionHandler(nil, false, nil) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try! Data(name.utf8).write(to: url)
        completionHandler(url, false, nil)
        try? FileManager.default.removeItem(at: url)
      }
    }
    return Progress(totalUnitCount: 100)
  }
  func loadDataRepresentation(for type: UTType, completionHandler: @escaping @Sendable (Data?, Error?) -> Void) -> Progress {
    if how != .hangs {
      DispatchQueue.global().async { [self] in completionHandler(how == .memory ? Data(name.utf8) : nil, nil) }
    }
    return Progress(totalUnitCount: 100)
  }
}

struct MediaFile: Sendable {
  enum Kind: String, Sendable { case photo, video }
  var kind = Kind.photo
  let data: Data
  var width = 1, height = 1
  var durationMs: UInt32 = 0
  static func photo(_ data: Data) -> MediaFile? { MediaFile(data: data) }
  static func length(of: URL) async -> Double? { 1 }
  static func pictures(in: URL) async -> Bool? { true }
  static func fits(_: Double) -> Bool { true }
  static func video(_ url: URL) async -> MediaFile? { (try? Data(contentsOf: url)).map { MediaFile(kind: .video, data: $0) } }
}
enum VideoRefusal { case tooLong, unreadable; static func of(seconds: Double?, pictures: Bool?) -> VideoRefusal? { nil } }
@MainActor final class VideoTrim {
  enum End { case cut(URL), cancelled, failed(VideoRefusal) }
  var refused = false
  func finish(_: End) {}
  static func run(_: URL, _: (VideoTrim?) -> Void) async -> End { .cancelled }
}

// The App Group

enum ShareBridge {
  struct Friend: Sendable { var name = "Mia", to = "mia" }
  struct List: Sendable { let owner = "me", friends = [Friend()] }
  struct Share { let id: UUID, data: Data }
  struct Yo { }
  static let container: URL? = FileManager.default.temporaryDirectory.appendingPathComponent("group")
  static let outbox: URL? = container!.appendingPathComponent("Outbox")
  static func readList() -> List? { List() }
  static func note(_ id: UUID, in dir: URL) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }
  static func media(_ share: Share, in dir: URL) -> URL { dir.appendingPathComponent("\(share.id.uuidString).jpg") }
  static func put(_ file: MediaFile, for _: Friend, of _: String, share: String) -> Share? { put(file.data, share) }
  static func putOriginal(_ url: URL, kind: MediaFile.Kind, cut: Bool, for _: Friend, of _: String, share: String) -> Share? {
    (try? Data(contentsOf: url)).flatMap { put($0, share) }
  }
  private static func put(_ data: Data, _ place: String) -> Share? {
    let share = Share(id: UUID(), data: data)
    try! FileManager.default.createDirectory(at: outbox!, withIntermediateDirectories: true)
    try! data.write(to: media(share, in: outbox!))
    try! Data(place.utf8).write(to: note(share.id, in: outbox!))
    return share
  }
  static func name(of: YoEvent, client: YoClient) -> String { "" }
  static func requests(of: YoClient, in: [YoEvent]) -> [YoEvent] { [] }
  static func yos(in: [YoEvent], name: (YoEvent) -> String, group: (String) -> String, requests: [YoEvent]) -> [Yo] { [] }
  static func noteLast(_: [Yo], client: YoClient) {}
  static func post(_: [Yo]) async {}
}

// The core and iOS: the state is locked, so all that is tapped is the app's.

struct YoEvent: Sendable {}
struct YoGroup { var id = "", name = "" }
struct Uploaded { var media = 0, events: [YoEvent] = [] }
struct Sealed { var media = 0, ciphertext = Data() }
enum MessageKind { case photo(media: Int), video(media: Int, durationMs: UInt32) }
final class YoClient: Sendable {
  func userId() -> String { "me" }
  func groups() throws -> [YoGroup] { [] }
  func uploadMediaShared(target: String, share: String, media: Int, ciphertext: Data) throws -> Uploaded { Uploaded() }
  func sendOnce(target: String, kind: MessageKind, once: OneSend) throws -> [YoEvent]? { [] }
  func sendWaits(target: String) -> Bool? { nil }
}
enum Guest { static func open(within: Double) -> YoClient? { nil } }
enum Hub { static func bytes(_ hex: String) -> Data? { Data(hex.utf8) } }
func sendTarget(to: String) -> String { to }
func sealMedia(plain: Data, width: UInt16, height: UInt16) throws -> Sealed { Sealed() }
enum Diagnostics { static func record(_: Error) {} }
enum IntentSent { static func note(to: String, back: Bool, began: Date) {} }
enum CoreThreads { static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T { await Task.detached { work() }.value } }
enum SharedAccess {
  final class Lifetime: Sendable { func run<T>(_ work: () -> T) -> T { work() }; func stop() {} }
}
func os_proc_available_memory() -> Int { 0 }
struct Logger {
  struct Privacy { static let `public` = Privacy() }
  struct Words: ExpressibleByStringInterpolation, StringInterpolationProtocol {
    typealias StringInterpolation = Words
    init(literalCapacity: Int, interpolationCount: Int) {}
    init(stringLiteral: String) {}
    init(stringInterpolation: Words) {}
    mutating func appendLiteral(_: String) {}
    mutating func appendInterpolation<T>(_: T, privacy: Privacy) {}
  }
  init(subsystem: String, category: String) {}
  func notice(_: Words) {}
}
extension ProcessInfo { func performExpiringActivity(withReason: String, using: @escaping @Sendable (Bool) -> Void) {} }
struct ShareLimits { let photos: UInt32 = 10, videos: UInt32 = 1 }
func productShareLimits() -> ShareLimits { ShareLimits() }
func productMediaSign(kind: MediaFile.Kind) -> String { "" }
func productShareSubtitle(photos: UInt32, videos: UInt32, lang: ProductLanguage) -> String { "" }
func productSendWords(mark: String, sending: Bool, lang: ProductLanguage) -> String { "" }
func productShareCanSend(sending: Bool, tooLong: Bool, hasMedia: Bool, hasFeedback: Bool) -> Bool { !sending && !hasFeedback }
extension ProductText { static let shareQueued = ProductText.waitingToSend, notSent = ProductText.waitingToSend }

// What is checked

/// What the app takes from the group, by its place in the share, and what its next start tells of.
func appHas() -> (sent: [String], told: [Bool]) {
  let files = (try? FileManager.default.contentsOfDirectory(at: ShareBridge.outbox!, includingPropertiesForKeys: nil)) ?? []
  let notes = files.compactMap { ShareNote.claim($0) }.map { note -> (String, String) in
    let id = String(note.lastPathComponent.prefix { $0 != "." })
    let media = try! Data(contentsOf: ShareBridge.outbox!.appendingPathComponent("\(id).jpg"))
    return (String(decoding: try! Data(contentsOf: note), as: UTF8.self), String(decoding: media, as: UTF8.self))
  }
  return (notes.sorted { $0.0 < $1.0 }.map(\.1), PickNotes.lost(in: ShareBridge.container!).take())
}

enum Ends { case swiped, done, byItself }

/// Shares `items`, taps a friend once the first `ready` of them had their time, and ends the sheet so.
@MainActor func share(_ items: [NSItemProvider], _ ends: Ends, tapped: Bool = true) async
  -> (sent: [String], told: [Bool], took: Duration, feedback: ShareModel.Feedback?)
{
  try? FileManager.default.removeItem(at: ShareBridge.container!)
  var over = false
  let model = ShareModel(showTrim: { _ in }, done: { over = true })
  model.prepare(items)
  try? await Task.sleep(for: .milliseconds(400))
  if tapped { model.give(to: ShareBridge.Friend()) }
  try? await Task.sleep(for: .milliseconds(200))
  let began = ContinuousClock.now
  switch ends {
  case .swiped: model.cancel()
  case .done: model.close()
  case .byItself: break
  }
  let most = began + .seconds(12)
  let finished: () -> Bool = { ends == .byItself || (ends == .done && !over) ? !model.sending : over }
  while !finished(), ContinuousClock.now < most { try? await Task.sleep(for: .milliseconds(20)) }
  let took = began.duration(to: .now)
  check(finished(), "the sheet never ends, and what was ready is nowhere: \(appHas().sent)")
  try? await Task.sleep(for: .milliseconds(100))
  let (sent, told) = appHas()
  return (sent, told, took, model.feedback["mia"])
}

@MainActor func checkAll() async {
  typealias Item = NSItemProvider
  // All here.
  let all = await share([Item("1", .file), Item("2", .memory), Item("3", .file)], .byItself)
  check(all.sent == ["1", "2", "3"] && all.told.isEmpty && all.feedback == .queued, "all here: \(all)")
  // One hangs, swiped away: what is before and behind it goes, once; the one that hangs is told.
  let one = await share([Item("1", .file), Item("2", .hangs), Item("3", .file), Item("4", .memory)], .swiped)
  check(one.sent == ["1", "3", "4"] && one.told == [false] && one.took < .seconds(4), "one hangs: \(one)")
  // Several hang, one of them the video.
  let more = await share([Item("1", .file), Item("2", .hangs), Item("3", .hangs), Item("4", .file), Item("5", .hangs, .movie)], .swiped)
  check(more.sent == ["1", "4"] && more.told.sorted { !$0 && $1 } == [false, false, true] && more.took < .seconds(4), "several hang: \(more)")
  // Done instead: five seconds for all of it, then as above. What did not come is said on the sheet, which stays, or
  // by the next start.
  let done = await share([Item("1", .file), Item("2", .hangs), Item("3", .hangs)], .done)
  check(done.sent == ["1"] && (done.feedback == .failed || done.told == [false, false]) && done.took < .seconds(10), "Done: \(done)")
  // Not to be had at all: said at once, nothing waits.
  let none = await share([Item("1", .file), Item("2", .none)], .byItself)
  check(none.sent == ["1"] && none.feedback == .failed && none.took < .seconds(2), "not to be had: \(none)")
  // Closed without a tap: nothing goes, nothing is told.
  let untapped = await share([Item("1", .file), Item("2", .hangs)], .swiped, tapped: false)
  check(untapped.sent.isEmpty && untapped.told.isEmpty, "not tapped: \(untapped)")
}

