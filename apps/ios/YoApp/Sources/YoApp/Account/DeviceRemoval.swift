import YoCore

/// Takes a device out of the account. One that is gone already (its removal's answer was lost, or another device took it
/// out) counts as taken out: the hub knows none of that number (404) and the devices asked for anew do not have it.
/// Those come back then, nil where it went now. A 404 alone does not say so, any request of a removal may get one. Else
/// the error, and the device stays listed.
@MainActor
func deviceRemoved<Listed: Sendable>(
  _ number: UInt8, remove: () async throws -> Void, reload: () async throws -> Listed, numbers: (Listed) -> [UInt8]
) async throws -> Listed? {
  do {
    try await remove()
    return nil
  } catch YoError.Refused(let status) where status == 404 {
    let now = try await reload()
    guard !numbers(now).contains(number) else { throw YoError.Refused(status: status) }
    return now
  }
}
