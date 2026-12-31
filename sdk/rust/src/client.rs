use std::borrow::Cow;
use std::collections::HashMap;
use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use futures_util::FutureExt;
use redis::aio::{ConnectionLike, MultiplexedConnection};
use redis::{
    AsyncConnectionConfig, Cmd, ConnectionInfo, FromRedisValue, IntoConnectionInfo, Msg, Pipeline, ProtocolVersion, PushInfo,
    PushKind, RedisFuture, RedisResult, ToRedisArgs, Value,
};
use tokio::sync::{Mutex, mpsc};

use crate::guard::{Inspected, inspect};
use crate::{Code, Error, Result, Scope};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Mode {
    Scoped,
    Fixed(String),
    Ordinary,
    Admin,
}

#[derive(Clone)]
pub struct Config {
    info: ConnectionInfo,
    owner: Option<String>,
    ordinary: bool,
    response_timeout: Duration,
    connection_timeout: Duration,
}

impl fmt::Debug for Config {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.debug_struct("Config")
            .field("address", &self.info.addr().to_string())
            .field("owner", &self.owner)
            .field("ordinary", &self.ordinary)
            .finish_non_exhaustive()
    }
}

impl Config {
    pub fn new(address: impl IntoConnectionInfo) -> Result<Self> {
        let info = address
            .into_connection_info()
            .map_err(|error| Error::from_redis(error, false))?;
        let settings = info.redis_settings().clone().set_protocol(ProtocolVersion::RESP3);
        Ok(Self {
            info: info.set_redis_settings(settings),
            owner: None,
            ordinary: false,
            response_timeout: Duration::from_secs(10),
            connection_timeout: Duration::from_secs(5),
        })
    }

    #[must_use]
    pub fn credentials(mut self, username: impl AsRef<str>, password: impl AsRef<str>) -> Self {
        let settings = self.info.redis_settings().clone();
        self.info = self
            .info
            .set_redis_settings(settings.set_username(username).set_password(password));
        self
    }

    #[must_use]
    pub fn fixed_owner(mut self, owner: impl Into<String>) -> Self {
        self.owner = Some(owner.into());
        self
    }

    #[must_use]
    pub fn ordinary(mut self) -> Self {
        self.ordinary = true;
        self
    }

    #[must_use]
    pub fn response_timeout(mut self, limit: Duration) -> Self {
        self.response_timeout = limit;
        self
    }

    #[must_use]
    pub fn connection_timeout(mut self, limit: Duration) -> Self {
        self.connection_timeout = limit;
        self
    }

    pub(crate) fn named(&self) -> bool {
        self.info.redis_settings().username().is_some() && self.owner.is_none() && !self.ordinary
    }
}

#[derive(Clone)]
struct Link {
    connection: MultiplexedConnection,
    dead: Arc<AtomicBool>,
}

#[derive(Default)]
struct Slot {
    link: Option<Link>,
    failed: Option<(Instant, Error)>,
}

struct Inner {
    client: redis::Client,
    mode: Mode,
    response_timeout: Duration,
    connection_timeout: Duration,
    slot: Mutex<Slot>,
}

