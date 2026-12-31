use redis::{Arg, Cmd};

use crate::contract::{BLOCKING, BLOCKING_WITH_OPTION, REFUSED, RETRYABLE, UNSCOPED};
use crate::{Code, Error, Result};

pub(crate) struct Inspected {
    pub arguments: Vec<Vec<u8>>,
    pub retryable: bool,
    pub unscoped: bool,
    pub blocking: bool,
    name: String,
    joined: String,
}

fn header(bytes: &[u8]) -> Option<(usize, &[u8])> {
    let end = bytes.iter().position(|byte| *byte == b'\r')?;
    let size = std::str::from_utf8(bytes.get(1..end)?).ok()?.parse().ok()?;
    Some((size, bytes.get(end + 2..)?))
}

fn packed(bytes: &[u8]) -> Option<Vec<Vec<u8>>> {
    let (count, mut rest) = header(bytes)?;
    let mut found = Vec::with_capacity(count);
    for _ in 0..count {
        let (size, body) = header(rest)?;
        found.push(body.get(..size)?.to_vec());
        rest = body.get(size + 2..)?;
    }
    Some(found)
}

fn arguments(cmd: &Cmd) -> Vec<Vec<u8>> {
    let mut found = Vec::with_capacity(cmd.args_iter().len());
    for argument in cmd.args_iter() {
        match argument {
            Arg::Simple(value) => found.push(value.to_vec()),
            _ => return packed(&cmd.get_packed_command()).unwrap_or_default(),
        }
    }
    found
}

fn waits(name: &str, options: &[Vec<u8>]) -> bool {
    let mut rest = options.iter();
    while let Some(option) = rest.next() {
        match option.to_ascii_uppercase().as_slice() {
            b"BLOCK" => return true,
            b"STREAMS" => return false,
            b"GROUP" if name == "xreadgroup" => {
                rest.nth(1);
            }
            _ => {}
        }
    }
    false
}

pub(crate) fn inspect(cmd: &Cmd) -> Inspected {
    let mut arguments = arguments(cmd);
    let head: Vec<Vec<u8>> = arguments
        .first()
        .map(|first| {
            first
                .split(u8::is_ascii_whitespace)
                .filter(|word| !word.is_empty())
                .map(<[u8]>::to_vec)
                .collect()
        })
        .unwrap_or_default();
    if head.is_empty() {
        arguments.clear();
    } else {
        arguments.splice(0..1, head);
    }
    let word = |at: usize| {
        arguments
            .get(at)
            .map(|value| String::from_utf8_lossy(value).to_ascii_lowercase())
            .unwrap_or_default()
    };
    let name = word(0);
    let joined = format!("{name}|{}", word(1));
    let listed = |table: &[&str]| table.contains(&name.as_str()) || table.contains(&joined.as_str());
    let optional = BLOCKING_WITH_OPTION.contains(&name.as_str()) && waits(&name, arguments.get(1..).unwrap_or_default());
    Inspected {
        retryable: listed(RETRYABLE),
        unscoped: listed(UNSCOPED),
        blocking: optional || listed(BLOCKING),
        arguments,
        name,
        joined,
    }
}

impl Inspected {
    pub fn check(&self, allowed: &[&str]) -> Result<()> {
        if self.name.is_empty() {
            return Err(Error::new(Code::CommandRefused, "a command needs a name"));
        }
        for name in [self.name.as_str(), self.joined.as_str()] {
            if let Some((_, group)) = REFUSED.iter().find(|(refused, _)| *refused == name)
                && !allowed.contains(&name)
            {
                let shown = name.replacen('|', " ", 1).to_ascii_uppercase();
                return Err(Error::new(
                    Code::CommandRefused,
                    format!("{shown} is not sent through a scoped connection ({group} command)"),
                ));
            }
        }
        Ok(())
    }
}
