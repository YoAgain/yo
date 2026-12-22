//! What becomes of a registration that did not come through (a link, a sign-in, a new account), the same for the apps
//! and the CLI. One the hub refused for good is not left where a later start finishes it; one found at a start is
//! finished only if it is this person's still: the hub took it, or its name is free (a new account's, lost otherwise).

use crate::statedb::StateDb;
use crate::{Client, Error, Result, Transport};

/// A registration answered with `error`: past the account's devices (`DeviceLimit`) its state goes from `db`. Any other
/// error leaves it, since the hub may have taken the device, and a new account's name with it.
pub fn answered(db: &StateDb, error: Error) -> Error {
    match (&error, matches!(error, Error::DeviceLimit(_)).then(|| db.clear())) {
        (_, Some(Err(kept))) => kept,
        _ => error,
    }
}

/// At an opening: finishes the registration `client` still waits for, its state in `db`. `Error::State`, with nothing
/// left in `db`: a link or a sign-in that never got to the hub, maybe given up long ago (also one that a build of before
/// left). The hub not reachable, or busy (`429`, `5xx`): nothing is decided, and the next opening asks again.
pub fn finish_at_opening(client: &mut Client, http: &dyn Transport, db: &StateDb) -> Result<()> {
    if !client.is_registering() {
        return Ok(());
    }
    if left_behind(client, http)? {
        db.clear()?;
        return Err(Error::State);
    }
    client.finish_registration().map_err(|error| answered(db, error))
}

/// Whether the hub never took this registration, and its name is someone's already: a link or a sign-in into an account
/// (or a new name lost to another). A new account's has its name still free.
fn left_behind(client: &mut Client, http: &dyn Transport) -> Result<bool> {
    match client.own_devices() {
        // The hub does not know the device.
        Err(Error::Refused(401)) => {}
        // It does: its answer was lost (or, on a hub of before, it has no list), or it was taken out since.
        Ok(_) | Err(Error::Refused(404) | Error::Replaced) => return Ok(false),
        Err(error) => return Err(error),
    }
    let Some(name) = client.username().map(str::to_owned) else { return Ok(false) };
    match Client::username_free(http, &name) {
        Ok(free) => Ok(!free),
        // A name the hub gives only with an attestation: free, as one taken is said first.
        Err(Error::Refused(400)) => Ok(false),
        Err(error) => Err(error),
    }
}
