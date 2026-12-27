//! Groups (spec 3.4): Signal's Groups v2 at the hub, zkgroup. The hub keeps each group encrypted with its revision;
//! members change it one revision on (the hub's compare and swap settles two at once), Yos go over the members'
//! sessions, sealed with group send endorsements where the sender lacks a member's profile key.

use yo_core::adding::{add_each, NotAdded};
use yo_core::shared::Locked;
use yo_core::SendYo;
use yo_core::{Client, Content, Event};
use yo_tests::{random_u64, register, username, Http, TestHub};

fn people(hub: &TestHub, n: usize) -> Vec<Client> {
    let base = random_u64() % 1_000_000_000;
    (0..n as u64).map(|i| register(Http::new(hub.url()), &username(base + i * 7), None)).collect()
}

/// A hub that lets an account have more than one device.
fn several_devices() -> TestHub {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().add_devices = true;
    TestHub::start_with(config, "127.0.0.1:0")
}

/// Another device of `client`'s account.
fn second_device(http: std::sync::Arc<Http>, name: &str, client: &Client) -> Client {
    let push = oyip::net::api::Push::none();
    Client::register_username(http, name, Some(client.account_secret()), None, push).unwrap()
}

/// What a client gets in a few rounds of its inbox.
fn take(c: &mut Client) -> Vec<Event> {
    (0..3).flat_map(|_| c.sync(0).unwrap()).collect()
}

/// The group Yos in events: (group, from).
fn group_yos(events: &[Event]) -> Vec<(String, String)> {
    events
        .iter()
        .filter_map(|e| match e {
            Event::GroupMessage { group, user, content: Content::Yo, .. } => Some((group.clone(), user.clone())),
            _ => None,
        })
        .collect()
}

fn view(c: &Client, id: &str) -> yo_core::groups::GroupView {
    c.groups().into_iter().find(|g| g.id == id).expect("the group")
}

fn ids(cs: &[&Client]) -> Vec<String> {
    let mut ids: Vec<String> = cs.iter().map(|c| c.user_id().to_owned()).collect();
    ids.sort();
    ids
}

/// Ann makes a group with Ben and Cleo, who do not know each other: everyone fetches the same group from the hub,
/// each Yo reaches the other two, and nobody becomes a 1:1 chat of anyone through it. Both say yes (their keys into
/// their entries, spec 3.4); Ben has no profile key of Cleo's yet: his Yo to her goes sealed on the group's send
/// endorsement, which the hub issues for members with their key only.
#[test]
fn a_group_yo_reaches_every_member_also_without_their_profile_key() {
    let hub = TestHub::start();
    let mut p = people(&hub, 3);
    let [a, b, c] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("FAMILY", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    for x in [&mut *b, &mut *c] {
        let events = take(x);
        assert!(events.iter().any(|e| matches!(e, Event::GroupChanged { group } if *group == id)));
    }
    for x in [&*a, &*b, &*c] {
        let g = view(x, &id);
        assert_eq!((g.name.as_str(), g.revision, g.left), ("FAMILY", 1, false));
        assert_eq!(g.members, ids(&[a, b, c]));
    }
    a.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(b)), [(id.clone(), a.user_id().to_owned())]);
    assert_eq!(group_yos(&take(c)), [(id.clone(), a.user_id().to_owned())]);
    // Cleo says yes first, then Ben: his answer has her keyed, so endorsed.
    c.accept_group(&id).unwrap();
    b.accept_group(&id).unwrap();
    let endorsed = b.endorsed_deliveries();
    b.send_group(&id, Content::Yo).unwrap();
    let to_c = take(c);
    assert_eq!(group_yos(&to_c), [(id.clone(), b.user_id().to_owned())]);
    assert_eq!(group_yos(&take(a)), [(id.clone(), b.user_id().to_owned())]);
    assert!(b.endorsed_deliveries() > endorsed, "sealed on endorsements: {:?}", b.drop_reasons());
    // Ben is no chat of Cleo's: no NewChat, no 1:1 message.
    assert!(!to_c.iter().any(|e| matches!(e, Event::NewChat { .. } | Event::Message { content: Content::Yo, .. })));
}