impl Inner {
    async fn open(&self, response_timeout: Option<Duration>, messages: Option<mpsc::UnboundedSender<PushInfo>>) -> Result<Link> {
        let dead = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&dead);
        let config = AsyncConnectionConfig::new()
            .set_connection_timeout(Some(self.connection_timeout))
            .set_response_timeout(response_timeout)
            .set_push_sender(move |push: PushInfo| {
                if push.kind == PushKind::Disconnection {
                    flag.store(true, Ordering::Release);
                }
                messages.as_ref().map_or(Ok(()), |messages| messages.send(push))
            });
        let connection = self
            .client
            .get_multiplexed_async_connection_with_config(&config)
            .await
            .map_err(|error| Error::from_redis(error, false))?;
        let mut link = Link { connection, dead };
        self.verify(&mut link).await?;
        Ok(link)
    }

    async fn verify(&self, link: &mut Link) -> Result<()> {
        if self.mode == Mode::Ordinary {
            return Ok(());
        }
        let facts: HashMap<String, Value> = redis::cmd("LABEL")
            .arg("WHOAMI")
            .query_async(&mut link.connection)
            .await
            .map_err(|error| Error::from_redis(error, false))?;
        let text = |name: &str| facts.get(name).and_then(|value| String::from_redis_value_ref(value).ok());
        let Some(owners) = text("owners") else {
            return Err(Error::new(Code::AccessControlUnavailable, "the server runs without owners"));
        };
        match &self.mode {
            Mode::Fixed(owner) if owners != "fixed" || text("owner").as_ref() != Some(owner) => Err(Error::new(
                Code::IdentityMismatch,
                "the login is not bound to the expected owner",
            )),
            Mode::Admin if text("top").as_deref() != Some("1") || text("owner-operator").as_deref() != Some("1") => {
                Err(Error::new(Code::OperatorRequired, "the login is not an operator of owners"))
            }
            Mode::Scoped if text("owner-operator").as_deref() == Some("1") => Err(Error::new(
                Code::IdentityMismatch,
                "the login belongs to the operator; use the administrative client",
            )),
            Mode::Scoped if owners == "fixed" => Err(Error::new(
                Code::IdentityMismatch,
                "the login belongs to one owner; name that owner as the fixed owner",
            )),
            _ => Ok(()),
        }
    }

    async fn shared(&self) -> Result<Link> {
        let asked = Instant::now();
        let mut slot = self.slot.lock().await;
        if let Some(link) = &slot.link
            && !link.dead.load(Ordering::Acquire)
        {
            return Ok(link.clone());
        }
        slot.link = None;
        if let Some((at, error)) = &slot.failed
            && *at >= asked
        {
            return Err(error.clone());
        }
        match self.open(Some(self.response_timeout), None).await {
            Ok(link) => {
                slot.failed = None;
                slot.link = Some(link.clone());
                Ok(link)
            }
            Err(error) => {
                slot.failed = Some((Instant::now(), error.clone()));
                Err(error)
            }
        }
    }
}

#[derive(Clone)]
pub struct Client {
    inner: Arc<Inner>,
}

impl fmt::Debug for Client {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.debug_struct("Client")
            .field("mode", &self.inner.mode)
            .finish_non_exhaustive()
    }
}

impl Client {
    pub fn new(config: Config) -> Result<Self> {
        let mode = match (&config.owner, config.ordinary) {
            (Some(_), true) => return Err(Error::new(Code::ScopeConflict, "an ordinary client has no fixed owner")),
            (Some(owner), false) => {
                Scope::owner(owner).validate()?;
                Mode::Fixed(owner.clone())
            }
            (None, true) => Mode::Ordinary,
            (None, false) => Mode::Scoped,
        };
        Self::open(config, mode)
    }

    pub(crate) fn open(config: Config, mode: Mode) -> Result<Self> {
        Ok(Self {
            inner: Arc::new(Inner {
                client: redis::Client::open(config.info).map_err(|error| Error::from_redis(error, false))?,
                mode,
                response_timeout: config.response_timeout,
                connection_timeout: config.connection_timeout,
                slot: Mutex::default(),
            }),
        })
    }

    pub async fn ping(&self) -> Result<()> {
        let mut link = self.inner.shared().await?;
        redis::cmd("PING")
            .exec_async(&mut link.connection)
            .await
            .map_err(|error| Error::from_redis(error, false))
    }

    pub fn connection(&self) -> Result<Connection> {
        if self.inner.mode == Mode::Scoped {
            return Err(Error::new(Code::ScopeMissing, "no scope is bound"));
        }
        Ok(self.bound(None))
    }

    pub fn scope(&self, scope: Scope) -> Result<Connection> {
        scope.validate()?;
        match &self.inner.mode {
            Mode::Ordinary | Mode::Admin => {
                return Err(Error::new(Code::ScopeConflict, "an ordinary client does not take a scope"));
            }
            Mode::Fixed(owner) if !scope.belongs_to(owner) => {
                return Err(Error::new(
                    Code::ScopeConflict,
                    "the scope belongs to another subject than the fixed owner",
                ));
            }
            _ => {}
        }
        Ok(self.bound(Some(Arc::new(scope))))
    }

