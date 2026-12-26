//! Several people into a group at once (Oy spec 3.4): one change with everyone who can go in. Who cannot is left out with
//! the reason, never the others with them.

use crate::{retry_later, Client, Error, Event, Result};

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

/// What became of it. Who was in the group already is in neither.
#[derive(Debug, Default)]
pub struct Added {
    pub added: Vec<String>,
    pub left_out: Vec<(String, NotAdded)>,
    pub events: Vec<Event>,
}

/// How often the choice is made anew on a group that grew meanwhile.
const TRIES: usize = 4;

pub trait AddToGroup {
    /// Adds whoever of `users` can go in, in their order. An error: nobody was added. `Refused(400)` may mean that the
    /// hub's limit is lower than the one known here (`Client::set_group_size`): ask it, then again.
    fn add_each(&mut self, group: &str, users: &[String]) -> Result<Added>;
}

impl AddToGroup for Client {
    fn add_each(&mut self, group: &str, users: &[String]) -> Result<Added> {
        let mut events = Vec::new();
        if self.stored_groups().iter().any(|id| id == group) {
            events = self.fetch_stored_group(group)?;
        }
        let mut done = add_all(self, group, users)?;
        events.append(&mut done.events);
        Ok(Added { events, ..done })
    }
}

/// What adding asks of a client, for the tests without one.
trait Grows {
    fn members(&self, group: &str) -> Option<Vec<String>>;
    fn size(&self) -> usize;
    fn why_not(&self, user: &str) -> Option<NotAdded>;
    fn add(&mut self, group: &str, users: &[String]) -> Result<Vec<Event>>;
}

impl Grows for Client {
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

    fn add(&mut self, group: &str, users: &[String]) -> Result<Vec<Event>> {
        self.add_to_group(group, users)
    }
}

type LeftOut = Vec<(String, NotAdded)>;

/// Who goes in, and who does not and why, by the group as it is known now.
fn choose(client: &impl Grows, group: &str, users: &[String]) -> Result<(Vec<String>, LeftOut)> {
    let members = client.members(group).ok_or(Error::Protocol("not in this group"))?;
    let room = client.size().saturating_sub(members.len());
    let (mut go, mut out) = (Vec::<String>::new(), LeftOut::new());
    for user in users.iter().map(|user| user.to_ascii_lowercase()) {
        if members.contains(&user) || go.contains(&user) || out.iter().any(|(u, _)| *u == user) {
            continue;
        }
        match client.why_not(&user) {
            Some(why) => out.push((user, why)),
            None if go.len() == room => out.push((user, NotAdded::Full)),
            None => go.push(user),
        }
    }
    Ok((go, out))
}

fn add_all(client: &mut impl Grows, group: &str, users: &[String]) -> Result<Added> {
    for _ in 0..TRIES {
        let (go, left_out) = choose(client, group, users)?;
        if go.is_empty() {
            return Ok(Added { left_out, ..Default::default() });
        }
        match client.add(group, &go) {
            Ok(events) => return Ok(Added { added: go, left_out, events }),
            // It grew meanwhile, and is known so now: chosen anew.
            Err(Error::GroupFull(_)) => {}
            Err(error) if go.len() == 1 || for_all(&error) => return Err(error),
            Err(_) => return Ok(one_by_one(client, group, go, left_out)),
        }
    }
    Err(Error::GroupFull(client.size()))
}

/// Not about one of them: none would go now.
fn for_all(error: &Error) -> bool {
    retry_later(error)
        || matches!(
            error,
            Error::Refused(400 | 401) | Error::Replaced | Error::State | Error::Protocol("not in this group")
        )
}

/// One of them does not go, and the hub does not say who: each alone.
fn one_by_one(client: &mut impl Grows, group: &str, go: Vec<String>, left_out: LeftOut) -> Added {
    let mut done = Added { left_out, ..Default::default() };
    let mut over = false;
    for user in go {
        if over {
            done.left_out.push((user, NotAdded::Failed));
            continue;
        }
        match client.add(group, std::slice::from_ref(&user)) {
            Ok(events) => {
                done.events.extend(events);
                done.added.push(user);
            }
            Err(Error::GroupFull(_)) => done.left_out.push((user, NotAdded::Full)),
            Err(error) => {
                over = for_all(&error);
                done.left_out.push((user, NotAdded::Failed));
            }
        }
    }
    done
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
        changes: Vec<usize>,
    }

    impl Grows for Fake {
        fn members(&self, _: &str) -> Option<Vec<String>> {
            Some(self.members.clone())
        }

        fn size(&self) -> usize {
            self.size
        }

        fn why_not(&self, user: &str) -> Option<NotAdded> {
            self.why.iter().find(|(u, _)| *u == user).map(|(_, why)| *why)
        }

        fn add(&mut self, _: &str, users: &[String]) -> Result<Vec<Event>> {
            self.members.append(&mut self.joins);
            self.changes.push(users.len());
            if let Some(error) = &self.fails {
                return Err(error.clone());
            }
            if self.members.len() + users.len() > self.size {
                return Err(Error::GroupFull(self.size));
            }
            if users.iter().any(|u| Some(u.as_str()) == self.poison) {
                return Err(Error::Protocol("a group answer"));
            }
            self.members.extend_from_slice(users);
            Ok(Vec::new())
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
    fn without_the_hub_it_is_an_error_after_one_try() {
        for error in [Error::Network("no".into()), Error::Refused(400), Error::Refused(503), Error::Replaced] {
            let mut g = Fake { fails: Some(error.clone()), ..of(20) };
            assert_eq!(add_all(&mut g, "g", &names(&["b", "c"])).unwrap_err(), error);
            assert_eq!(g.changes, [2]);
        }
    }
}
