//! Four sequential workloads against real clients. Tagged Yos let the receiver identify individual losses.
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use yo_core::{Client, Event, Push, Response, Transport};
use yo_tests::{Http, Rng, TestHub};

const USAGE: &str =
    "yo-bench [--urls a,b,c] [--accounts 500] [--concurrency 16] [--sends 5000] [--json out.json] [--pids p1,p2,...]";
const IDLE_LIMIT: Duration = Duration::from_secs(30);

struct Args {
    urls: Vec<String>,
    accounts: usize,
    concurrency: usize,
    sends: usize,
    json: Option<String>,
    pids: Vec<u32>,
}

fn arguments() -> Result<Args, String> {
    let mut a = Args { urls: vec![], accounts: 500, concurrency: 16, sends: 5000, json: None, pids: vec![] };
    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        if flag == "--help" {
            println!("{USAGE}");
            std::process::exit(0);
        }
        let value = args.next().ok_or_else(|| format!("missing value for {flag}"))?;
        let number = || value.parse().map_err(|_| format!("invalid number for {flag}"));
        match flag.as_str() {
            "--accounts" => a.accounts = number()?,
            "--concurrency" => a.concurrency = number()?,
            "--sends" => a.sends = number()?,
            "--json" => a.json = Some(value),
            "--pids" => {
                a.pids =
                    value.split(',').map(|p| p.trim().parse().map_err(|_| "invalid PID")).collect::<Result<_, _>>()?
            }
            "--urls" => {
                for url in value.split(',') {
                    let url = url.trim().trim_end_matches('/');
                    let parsed = reqwest::Url::parse(url).map_err(|e| e.to_string())?;
                    if !matches!(parsed.scheme(), "http" | "https") || parsed.host().is_none() {
                        return Err(format!("invalid hub URL: {url}"));
                    }
                    a.urls.push(url.to_owned());
                }
            }
            _ => return Err(format!("unknown flag {flag}")),
        }
    }
    if a.accounts < 2 || a.concurrency == 0 {
        return Err("need at least two accounts and positive concurrency".into());
    }
    Ok(a)
}

struct Route {
    hubs: Arc<Vec<Arc<Http>>>,
    home: usize,
}

impl Transport for Route {
    fn request(&self, method: &str, path: &str, headers: &[(String, String)], body: &[u8]) -> Result<Response, String> {
        // Same routing rule as yo-chaos, including deliveries flushed during sync.
        let target = if self.hubs.len() > 1 && headers.iter().any(|(k, _)| k == yoip::net::api::HEADER_COPIES) {
            rand::random_range(0..self.hubs.len())
        } else {
            self.home
        };
        self.hubs[target].request(method, path, headers, body)
    }
}

#[derive(Default)]
struct Samples {
    times: Vec<Duration>,
    errors: usize,
}

impl Samples {
    fn record(&mut self, start: Instant, ok: bool) {
        self.times.push(start.elapsed());
        self.errors += usize::from(!ok);
    }

    fn append(&mut self, other: Self) {
        self.times.extend(other.times);
        self.errors += other.errors;
    }
}

fn parallel<T: Send>(
    items: &mut [T],
    concurrency: usize,
    work: impl Fn(usize, &mut T, &mut Samples) + Sync,
) -> Samples {
    let workers = concurrency.min(items.len());
    let queue = Mutex::new(items.iter_mut().enumerate());
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..workers)
            .map(|_| {
                scope.spawn(|| {
                    let mut samples = Samples::default();
                    loop {
                        let item = queue.lock().unwrap().next();
                        let Some((i, item)) = item else { break };
                        work(i, item, &mut samples);
                    }
                    samples
                })
            })
            .collect();
        let mut totals = Samples::default();
        for thread in threads {
            totals.append(thread.join().unwrap());
        }
        totals
    })
}

fn percentile_ms(sorted: &[Duration], percent: usize) -> Option<f64> {
    let rank = (sorted.len() * percent).div_ceil(100);
    sorted.get(rank.checked_sub(1)?).map(|d| d.as_secs_f64() * 1000.)
}

struct Process {
    rss_kib: u64,
    ticks: u64,
    birth: u64,
}

fn process(pid: u32) -> Result<Process, Box<dyn std::error::Error>> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat"))?;
    // comm is parenthesized and may contain spaces or closing parentheses.
    let fields: Vec<_> = stat.rsplit_once(')').ok_or("missing comm")?.1.split_whitespace().collect();
    let field = |i: usize| -> Result<u64, Box<dyn std::error::Error>> {
        Ok(fields.get(i).copied().ok_or("missing stat field")?.parse()?)
    };
    let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
    let rss_kib = status
        .lines()
        .find_map(|l| l.strip_prefix("VmRSS:"))
        .and_then(|l| l.split_whitespace().next())
        .ok_or("missing VmRSS")?
        .parse()?;
    Ok(Process { rss_kib, ticks: field(11)? + field(12)?, birth: field(19)? })
}