    fn bound(&self, scope: Option<Arc<Scope>>) -> Connection {
        Connection {
            inner: Arc::clone(&self.inner),
            scope,
            own: None,
        }
    }
}

#[derive(Clone)]
pub struct Connection {
    inner: Arc<Inner>,
    scope: Option<Arc<Scope>>,
    own: Option<Link>,
}

impl fmt::Debug for Connection {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.debug_struct("Connection")
            .field("scope", &self.scope)
            .field("dedicated", &self.own.is_some())
            .finish_non_exhaustive()
    }
}

fn dropped(error: &Error) -> bool {
    error.code() == Code::ConnectionLost
}

fn unusable(error: &Error) -> bool {
    dropped(error) || error.code() == Code::Timeout
}

impl Connection {
    pub fn scope(&self, scope: Scope) -> Result<Self> {
        scope.validate()?;
        scope.within(self.scope.as_deref())?;
        let mut inner = Client {
            inner: Arc::clone(&self.inner),
        }
        .scope(scope)?;
        inner.own.clone_from(&self.own);
        Ok(inner)
    }

    pub fn current_scope(&self) -> Option<&Scope> {
        self.scope.as_deref()
    }

    pub async fn dedicated(&self) -> Result<Self> {
        Ok(Self {
            own: Some(self.inner.open(None, None).await?),
            ..self.clone()
        })
    }

    fn prefixed(&self, arguments: &[Vec<u8>]) -> Cmd {
        let words = self.scope.as_ref().map(|scope| scope.wire()).unwrap_or_default();
        let mut out = Cmd::new();
        for word in words {
            out.arg(word);
        }
        for argument in arguments {
            out.arg(argument.as_slice());
        }
        out
    }

