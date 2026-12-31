mod support;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use eski::redis::aio::transaction_async;
use eski::redis::{self, AsyncCommands, AsyncIter, Pipeline, Script, cmd, pipe};
use eski::{Admin, Client, Code, Config, Error, Result, Scope, encode_token};
use support::{SETTINGS, config, control, own, pooled, quiet_proxy, text, token};

fn fails<T: std::fmt::Debug>(outcome: Result<T>, code: Code) -> Error {
    let error = outcome.unwrap_err();
    assert_eq!(error.code(), code, "{error:?}");
    error
}

#[tokio::test]
async fn typed_commands_keep_the_scope() {
    control("reset");
    let client = pooled();
    let (mut alice, mut bob) = (client.scope(own("alice")).unwrap(), client.scope(own("bob")).unwrap());
    let () = alice.hset_multiple("h", &[("a", 1), ("b", 2)]).await.unwrap();
    let () = alice.set("k", "mine").await.unwrap();
    assert_eq!(alice.hget::<_, _, i64>("h", "b").await.unwrap(), 2);
    assert_eq!(bob.hget::<_, _, Option<i64>>("h", "b").await.unwrap(), None);
    let keys: AsyncIter<String> = alice.scan_match("*").await.unwrap();
    let mut keys = keys;
    let mut seen = Vec::new();
    while let Some(key) = keys.next_item().await {
        seen.push(key.unwrap());
    }
    drop(keys);
    seen.sort();
    assert_eq!(seen, ["h", "k"]);
    let script = Script::new("return redis.call('GET', KEYS[1])");
    assert_eq!(script.key("k").invoke_async::<String>(&mut alice).await.unwrap(), "mine");
    assert_eq!(script.key("k").invoke_async::<Option<String>>(&mut bob).await.unwrap(), None);
    fails(client.connection(), Code::ScopeMissing);
}

#[tokio::test]
async fn raw_commands_cannot_change_the_identity() {
    control("reset");
    let mut alice = pooled().scope(own("alice")).unwrap();
    let secret = text(&SETTINGS["logins"]["bob"]);
    let refused: Vec<Vec<&str>> = vec![
        vec!["AUTH", "bob", secret],
        vec!["LABEL\tAS OWNER bob GET", "k"],
        vec![" label  as", "x"],
        vec!["client reply", "off"],
        vec!["HELLO", "3", "AUTH", "bob", secret],
        vec!["SELECT", "1"],
        vec!["MULTI"],
        vec!["WATCH", "k"],
        vec!["SUBSCRIBE", "news"],
        vec!["", "k"],
    ];
    for words in refused {
        let mut request = redis::Cmd::new();
        request.arg(&words);
        fails(alice.command::<()>(&request).await, Code::CommandRefused);
        let mut pipeline = pipe();
        pipeline.set("k", "v").add_command(request);
        let outcome: redis::RedisResult<()> = pipeline.query_async(&mut alice).await;
        fails(outcome.map_err(Error::from), Code::CommandRefused);
        let outcome: redis::RedisResult<()> = pipeline.atomic().query_async(&mut alice).await;
        fails(outcome.map_err(Error::from), Code::CommandRefused);
    }
    fails(alice.command::<()>(cmd("BLPOP").arg("q").arg(0)).await, Code::Unsupported);
    let read = cmd("XREAD").arg("BLOCK").arg(0).arg("STREAMS").arg("s").arg("$").clone();
    fails(alice.command::<()>(&read).await, Code::Unsupported);
    let group = redis::Cmd::new()
        .arg(&[
            "XREADGROUP",
            "COUNT",
            "1",
            "GROUP",
            "streams",
            "block",
            "BLOCK",
            "0",
            "STREAMS",
            "s",
            ">",
        ])
        .clone();
    fails(alice.command::<()>(&group).await, Code::Unsupported);
    let plain = redis::Cmd::new()
        .arg(&["XREADGROUP", "GROUP", "block", "block", "STREAMS", "block", ">"])
        .clone();
    fails(alice.command::<()>(&plain).await, Code::ServerError);
    assert_eq!(alice.exists::<_, i64>("k").await.unwrap(), 0);
    assert_eq!(alice.who_am_i().await.unwrap().owner.as_deref(), Some("alice"));
}

