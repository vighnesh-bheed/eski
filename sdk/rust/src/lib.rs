#![doc = include_str!("../README.md")]

mod admin;
mod client;
#[rustfmt::skip]
mod contract;
mod data;
mod error;
mod guard;
mod scope;

pub use admin::{Admin, Forgotten, OwnerInfo};
pub use client::{Client, Config, Connection, Subscription};
pub use data::{
    ContextInfo, Contexts, Documents, Field, FieldKind, Hit, Index, Metric, Provenance, SearchOptions, SearchResult, VectorMatch,
    Vectors, WhoAmI,
};
pub use error::{Code, Error, Result};
pub use redis;
pub use scope::{Scope, encode_token};
