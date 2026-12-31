use std::collections::HashMap;

use redis::cmd;

use crate::client::Mode;
use crate::{Client, Code, Config, Connection, Error, Result};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Forgotten {
    pub keys: u64,
    pub elements: u64,
    pub bytes: u64,
    pub sequence: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OwnerInfo {
    pub keys: u64,
    pub elements: u64,
    pub bytes: u64,
    pub quota: u64,
}

#[derive(Clone, Debug)]
pub struct Admin {
    client: Client,
}

fn count(facts: &HashMap<String, redis::Value>, name: &str) -> Result<u64> {
    let value = facts
        .get(name)
        .ok_or_else(|| Error::new(Code::ServerError, format!("the reply has no {name}")))?;
    Ok(redis::from_redis_value_ref(value)?)
}

impl Admin {
    pub fn new(config: Config) -> Result<Self> {
        if !config.named() {
            return Err(Error::new(
                Code::Unsupported,
                "an administrative client takes the credentials of an operator only",
            ));
        }
        Ok(Self {
            client: Client::open(config, Mode::Admin)?,
        })
    }

    pub async fn ping(&self) -> Result<()> {
        self.client.ping().await
    }

    pub fn connection(&self) -> Result<Connection> {
        self.client.connection()
    }

    pub async fn forget_owner(&self, owner: &str) -> Result<Forgotten> {
        let facts = self.connection()?.command(cmd("OWNERS").arg("FORGET").arg(owner)).await?;
        Ok(Forgotten {
            keys: count(&facts, "keys")?,
            elements: count(&facts, "elements")?,
            bytes: count(&facts, "bytes")?,
            sequence: count(&facts, "sequence")?,
        })
    }

    pub async fn owner_info(&self, owner: &str) -> Result<OwnerInfo> {
        let facts = self.connection()?.command(cmd("OWNERS").arg("INFO").arg(owner)).await?;
        Ok(OwnerInfo {
            keys: count(&facts, "keys")?,
            elements: count(&facts, "elements")?,
            bytes: count(&facts, "bytes")?,
            quota: count(&facts, "quota")?,
        })
    }

    pub async fn list_owners(&self) -> Result<Vec<String>> {
        let connection = self.connection()?;
        let mut found = Vec::new();
        let mut cursor = "0".to_owned();
        loop {
            let (next, owners): (String, Vec<String>) = connection.command(cmd("OWNERS").arg("LIST").arg(&cursor)).await?;
            found.extend(owners);
            if next == "0" {
                return Ok(found);
            }
            cursor = next;
        }
    }

    pub async fn set_owner_quota(&self, owner: &str, bytes: u64) -> Result<()> {
        self.connection()?
            .command(cmd("OWNERS").arg("QUOTA").arg(owner).arg("LIMIT").arg(bytes))
            .await
    }
}
