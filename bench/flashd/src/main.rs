//! flashd: the request path from the design document, small enough to read in one sitting.
//!
//!   POST /claim/{key}   key = 32 hex characters: the client's idempotency key, which is also the hold id
//!   GET  /stats         one TSV line of counters
//!
//! It implements the gate and the ledger call. It does not implement admission tokens or payment.
//!
//! Env: GATE=on|off        on  = in-memory sold-out flag + bounded admission in front of a small pool
//!                         off = every request goes to Postgres
//!      ARBITER=unit|counter   claim() over ticket rows (the design), or claim_counter() (the comparison)
//!      POOL  database connections        QUEUE  most requests allowed to wait for or use a connection
//!      WORKERS, PORT

use axum::{
    extract::{Path, State},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Router,
};
use deadpool_postgres::{Config, ManagerConfig, Pool, PoolConfig, RecyclingMethod, Runtime};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::Semaphore;
use tokio_postgres::NoTls;

/// While sold out, one request per PROBE_MS still goes to the ledger, so stock that comes back
/// (expired holds) is noticed without anything having to tell this process.
const PROBE_MS: u64 = 250;
const HIST_BUCKETS: usize = 2001; // 100 µs each; the last bucket is everything over 200 ms

struct App {
    pool: Pool,
    gate: bool,
    sql: &'static str,
    admit: Semaphore,
    sold_out_until: AtomicU64, // ms since start; 0 = on sale
    start: Instant,
    accepted: AtomicU64,
    rej_memory: AtomicU64,
    rej_busy: AtomicU64,
    ledger_sold_out: AtomicU64,
    conflicts: AtomicU64,
    db_err: AtomicU64,
    accept_hist: Vec<AtomicU64>, // server-side time of accepted claims, admission to answer
}

fn env(k: &str, d: &str) -> String {
    std::env::var(k).unwrap_or_else(|_| d.into())
}

fn main() {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(env("WORKERS", "6").parse().expect("WORKERS"))
        .enable_all()
        .build()
        .unwrap()
        .block_on(run());
}

async fn run() {
    let size: usize = env("POOL", "32").parse().expect("POOL");
    let queue: usize = env("QUEUE", "64").parse().expect("QUEUE");
    let mut cfg = Config::new();
    cfg.host = Some(env("PGHOST", "127.0.0.1"));
    cfg.port = Some(env("PGPORT", "5432").parse().expect("PGPORT"));
    cfg.dbname = Some(env("PGDATABASE", "flash"));
    cfg.user = Some(env("PGUSER", "postgres"));
    cfg.manager = Some(ManagerConfig { recycling_method: RecyclingMethod::Fast });
    cfg.pool = Some(PoolConfig::new(size));

    let app = Arc::new(App {
        pool: cfg.create_pool(Some(Runtime::Tokio1), NoTls).expect("pool"),
        gate: env("GATE", "on") == "on",
        // Both arbiters answer in the same shape: an outcome and the seats.
        sql: if env("ARBITER", "unit") == "counter" {
            "SELECT CASE WHEN claim_counter(1, $1::text::uuid, $2, 1) THEN 'held' ELSE 'sold_out' END, NULL::int[]"
        } else {
            "SELECT outcome, seats FROM claim(1, $1::text::uuid, $2, 1)"
        },
        admit: Semaphore::new(queue),
        sold_out_until: AtomicU64::new(0),
        start: Instant::now(),
        accepted: AtomicU64::new(0),
        rej_memory: AtomicU64::new(0),
        rej_busy: AtomicU64::new(0),
        ledger_sold_out: AtomicU64::new(0),
        conflicts: AtomicU64::new(0),
        db_err: AtomicU64::new(0),
        accept_hist: (0..HIST_BUCKETS).map(|_| AtomicU64::new(0)).collect(),
    });

    // Open and prepare every connection before the sale, so the first buyers do not pay for it.
    let mut warm = Vec::new();
    for _ in 0..size {
        let a = app.clone();
        warm.push(tokio::spawn(async move {
            let c = a.pool.get().await.expect("connect");
            c.prepare_cached(a.sql).await.expect("prepare");
            tokio::time::sleep(std::time::Duration::from_millis(300)).await; // hold it so all of them get opened
        }));
    }
    for w in warm {
        w.await.unwrap();
    }

    let router = Router::new().route("/claim/{key}", post(claim)).route("/stats", get(stats)).with_state(app.clone());
    // A deep accept queue: a sale opens with thousands of connections arriving in the same millisecond.
    let socket = tokio::net::TcpSocket::new_v4().unwrap();
    socket.set_reuseaddr(true).unwrap();
    socket.bind(format!("127.0.0.1:{}", env("PORT", "8080")).parse().unwrap()).expect("bind");
    axum::serve(socket.listen(4096).expect("listen"), router).await.unwrap();
}

