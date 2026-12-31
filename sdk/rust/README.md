# Eski for Rust

An async Rust client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over the [redis](https://crates.io/crates/redis) crate: its typed commands work as they are, and the owner, label and trust level belong to the connection value you hold.

It needs Rust 1.88 or newer and Tokio. TLS is available through the features `tls-rustls` and `tls-native-tls`.
