mod support;

use std::collections::HashMap;
use std::pin::Pin;
use std::time::Duration;

use eski::redis::{self, Cmd, Pipeline, Value};
use eski::{Admin, Client, Code, Config, Connection, Field, FieldKind, Result, Scope, SearchOptions, SearchResult};
use serde_json::{Value as Json, json};
use support::{SETTINGS, config, control, text, token};

#[derive(Clone)]
struct Place {
    scope: Option<Scope>,
}

#[derive(Default)]
struct Runner {
    clients: HashMap<String, Client>,
    admins: HashMap<String, Admin>,
    bound: HashMap<String, Scope>,
    saved: HashMap<String, Json>,
}

fn request(step: &Json) -> Config {
    let login = step["login"].as_str();
    let mut found = match step["server"].as_str() {
        None => config(login),
        Some(server) => {
            let port = &SETTINGS[format!("{server}_port")];
            let address = format!("redis://{}:{port}", text(&SETTINGS["host"]));
            let found = Config::new(address).unwrap();
            match login {
                None => found,
                Some(name) => found.credentials(name, text(&SETTINGS["logins"][name])),
            }
        }
    };
    if let Some(password) = step["password"].as_str() {
        found = found.credentials(login.unwrap(), password);
    }
    if let Some(owner) = step["owner"].as_str() {
        found = found.fixed_owner(owner);
    }
    if step["mode"] == "ordinary" {
        found = found.ordinary();
    }
    found
}

fn command(arguments: &Json) -> Cmd {
    let mut out = Cmd::new();
    for argument in arguments.as_array().unwrap() {
        match argument {
            Json::String(word) => out.arg(word),
            other => out.arg(other.to_string()),
        };
    }
    out
}

fn plain(value: Value) -> Json {
    match value {
        Value::Nil => Json::Null,
        Value::Int(number) => number.into(),
        Value::Double(number) => number.into(),
        Value::Boolean(flag) => flag.into(),
        Value::Okay => "OK".into(),
        Value::ServerError(error) => json!({"$error": Code::of_server_error(&error).as_str()}),
        Value::Array(items) | Value::Set(items) => items.into_iter().map(plain).collect(),
        Value::Map(pairs) => pairs
            .into_iter()
            .map(|(name, value)| (text(&plain(name)).to_owned(), plain(value)))
            .collect::<serde_json::Map<_, _>>()
            .into(),
        other => redis::from_redis_value::<String>(other).unwrap().into(),
    }
}

fn matches(expected: &Json, actual: &Json) -> bool {
    match (expected, actual) {
        (Json::Object(wanted), Json::Object(found)) => wanted
            .iter()
            .all(|(name, item)| found.get(name).is_some_and(|given| matches(item, given))),
        (Json::Array(wanted), Json::Array(found)) => {
            wanted.len() == found.len() && wanted.iter().zip(found).all(|(item, given)| matches(item, given))
        }
        (Json::Number(wanted), Json::Number(found)) => {
            let (wanted, found) = (wanted.as_f64().unwrap(), found.as_f64().unwrap());
            (wanted - found).abs() <= 1e-5 * wanted.abs().max(1.0)
        }
        _ => expected == actual,
    }
}

fn sort(value: &mut Json) {
    let items = if value.is_array() { value } else { &mut value["hits"] };
    items
        .as_array_mut()
        .unwrap()
        .sort_by_key(|item| item["key"].as_str().or(item.as_str()).unwrap().to_owned());
}

fn vector(value: &Json) -> Vec<f32> {
    serde_json::from_value(value.clone()).unwrap()
}

fn found(result: SearchResult) -> Json {
    let hits: Vec<Json> = result
        .hits
        .into_iter()
        .map(|hit| json!({"key": hit.key, "fields": hit.fields, "score": hit.score, "distance": hit.distance}))
        .collect();
    json!({"total": result.total, "hits": hits})
}