/// Added, removed, renamed, left: everyone in it before and after fetches the new revision; who is out sees the group
/// as left, gets nothing more and cannot change it. Ben and Dana, strangers, said yes: he tells of his leaving sealed on
/// the group's endorsements, never signed.
#[test]
fn members_come_and_go_and_who_is_out_gets_nothing() {
    let hub = TestHub::start();
    let base = random_u64() % 1_000_000_000;
    let lines: Vec<_> = (0..4).map(|_| Http::new(hub.url())).collect();
    let mut p: Vec<Client> =
        (0..4u64).map(|i| register(lines[i as usize].clone(), &username(base + i * 7), None)).collect();
    let [a, b, c, d] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("CREW", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    a.add_to_group(&id, &[d.user_id().to_owned()]).unwrap();
    take(d);
    assert_eq!(view(d, &id).members, ids(&[a, b, c, d]));
    a.remove_from_group(&id, &[c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    take(d);
    assert!(view(c, &id).left, "removed");
    assert_eq!(view(b, &id).members, ids(&[a, b, d]));
    // A Yo after it: to Ben and Dana, not to Cleo.
    a.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(b)).len(), 1);
    assert_eq!(group_yos(&take(d)).len(), 1);
    assert!(group_yos(&take(c)).is_empty());
    // Cleo cannot send to it nor add herself back.
    assert!(c.send_group(&id, Content::Yo).is_err());
    assert!(c.add_to_group(&id, &[c.user_id().to_owned()]).is_err());
    // Dana renames it, Ben leaves.
    d.rename_group(&id, "GANG").unwrap();
    for _ in 0..2 {
        for x in [&mut *b, &mut *d] {
            x.accept_group(&id).unwrap();
            take(x);
        }
        take(a);
    }
    let named = signed_to(&lines[1], a) + signed_to(&lines[1], d);
    let before = view(d, &id).revision;
    b.leave_group(&id).unwrap();
    assert_eq!(signed_to(&lines[1], a) + signed_to(&lines[1], d), named, "his leaving names nobody");
    take(a);
    take(d);
    assert!(view(b, &id).left);
    for x in [&*a, &*d] {
        let g = view(x, &id);
        assert_eq!((g.name.as_str(), g.revision, g.members.clone()), ("GANG", before + 1, ids(&[a, d])));
    }
}

/// Two members change the group at once, each from the same revision and neither seeing the other's first: the hub
/// takes one, refuses the other (`409`, the group as it is), which is made again on top of it. Both changes stand.
#[test]
fn two_changes_at_once_are_settled_by_the_hub() {
    let hub = TestHub::start();
    let mut p = people(&hub, 4);
    let [a, b, c, d] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("ONE", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    // Neither reads before changing.
    a.rename_group(&id, "TWO").unwrap();
    b.add_to_group(&id, &[d.user_id().to_owned()]).unwrap();
    let g = view(b, &id);
    assert_eq!((g.name.as_str(), g.revision), ("TWO", 3), "made again on Ann's");
    assert!(g.members.contains(&d.user_id().to_owned()));
    let all = ids(&[a, b, c, d]);
    for x in [&mut *a, &mut *c, &mut *d] {
        take(x);
        let g = view(x, &id);
        assert_eq!((g.name.as_str(), g.revision, g.members.clone()), ("TWO", 3, all.clone()));
    }
}

/// A group a stranger added this account to is a request until a yes; one a contact (who has its profile key) added
/// it to is joined at once.
#[test]
fn a_strangers_group_is_a_request_a_contacts_is_joined() {
    let hub = TestHub::start();
    let mut p = people(&hub, 3);
    let [a, b, c] = p.as_mut_slice() else { unreachable!() };
    // Ben writes to Ann: Ann is his contact and gets his profile key.
    b.send_yo(a.user_id()).unwrap();
    take(a);
    take(b);
    let (id, _) = a.create_group("MIXED", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    assert!(view(a, &id).accepted);
    assert!(view(b, &id).accepted, "added by a contact holding his key");
    assert!(!view(c, &id).accepted, "added by a stranger: a request");
    // A Yo into it shows, as part of the request.
    a.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(c)).len(), 1);
    c.accept_group(&id).unwrap();
    assert!(view(c, &id).accepted);
    // Her yes put her profile key into her entry: another device of hers would see it joined.
    c.rename_group(&id, "YES").unwrap();
    take(a);
    assert_eq!(view(a, &id).name, "YES");
}

/// At most 20 accounts in a group, its maker among them, until the app gives the client the hub's limit.
#[test]
fn a_group_has_twenty_members_at_most() {
    let hub = TestHub::start();
    let mut p = people(&hub, 1);
    let a = &mut p[0];
    let others: Vec<String> = (1..=20u32).map(|i| format!("{i:032x}")).collect();
    assert!(a.create_group("TOO MANY", &others).is_err());
    assert!(a.groups().is_empty());
}

/// Past 20 where the hub says so: the app asks it and tells the client; one more than the hub takes is refused.
#[test]
fn a_group_grows_to_the_size_the_hub_names() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().group_size = 23;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let mut p = people(&hub, 24);
    let all: Vec<String> = p.iter().map(|c| c.user_id().to_owned()).collect();
    assert_eq!(p[0].group_size(), 20);
    let size = Client::hub_group_size(&*Http::new(hub.url())).unwrap();
    assert_eq!(size, 23);
    p[0].set_group_size(size);
    let id = p[0].create_group("LARGE", &all[1..22]).unwrap().0;
    p[0].add_to_group(&id, &all[22..23]).unwrap();
    let refused = p[0].add_to_group(&id, &all[23..]);
    assert!(matches!(refused, Err(yo_core::Error::GroupFull(23))), "{refused:?}");
    p[0].set_group_size(100);
    assert!(p[0].add_to_group(&id, &all[23..]).is_err(), "the hub holds its limit by itself");
    p[0].send_group(&id, Content::Yo).unwrap();
    for c in &mut p[1..23] {
        assert_eq!(group_yos(&take(c)).len(), 1);
        assert_eq!(view(c, &id).members.len(), 23);
    }
    // A member that never asked for the limit still renames and leaves.
    p[5].accept_group(&id).unwrap();
    p[5].rename_group(&id, "STILL").unwrap();
    p[5].leave_group(&id).unwrap();
    take(&mut p[0]);
    assert_eq!((view(&p[0], &id).members.len(), view(&p[0], &id).name.as_str()), (22, "STILL"));
}

