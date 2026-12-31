#![allow(dead_code)]

use std::io::{BufRead, BufReader, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};

use eski::{Client, Config, Scope};
use serde_json::Value as Json;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub static SETTINGS: LazyLock<Json> = LazyLock::new(|| {
    let path = std::env::var("ESKI_CONTRACT").expect("run the tests through sdk/contract/harness.py");
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
});

pub fn text(value: &Json) -> &str {
    value.as_str().unwrap()
}

pub fn token(name: &str, part: &str) -> String {
    text(&SETTINGS["tokens"][name][part]).to_owned()
}

pub fn control(request: &str) {
    let port = u16::try_from(SETTINGS["control_port"].as_u64().unwrap()).unwrap();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    writeln!(stream, "{request}").unwrap();
    let mut answer = String::new();
    BufReader::new(stream).read_line(&mut answer).unwrap();
    assert_eq!(answer, "ok\n", "{request}");
}

pub fn config(login: Option<&str>) -> Config {
    let address = format!("redis://{}:{}", text(&SETTINGS["host"]), SETTINGS["port"]);
    let config = Config::new(address).unwrap();
    match login {
        Some(login) => config.credentials(login, text(&SETTINGS["logins"][login])),
        None => config,
    }
}

pub fn pooled() -> Client {
    Client::new(config(Some("pooled"))).unwrap()
}

pub fn own(owner: &str) -> Scope {
    Scope::owner(owner).label("INTERNAL")
}

pub async fn quiet_proxy(silent: Arc<AtomicBool>) -> String {
    let server = format!("{}:{}", text(&SETTINGS["host"]), SETTINGS["port"]);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap().to_string();
    tokio::spawn(async move {
        let mut first = true;
        while let Ok((near, _)) = listener.accept().await {
            let quiet = std::mem::take(&mut first).then(|| Arc::clone(&silent));
            let (mut asked, mut answered) = near.into_split();
            let (mut replies, mut requests) = tokio::net::TcpStream::connect(&server).await.unwrap().into_split();
            tokio::spawn(async move { tokio::io::copy(&mut asked, &mut requests).await });
            tokio::spawn(async move {
                let mut buffer = vec![0; 65536];
                while let Ok(size @ 1..) = replies.read(&mut buffer).await {
                    let hold = quiet.as_ref().is_some_and(|quiet| quiet.load(Ordering::Acquire));
                    if !hold && answered.write_all(&buffer[..size]).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    address
}