impl Runner {
    fn resolve(&self, value: &Json) -> Json {
        match value {
            Json::Object(items) => {
                if let Some(name) = items.get("$").and_then(Json::as_str) {
                    return self.saved[name].clone();
                }
                if let Some(name) = items.get("$token").and_then(Json::as_str) {
                    return token(name, "token").into();
                }
                items
                    .iter()
                    .map(|(name, item)| (name.clone(), self.resolve(item)))
                    .collect::<serde_json::Map<_, _>>()
                    .into()
            }
            Json::Array(items) => items.iter().map(|item| self.resolve(item)).collect(),
            other => other.clone(),
        }
    }

    fn scope(&self, value: &Json) -> Result<Scope> {
        let fields = self.resolve(value);
        let word = |name: &str| fields[name].as_str();
        let subjects = [word("owner"), word("context"), word("token")].iter().flatten().count();
        if subjects + usize::from(fields["shared"] == true) > 1 {
            return Err(redis::make_extension_error("scope_invalid".to_owned(), None).into());
        }
        let mut scope = if let Some(owner) = word("owner") {
            Scope::owner(owner)
        } else if let Some(handle) = word("context") {
            Scope::context(handle)
        } else if let Some(token) = word("token") {
            Scope::token(token)
        } else if fields["shared"] == true {
            Scope::shared()
        } else {
            Scope::at_label(word("label").unwrap_or_default())
        };
        if let Some(label) = word("label") {
            scope = scope.label(label);
        }
        if let Some(trust) = word("trust") {
            scope = scope.trust(trust);
        }
        scope.validate()?;
        Ok(scope)
    }

    fn connection(&self, name: &str, place: &Place) -> Result<Connection> {
        let client = &self.clients[name];
        match (self.bound.get(name), &place.scope) {
            (Some(bound), Some(outer)) => client.scope(outer.clone())?.scope(bound.clone()),
            (Some(scope), None) | (None, Some(scope)) => client.scope(scope.clone()),
            (None, None) => client.connection(),
        }
    }

    fn steps<'a>(&'a mut self, place: Place, steps: &'a Json) -> Pin<Box<dyn Future<Output = ()> + 'a>> {
        Box::pin(async move {
            for step in steps.as_array().into_iter().flatten() {
                self.step(&place, step).await;
            }
        })
    }

    async fn step(&mut self, place: &Place, step: &Json) {
        let outcome = self.perform(place, step).await;
        if let Some(wanted) = step["error"].as_str() {
            match outcome {
                Err(error) => assert_eq!(error.code().as_str(), wanted, "{step}\n{error:?}"),
                Ok(value) => panic!("{step}\nexpected {wanted}, got {value}"),
            }
            return;
        }
        let mut actual = outcome.unwrap_or_else(|error| panic!("{step}\n{error:?}"));
        if let Some(name) = step["save"].as_str() {
            self.saved.insert(name.to_owned(), actual.clone());
        }
        if let Some(expected) = step.get("expect") {
            let mut expected = self.resolve(expected);
            if step["with"]["order"] == "any" {
                sort(&mut expected);
                sort(&mut actual);
            }
            assert!(matches(&expected, &actual), "{step}\nexpected {expected}\nactual   {actual}");
        }
    }

