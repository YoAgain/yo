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
  /// How long one is made, and whether it can be.
  nonisolated(unsafe) static var slow = 0.0, makes = true
  static func video(_ url: URL) async -> MediaFile? {
    let read = try? Data(contentsOf: url)
    try? await Task.sleep(for: .seconds(slow))
    return makes ? read.map { MediaFile(kind: .video, data: Data("small ".utf8) + $0) } : nil
  }
}
enum VideoRefusal {
  case tooLong, unreadable
  nonisolated(unsafe) static var next: VideoRefusal?
  static func of(seconds: Double?, pictures: Bool?) -> VideoRefusal? { next }
}
@MainActor final class VideoTrim {
  enum End { case cut(URL), cancelled, failed(VideoRefusal) }
  var refused = false
  func finish(_: End) {}
  static func run(_: URL, _: (VideoTrim?) -> Void) async -> End { .cancelled }
}

// The App Group

enum ShareBridge {
  struct Friend: Sendable { var name = "Mia", to = "mia" }
  struct List: Sendable { let owner = "bWU=", friends = ["mia", "ben", "zoe"].map { Friend(name: $0, to: $0) } }
  struct Share { let id: UUID, data: Data }
  struct Yo { }
  static let container: URL? = FileManager.default.temporaryDirectory.appendingPathComponent("group")
  static let outbox: URL? = container!.appendingPathComponent("Outbox")
  static func readList() -> List? { List() }
  static func note(_ id: UUID, in dir: URL) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }
  static func media(_ share: Share, in dir: URL) -> URL { dir.appendingPathComponent("\(share.id.uuidString).jpg") }
  static func put(_ file: MediaFile, for to: Friend, of _: String, share: String) -> Share? { put(file.data, to, share) }
  static func putOriginal(_ url: URL, kind: MediaFile.Kind, cut: Bool, for to: Friend, of _: String, share: String) -> Share? {
    (try? Data(contentsOf: url)).flatMap { put($0, to, share) }
  }
  static func putEarly(_ url: URL, kind: MediaFile.Kind, cut: Bool, for to: Friend, of _: String, share: String) -> (share: Share, note: ShareNote)? {
    if world.noRoom.contains(to.to) { return nil }
    let place = "\(world.next()) \(to.to) \(share.split(separator: "/").last!)"
    let share = Share(id: UUID(), data: Data(place.utf8))
    try! FileManager.default.createDirectory(at: outbox!, withIntermediateDirectories: true)
    try! FileManager.default.copyItem(at: url, to: media(share, in: outbox!))
    return (share, try! ShareNote.early(note: note(share.id, in: outbox!), media: media(share, in: outbox!), text: share.data))
  }
  static func finish(_ early: (share: Share, note: ShareNote), with file: MediaFile?) { early.note.made(file?.data, text: early.share.data) }
  private static func put(_ data: Data, _ to: Friend, _ share: String) -> Share? {
    if world.noRoom.contains(to.to) { return nil }
    let place = "\(world.next()) \(to.to) \(share.split(separator: "/").last!)"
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

// The core and iOS.

/// The hub and the state: closed, all that is tapped is the app's.
final class World: @unchecked Sendable {
  private let lock = NSLock()
  private var state = (number: 100, open: false, takes: 0.0, refuses: Set<String>(), noRoom: Set<String>(), arrived: [String](),
    uploads: [String: Int](), at: 0, most: 0)
  func next() -> Int { lock.withLock { state.number += 1; return state.number } }
  func begin(open: Bool, takes: Double, refuses: Set<String>, noRoom: Set<String>) {
    lock.withLock { state = (100, open, takes, refuses, noRoom, [], [:], 0, 0) }
  }
  var open: Bool { lock.withLock { state.open } }
  var takes: Double { lock.withLock { state.takes } }
  var refuses: Set<String> { lock.withLock { state.refuses } }
  var noRoom: Set<String> { lock.withLock { state.noRoom } }
  /// What the friends got, in its order: "mia 1".
  var arrived: [String] { lock.withLock { state.arrived } }
  /// The most sends at the same time.
  var most: Int { lock.withLock { state.most } }
  var uploads: [String: Int] { lock.withLock { state.uploads } }
  func enter() { lock.withLock { state.at += 1; state.most = max(state.most, state.at) } }
  func leave(_ got: String?) { lock.withLock { state.at -= 1; if let got { state.arrived.append(got) } } }
  func upload(_ share: String) { lock.withLock { state.uploads[share, default: 0] += 1 } }
}
let world = World()

struct YoEvent: Sendable {}
struct YoGroup { var id = "", name = "" }
struct Uploaded { var media = "", events: [YoEvent] = [] }
struct Sealed { var media = "", ciphertext = Data() }
enum MessageKind { case photo(media: String), video(media: String, durationMs: UInt32) }
final class YoClient: Sendable {
  func userId() -> String { "me" }
  func groups() throws -> [YoGroup] { [] }
  func uploadMediaShared(target: String, share: String, media: String, ciphertext: Data) throws -> Uploaded {
    world.upload(share)
    return Uploaded(media: media)
  }
  func sendOnce(target: String, kind: MessageKind, once: OneSend) throws -> [YoEvent]? {
    world.enter()
    Thread.sleep(forTimeInterval: world.takes)
    guard !world.refuses.contains(target) else { world.leave(nil); throw YoError.Refused(status: 404) }
    guard once.take() else { world.leave(nil); return nil }
    once.queued()
    if case .photo(let media) = kind { world.leave("\(target) \(media)") } else { world.leave(target) }
    return []
  }
  func sendWaits(target: String) -> Bool? { nil }
}
enum Guest { static func open(within: Double) -> YoClient? { world.open ? YoClient() : nil } }
enum Hub { static func bytes(_ hex: String) -> Data? { Data(hex.utf8) } }
func sendTarget(to: String) -> String { to }
func sealMedia(plain: Data, width: UInt16, height: UInt16) throws -> Sealed { Sealed(media: String(decoding: plain, as: UTF8.self)) }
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
/// The time iOS gives, until it says that this is over (`stop`).
final class Time: @unchecked Sendable {
  private let lock = NSLock()
  private var asked: [@Sendable (Bool) -> Void] = []
  private var going = 0
  /// How many hold up the suspension now.
  var held: Int { lock.withLock { going } }
  func ask(_ block: @escaping @Sendable (Bool) -> Void) {
    lock.withLock { asked.append(block); going += 1 }
    Thread.detachNewThread { [self] in
      block(false)
      lock.withLock { going -= 1 }
    }
  }
  /// The process may be stopped once this is back.
  func stop() { for block in lock.withLock({ defer { asked = [] }; return asked }) { block(true) } }
}
let time = Time()
extension ProcessInfo { func performExpiringActivity(withReason: String, using: @escaping @Sendable (Bool) -> Void) { time.ask(using) } }
struct ShareLimits { let photos: UInt32 = 10, videos: UInt32 = 1 }
func productShareLimits() -> ShareLimits { ShareLimits() }
func productMediaSign(kind: MediaFile.Kind) -> String { "" }
func productShareSubtitle(photos: UInt32, videos: UInt32, lang: ProductLanguage) -> String { "" }
func productSendWords(mark: String, sending: Bool, lang: ProductLanguage) -> String { "" }
func productShareCanSend(sending: Bool, tooLong: Bool, hasMedia: Bool, hasFeedback: Bool) -> Bool {
  !sending && !tooLong && hasMedia && !hasFeedback
}
extension ProductText {
  static let shareQueued = ProductText.waitingToSend, notSent = ProductText.waitingToSend, sending = ProductText.waitingToSend
}

// What is checked

/// What the app takes from the group, by its place in the share, and what its next start tells of.
func appHas() -> (sent: [String], told: [Bool]) {
  let (sent, told) = appHasFor()
  return (sent.map { $0.components(separatedBy: " ")[1] }, told)
}

/// The same with whom it is for: "mia 1", for each friend as written.
func appHasFor(at now: Date = Date()) -> (sent: [String], told: [Bool]) {
  let files = (try? FileManager.default.contentsOfDirectory(at: ShareBridge.outbox!, includingPropertiesForKeys: nil)) ?? []
  let notes = files.compactMap { ShareNote.claim($0, now: now) }.map { note -> (String, String) in
    let id = String(note.lastPathComponent.prefix { $0 != "." })
    let media = try! Data(contentsOf: ShareBridge.outbox!.appendingPathComponent("\(id).jpg"))
    return (String(decoding: try! Data(contentsOf: note), as: UTF8.self), String(decoding: media, as: UTF8.self))
  }
  return (byFriend(notes.sorted { $0.0 < $1.0 }.map { "\($0.0.components(separatedBy: " ")[1]) \($0.1)" }), PickNotes.lost(in: ShareBridge.container!).take())
}

func byFriend(_ all: [String]) -> [String] { ["mia ", "ben ", "zoe "].flatMap { to in all.filter { $0.hasPrefix(to) } } }

enum Ends { case swiped, done, byItself }

/// Shares `items`, taps a friend once the first `ready` of them had their time, and ends the sheet so.
@MainActor func share(_ items: [NSItemProvider], _ ends: Ends, tapped: Bool = true) async
  -> (sent: [String], told: [Bool], took: Duration, feedback: ShareModel.Feedback?)
{
  try? FileManager.default.removeItem(at: ShareBridge.container!)
  world.begin(open: false, takes: 0, refuses: [], noRoom: [])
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
  // Its end lets iOS stop the process: all is said by then.
  let (sent, told) = appHas()
  try? await Task.sleep(for: .milliseconds(100))
  let late = appHas()
  check(!over || late.sent == sent && late.told.isEmpty && time.held == 0, "after the end: \(late), held \(time.held)")
  return (sent, told, took, model.feedback["mia"])
}

/// Three friends tapped one right after the other, each `twice` or once; then the sheet ends so.
@MainActor func three(
  _ items: [NSItemProvider], _ ends: Ends, takes: Double = 0.1, refuses: Set<String> = [], noRoom: Set<String> = [], twice: Bool = false,
  open: Bool = true
) async -> (arrived: [String], app: [String], told: [Bool], bars: [ShareModel.Feedback?], atOnce: [ShareModel.Feedback?], over: Bool, took: Duration) {
  try? FileManager.default.removeItem(at: ShareBridge.container!)
  world.begin(open: open, takes: takes, refuses: refuses, noRoom: noRoom)
  var over = false
  let model = ShareModel(showTrim: { _ in }, done: { over = true })
  model.prepare(items)
  try? await Task.sleep(for: .milliseconds(300))
  let friends = model.friends!
  for friend in friends {
    model.give(to: friend)
    if twice { model.give(to: friend) }
    try? await Task.sleep(for: .milliseconds(10))
  }
  if twice { for friend in friends { model.give(to: friend) } }
  let bars = { friends.map { model.feedback[$0.to] } }
  let atOnce = bars()
  let began = ContinuousClock.now
  switch ends {
  case .swiped: model.cancel()
  case .done: model.close()
  case .byItself: break
  }
  let most = began + .seconds(15)
  while ContinuousClock.now < most, ends == .byItself ? model.sending : !over && !(ends == .done && !model.sending && bars().contains(.failed)) {
    try? await Task.sleep(for: .milliseconds(20))
  }
  let took = began.duration(to: .now)
  // Its end lets iOS stop the process: nothing is under way by then, and all is said.
  check(!over || !model.sending, "over, and it still sends")
  while model.sending, ContinuousClock.now < most { try? await Task.sleep(for: .milliseconds(20)) }
  let (app, told) = appHasFor()
  try? await Task.sleep(for: .milliseconds(100))
  let late = appHasFor()
  check(!over || late.sent == app && late.told.isEmpty && time.held == 0, "after the end: \(late), held \(time.held)")
  return (world.arrived, app, told, bars(), atOnce, over, took)
}

@MainActor func checkThree() async {
  typealias Item = NSItemProvider
  let two = { [Item("1", .file), Item("2", .memory)] }
  let all = ["mia 1", "mia 2", "ben 1", "ben 2", "zoe 1", "zoe 2"]
  // Each tap counts at once, each gets all of it once, in the order tapped, never two at a time, each photo up by one name.
  let quick = await three(two(), .byItself)
  check(quick.atOnce == [.sending, .next, .next], "said at once: \(quick)")
  check(quick.arrived == all && quick.app.isEmpty && quick.bars == [.sent, .sent, .sent], "three friends: \(quick)")
  check(world.most == 1 && world.uploads.count == 2, "one after the other, two names: \(world.most) \(world.uploads)")
  // Tapped twice, and once more after the others: still once.
  let twice = await three(two(), .byItself, twice: true)
  check(twice.arrived == all && twice.app.isEmpty, "tapped twice: \(twice)")
  // One fails: the others get it, and it says so.
  let fails = await three(two(), .byItself, refuses: ["mia"])
  check(fails.arrived == Array(all[2...]) && fails.app.isEmpty && fails.bars == [.failed, .sent, .sent], "one fails: \(fails)")
  // Closed while the first is still under way: what is not at a friend is with the app, each once, in its order.
  for ends in [Ends.swiped, .done] {
    let cut = await three(two(), ends, takes: ends == .swiped ? 1 : 3)
    check(byFriend(cut.arrived + cut.app) == all && !cut.arrived.isEmpty && cut.app.count >= 2 && cut.told.isEmpty && cut.over, "closed, \(ends): \(cut)")
    check(cut.took < .seconds(8) && !cut.bars.contains(.next) && !cut.bars.contains(.sending), "closed, \(ends), its bars: \(cut)")
  }
  // Done with time enough: all sent, then it closes.
  let done = await three(two(), .done)
  check(done.arrived == all && done.app.isEmpty && done.over && done.took < .seconds(3), "Done: \(done)")
  // Done, one refused: it stays to be read.
  let read = await three(two(), .done, refuses: ["ben"])
  check(read.arrived.count == 4 && !read.over && read.bars == [.sent, .failed, .sent], "Done, one refused: \(read)")
  // A photo that hangs, swiped away: the others are with the app for each friend, it is told.
  let hangs = await three([Item("1", .file), Item("2", .hangs), Item("3", .file)], .swiped)
  check(byFriend(hangs.app + hangs.arrived) == ["mia 1", "mia 3", "ben 1", "ben 3", "zoe 1", "zoe 3"] && hangs.told == [false], "one hangs: \(hangs)")
  // No room for one friend's: told, the others' is there.
  let full = await three(two(), .swiped, takes: 1, noRoom: ["ben"])
  check(byFriend(full.arrived + full.app) == ["mia 1", "mia 2", "zoe 1", "zoe 2"] && full.told == [false, false], "no room: \(full)")
  // The same for the one under way: what did not go by the end is told, also where the state cannot be used.
  let first = await three(two(), .swiped, takes: 1, noRoom: ["mia"])
  check(byFriend(first.arrived + first.app) == ["mia 1", "ben 1", "ben 2", "zoe 1", "zoe 2"] && first.told == [false], "no room, the first: \(first)")
  let shut = await three([Item("1", .file), Item("2", .hangs)], .swiped, noRoom: ["mia", "ben", "zoe"], open: false)
  check(shut.app.isEmpty && shut.told.count == 4 && shut.over, "no room at all: \(shut)")
  let said = await three(two(), .done, takes: 3, noRoom: ["ben"])
  check(said.bars[1...] == [.failed, .queued] && !said.over && said.told.isEmpty, "no room, Done: \(said)")
}

/// iOS stops the process while a photo hangs, the sheet still open and nothing said of the background.
@MainActor func checkStopped() async {
  typealias Item = NSItemProvider
  for goesOn in [false, true] {
    try? FileManager.default.removeItem(at: ShareBridge.container!)
    world.begin(open: true, takes: 0, refuses: [], noRoom: [])
    var over = false
    let model = ShareModel(showTrim: { _ in }, done: { over = true })
    model.prepare([Item("1", .file), Item("2", .hangs), Item("3", .file)])
    model.inactive()
    check(time.held == 0, "nothing tapped, nothing to wait for")
    for friend in model.friends!.prefix(2) { model.give(to: friend) }
    try? await Task.sleep(for: .milliseconds(300))
    // Something lies over the app for a moment: the sheet stays, and iOS is asked for no more time than that.
    model.inactive()
    model.inactive()
    try? await Task.sleep(for: .milliseconds(50))
    check(time.held == 1, "held once: \(time.held)")
    model.active()
    try? await Task.sleep(for: .milliseconds(50))
    check(time.held == 0 && !over && model.sending, "here again")
    model.inactive()
    time.stop()
    if !goesOn {
      let (app, told) = appHasFor()
      check(app == ["mia 1", "ben 1"] && told == [false, false], "stopped: \(app) \(told)")
    }
    // Not stopped after all: what still came is with the app, and told is only what did not.
    model.cancel()
    while !over { try? await Task.sleep(for: .milliseconds(20)) }
    let (app, told) = appHasFor()
    if goesOn { check(app == ["mia 1", "mia 3", "ben 1", "ben 3"] && told == [false], "goes on: \(app) \(told)") }
  }
}

/// A video nothing can be made of: nothing of the share goes, also what lay in the group's outbox already.
@MainActor func checkRefused() async {
  try? FileManager.default.removeItem(at: ShareBridge.container!)
  world.begin(open: true, takes: 0, refuses: [], noRoom: [])
  VideoRefusal.next = .unreadable
  defer { VideoRefusal.next = nil }
  let model = ShareModel(showTrim: { _ in }, done: {})
  model.prepare([NSItemProvider("1", .file), NSItemProvider("2", .file, .movie)])
  model.give(to: ShareBridge.Friend())
  while model.sending { try? await Task.sleep(for: .milliseconds(20)) }
  let (app, told) = appHasFor()
  check(model.refused == .unreadable && app.isEmpty && told.isEmpty && world.arrived.isEmpty, "refused: \(app) \(told) \(world.arrived)")
}

/// Tapped while a video is still made small. iOS ends the process without a word: the app has it as it was shared, for each
/// friend, once the extension's minute is over. Not ended: it goes small, once, and nothing of the first stays.
@MainActor func checkMaking() async {
  typealias Item = NSItemProvider
  defer { (MediaFile.slow, MediaFile.makes) = (0, true) }
  for (ends, makes) in [(true, true), (false, true), (false, false)] {
    try? FileManager.default.removeItem(at: ShareBridge.container!)
    world.begin(open: true, takes: 0, refuses: [], noRoom: [])
    (MediaFile.slow, MediaFile.makes) = (1, makes)
    let model = ShareModel(showTrim: { _ in }, done: {})
    model.prepare([Item("1", .file, .movie)])
    // One before it is here, one while it is made.
    model.give(to: model.friends![0])
    try? await Task.sleep(for: .milliseconds(400))
    model.give(to: model.friends![1])
    check(appHasFor().sent.isEmpty, "the extension is at it")
    if ends {
      let (app, _) = appHasFor(at: Date() + 61)
      check(app == ["mia 1", "ben 1"], "ended: \(app)")
    }
    while model.sending { try? await Task.sleep(for: .milliseconds(20)) }
    let (app, told) = appHasFor(at: Date() + 61)
    let left = (try? FileManager.default.contentsOfDirectory(atPath: ShareBridge.outbox!.path)) ?? []
    if ends {
      check(world.arrived.isEmpty && app == ["mia 1", "ben 1"], "the app's, and only the app's: \(world.arrived) \(app)")
    } else if makes {
      check(world.arrived == ["mia", "ben"] && app.isEmpty && told.isEmpty && left.isEmpty, "made: \(world.arrived) \(app) \(told) \(left)")
    } else {
      check(world.arrived.isEmpty && app == ["mia 1", "ben 1"] && told.isEmpty, "not made: the app's: \(world.arrived) \(app) \(told)")
    }
  }
}

@MainActor func checkAll() async {
  await checkMaking()
  await checkThree()
  await checkStopped()
  await checkRefused()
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

