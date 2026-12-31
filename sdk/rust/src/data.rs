use std::borrow::Cow;
use std::collections::HashMap;

use redis::{Cmd, FromRedisValue, Value, cmd, from_redis_value};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value as Json};

use crate::{Code, Connection, Error, Result};

#[derive(Clone, Debug, PartialEq)]
pub struct Hit {
    pub key: String,
    pub fields: Map<String, Json>,
    pub score: Option<f64>,
    pub distance: Option<f64>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct SearchResult {
    pub total: u64,
    pub hits: Vec<Hit>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct VectorMatch {
    pub id: String,
    pub score: f64,
    pub attributes: Option<Json>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Provenance {
    pub label: String,
    pub trust: Option<String>,
    pub owner: Option<String>,
    pub shared: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WhoAmI {
    pub login: String,
    pub label: String,
    pub trust: String,
    pub owner: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ContextInfo {
    pub label: String,
    pub trust: String,
    pub owner: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Metric {
    #[default]
    Cosine,
    L2,
    InnerProduct,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FieldKind {
    Text,
    Tag,
    Numeric,
    Vector { dimensions: usize, metric: Metric, hnsw: bool },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Field {
    pub name: String,
    pub path: String,
    pub kind: FieldKind,
    pub options: Vec<String>,
}

impl Field {
    pub fn new(name: impl Into<String>, kind: FieldKind) -> Self {
        let name = name.into();
        Self {
            path: format!("$.{name}"),
            name,
            kind,
            options: Vec::new(),
        }
    }

    pub fn vector(name: impl Into<String>, dimensions: usize) -> Self {
        Self::new(
            name,
            FieldKind::Vector {
                dimensions,
                metric: Metric::default(),
                hnsw: false,
            },
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SearchOptions {
    pub count: usize,
    pub match_all: bool,
    pub filter: Option<String>,
    pub fields: Option<Vec<String>>,
}

impl Default for SearchOptions {
    fn default() -> Self {
        Self {
            count: 10,
            match_all: false,
            filter: None,
            fields: None,
        }
    }
}

type Facts = HashMap<String, Value>;

fn blob(vector: &[f32]) -> Vec<u8> {
    vector.iter().flat_map(|value| value.to_le_bytes()).collect()
}

fn take<T: FromRedisValue>(facts: &mut Facts, name: &str) -> Result<T> {
    let value = facts
        .remove(name)
        .ok_or_else(|| Error::new(Code::ServerError, format!("the reply has no {name}")))?;
    Ok(from_redis_value(value)?)
}

impl Connection {
    pub fn documents(&self) -> Documents<'_> {
        Documents(self)
    }

    pub fn vectors(&self) -> Vectors<'_> {
        Vectors(self)
    }

    pub fn contexts(&self) -> Contexts<'_> {
        Contexts(self)
    }

    pub fn index(&self, name: impl Into<String>) -> Index<'_> {
        Index {
            connection: self,
            name: name.into(),
        }
    }

    pub async fn who_am_i(&self) -> Result<WhoAmI> {
        let mut facts: Facts = self.command(cmd("LABEL").arg("WHOAMI")).await?;
        Ok(WhoAmI {
            login: take(&mut facts, "login")?,
            label: take(&mut facts, "marking")?,
            trust: take(&mut facts, "trust")?,
            owner: take(&mut facts, "owner").unwrap_or_default(),
        })
    }

    pub async fn provenance(&self, key: &str) -> Result<Option<Provenance>> {
        let reply: Option<String> = self.command(cmd("LABEL").arg("OF").arg(key)).await?;
        Ok(reply.map(|text| {
            let (rest, owner, shared) = if let Some((rest, owner)) = text.rsplit_once(" OWNER ") {
                (rest, Some(owner.to_owned()), false)
            } else if let Some(rest) = text.strip_suffix(" SHARED") {
                (rest, None, true)
            } else {
                (text.as_str(), None, false)
            };
            let (label, trust) = match rest.split_once(';') {
                Some((label, trust)) => (label, Some(trust.to_owned())),
                None => (rest, None),
            };
            Provenance {
                label: label.to_owned(),
                trust,
                owner,
                shared,
            }
        }))
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Documents<'a>(&'a Connection);

impl Documents<'_> {
    pub async fn put<T: Serialize + ?Sized>(&self, key: &str, document: &T) -> Result<()> {
        let text = serde_json::to_string(document)?;
        self.0.command(cmd("JSON.SET").arg(key).arg("$").arg(text)).await
    }

    pub async fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let text: Option<String> = self.0.command(cmd("JSON.GET").arg(key)).await?;
        Ok(text.map(|text| serde_json::from_str(&text)).transpose()?)
    }

    pub async fn delete(&self, key: &str) -> Result<bool> {
        self.0.command(cmd("JSON.DEL").arg(key)).await
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Vectors<'a>(&'a Connection);

impl Vectors<'_> {
    pub async fn add(&self, name: &str, id: &str, vector: &[f32], attributes: Option<&Json>) -> Result<bool> {
        let mut request = cmd("VADD");
        request.arg(name).arg("FP32").arg(blob(vector)).arg(id);
        if let Some(attributes) = attributes {
            request.arg("SETATTR").arg(serde_json::to_string(attributes)?);
        }
        self.0.command(&request).await
    }

    pub async fn similar(&self, name: &str, vector: &[f32], count: usize, filter: Option<&str>) -> Result<Vec<VectorMatch>> {
        let mut request = cmd("VSIM");
        request.arg(name).arg("FP32").arg(blob(vector));
        request.arg("WITHSCORES").arg("WITHATTRIBS").arg("COUNT").arg(count);
        if let Some(filter) = filter {
            request.arg("FILTER").arg(filter);
        }
        let reply: Vec<(String, (f64, Option<String>))> = match self.0.command(&request).await? {
            Value::Map(pairs) => from_redis_value(Value::Map(pairs))?,
            _ => Vec::new(),
        };
        reply
            .into_iter()
            .map(|(id, (score, attributes))| {
                Ok(VectorMatch {
                    id,
                    score,
                    attributes: attributes.map(|text| serde_json::from_str(&text)).transpose()?,
                })
            })
            .collect()
    }

    pub async fn remove(&self, name: &str, id: &str) -> Result<bool> {
        self.0.command(cmd("VREM").arg(name).arg(id)).await
    }

    pub async fn count(&self, name: &str) -> Result<u64> {
        self.0.command(cmd("VCARD").arg(name)).await
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Contexts<'a>(&'a Connection);

impl Contexts<'_> {
    pub async fn create(&self) -> Result<String> {
        self.0.run(cmd("CONTEXT").arg("CREATE"), true).await
    }

    pub async fn info(&self, handle: &str) -> Result<ContextInfo> {
        let mut facts: Facts = self.0.command(cmd("CONTEXT").arg("INFO").arg(handle)).await?;
        Ok(ContextInfo {
            label: take(&mut facts, "marking")?,
            trust: take(&mut facts, "trust")?,
            owner: take(&mut facts, "owner").unwrap_or_default(),
        })
    }

    pub async fn drop(&self, handle: &str) -> Result<()> {
        self.0.run(cmd("CONTEXT").arg("DROP").arg(handle), true).await
    }
}

#[derive(Clone, Debug)]
pub struct Index<'a> {
    connection: &'a Connection,
    name: String,
}

fn json(value: Value) -> Result<Json> {
    Ok(match value {
        Value::Nil => Json::Null,
        Value::Int(number) => number.into(),
        Value::Double(number) => number.into(),
        Value::Boolean(flag) => flag.into(),
        other => Json::String(String::from_utf8_lossy(&from_redis_value::<Vec<u8>>(other)?).into_owned()),
    })
}

fn fields(mut facts: Facts) -> Result<Map<String, Json>> {
    let mut found = match facts.remove("$") {
        Some(document) => match serde_json::from_str(&from_redis_value::<String>(document)?)? {
            Json::Object(document) => document,
            other => Map::from_iter([("$".to_owned(), other)]),
        },
        None => Map::new(),
    };
    for (name, value) in facts {
        found.insert(name, json(value)?);
    }
    Ok(found)
}

impl SearchOptions {
    fn query(&self, words: &str) -> Option<String> {
        let found: Vec<Cow<'_, str>> = words
            .split(|letter: char| letter.is_ascii() && !letter.is_ascii_alphanumeric() && letter != '_')
            .filter(|word| !word.is_empty())
            .map(|word| {
                if word.eq_ignore_ascii_case("ismissing") || word.bytes().all(|letter| letter == b'_') {
                    Cow::Owned(format!("\"{word}\""))
                } else {
                    Cow::Borrowed(word)
                }
            })
            .collect();
        if found.is_empty() {
            return None;
        }
        let query = found.join(if self.match_all { " " } else { "|" });
        Some(match &self.filter {
            Some(filter) => format!("({filter}) ({query})"),
            None => format!("({query})"),
        })
    }

    fn returned(&self, request: &mut Cmd, extra: &[&str]) {
        if let Some(fields) = &self.fields {
            request.arg("RETURN").arg(fields.len() + extra.len()).arg(fields).arg(extra);
        }
    }
}

impl Index<'_> {
    pub async fn create(&self, prefix: &str, fields: &[Field]) -> Result<()> {
        let mut request = cmd("FT.CREATE");
        request
            .arg(&self.name)
            .arg("ON")
            .arg("JSON")
            .arg("PREFIX")
            .arg(1)
            .arg(prefix)
            .arg("SCHEMA");
        for field in fields {
            request.arg(&field.path).arg("AS").arg(&field.name);
            match field.kind {
                FieldKind::Text => request.arg("TEXT"),
                FieldKind::Tag => request.arg("TAG"),
                FieldKind::Numeric => request.arg("NUMERIC"),
                FieldKind::Vector {
                    dimensions,
                    metric,
                    hnsw,
                } => request
                    .arg("VECTOR")
                    .arg(if hnsw { "HNSW" } else { "FLAT" })
                    .arg(6)
                    .arg("TYPE")
                    .arg("FLOAT32")
                    .arg("DIM")
                    .arg(dimensions)
                    .arg("DISTANCE_METRIC")
                    .arg(match metric {
                        Metric::Cosine => "COSINE",
                        Metric::L2 => "L2",
                        Metric::InnerProduct => "IP",
                    }),
            };
            request.arg(&field.options);
        }
        self.connection.command(&request).await
    }

    pub async fn drop(&self) -> Result<()> {
        self.connection.command(cmd("FT.DROPINDEX").arg(&self.name)).await
    }

    async fn search(&self, request: &Cmd) -> Result<SearchResult> {
        let mut reply: Facts = self.connection.command(request).await?;
        let rows: Vec<Facts> = take(&mut reply, "results")?;
        let hits = rows.into_iter().map(|mut row| {
            let mut facts: Facts = take(&mut row, "extra_attributes")?;
            let distance = facts.remove("__distance").map(from_redis_value).transpose()?;
            let score = row.remove("score").map(from_redis_value).transpose()?;
            Ok(Hit {
                key: take(&mut row, "id")?,
                fields: fields(facts)?,
                score,
                distance,
            })
        });
        Ok(SearchResult {
            hits: hits.collect::<Result<_>>()?,
            total: take(&mut reply, "total_results")?,
        })
    }

    pub async fn text(&self, words: &str, options: &SearchOptions) -> Result<SearchResult> {
        let Some(query) = options.query(words) else {
            return Ok(SearchResult::default());
        };
        let mut request = cmd("FT.SEARCH");
        request.arg(&self.name).arg(query).arg("WITHSCORES");
        options.returned(&mut request, &[]);
        request.arg("LIMIT").arg(0).arg(options.count).arg("DIALECT").arg(2);
        self.search(&request).await
    }

    pub async fn nearest(&self, field: &str, vector: &[f32], options: &SearchOptions) -> Result<SearchResult> {
        let filter = options.filter.as_deref().unwrap_or("*");
        let query = format!("({filter})=>[KNN {} @{field} $vector AS __distance]", options.count);
        let mut request = cmd("FT.SEARCH");
        request.arg(&self.name).arg(query).arg("SORTBY").arg("__distance");
        options.returned(&mut request, &["__distance"]);
        request
            .arg("LIMIT")
            .arg(0)
            .arg(options.count)
            .arg("PARAMS")
            .arg(2)
            .arg("vector")
            .arg(blob(vector));
        self.search(request.arg("DIALECT").arg(2)).await
    }

    pub async fn hybrid(&self, words: &str, field: &str, vector: &[f32], options: &SearchOptions) -> Result<SearchResult> {
        let Some(query) = options.query(words) else {
            return self.nearest(field, vector, options).await;
        };
        let mut request = cmd("FT.HYBRID");
        request
            .arg(&self.name)
            .arg("SEARCH")
            .arg(query)
            .arg("VSIM")
            .arg(format!("@{field}"))
            .arg("$vector");
        request.arg("KNN").arg(2).arg("K").arg(options.count);
        if let Some(filter) = &options.filter {
            request.arg("FILTER").arg(filter);
        }
        let mut loaded = vec!["@__key".to_owned(), "@__score".to_owned()];
        match &options.fields {
            Some(fields) => loaded.extend(fields.iter().map(|name| format!("@{name}"))),
            None => loaded.push("@$".to_owned()),
        }
        request.arg("COMBINE").arg("RRF").arg(2).arg("CONSTANT").arg(60);
        request
            .arg("LOAD")
            .arg(loaded.len())
            .arg(loaded)
            .arg("LIMIT")
            .arg(0)
            .arg(options.count);
        request.arg("PARAMS").arg(2).arg("vector").arg(blob(vector));
        let mut reply: Facts = self.connection.command(&request).await?;
        let rows: Vec<Facts> = take(&mut reply, "results")?;
        let hits = rows.into_iter().map(|mut row| {
            Ok(Hit {
                key: take(&mut row, "__key")?,
                score: Some(take(&mut row, "__score")?),
                distance: None,
                fields: fields(row)?,
            })
        });
        Ok(SearchResult {
            hits: hits.collect::<Result<_>>()?,
            total: take(&mut reply, "total_results")?,
        })
    }
}