    async fn perform(&mut self, place: &Place, step: &Json) -> Result<Json> {
        match text(&step["do"]) {
            "control" => {
                control(text(&step["request"]));
                return Ok(Json::Null);
            }
            "sleep" => {
                tokio::time::sleep(Duration::from_secs_f64(step["seconds"].as_f64().unwrap())).await;
                return Ok(Json::Null);
            }
            "open" => {
                let client = Client::new(request(step))?;
                self.clients.insert(text(&step["as"]).to_owned(), client.clone());
                client.ping().await?;
                return Ok("PONG".into());
            }
            "admin" => {
                let admin = Admin::new(request(step))?;
                self.admins.insert(text(&step["as"]).to_owned(), admin.clone());
                admin.ping().await?;
                return Ok("PONG".into());
            }
            "enter" => {
                let scope = self.scope(&step["scope"])?;
                if let (Some(outer), Some(client)) = (&place.scope, self.clients.values().next()) {
                    client.scope(outer.clone())?.scope(scope.clone())?;
                }
                self.steps(Place { scope: Some(scope) }, &step["steps"]).await;
                return Ok(Json::Null);
            }
            "bind" => {
                let scope = self.scope(&step["scope"])?;
                let client = self.clients[text(&step["on"])].clone();
                client.scope(scope.clone())?;
                self.bound.insert(text(&step["as"]).to_owned(), scope);
                self.clients.insert(text(&step["as"]).to_owned(), client);
                return Ok(Json::Null);
            }
            _ => {}
        }
        let name = text(&step["on"]);
        if let Some(admin) = self.admins.get(name) {
            return administer(admin, step).await;
        }
        if step["do"] == "command" && step["args"] == json!(["PING"]) && place.scope.is_none() {
            return self.clients[name].ping().await.map(|()| "PONG".into());
        }
        if step["do"] == "interleave" {
            let scopes = step["scopes"].as_array().unwrap();
            let client = self.clients[name].clone();
            let rounds = i64::try_from(step["rounds"].as_u64().unwrap()).unwrap();
            let mut tasks = Vec::new();
            for scope in scopes {
                tasks.push(tokio::spawn(turns(
                    client.scope(self.scope(scope)?)?,
                    scope["owner"].to_string(),
                    rounds,
                    step["shared_keys"].as_i64().unwrap_or(0),
                )));
            }
            for task in tasks {
                task.await.unwrap()?;
            }
            return Ok(Json::Null);
        }
        let mut connection = self.connection(name, place)?;
        let mut queued = Pipeline::new();
        for arguments in step["commands"].as_array().into_iter().flatten() {
            queued.add_command(command(arguments));
        }
        match text(&step["do"]) {
            "command" => {
                let reply: Value = connection.command(&command(&step["args"])).await?;
                Ok(plain(reply))
            }
            "pipeline" => {
                let replies: Vec<Value> = queued.ignore_errors().query_async(&mut connection).await?;
                Ok(replies.into_iter().map(plain).collect())
            }
            "transaction" => {
                let replies: Vec<Value> = connection.transaction(queued.ignore_errors()).await?;
                Ok(replies.into_iter().map(plain).collect())
            }
            "watch" => {
                let own = connection.dedicated().await?;
                own.command::<()>(redis::cmd("WATCH").arg(serde_json::from_value::<Vec<String>>(step["keys"].clone()).unwrap()))
                    .await?;
                for arguments in step["during"].as_array().unwrap() {
                    connection.command::<()>(&command(arguments)).await?;
                }
                let replies: Vec<Value> = own.transaction(&queued).await?;
                Ok(replies.into_iter().map(plain).collect())
            }
            _ => call(&connection, text(&step["api"]), &self.resolve(&step["with"])).await,
        }
    }
}

async fn turns(connection: Connection, owner: String, rounds: i64, shared: i64) -> Result<()> {
    for turn in 0..rounds {
        let (key, mark) = (format!("k:{turn}"), format!("{owner}-{turn}"));
        connection.command::<()>(redis::cmd("SET").arg(&key).arg(&mark)).await?;
        let mut pipeline = Pipeline::new();
        pipeline.cmd("GET").arg(&key).cmd("DBSIZE");
        let (read, size): (String, i64) = connection.transaction(&pipeline).await?;
        assert_eq!((read, size), (mark, turn + 1 + shared));
    }
    Ok(())
}

async fn administer(admin: &Admin, step: &Json) -> Result<Json> {
    let owner = step["with"]["owner"].as_str().unwrap_or_default();
    Ok(match text(&step["api"]) {
        "list_owners" => json!(admin.list_owners().await?),
        "owner_info" => json!({"keys": admin.owner_info(owner).await?.keys}),
        "forget_owner" => json!({"keys": admin.forget_owner(owner).await?.keys}),
        _ => {
            admin.set_owner_quota(owner, step["with"]["bytes"].as_u64().unwrap()).await?;
            true.into()
        }
    })
}