fn snapshot(pids: &[u32]) -> Vec<Option<Process>> {
    pids.iter().map(|&pid| process(pid).map_err(|e| eprintln!("PID {pid}: {e}")).ok()).collect()
}

struct Phase {
    start: Instant,
    before: Vec<Option<Process>>,
}

impl Phase {
    fn start(pids: &[u32]) -> Self {
        let before = snapshot(pids);
        Self { start: Instant::now(), before }
    }

    fn finish(self, name: &str, pids: &[u32], rows: Vec<(&str, Samples)>) -> Value {
        let elapsed = self.start.elapsed().as_secs_f64();
        let after = snapshot(pids);
        println!("\n{name} ({elapsed:.3} s)\noperation       samples errors      ops/s   median ms     p95 ms     p99 ms     max ms");
        let mut results = json!({});
        for (label, mut sample) in rows {
            sample.times.sort_unstable();
            let n = sample.times.len();
            let ms = [50, 95, 99, 100].map(|q| percentile_ms(&sample.times, q));
            let rate = (n - sample.errors) as f64 / elapsed;
            print!("{label:<15} {n:7} {:6} {rate:10.2}", sample.errors);
            for x in ms {
                print!(" {:>10}", x.map_or_else(|| "-".into(), |v| format!("{v:.2}")));
            }
            println!();
            results[label] = json!({"samples":n,"errors":sample.errors,"ops_per_s":rate,"median_ms":ms[0],"p95_ms":ms[1],"p99_ms":ms[2],"max_ms":ms[3]});
        }
        // SAFETY: sysconf takes a constant selector and has no pointer arguments.
        let hz = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        let mut hubs = Vec::new();
        for ((pid, start), end) in pids.iter().zip(self.before).zip(after) {
            let cpu = start
                .as_ref()
                .zip(end.as_ref())
                .filter(|(a, b)| a.birth == b.birth && hz > 0)
                .and_then(|(a, b)| b.ticks.checked_sub(a.ticks))
                .map(|d| d as f64 / hz as f64);
            let usage = json!({"pid":pid,"rss_start_kib":start.map(|s|s.rss_kib),"rss_end_kib":end.map(|s|s.rss_kib),"cpu_seconds":cpu});
            println!("{usage}");
            hubs.push(usage);
        }
        json!({"phase":name,"seconds":elapsed,"operations":results,"hubs":hubs})
    }
}

struct Account {
    name: String,
    home: usize,
    client: Option<Client>,
    sends: Vec<(usize, usize)>, // (message id, recipient index)
    started: Vec<(usize, usize, Instant)>,
    pending: HashMap<usize, Instant>,
    delivery: Vec<Duration>,
    retry_ack: bool,
}