/// A client nobody shares, as the steps that give it back want one.
struct Alone<'a>(std::cell::RefCell<&'a mut Client>);

impl Locked for Alone<'_> {
    type Content = Content;
    type Error = yo_core::Error;

    fn step<T>(&self, step: impl FnOnce(&mut Client) -> T) -> yo_core::Result<T> {
        Ok(step(&mut self.0.borrow_mut()))
    }
}

/// Several at once at a real hub: whoever fits goes in, in one change; a blocked one and who is past the limit are named,
/// and every one that came in gets the group's Yos.
#[test]
fn several_are_added_at_once_and_one_left_out_holds_nobody() {
    let mut config = oy_hub::config::Config::for_tests();
    config.yo_mut().group_size = 4;
    let hub = TestHub::start_with(config, "127.0.0.1:0");
    let mut p = people(&hub, 6);
    let all: Vec<String> = p.iter().map(|c| c.user_id().to_owned()).collect();
    p[0].set_group_size(4);
    let id = p[0].create_group("SOME", &all[1..2]).unwrap().0;
    p[0].set_blocked(&all[2], true).unwrap();
    let done = add_each(&Alone((&mut p[0]).into()), &id, &all[1..]).unwrap();
    assert_eq!(done.added, all[3..5]);
    assert_eq!(done.left_out, [(all[2].clone(), NotAdded::Blocked), (all[5].clone(), NotAdded::Full)]);
    let group = view(&p[0], &id);
    assert_eq!((group.members.len(), group.revision), (4, 2), "one change");
    p[0].send_group(&id, Content::Yo).unwrap();
    for (i, yos) in [(1, 1), (2, 0), (3, 1), (4, 1), (5, 0)] {
        assert_eq!(group_yos(&take(&mut p[i])).len(), yos, "{i}");
    }
}

/// One left, and the word of it is not here yet: added again they are in, not taken for one that is in already. Alone, and
/// with one more.
#[test]
fn one_who_left_unknown_here_is_added_all_the_same() {
    for more in [false, true] {
        let hub = TestHub::start();
        let mut p = people(&hub, 4);
        let all: Vec<String> = p.iter().map(|c| c.user_id().to_owned()).collect();
        let id = p[0].create_group("BACK", &all[1..3]).unwrap().0;
        take(&mut p[2]);
        p[2].accept_group(&id).unwrap();
        take(&mut p[0]);
        p[2].leave_group(&id).unwrap();
        assert!(view(&p[2], &id).left);
        assert!(view(&p[0], &id).members.contains(&all[2]), "not known here yet");
        let users = if more { &all[2..] } else { &all[2..3] };
        let done = add_each(&Alone((&mut p[0]).into()), &id, users).unwrap();
        assert_eq!(done.left_out, []);
        for (i, c) in p.iter_mut().enumerate().take(users.len() + 2) {
            take(c);
            let group = view(c, &id);
            assert!(!group.left && group.members.contains(&all[2]), "more {more}, {i}: {:?}", group.members);
            assert_eq!(group.members.len(), users.len() + 2, "more {more}, {i}");
        }
    }
}

/// One blocked here left, and the word of it is not here yet: added again they stay out and are named as blocked. Alone,
/// and with one more, who goes in.
#[test]
fn one_blocked_who_left_unknown_here_stays_out_and_is_named() {
    for more in [false, true] {
        let hub = TestHub::start();
        let mut p = people(&hub, 4);
        let all: Vec<String> = p.iter().map(|c| c.user_id().to_owned()).collect();
        let id = p[0].create_group("BLOCKED", &all[1..3]).unwrap().0;
        take(&mut p[2]);
        p[2].accept_group(&id).unwrap();
        take(&mut p[0]);
        p[0].set_blocked(&all[2], true).unwrap();
        p[2].leave_group(&id).unwrap();
        assert!(view(&p[0], &id).members.contains(&all[2]), "not known here yet");
        let users = if more { &all[2..] } else { &all[2..3] };
        let done = add_each(&Alone((&mut p[0]).into()), &id, users).unwrap();
        take(&mut p[2]);
        assert!(view(&p[2], &id).left, "more {more}: still out");
        assert_eq!(done.left_out, [(all[2].clone(), NotAdded::Blocked)], "more {more}");
        assert_eq!(done.added, users[1..], "more {more}");
        for i in [0, 1] {
            take(&mut p[i]);
            let group = view(&p[i], &id);
            assert!(!group.members.contains(&all[2]), "more {more}, {i}");
            assert_eq!(group.members.len(), users.len() + 1, "more {more}, {i}");
        }
    }
}