async fn call(connection: &Connection, api: &str, given: &Json) -> Result<Json> {
    let word = |name: &str| given[name].as_str().unwrap_or_default();
    let count = given["count"].as_u64().map_or(10, |count| usize::try_from(count).unwrap());
    let options = SearchOptions {
        count,
        match_all: given["match"] == "all",
        filter: given["filter"].as_str().map(str::to_owned),
        fields: None,
    };
    let index = connection.index(word("index"));
    Ok(match api {
        "documents.put" => {
            connection.documents().put(word("key"), &given["value"]).await?;
            true.into()
        }
        "documents.get" => connection.documents().get::<Json>(word("key")).await?.unwrap_or_default(),
        "documents.delete" => connection.documents().delete(word("key")).await?.into(),
        "vectors.add" => {
            let attributes = given.get("attributes").filter(|value| !value.is_null());
            let vectors = connection.vectors();
            vectors
                .add(word("set"), word("id"), &vector(&given["vector"]), attributes)
                .await?
                .into()
        }
        "vectors.similar" => connection
            .vectors()
            .similar(word("set"), &vector(&given["vector"]), count, given["filter"].as_str())
            .await?
            .into_iter()
            .map(|hit| json!({"id": hit.id, "score": hit.score, "attributes": hit.attributes}))
            .collect(),
        "vectors.remove" => connection.vectors().remove(word("set"), word("id")).await?.into(),
        "vectors.count" => connection.vectors().count(word("set")).await?.into(),
        "contexts.create" => connection.contexts().create().await?.into(),
        "contexts.info" => {
            let info = connection.contexts().info(word("handle")).await?;
            json!({"label": info.label, "trust": info.trust, "owner": info.owner})
        }
        "contexts.drop" => {
            connection.contexts().drop(word("handle")).await?;
            true.into()
        }
        "index.create" => {
            let fields: Vec<Field> = given["fields"].as_array().unwrap().iter().map(field).collect();
            index.create(word("prefix"), &fields).await?;
            true.into()
        }
        "index.text" => found(index.text(word("text"), &options).await?),
        "index.nearest" => found(index.nearest(word("field"), &vector(&given["vector"]), &options).await?),
        "index.hybrid" => found(
            index
                .hybrid(word("text"), word("field"), &vector(&given["vector"]), &options)
                .await?,
        ),
        "provenance" => connection.provenance(word("key")).await?.map_or(
            Json::Null,
            |source| json!({"label": source.label, "trust": source.trust, "owner": source.owner, "shared": source.shared}),
        ),
        "whoami" => {
            let who = connection.who_am_i().await?;
            json!({"login": who.login, "label": who.label, "trust": who.trust, "owner": who.owner})
        }
        other => panic!("unknown call {other}"),
    })
}

fn field(value: &Json) -> Field {
    let name = text(&value["name"]);
    match text(&value["type"]) {
        "text" => Field::new(name, FieldKind::Text),
        "tag" => Field::new(name, FieldKind::Tag),
        "numeric" => Field::new(name, FieldKind::Numeric),
        _ => Field::vector(name, usize::try_from(value["dimensions"].as_u64().unwrap()).unwrap()),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn every_case_of_the_contract() {
    let path = format!("{}/cases.json", text(&SETTINGS["contract"]));
    let file: Json = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let mut failed = Vec::new();
    let cases = file["cases"].as_array().unwrap();
    for case in cases {
        let (name, steps) = (text(&case["name"]).to_owned(), case["steps"].clone());
        let outcome = tokio::task::spawn_blocking(move || {
            control("reset");
            tokio::runtime::Handle::current().block_on(Runner::default().steps(Place { scope: None }, &steps));
        })
        .await;
        println!("{} {name}", if outcome.is_ok() { "pass" } else { "FAIL" });
        if outcome.is_err() {
            failed.push(name);
        }
    }
    println!("{} of {} cases passed", cases.len() - failed.len(), cases.len());
    assert!(failed.is_empty(), "{failed:#?}");
}