fn run(a: Args) -> Result<(), Box<dyn std::error::Error>> {
    let hub = a.urls.is_empty().then(TestHub::start);
    let urls = hub.as_ref().map_or(a.urls, |h| vec![h.url()]);
    let hubs: Arc<Vec<_>> = Arc::new(urls.into_iter().map(Http::unrecorded).collect());
    let mut rng = Rng(yo_tests::random_u64().max(1));
    let prefix: String = (0..8).map(|_| (b'a' + rng.below(26) as u8) as char).collect();
    let mut accounts: Vec<_> = (0..a.accounts)
        .map(|i| Account {
            name: format!("{prefix}{i}"),
            home: i % hubs.len(),
            client: None,
            sends: vec![],
            started: vec![],
            pending: HashMap::new(),
            delivery: vec![],
            retry_ack: false,
        })
        .collect();
    let mut reports = vec![];
    let phase = Phase::start(&a.pids);
    let samples = parallel(&mut accounts, a.concurrency, |_, acc, s| {
        let route = Arc::new(Route { hubs: hubs.clone(), home: acc.home });
        let start = Instant::now();
        let result = Client::register_username(route, &acc.name, None, None, Push::none());
        s.record(start, result.is_ok());
        acc.client = result.ok();
    });
    reports.push(phase.finish("register", &a.pids, vec![("register", samples)]));
    accounts.retain(|acc| acc.client.is_some());
    let directory: Vec<_> =
        accounts.iter().map(|acc| (acc.name.clone(), acc.client.as_ref().unwrap().user_id().to_owned())).collect();
    let n = directory.len();
    let phase = Phase::start(&a.pids);
    let samples = parallel(&mut accounts, a.concurrency, |i, acc, s| {
        let client = acc.client.as_mut().unwrap();
        for k in 1..=5.min(n - 1) {
            let (name, user) = &directory[(i + k) % n];
            let start = Instant::now();
            let result = client.whois_begin(name).and_then(|query| query.send());
            s.record(start, result.is_ok_and(|answer| &answer.0 == user));
        }
    });
    reports.push(phase.finish("contacts", &a.pids, vec![("lookup", samples)]));
    if n >= 2 {
        for id in 0..a.sends {
            let from = rng.below(n as u64) as usize;
            let to = (from + 1 + rng.below((n - 1) as u64) as usize) % n;
            accounts[from].sends.push((id, to));
        }
    }
    let phase = Phase::start(&a.pids);
    let samples = parallel(&mut accounts, a.concurrency, |_, acc, s| {
        let client = acc.client.as_mut().unwrap();
        for &(id, to) in &acc.sends {
            let content = yo_tests::tagged(id.to_string());
            let start = Instant::now();
            let result = client.send(&directory[to].1, content);
            s.record(start, result.is_ok());
            acc.started.push((id, to, start));
        }
    });
    reports.push(phase.finish("send", &a.pids, vec![("send", samples)]));
    for i in 0..n {
        for (id, to, start) in std::mem::take(&mut accounts[i].started) {
            accounts[to].pending.insert(id, start);
        }
    }
    let phase = Phase::start(&a.pids);
    let mut samples = Samples::default();
    let mut remaining: usize = accounts.iter().map(|acc| acc.pending.len()).sum();
    let mut progress = Instant::now();
    while remaining > 0 || accounts.iter().any(|acc| acc.retry_ack) {
        samples.append(parallel(&mut accounts, a.concurrency, |_, acc, s| {
            let client = acc.client.as_mut().unwrap();
            if acc.pending.is_empty() && client.waiting() == 0 && !acc.retry_ack {
                return;
            }
            let start = Instant::now();
            let result = client.sync(0);
            let seen = Instant::now();
            let ok = result.is_ok();
            for event in result.into_iter().flatten() {
                if let Event::Message { content, .. } = event {
                    if let Some(sent) = yo_tests::tag_of(&content)
                        .and_then(|t| t.parse::<usize>().ok())
                        .and_then(|id| acc.pending.remove(&id))
                    {
                        acc.delivery.push(seen - sent);
                    }
                }
            }
            acc.retry_ack = client.after_sync().is_err();
            s.record(start, ok && !acc.retry_ack);
        }));
        let left = accounts.iter().map(|acc| acc.pending.len()).sum();
        if left < remaining {
            progress = Instant::now();
        } else if progress.elapsed() >= IDLE_LIMIT {
            break;
        } else {
            std::thread::sleep(Duration::from_millis(100));
        }
        remaining = left;
    }
    let delivery =
        Samples { times: accounts.iter_mut().flat_map(|a| std::mem::take(&mut a.delivery)).collect(), errors: 0 };
    let delivered = delivery.times.len();
    let lost = a.sends - delivered;
    reports.push(phase.finish("fetch + ack", &a.pids, vec![("fetch+ack", samples), ("delivery", delivery)]));
    println!("delivered {delivered}/{}; lost {lost} (drain stops after 30 s without progress)", a.sends);
    if let Some(path) = a.json {
        let report = json!({"accounts":a.accounts,"registered":n,"concurrency":a.concurrency,"sends":a.sends,"delivered":delivered,"lost":lost,"phases":reports});
        fs::write(path, serde_json::to_string_pretty(&report)?)?;
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    run(arguments()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn percentiles_use_nearest_rank_and_preserve_empty_samples() {
        let times: Vec<_> = (1..=100).map(Duration::from_millis).collect();
        for q in [50, 95, 99, 100] {
            assert_eq!(percentile_ms(&times, q), Some(q as f64));
            assert_eq!(percentile_ms(&times[..1], q), Some(1.0));
            assert_eq!(percentile_ms(&[], q), None);
        }
    }

    #[test]
    fn workers_visit_each_account_once() {
        let mut counts = [0; 50];
        let samples = parallel(&mut counts, 16, |i, count, s| {
            *count += i + 1;
            s.record(Instant::now(), i % 2 == 0);
        });
        assert!(counts.into_iter().eq(1..=50));
        assert_eq!((samples.times.len(), samples.errors), (50, 25));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn samples_current_process() {
        let sample = process(std::process::id()).unwrap();
        assert!(sample.rss_kib > 0);
        assert!(sample.birth > 0);
    }
}