    fn prepare<'a>(&self, cmd: &'a Cmd, inspected: &Inspected, allowed: &[&str]) -> Result<Cow<'a, Cmd>> {
        if inspected.blocking && self.own.is_none() {
            return Err(Error::new(
                Code::Unsupported,
                "a blocking command needs a dedicated connection, because it holds up all others",
            ));
        }
        if matches!(self.inner.mode, Mode::Ordinary | Mode::Admin) {
            return Ok(Cow::Borrowed(cmd));
        }
        inspected.check(allowed)?;
        if self.scope.is_none() || inspected.unscoped {
            return Ok(Cow::Borrowed(cmd));
        }
        let mut out = self.prefixed(&inspected.arguments);
        out.set_no_response(cmd.is_no_response());
        Ok(Cow::Owned(out))
    }

    async fn link(&self) -> Result<Link> {
        match &self.own {
            Some(link) => Ok(link.clone()),
            None => self.inner.shared().await,
        }
    }

    pub(crate) async fn execute(&self, cmd: &Cmd, internal: bool) -> Result<Value> {
        let inspected = inspect(cmd);
        let allowed: &[&str] = match (internal, self.own.is_some()) {
            (true, _) => &["context|create", "context|drop"],
            (false, true) => &["watch", "unwatch"],
            (false, false) => &[],
        };
        let ready = self.prepare(cmd, &inspected, allowed)?;
        let mut again = inspected.retryable && self.own.is_none();
        loop {
            let mut link = self.link().await?;
            let error = match link.connection.send_packed_command(&ready).await {
                Ok(value) => return Ok(value),
                Err(error) => Error::from_redis(error, !inspected.retryable),
            };
            if unusable(&error) {
                link.dead.store(true, Ordering::Release);
            }
            if !dropped(&error) || !std::mem::take(&mut again) {
                return Err(error);
            }
        }
    }

    async fn execute_all(&self, pipeline: &Pipeline) -> Result<Vec<Value>> {
        let atomic = pipeline.is_transaction();
        let mut ready = Pipeline::with_capacity(pipeline.len() + 2);
        if atomic {
            ready.add_command(self.prefixed(&[b"MULTI".to_vec()]));
        }
        for cmd in pipeline.cmd_iter() {
            ready.add_command(self.prepare(cmd, &inspect(cmd), &[])?.into_owned());
        }
        if atomic {
            ready.add_command(self.prefixed(&[b"EXEC".to_vec()]));
        }
        let mut link = self.link().await?;
        let mut replies = link
            .connection
            .send_packed_commands(&ready, 0, ready.len())
            .await
            .map_err(|error| Error::from_redis(error, true))
            .inspect_err(|error| {
                if unusable(error) {
                    link.dead.store(true, Ordering::Release);
                }
            })?;
        if !atomic {
            return Ok(replies);
        }
        let outcome = replies.pop();
        for reply in replies {
            if let Value::ServerError(error) = reply {
                return Err(Error::from_redis(error.into(), false));
            }
        }
        Ok(outcome.into_iter().collect())
    }

    pub async fn command<T: FromRedisValue>(&self, cmd: &Cmd) -> Result<T> {
        self.run(cmd, false).await
    }

    pub(crate) async fn run<T: FromRedisValue>(&self, cmd: &Cmd, internal: bool) -> Result<T> {
        let reply = self
            .execute(cmd, internal)
            .await?
            .extract_error()
            .map_err(|error| Error::from_redis(error, false))?;
        redis::from_redis_value(reply).map_err(|error| Error::from_redis(error.into(), !inspect(cmd).retryable))
    }

    pub async fn transaction<T: FromRedisValue>(&self, pipeline: &Pipeline) -> Result<T> {
        let mut pipeline = pipeline.clone();
        pipeline.atomic();
        let mut connection = self.clone();
        let outcome: Option<T> = pipeline.query_async(&mut connection).await?;
        outcome.ok_or_else(|| Error::new(Code::TransactionAborted, "a watched key changed"))
    }

    async fn listen(&self, channels: impl ToRedisArgs, patterns: bool) -> Result<Subscription> {
        if self.inner.mode == Mode::Scoped {
            return Err(Error::new(
                Code::Unsupported,
                "a subscription needs a login with a fixed owner",
            ));
        }
        if self.scope.as_ref().is_some_and(|scope| scope.has_label()) {
            return Err(Error::new(Code::Unsupported, "a subscription runs at the label of its login"));
        }
        let (sender, messages) = mpsc::unbounded_channel();
        let mut link = self.inner.open(Some(self.inner.response_timeout), Some(sender)).await?;
        let outcome = if patterns {
            link.connection.psubscribe(channels).await
        } else {
            link.connection.subscribe(channels).await
        };
        outcome.map_err(|error| Error::from_redis(error, false))?;
        Ok(Subscription { messages, _link: link })
    }

    pub async fn subscribe(&self, channels: impl ToRedisArgs) -> Result<Subscription> {
        self.listen(channels, false).await
    }

    pub async fn psubscribe(&self, patterns: impl ToRedisArgs) -> Result<Subscription> {
        self.listen(patterns, true).await
    }
}

impl ConnectionLike for Connection {
    fn req_packed_command<'a>(&'a mut self, cmd: &'a Cmd) -> RedisFuture<'a, Value> {
        async move { Ok(self.execute(cmd, false).await?) }.boxed()
    }

    fn req_packed_commands<'a>(&'a mut self, pipeline: &'a Pipeline, _: usize, _: usize) -> RedisFuture<'a, Vec<Value>> {
        async move { RedisResult::Ok(self.execute_all(pipeline).await?) }.boxed()
    }

    fn get_db(&self) -> i64 {
        self.inner.client.get_connection_info().redis_settings().db()
    }
}

pub struct Subscription {
    messages: mpsc::UnboundedReceiver<PushInfo>,
    _link: Link,
}

impl fmt::Debug for Subscription {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.debug_struct("Subscription").finish_non_exhaustive()
    }
}

impl Subscription {
    pub async fn next(&mut self) -> Result<Msg> {
        while let Some(push) = self.messages.recv().await {
            if push.kind == PushKind::Disconnection {
                break;
            }
            if let Some(message) = Msg::from_push_info(push) {
                return Ok(message);
            }
        }
        self.messages.close();
        Err(Error::new(Code::ConnectionLost, "the subscription lost its connection"))
    }
}
