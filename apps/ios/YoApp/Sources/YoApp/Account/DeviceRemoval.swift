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

/// Lets the new device in, on a full account in place of `replacing`. That one goes only once the hub said the code still
/// takes an answer (`check`), and `freed` notes it at once: whatever happens then, the next try takes no second one.
/// False: the code is over (expired or used).
@MainActor
func linkedMakingRoom(
  replacing: UInt8?, check: () async throws -> Void, remove: (UInt8) async throws -> Void, freed: () -> Void,
  approve: () async throws -> Void
) async throws -> Bool {
  if let replacing {
    guard try await codeTaken(check) else { return false }
    try await remove(replacing)
    freed()
  }
  return try await codeTaken(approve)
}

/// False where the hub says the code is over (404 or 409).
@MainActor
private func codeTaken(_ ask: () async throws -> Void) async throws -> Bool {
  do {
    try await ask()
    return true
  } catch YoError.Refused(let status) where status == 404 || status == 409 {
    return false
  }
}
