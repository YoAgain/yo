import YoCore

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