async fn claim(State(a): State<Arc<App>>, Path(key): Path<String>) -> Response {
    // Trust boundary: the key goes into SQL as a uuid and seeds the buyer id.
    if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        return (StatusCode::BAD_REQUEST, "key must be 32 hex characters").into_response();
    }
    let t0 = Instant::now();
    let now = a.start.elapsed().as_millis() as u64 + 1; // +1 so that 0 can mean "on sale"

    let _permit = if a.gate {
        // 1. Sold out: answered from memory. Terminal for the client, no retry.
        let until = a.sold_out_until.load(Relaxed);
        if until != 0 {
            let probe = now >= until && a.sold_out_until.compare_exchange(until, now + PROBE_MS, Relaxed, Relaxed).is_ok();
            if !probe {
                a.rej_memory.fetch_add(1, Relaxed);
                return (StatusCode::GONE, "sold out").into_response();
            }
        }
        // 2. Bounded admission: never more than QUEUE requests waiting on the pool.
        match a.admit.try_acquire() {
            Ok(p) => Some(p),
            Err(_) => {
                a.rej_busy.fetch_add(1, Relaxed);
                return (StatusCode::SERVICE_UNAVAILABLE, [(header::RETRY_AFTER, "1")], "busy, retry with jitter").into_response();
            }
        }
    } else {
        None
    };

    // 3. The ledger decides.
    let buyer = i64::from_str_radix(&key[..15], 16).unwrap();
    let answer: Result<(String, Vec<i32>), String> = async {
        let c = a.pool.get().await.map_err(|e| e.to_string())?;
        let stmt = c.prepare_cached(a.sql).await.map_err(|e| e.to_string())?;
        let row = c.query_one(&stmt, &[&key, &buyer]).await.map_err(|e| e.to_string())?;
        Ok((row.get(0), row.get::<_, Option<Vec<i32>>>(1).unwrap_or_default()))
    }
    .await;

    match answer {
        Ok((outcome, seats)) => match outcome.as_str() {
            "held" => {
                a.accepted.fetch_add(1, Relaxed);
                let bucket = (t0.elapsed().as_micros() as usize / 100).min(HIST_BUCKETS - 1);
                a.accept_hist[bucket].fetch_add(1, Relaxed);
                (StatusCode::CREATED, format!("{seats:?}")).into_response()
            }
            "replayed" => (StatusCode::OK, format!("{seats:?}")).into_response(),
            "sold_out" => {
                a.ledger_sold_out.fetch_add(1, Relaxed);
                if a.gate {
                    a.sold_out_until.store(a.start.elapsed().as_millis() as u64 + 1 + PROBE_MS, Relaxed);
                }
                (StatusCode::GONE, "sold out").into_response()
            }
            // "short" or "buyer_limit": this request cannot be filled, but the sale goes on.
            other => {
                a.conflicts.fetch_add(1, Relaxed);
                (StatusCode::CONFLICT, other.to_string()).into_response()
            }
        },
        Err(e) => {
            a.db_err.fetch_add(1, Relaxed);
            (StatusCode::SERVICE_UNAVAILABLE, [(header::RETRY_AFTER, "1")], e).into_response()
        }
    }
}

/// Upper edge, in ms, of the histogram bucket holding percentile p.
fn pct(h: &[AtomicU64], p: f64) -> f64 {
    let total: u64 = h.iter().map(|x| x.load(Relaxed)).sum();
    let mut seen = 0;
    for (i, x) in h.iter().enumerate() {
        seen += x.load(Relaxed);
        if total > 0 && seen as f64 >= p * total as f64 {
            return (i + 1) as f64 / 10.0;
        }
    }
    0.0
}

/// accepted, rejected_in_memory, rejected_busy, sold_out_at_ledger, conflicts, db_errors, accept_p50_ms, accept_p99_ms
async fn stats(State(a): State<Arc<App>>) -> String {
    format!(
        "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\n",
        a.accepted.load(Relaxed),
        a.rej_memory.load(Relaxed),
        a.rej_busy.load(Relaxed),
        a.ledger_sold_out.load(Relaxed),
        a.conflicts.load(Relaxed),
        a.db_err.load(Relaxed),
        pct(&a.accept_hist, 0.50),
        pct(&a.accept_hist, 0.99),
    )
}