#[tokio::test]
async fn scopes_nest_and_hide_their_secrets() {
    let client = pooled();
    let alice = client.scope(own("alice")).unwrap();
    fails(alice.scope(own("bob")), Code::ScopeConflict);
    alice.scope(Scope::owner("alice").label("PUBLIC")).unwrap();
    let hidden = token("alice", "token");
    let scoped = client.scope(Scope::token(&hidden)).unwrap();
    let settings = config(Some("pooled"));
    let shown = format!("{scoped:?} {:?} {client:?} {settings:?}", Scope::token(&hidden));
    assert!(!shown.contains(&hidden) && !shown.contains(text(&SETTINGS["logins"]["pooled"])));
}

#[tokio::test]
async fn subscriptions_follow_the_fixed_owner() {
    control("reset");
    let fixed = |login: &str, owner: &str| Client::new(config(Some(login)).fixed_owner(owner)).unwrap();
    let alice = fixed("alice", "alice").connection().unwrap();
    let bob = fixed("bob", "bob").connection().unwrap();
    let mut mine = alice.subscribe("news").await.unwrap();
    let mut theirs = bob.psubscribe(&["n*", "m*"]).await.unwrap();
    assert_eq!(
        alice.command::<i64>(cmd("PUBLISH").arg("news").arg("hello")).await.unwrap(),
        1
    );
    let message = tokio::time::timeout(Duration::from_secs(5), mine.next())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(message.get_payload::<String>().unwrap(), "hello");
    assert!(tokio::time::timeout(Duration::from_millis(200), theirs.next()).await.is_err());
    control("drop alice");
    fails(mine.next().await, Code::ConnectionLost);
    fails(
        pooled().scope(own("alice")).unwrap().subscribe("news").await,
        Code::Unsupported,
    );
    fails(alice.scope(own("alice")).unwrap().subscribe("news").await, Code::Unsupported);
    fails(
        fixed("bob", "alice").connection().unwrap().subscribe("news").await,
        Code::IdentityMismatch,
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lost_writes_are_reported_and_reads_repeated() {
    control("reset");
    let client = pooled();
    let mut alice = client.scope(own("alice")).unwrap();
    let () = alice.set("n", 0).await.unwrap();
    let own_line = alice.dedicated().await.unwrap();
    let waiting = tokio::spawn(async move { own_line.command::<()>(cmd("BLPOP").arg("never").arg(5)).await });
    tokio::time::sleep(Duration::from_millis(200)).await;
    control("drop pooled");
    assert!(fails(waiting.await.unwrap(), Code::ConnectionLost).outcome_unknown());
    for turn in 1..=150_i64 {
        control("drop pooled");
        let mut readers = Vec::new();
        for _ in 0..4 {
            let mut reader = alice.clone();
            readers.push(tokio::spawn(async move { reader.get::<_, i64>("n").await }));
        }
        for reader in readers {
            assert_eq!(reader.await.unwrap().unwrap(), turn - 1);
        }
        assert_eq!(alice.incr::<_, _, i64>("n", 1).await.unwrap(), turn);
    }
}

#[tokio::test]
async fn deadlines_and_unreachable_servers() {
    control("reset");
    let quick = Client::new(config(Some("pooled")).response_timeout(Duration::from_millis(150))).unwrap();
    let alice = quick.scope(own("alice")).unwrap();
    let line = alice.dedicated().await.unwrap();
    let reply: Option<(String, String)> = line.command(cmd("BLPOP").arg("never").arg("0.3")).await.unwrap();
    assert_eq!(reply, None);
    let slow = Script::new("local n = 0 for i = 1, 60000000 do n = n + i end return n");
    let outcome: redis::RedisResult<i64> = slow.prepare_invoke().invoke_async(&mut alice.clone()).await;
    let error = fails(outcome.map_err(Error::from), Code::Timeout);
    assert!(error.outcome_unknown());
    let unreachable = Client::new(Config::new("redis://127.0.0.1:1").unwrap()).unwrap();
    let nobody = unreachable.scope(own("alice")).unwrap();
    let started = Instant::now();
    let attempts = (0..50).map(|_| {
        let nobody = nobody.clone();
        tokio::spawn(async move { nobody.command::<()>(cmd("SET").arg("k").arg("v")).await })
    });
    for attempt in attempts.collect::<Vec<_>>() {
        assert!(!fails(attempt.await.unwrap(), Code::ConnectionLost).outcome_unknown());
    }
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_silent_connection_is_replaced() {
    control("reset");
    let silent = Arc::new(AtomicBool::new(false));
    let address = quiet_proxy(Arc::clone(&silent)).await;
    let config = Config::new(format!("redis://{address}"))
        .unwrap()
        .credentials("pooled", text(&SETTINGS["logins"]["pooled"]))
        .response_timeout(Duration::from_millis(200));
    let mut alice = Client::new(config).unwrap().scope(own("alice")).unwrap();
    let () = alice.set("k", "mine").await.unwrap();
    silent.store(true, Ordering::Release);
    assert!(fails(alice.command::<()>(cmd("INCR").arg("n")).await, Code::Timeout).outcome_unknown());
    assert_eq!(alice.get::<_, String>("k").await.unwrap(), "mine");
}

#[tokio::test]
async fn writes_that_ran_are_reported() {
    control("reset");
    let mut alice = pooled().scope(own("alice")).unwrap();
    assert!(fails(alice.command::<Vec<String>>(cmd("INCR").arg("n")).await, Code::ServerError).outcome_unknown());
    assert!(!fails(alice.command::<i64>(cmd("GET").arg("missing")).await, Code::ServerError).outcome_unknown());
    let operator = Admin::new(config(Some("operator"))).unwrap().connection().unwrap();
    let rules = [
        "reset",
        "on",
        ">moving",
        "~*",
        "&*",
        "+@all",
        "clearance:*",
        "owners:*",
        "-multi",
    ];
    let () = operator
        .command(cmd("ACL").arg("SETUSER").arg("moving").arg(&rules))
        .await
        .unwrap();
    let half = Client::new(config(None).credentials("moving", "moving"))
        .unwrap()
        .scope(own("alice"))
        .unwrap();
    let error = fails(
        half.transaction::<()>(pipe().set("a", 1).set("b", 2)).await,
        Code::PermissionDenied,
    );
    assert!(error.outcome_unknown());
    assert_eq!(alice.get::<_, i64>("a").await.unwrap(), 1);
    let () = operator.command(cmd("ACL").arg("DELUSER").arg("moving")).await.unwrap();
}

#[tokio::test]
async fn the_transaction_helper_of_the_library_works() {
    control("reset");
    let alice = pooled().scope(own("alice")).unwrap();
    let line = alice.dedicated().await.unwrap();
    let mut rounds = 0;
    let (total,): (i64,) = transaction_async(line, &["n"], |mut line, mut pipeline: Pipeline| {
        rounds += 1;
        let (mut other, disturb) = (alice.clone(), rounds == 1);
        async move {
            let value: Option<i64> = line.get("n").await?;
            if disturb {
                let () = other.set("n", 10).await?;
            }
            pipeline
                .set("n", value.unwrap_or(0) + 1)
                .ignore()
                .get("n")
                .query_async(&mut line)
                .await
        }
    })
    .await
    .unwrap();
    assert_eq!((total, rounds), (11, 2));
    fails(Admin::new(config(None)).map(|_| ()), Code::Unsupported);
    fails(Client::new(config(None).ordinary().fixed_owner("alice")), Code::ScopeConflict);
}

#[tokio::test]
async fn tokens_match_the_server_format() {
    let audience = text(&SETTINGS["tokens"]["audience"]);
    let statement = own("alice").token_statement(audience, 4_102_444_800_000).unwrap();
    assert_eq!(String::from_utf8(statement.clone()).unwrap(), token("alice", "statement"));
    let signature: Vec<u8> = token("alice", "signature")
        .as_bytes()
        .chunks(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect();
    let encoded = encode_token(&statement, &signature.try_into().unwrap());
    assert_eq!(encoded, token("alice", "token"));
    let signed = Client::new(config(Some("signed"))).unwrap();
    let who = signed.scope(Scope::token(encoded)).unwrap().who_am_i().await.unwrap();
    assert_eq!(who.owner.as_deref(), Some("alice"));
}