/// With `group_send` enabled on the client against a hub that answers 404 (switched off, or no mesh), the first
/// `/v1/group-send` attempt turns `group_send` off and delivers the same Yo pairwise to every member at once.
#[test]
fn group_send_falls_back_to_pairwise_on_404() {
    let hub = TestHub::start();
    assert!(!Client::hub_group_send(&*Http::new(hub.url())).unwrap());
    let mut p = people(&hub, 5);
    let others: Vec<String> = p[1..].iter().map(|c| c.user_id().to_owned()).collect();
    let (id, _) = p[0].create_group("FIVE", &others).unwrap();
    for c in &mut p[1..] {
        take(c);
        c.accept_group(&id).unwrap();
        // Each member writes once so p[0] sees their `With 257` capability.
        c.send_group(&id, Content::Yo).unwrap();
    }
    take(&mut p[0]);
    for c in &mut p[1..] {
        take(c);
    }
    p[0].set_group_send(true).unwrap();
    assert!(p[0].group_send());
    // First send distributes sender keys pairwise; second attempts `/v1/group-send`, gets 404, turns off and falls back.
    p[0].send_group(&id, Content::Yo).unwrap();
    for c in &mut p[1..] {
        assert_eq!(group_yos(&take(c)).len(), 1);
    }
    p[0].send_group(&id, Content::Yo).unwrap();
    assert!(!p[0].group_send(), "404 on /v1/group-send switches group_send off");
    for c in &mut p[1..] {
        assert_eq!(group_yos(&take(c)).len(), 1, "still delivered pairwise on 404");
    }
}

/// The last member leaving ends the group at the hub, without an error. Who left before had said yes: the word of it goes
/// sealed on the group's endorsement (who did not is not heard of, never told signed).
#[test]
fn the_last_member_can_leave() {
    let hub = TestHub::start();
    let mut p = people(&hub, 2);
    let [a, b] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("PAIR", &[b.user_id().to_owned()]).unwrap();
    take(b);
    b.accept_group(&id).unwrap();
    take(a);
    take(b);
    b.leave_group(&id).unwrap();
    take(a);
    assert!(matches!(a.send_group(&id, Content::Yo), Err(yo_core::Error::GroupEmpty)));
    a.leave_group(&id).unwrap();
    assert!(view(a, &id).left);
}

/// The hub ends a group only at the revision its last member knew: someone added meanwhile (from another device of the
/// account) keeps the group, the one who leaves is out of it all the same (hub `end_group`, spec 3.4).
#[test]
fn leaving_what_looks_empty_never_ends_a_group_someone_joined_meanwhile() {
    let hub = several_devices();
    let http = || Http::new(hub.url());
    let mut p = people(&hub, 2);
    let [b, c] = p.as_mut_slice() else { unreachable!() };
    let name = username(random_u64() % 1_000_000_000);
    let mut a1 = register(http(), &name, None);
    let (id, _) = a1.create_group("PAIR", &[b.user_id().to_owned()]).unwrap();
    let mut a2 = second_device(http(), &name, &a1);
    a1.maintenance().unwrap();
    take(b);
    b.leave_group(&id).unwrap();
    for a in [&mut a1, &mut a2] {
        take(a);
        a.fetch_stored_group(&id).unwrap();
        assert_eq!(view(a, &id).members, [a.user_id().to_owned()], "alone in it");
    }
    a2.add_to_group(&id, &[c.user_id().to_owned()]).unwrap();
    assert_eq!(view(&a1, &id).members.len(), 1, "the first device does not know yet");
    a1.leave_group(&id).unwrap();
    assert!(view(&a1, &id).left);
    take(c);
    assert_eq!((view(c, &id).left, view(c, &id).members), (false, vec![c.user_id().to_owned()]), "theirs now");
}

/// A group left on one device goes from the account's other devices too: ended, or with members left in it.
#[test]
fn a_group_left_on_one_device_goes_from_the_others() {
    let hub = several_devices();
    let http = || Http::new(hub.url());
    let mut p = people(&hub, 1);
    let b = &mut p[0];
    let name = username(random_u64() % 1_000_000_000);
    let mut a1 = register(http(), &name, None);
    let (ended, _) = a1.create_group("ALONE", &[]).unwrap();
    let (kept, _) = a1.create_group("PAIR", &[b.user_id().to_owned()]).unwrap();
    a1.maintenance().unwrap();
    let mut a2 = second_device(http(), &name, &a1);
    take(&mut a2);
    a2.maintenance().unwrap();
    take(&mut a1); // it hears of the new device
    for id in [&ended, &kept] {
        a2.fetch_stored_group(id).unwrap();
        assert!(!view(&a2, id).left);
        a1.leave_group(id).unwrap();
    }
    a1.maintenance().unwrap();
    let mut told = Vec::new();
    for _ in 0..3 {
        take(&mut a1); // what the storage's write queued for the other device goes
        a1.maintenance().unwrap();
        told.extend(take(&mut a2));
        told.extend(a2.maintenance().unwrap());
    }
    for id in [&ended, &kept] {
        assert!(view(&a2, id).left, "left on the other device too");
        assert!(told.iter().any(|e| matches!(e, Event::GroupChanged { group } if group == id)), "the app is told");
    }
}

