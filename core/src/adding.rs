//! Several people into a group at once (Oy spec 3.4): one change with everyone who can go in. Who cannot is left out with
//! the reason, never the others with them. The client is given back while the hub is asked (`shared`): Yos go out and
//! come in meanwhile, and the group may change.

use crate::shared::{self, Locked};
use crate::{retry_later, Client, Content, Error, Event};

/// Why someone was not added.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotAdded {
    /// The group has as many members as the hub lets it have.
    Full,
    /// Blocked here.
    Blocked,
    /// Their app is too old for sessions: nothing of the group would reach them.
    Outdated,
    /// Anything else: tried alone, it did not go.
    Failed,
}

/// What became of it. In neither: who was in the group already, as far as was known here; they are in it now.
#[derive(Debug, Default)]
pub struct Added {
    pub added: Vec<String>,
    pub left_out: Vec<(String, NotAdded)>,
    pub events: Vec<Event>,
}

/// How often the choice is made anew on a group that grew meanwhile.
const TRIES: usize = 4;

/// Adds whoever of `users` can go in, in their order. An error: nobody was added, as far as is known (closed as the hub
/// took it, the group says so with a later sync). `Refused(400)` may mean that the hub's limit is lower than the one
/// known here (`Client::set_group_size`): ask it, then again.
pub fn add_each<L: Locked<Content = Content>>(locked: &L, group: &str, users: &[String]) -> Result<Added, L::Error> {
    let mut events = Vec::new();
    if locked.step(|c| c.stored_groups().iter().any(|id| id == group))? {
        events = shared::fetch_stored_group(locked, group)?;
    }
    match add_all(&mut Behind(locked), group, users) {
        Ok(mut done) => {
            events.append(&mut done.events);
            Ok(Added { events, ..done })
        }
        Err(error) => {
            if !events.is_empty() {
                locked.keep(events);
            }
            Err(error)
        }
    }
}

/// What the choice goes by.
trait Knows {
    fn members(&self, group: &str) -> Option<Vec<String>>;
    fn size(&self) -> usize;
    fn why_not(&self, user: &str) -> Option<NotAdded>;
}

/// What adding asks of a client, for the tests without one. The outer error is the lock's: no step runs any more.
trait Grows {
    type Error: From<Error>;
    /// `choose`, and the limit it went by.
    fn choose(&mut self, group: &str, users: &[String]) -> Result<(crate::Result<Choice>, usize), Self::Error>;
    fn add(&mut self, group: &str, users: &[String]) -> Result<crate::Result<Vec<Event>>, Self::Error>;
}

/// A client behind its lock.
struct Behind<'a, L>(&'a L);

impl<L: Locked<Content = Content>> Grows for Behind<'_, L> {
    type Error = L::Error;

    fn choose(&mut self, group: &str, users: &[String]) -> Result<(crate::Result<Choice>, usize), L::Error> {
        self.0.step(|c| (choose(&*c, group, users), c.group_size()))
    }

    fn add(&mut self, group: &str, users: &[String]) -> Result<crate::Result<Vec<Event>>, L::Error> {
        shared::add_to_group(self.0, group, users)
    }
}

impl Knows for Client {
    fn members(&self, group: &str) -> Option<Vec<String>> {
        self.groups().into_iter().find(|g| g.id == group && !g.left).map(|g| g.members)
    }

    fn size(&self) -> usize {
        self.group_size()
    }

    fn why_not(&self, user: &str) -> Option<NotAdded> {
        let contact = self.contact_info(user)?;
        match (contact.blocked, contact.outdated) {
            (true, _) => Some(NotAdded::Blocked),
            (_, true) => Some(NotAdded::Outdated),
            _ => None,
        }
    }
}

type LeftOut = Vec<(String, NotAdded)>;
/// Who goes in, who does not and why, and who is in already.
type Choice = (Vec<String>, LeftOut, Vec<String>);

/// The choice by the group as it is known now.
fn choose(client: &impl Knows, group: &str, users: &[String]) -> crate::Result<Choice> {
    let members = client.members(group).ok_or(Error::Protocol("not in this group"))?;
    let room = client.size().saturating_sub(members.len());
    let (mut go, mut out, mut known) = (Vec::<String>::new(), LeftOut::new(), Vec::new());
    for user in users.iter().map(|user| user.to_ascii_lowercase()) {
        if go.contains(&user) || known.contains(&user) || out.iter().any(|(u, _)| *u == user) {
            continue;
        }
        match client.why_not(&user) {
            Some(why) => out.push((user, why)),
            None if members.contains(&user) => known.push(user),
            None if go.len() == room => out.push((user, NotAdded::Full)),
            None => go.push(user),
        }
    }
    Ok((go, out, known))
}