/// The same photo sent to a group again reaches each member once; a member added since gets it (spec 3.2).
#[test]
fn the_same_group_photo_goes_to_each_member_once() {
    use yo_core::media;
    let hub = TestHub::start();
    let mut p = people(&hub, 4);
    let [a, b, c, d] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("FAMILY", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    let (photo, sealed) = media::seal(b"one photo", 4, 3).unwrap();
    a.upload(&photo, 3).unwrap().send(&sealed).unwrap();
    let photos = |events: &[Event]| {
        events
            .iter()
            .filter(|e| matches!(e, Event::GroupMessage { content: Content::Photo(m), .. } if m.id == photo.id))
            .count()
    };
    a.send_group(&id, Content::Photo(photo.clone())).unwrap();
    a.send_group(&id, Content::Photo(photo.clone())).unwrap();
    assert_eq!((photos(&take(b)), photos(&take(c))), (1, 1), "once each, though sent twice");
    a.add_to_group(&id, &[d.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    a.send_group(&id, Content::Photo(photo.clone())).unwrap();
    assert_eq!(photos(&take(d)), 1, "the member added since gets it");
    assert_eq!((photos(&take(b)), photos(&take(c))), (0, 0), "who had it does not get it again");
}

/// A blocked member's group Yos are not shown; the group stays one.
#[test]
fn a_blocked_member_is_not_heard_but_the_group_stays_one() {
    let hub = TestHub::start();
    let mut p = people(&hub, 3);
    let [a, b, c] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("TRIO", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    c.set_blocked(b.user_id(), true).unwrap();
    b.send_group(&id, Content::Yo).unwrap();
    assert!(group_yos(&take(c)).is_empty());
    b.rename_group(&id, "STILL").unwrap();
    take(c);
    assert_eq!(view(c, &id).name, "STILL");
}

/// The groups' master keys are in the account's storage, as Signal keeps them (GroupV2Record): a new phone of the
/// account has them from its first sync (`stored_groups`) and fetches each from the hub when it is used or listed (Oy
/// 0.7.0, spec 4.3: a bot of hundreds of groups fetches none at its link), named and with their members, before anyone
/// writes to them. Requests and groups left stay off the new phone.
#[test]
fn a_new_phone_gets_its_groups_back_before_any_yo() {
    let hub = TestHub::start();
    let base = random_u64() % 1_000_000_000;
    let names: Vec<String> = (0..3).map(|i| username(base + i * 7)).collect();
    let mut p: Vec<Client> = names.iter().map(|n| register(Http::new(hub.url()), n, None)).collect();
    let [a, b, c] = p.as_mut_slice() else { unreachable!() };
    let (id, _) = a.create_group("FAMILY", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    let (gone, _) = a.create_group("GONE", &[b.user_id().to_owned()]).unwrap();
    take(b);
    take(c);
    b.leave_group(&gone).unwrap();
    for x in [&mut *a, &mut *b] {
        x.maintenance().unwrap();
        assert!(x.storage_saved_at().is_some(), "written: {:?}", x.drop_reasons());
    }

    // Ann's new phone: both groups, joined, before anyone writes to them.
    let mut ann = yo_tests::new_phone(Http::new(hub.url()), &names[0], a);
    assert_eq!(ann.user_id(), a.user_id());
    let mut events = ann.sync(0).unwrap();
    let stored = ann.stored_groups();
    assert!(stored.contains(&id), "known from the storage, not fetched yet: {stored:?}");
    // The list shows them: fetched (as the apps and the CLI do before a list).
    for group in stored {
        events.extend(ann.fetch_stored_group(&group).unwrap());
    }
    assert!(events.iter().any(|e| matches!(e, Event::GroupChanged { group } if *group == id)), "{events:?}");
    let g = view(&ann, &id);
    assert_eq!((g.name.as_str(), g.revision, g.left, g.accepted), ("FAMILY", 1, false, true));
    assert_eq!(g.members, ids(&[a, b, c]));
    assert_eq!(view(&ann, &gone).members, ids(&[a]));

    assert!(!view(b, &id).accepted);
    assert!(!b.saved().state.storage.groups.contains_key(&id));
    // An older phone could write a request into storage. The new phone skips it.
    let mut legacy = b.saved().state.storage.clone();
    let mut entry = a.saved().state.storage.groups[&id].clone();
    entry.accepted.value = false;
    legacy.groups.insert(id.clone(), entry);
    let version = legacy.version;
    legacy.version += 1;
    let data = yo_core::storage::seal(&b.account_secret(), &yo_tests::user_id(b.user_id()), &legacy).unwrap();
    let body = oyip::encode(&oyip::net::api::Storage { version, data: data.into() });
    assert_eq!(b.signed_for_tests("PUT", oyip::net::api::STORAGE, &body).unwrap().status, 204);
    let mut ben = yo_tests::new_phone(Http::new(hub.url()), &names[1], b);
    ben.sync(0).unwrap();
    // Neither listed nor there to be fetched: a request and a left group stay out.
    assert!(ben.stored_groups().is_empty(), "{:?}", ben.stored_groups());
    assert!(!ben.groups().iter().any(|g| g.id == id));
    assert!(!ben.groups().iter().any(|g| g.id == gone), "{:?}", ben.groups());

    // And it works: Ann's Yo from her new phone reaches the others.
    ann.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(c)), [(id.clone(), a.user_id().to_owned())]);
}

/// Deliveries `of` sent to `to` signed by its device: requests (spec 3.3), counted in the hub's buckets.
fn signed_to(of: &Http, to: &Client) -> usize {
    let path = oyip::net::api::deliver_path(&yo_tests::user_id(to.user_id()));
    let signed = |hs: &[(String, String)]| hs.iter().any(|(n, _)| n == oyip::net::request::HEADER_DEVICE);
    of.recorded.lock().unwrap().iter().filter(|(_, p, hs, _)| *p == path && signed(hs)).count()
}

/// Two accepted contacts and a third member who is neither's contact (as YoGPT), in a group: (a, b, c), their
/// transports, the group.
fn contacts_and_a_bot(hub: &TestHub) -> ([Client; 3], [std::sync::Arc<Http>; 3], String) {
    let https = [(); 3].map(|_| Http::new(hub.url()));
    let base = random_u64() % 1_000_000_000;
    let mut a = register(https[0].clone(), &username(base), Some("ANN"));
    let mut b = register(https[1].clone(), &username(base + 7), Some("BEN"));
    let mut c = register(https[2].clone(), &username(base + 14), Some("BOT"));
    a.send_yo(&username(base + 7)).unwrap();
    b.sync(0).unwrap();
    b.accept(a.user_id()).unwrap();
    for _ in 0..2 {
        for x in [&mut a, &mut b] {
            x.sync(0).unwrap();
            x.after_sync().unwrap();
        }
    }
    let (id, _) = a.create_group("FAMILY", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(&mut b);
    take(&mut c);
    c.accept_group(&id).unwrap();
    // Her yes is told to every member (type 8): they fetch the group, now endorsing her (spec 3.4), and get her key.
    take(&mut a);
    take(&mut b);
    ([a, b, c], https, id)
}

/// A group's Yo as the app sends it (`YoClient::send_group_yo`): split around its network step where it can, else
/// whole.
fn send_group_as_the_app(c: &mut Client, id: &str) -> Vec<Event> {
    let Some(mut deliveries) = c.send_group_begin(id, Content::Yo) else {
        return c.send_group(id, Content::Yo).unwrap();
    };
    loop {
        let answers = deliveries.send();
        match c.send_end(&deliveries, answers) {
            yo_core::Sent::More(more) => deliveries = more,
            yo_core::Sent::Done(events) => return events.unwrap(),
        }
    }
}

/// Two accepted contacts in a group with a third member who is neither's contact (as YoGPT, who answers into the
/// group) fire many Yos into it, fast: each goes as a contact's (sealed, the access key or the group's endorsement),
/// none as a request, so the hub's request bucket (ten per pair) never holds one back, and all arrive.
#[test]
fn contacts_in_a_group_send_many_yos_fast_and_none_is_a_request() {
    let hub = TestHub::start();
    let ([mut a, mut b, mut c], [ha, hb, hc], id) = contacts_and_a_bot(&hub);
    let requests = |a: &Client, b: &Client, c: &Client| {
        [(&ha, b), (&hb, a), (&ha, c), (&hb, c), (&hc, a), (&hc, b)].map(|(of, to)| signed_to(of, to))
    };
    let before = requests(&a, &b, &c);
    const N: usize = 30;
    let (mut at_a, mut at_b) = (Vec::new(), Vec::new());
    for i in 0..N {
        // Both ways the app sends: whole, and split around the network.
        let send = |x: &mut Client| match i % 2 {
            0 => x.send_group(&id, Content::Yo).unwrap(),
            _ => send_group_as_the_app(x, &id),
        };
        at_a.extend(send(&mut a));
        at_b.extend(send(&mut b));
        // The third member answers each Yo into the group, as YoGPT does.
        for _ in group_yos(&take(&mut c)) {
            c.send_group(&id, Content::Yo).unwrap();
        }
    }
    for x in [&a, &b, &c] {
        assert_eq!((x.waiting(), x.dropped()), (0, 0), "none held back: {:?}", x.drop_reasons());
    }
    assert_eq!(requests(&a, &b, &c), before, "none sent as a request");
    at_a.extend(take(&mut a));
    at_b.extend(take(&mut b));
    let from = |events: &[Event], who: &Client| group_yos(events).iter().filter(|(_, u)| u == who.user_id()).count();
    assert_eq!((from(&at_b, &a), from(&at_a, &b)), (N, N));
    assert_eq!((from(&at_a, &c), from(&at_b, &c)), (2 * N, 2 * N));
}

/// A burst of Yos into a group costs its deliveries alone, as a burst to one friend does: while the inbox is up to
/// date no inbox read and no acknowledgement goes before each (a round trip each, with the client held meanwhile),
/// one delivery per member, the members side by side.
#[test]
fn a_burst_into_a_group_costs_its_deliveries_alone() {
    let hub = TestHub::start();
    let ([mut a, mut b, mut c], [ha, _, _], id) = contacts_and_a_bot(&hub);
    // The endorsements fetched, the inbox just read.
    a.send_group(&id, Content::Yo).unwrap();
    a.sync(0).unwrap();
    a.after_sync().unwrap();
    let sent_before = ha.sent.lock().unwrap().len();
    const N: usize = 20;
    for _ in 0..N {
        let mut deliveries = a.send_group_begin(&id, Content::Yo).expect("the inbox just read");
        loop {
            let answers = deliveries.send();
            match a.send_end(&deliveries, answers) {
                yo_core::Sent::More(more) => deliveries = more,
                yo_core::Sent::Done(events) => break assert!(events.is_ok()),
            }
        }
    }
    let paths: Vec<String> = ha.sent.lock().unwrap()[sent_before..].iter().map(|(_, p, _)| p.clone()).collect();
    let to = |x: &Client| oyip::net::api::deliver_path(&yo_tests::user_id(x.user_id()));
    assert!(paths.iter().all(|p| *p == to(&b) || *p == to(&c)), "deliveries only: {paths:?}");
    assert_eq!(paths.len(), 2 * N, "one per member and Yo");
    assert_eq!(a.waiting(), 0);
    let from_a = |x: &mut Client| group_yos(&take(x)).iter().filter(|(_, u)| u == a.user_id()).count();
    assert_eq!((from_a(&mut b), from_a(&mut c)), (N + 1, N + 1));
}

#[test]
fn a_non_contact_group_sender_name_is_learned() {
    let hub = TestHub::start();
    let ([_, mut a, mut c], _, id) = contacts_and_a_bot(&hub);
    c.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(&mut a)), [(id, c.user_id().to_owned())]);
    let contact = a.contacts().into_iter().find(|x| x.user == c.user_id()).unwrap();
    assert!(
        contact.handles.iter().any(|name| Some(name.as_str()) == c.username()),
        "a non-contact member has the sender's username"
    );
}

/// A hub with its database in a file the test opens beside it, that file.
fn hub_on_disk() -> (TestHub, rusqlite::Connection, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("yo-groups-commitment-{}", random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = oy_hub::config::Config::for_tests();
    config.db_path = dir.join("hub.sqlite").to_string_lossy().into_owned();
    let hub = TestHub::start_with(config.clone(), "127.0.0.1:0");
    let db = rusqlite::Connection::open(&config.db_path).unwrap();
    db.busy_timeout(std::time::Duration::from_secs(10)).unwrap();
    (hub, db, dir)
}

/// The requests to `path` a transport sent.
fn asked(of: &Http, path: &str) -> usize {
    of.sent.lock().unwrap().iter().filter(|(_, p, _)| p == path).count()
}

/// Reads and the work after them, `n` times.
fn rounds(c: &mut Client, n: usize) {
    for _ in 0..n {
        c.sync(0).unwrap();
        c.after_sync().unwrap();
    }
}

/// YoGPT's case: an account that told its access key before the hub kept commitments (spec 3.4) has none there,
/// while its device holds it told. Its key going into a group it joined tells the access key with the commitment
/// again, once, and then goes in; the device does not ask for its own credential after every read (it did, 404 each
/// time, about 15 a second).
#[test]
fn a_commitment_the_hub_lacks_is_told_again_and_not_asked_for_after_every_read() {
    let (hub, db, dir) = hub_on_disk();
    let https = [(); 2].map(|_| Http::new(hub.url()));
    let base = random_u64() % 1_000_000_000;
    let mut a = register(https[0].clone(), &username(base), Some("ANN"));
    let mut c = register(https[1].clone(), &username(base + 7), Some("BOT"));
    rounds(&mut c, 2);
    let user = yo_tests::user_id(c.user_id()).to_vec();
    let gone = db.execute("DELETE FROM account_profile WHERE user_id = ?1", [&user]).unwrap();
    assert_eq!(gone, 1, "the commitment was told at first");
    let (id, _) = a.create_group("BOTS", &[c.user_id().to_owned()]).unwrap();
    take(&mut c);
    c.accept_group(&id).unwrap();
    rounds(&mut c, 3);
    let told: usize =
        db.query_row("SELECT count(*) FROM account_profile WHERE user_id = ?1", [&user], |row| row.get(0)).unwrap();
    assert_eq!(told, 1, "the commitment is at the hub again");
    let before = asked(&https[1], oyip::net::api::GROUP_CREDENTIAL);
    assert!(before <= 2, "its own credential asked for {before} times");
    rounds(&mut c, 10);
    assert_eq!(asked(&https[1], oyip::net::api::GROUP_CREDENTIAL), before, "keyed: not asked for again");
    // And the group works for it: Ann's Yo reaches the bot.
    a.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(&mut c)), [(id.clone(), a.user_id().to_owned())]);
    hub.stop();
    let _ = std::fs::remove_dir_all(&dir);
}

/// A hub that keeps refusing the own credential (`404`, `403`): after the access key told again it is asked for at
/// most once a pass after a growing pause (a minute first), not after every read.
#[test]
fn an_own_credential_refused_for_good_is_asked_for_after_a_pause_only() {
    let hub = TestHub::start();
    let https = [(); 2].map(|_| Http::new(hub.url()));
    let base = random_u64() % 1_000_000_000;
    let mut a = register(https[0].clone(), &username(base), Some("ANN"));
    let mut c = register(https[1].clone(), &username(base + 7), Some("BOT"));
    rounds(&mut c, 2);
    let (id, _) = a.create_group("BOTS", &[c.user_id().to_owned()]).unwrap();
    take(&mut c);
    for _ in 0..200 {
        https[1].fault(oyip::net::api::GROUP_CREDENTIAL, yo_tests::Fault::Answer(404));
    }
    let credential = |h: &Http| asked(h, oyip::net::api::GROUP_CREDENTIAL);
    let access = |h: &Http| asked(h, oyip::net::api::ACCESS_KEY);
    let (asked_before, told_before) = (credential(&https[1]), access(&https[1]));
    c.accept_group(&id).unwrap();
    rounds(&mut c, 20);
    // One pass: refused, the access key told again, asked once more, refused: a pause.
    assert_eq!(credential(&https[1]) - asked_before, 2);
    assert_eq!(access(&https[1]) - told_before, 1);
    // A minute on (the monotonic clock: a wall clock set back or ahead does not move it): one more pass, then a
    // longer pause.
    c.set_clock_skew(-3_600_000);
    rounds(&mut c, 20);
    assert_eq!(credential(&https[1]) - asked_before, 2, "a clock set back: the pause holds as it was");
    c.pass_time_for_tests(61_000);
    rounds(&mut c, 20);
    assert_eq!(credential(&https[1]) - asked_before, 4);
    c.pass_time_for_tests(61_000);
    rounds(&mut c, 20);
    assert_eq!(credential(&https[1]) - asked_before, 4, "the second pause is longer");
}

/// Audit M1 (spec 1, 3.4): the hub never learns who is in a group. Every group request but the day's auth credential
/// goes unsigned, on the connection that names no account (`api::anonymous`): making, fetching, changing, the yes,
/// leaving, the profile key credentials; a Yo and a photo to the group go as ever.
#[test]
fn group_requests_name_no_account() {
    let hub = TestHub::start();
    let https = [(); 3].map(|_| Http::new(hub.url()));
    let base = random_u64() % 1_000_000_000;
    let mut a = register(https[0].clone(), &username(base), Some("ANN"));
    let mut b = register(https[1].clone(), &username(base + 7), Some("BEN"));
    let mut c = register(https[2].clone(), &username(base + 14), Some("CLE"));
    // Ann and Ben are contacts: Ben goes in with his key (a credential), Cleo invited.
    b.send_yo(a.user_id()).unwrap();
    take(&mut a);
    take(&mut b);
    let (id, _) = a.create_group("CREW", &[b.user_id().to_owned(), c.user_id().to_owned()]).unwrap();
    take(&mut b);
    take(&mut c);
    c.accept_group(&id).unwrap();
    a.rename_group(&id, "GANG").unwrap();
    take(&mut b);
    b.send_group(&id, Content::Yo).unwrap();
    assert_eq!(group_yos(&take(&mut c)), [(id.clone(), b.user_id().to_owned())]);
    c.leave_group(&id).unwrap();
    a.add_to_group(&id, &[c.user_id().to_owned()]).unwrap();
    let is_group = |path: &str| {
        path.starts_with(&format!("{}/", oyip::net::api::GROUPS)) || path == oyip::net::api::GROUP_CREDENTIAL
    };
    let mut groups = 0;
    for http in &https {
        for (method, path, _) in http.sent.lock().unwrap().iter().filter(|(_, p, _)| is_group(p)) {
            groups += 1;
            assert!(oyip::net::api::anonymous(method, path), "{method} {path} on the anonymous connection");
        }
        // Signed requests (those with headers) are recorded: none is a group's.
        for (method, path, headers, _) in http.recorded.lock().unwrap().iter().filter(|(_, p, _, _)| is_group(p)) {
            let signed = headers.iter().any(|(n, _)| n.eq_ignore_ascii_case(oyip::net::request::HEADER_DEVICE));
            assert!(!signed, "{method} {path} signed");
        }
    }
    assert!(groups >= 8, "made, fetched, changed, credentials: {groups}");
    assert_eq!(view(&a, &id).name, "GANG");
}

/// Yo's receipts (`set_receipts`): a Yo between two people is answered each time; a group's only until the session is
/// answered, then not again for hours.
#[test]
fn group_yos_are_not_answered_each_time() {
    let hub = TestHub::start();
    let https: Vec<_> = (0..2).map(|_| Http::new(hub.url())).collect();
    let base = random_u64() % 1_000_000_000;
    let mut both: Vec<Client> =
        https.iter().zip(0..).map(|(h, i)| register(h.clone(), &username(base + i * 7), None)).collect();
    both.iter_mut().for_each(yo_core::set_receipts);
    let [a, b] = &mut both[..] else { unreachable!() };
    let delivered = || {
        let sent = std::mem::take(&mut *https[1].sent.lock().unwrap());
        sent.iter().filter(|(_, p, _)| p.starts_with("/v1/inbox/") && !p.starts_with("/v1/inbox/ack")).count()
    };
    let (id, _) = a.create_group("PAIR", &[b.user_id().to_owned()]).unwrap();
    take(b);
    b.accept_group(&id).unwrap();
    take(a);
    a.send_group(&id, Content::Yo).unwrap();
    take(b);
    b.pass_receipt_time_for_tests(15 * 60 * 1000);
    take(b);
    take(a);
    delivered();
    for _ in 0..3 {
        a.send_group(&id, Content::Yo).unwrap();
        assert_eq!(group_yos(&take(b)).len(), 1);
        b.pass_receipt_time_for_tests(15 * 60 * 1000);
        take(b);
    }
    assert_eq!(delivered(), 0, "in a group");
    let name = b.user_id().to_owned();
    a.send_yo(&name).unwrap();
    take(b);
    b.accept(a.user_id()).unwrap(); // a request gets no receipt
    take(b);
    delivered();
    for _ in 0..3 {
        a.send_yo(&name).unwrap();
        take(b);
    }
    assert_eq!(delivered(), 3, "between two");
}