fn add_all<G: Grows>(client: &mut G, group: &str, users: &[String]) -> Result<Added, G::Error> {
    let mut limit = 0;
    for _ in 0..TRIES {
        let (chosen, size) = client.choose(group, users)?;
        let (go, left_out, known) = chosen?;
        limit = size;
        // Who is in as far as is known here may have left meanwhile: the change goes by the hub's group.
        let asked = [&go[..], &known].concat();
        if asked.is_empty() {
            return Ok(Added { left_out, ..Default::default() });
        }
        match client.add(group, &asked)? {
            Ok(events) => return Ok(Added { added: go, left_out, events }),
            // It grew meanwhile, and is known so now: chosen anew.
            Err(Error::GroupFull(_)) => {}
            Err(error) if asked.len() == 1 || for_all(&error) => return Err(error.into()),
            Err(_) => {
                let mut done = one_by_one(client, group, asked, left_out)?;
                done.added.retain(|user| go.contains(user));
                return Ok(done);
            }
        }
    }
    Err(Error::GroupFull(limit).into())
}

/// Not about one of them: none would go now.
fn for_all(error: &Error) -> bool {
    retry_later(error)
        || matches!(
            error,
            Error::Refused(400 | 401)
                | Error::Replaced
                | Error::State
                | Error::Protocol(
                    "not in this group" | "the group changed meanwhile" | "the group changed too often meanwhile"
                )
        )
}

/// One of them does not go, and the hub does not say who: each alone.
fn one_by_one<G: Grows>(client: &mut G, group: &str, go: Vec<String>, left_out: LeftOut) -> Result<Added, G::Error> {
    let mut done = Added { left_out, ..Default::default() };
    let mut over = false;
    for user in go {
        if over {
            done.left_out.push((user, NotAdded::Failed));
            continue;
        }
        match client.add(group, std::slice::from_ref(&user)) {
            Ok(Ok(events)) => {
                done.events.extend(events);
                done.added.push(user);
            }
            Ok(Err(Error::GroupFull(_))) => done.left_out.push((user, NotAdded::Full)),
            Ok(Err(error)) => {
                over = for_all(&error);
                done.left_out.push((user, NotAdded::Failed));
            }
            Err(error) if done.added.is_empty() => return Err(error),
            // Who is in is in, and is said to be.
            Err(_) => {
                over = true;
                done.left_out.push((user, NotAdded::Failed));
            }
        }
    }
    Ok(done)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A group at a hub that takes `size`, and what is said of whom.
    #[derive(Default)]
    struct Fake {
        members: Vec<String>,
        size: usize,
        why: Vec<(&'static str, NotAdded)>,
        /// Join as the next change is made.
        joins: Vec<String>,
        /// Never goes, whoever goes with them.
        poison: Option<&'static str>,
        fails: Option<Error>,
        /// No step runs once so many changes were asked for.
        closes: Option<usize>,
        changes: Vec<usize>,
    }

    impl Knows for Fake {
        fn members(&self, _: &str) -> Option<Vec<String>> {
            Some(self.members.clone())
        }

        fn size(&self) -> usize {
            self.size
        }

        fn why_not(&self, user: &str) -> Option<NotAdded> {
            self.why.iter().find(|(u, _)| *u == user).map(|(_, why)| *why)
        }
    }

    impl Grows for Fake {
        type Error = Error;

        fn choose(&mut self, group: &str, users: &[String]) -> Result<(crate::Result<Choice>, usize), Error> {
            Ok((choose(&*self, group, users), self.size))
        }

        fn add(&mut self, _: &str, users: &[String]) -> Result<crate::Result<Vec<Event>>, Error> {
            if self.closes == Some(self.changes.len()) {
                return Err(Error::State);
            }
            self.members.append(&mut self.joins);
            self.changes.push(users.len());
            if let Some(error) = &self.fails {
                return Ok(Err(error.clone()));
            }
            let users: Vec<String> = users.iter().filter(|user| !self.members.contains(user)).cloned().collect();
            if self.members.len() + users.len() > self.size {
                return Ok(Err(Error::GroupFull(self.size)));
            }
            if users.iter().any(|u| Some(u.as_str()) == self.poison) {
                return Ok(Err(Error::Protocol("a group answer")));
            }
            self.members.extend(users);
            Ok(Ok(Vec::new()))
        }
    }

    fn names(names: &[&str]) -> Vec<String> {
        names.iter().map(|n| (*n).to_owned()).collect()
    }

    fn of(size: usize) -> Fake {
        Fake { members: names(&["me", "ann"]), size, ..Default::default() }
    }

    #[test]
    fn everyone_goes_in_one_change() {
        let mut g = of(50);
        let many: Vec<String> = (0..48).map(|i| format!("f{i}")).collect();
        let done = add_all(&mut g, "g", &many).unwrap();
        assert_eq!((done.added.len(), done.left_out.len(), g.members.len()), (48, 0, 50));
        assert_eq!(g.changes, [48]);
    }

    #[test]
    fn who_cannot_is_left_out_with_the_reason_and_the_others_go() {
        let mut g = Fake { why: vec![("bad", NotAdded::Blocked), ("old", NotAdded::Outdated)], ..of(4) };
        let done = add_all(&mut g, "g", &names(&["ANN", "bad", "b", "old", "B", "c", "d"])).unwrap();
        assert_eq!(done.added, names(&["b", "c"]), "a member, and one named twice, is nobody new");
        let out = [("bad", NotAdded::Blocked), ("old", NotAdded::Outdated), ("d", NotAdded::Full)];
        assert_eq!(done.left_out, out.map(|(u, why)| (u.to_owned(), why)));
    }

    #[test]
    fn a_known_member_is_asked_about_too_but_for_one_who_cannot() {
        let mut g = Fake { why: vec![("ann", NotAdded::Blocked)], ..of(4) };
        let done = add_all(&mut g, "g", &names(&["ann", "me", "b"])).unwrap();
        assert_eq!((done.added, done.left_out), (names(&["b"]), vec![("ann".into(), NotAdded::Blocked)]));
        assert_eq!(g.changes, [2], "b, and me at the hub");
    }

    #[test]
    fn a_group_past_the_limit_takes_nobody_and_the_hub_is_not_asked() {
        let mut g = Fake { members: (0..25).map(|i| format!("m{i}")).collect(), ..of(20) };
        let done = add_all(&mut g, "g", &names(&["b"])).unwrap();
        assert_eq!((done.added.len(), done.left_out), (0, vec![("b".into(), NotAdded::Full)]));
        assert!(g.changes.is_empty());
    }

    #[test]
    fn a_group_that_grew_meanwhile_takes_who_still_fits() {
        let mut g = Fake { joins: names(&["x"]), ..of(4) };
        let done = add_all(&mut g, "g", &names(&["b", "c"])).unwrap();
        assert_eq!((done.added, done.left_out), (names(&["b"]), vec![("c".into(), NotAdded::Full)]));
    }

    #[test]
    fn one_that_does_not_go_never_holds_the_others() {
        let mut g = Fake { poison: Some("c"), ..of(20) };
        let done = add_all(&mut g, "g", &names(&["b", "c", "d"])).unwrap();
        assert_eq!((done.added, done.left_out), (names(&["b", "d"]), vec![("c".into(), NotAdded::Failed)]));
    }

    #[test]
    fn closed_in_between_who_is_in_is_said_to_be() {
        // The one change for all, then b alone, then no more.
        let mut g = Fake { poison: Some("c"), closes: Some(2), ..of(20) };
        let done = add_all(&mut g, "g", &names(&["b", "c", "d"])).unwrap();
        let out = names(&["c", "d"]).into_iter().map(|u| (u, NotAdded::Failed)).collect::<Vec<_>>();
        assert_eq!((done.added, done.left_out), (names(&["b"]), out));
        let mut g = Fake { closes: Some(0), ..of(20) };
        assert_eq!(add_all(&mut g, "g", &names(&["b", "c"])).unwrap_err(), Error::State);
    }

    #[test]
    fn without_the_hub_it_is_an_error_after_one_try() {
        let meanwhile = Error::Protocol("the group changed meanwhile");
        for error in [Error::Network("no".into()), Error::Refused(400), Error::Refused(503), Error::Replaced, meanwhile]
        {
            let mut g = Fake { fails: Some(error.clone()), ..of(20) };
            assert_eq!(add_all(&mut g, "g", &names(&["b", "c"])).unwrap_err(), error);
            assert_eq!(g.changes, [2]);
        }
    }
}
