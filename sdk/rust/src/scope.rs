use std::fmt;

use crate::contract::RESERVED_NAMES;
use crate::{Code, Error, Result};

#[derive(Clone, PartialEq, Eq, Hash)]
enum Subject {
    Login,
    Owner(String),
    Shared,
    Context(String),
    Token(String),
}

#[derive(Clone, PartialEq, Eq, Hash)]
pub struct Scope {
    subject: Subject,
    label: Option<String>,
    trust: Option<String>,
}

impl fmt::Debug for Scope {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        let subject = match &self.subject {
            Subject::Login => "login",
            Subject::Owner(owner) => owner,
            Subject::Shared => "shared",
            Subject::Context(_) => "context (hidden)",
            Subject::Token(_) => "token (hidden)",
        };
        out.debug_struct("Scope")
            .field("subject", &subject)
            .field("label", &self.label)
            .field("trust", &self.trust)
            .finish()
    }
}

fn name(text: &str) -> bool {
    text.split(' ').all(|word| {
        word.starts_with(|first: char| first.is_ascii_alphanumeric())
            && word
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
    })
}

fn marking(text: &str) -> bool {
    match text.split_once("//") {
        Some((level, compartments)) => name(level) && compartments.split('/').all(name),
        None => name(text),
    }
}

fn hexadecimal(text: &str) -> bool {
    text.bytes()
        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn invalid(message: &str) -> Error {
    Error::new(Code::ScopeInvalid, message)
}

impl Scope {
    fn of(subject: Subject) -> Self {
        Self {
            subject,
            label: None,
            trust: None,
        }
    }

    pub fn owner(owner: impl Into<String>) -> Self {
        Self::of(Subject::Owner(owner.into()))
    }

    pub fn shared() -> Self {
        Self::of(Subject::Shared)
    }

    pub fn at_label(label: impl Into<String>) -> Self {
        Self::of(Subject::Login).label(label)
    }

    pub fn context(handle: impl Into<String>) -> Self {
        Self::of(Subject::Context(handle.into()))
    }

    pub fn token(token: impl Into<String>) -> Self {
        Self::of(Subject::Token(token.into()))
    }

    #[must_use]
    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    #[must_use]
    pub fn trust(mut self, trust: impl Into<String>) -> Self {
        self.trust = Some(trust.into());
        self
    }

    pub fn validate(&self) -> Result<()> {
        let sound = match &self.subject {
            Subject::Login => self.label.is_some(),
            Subject::Owner(owner) => {
                owner != "*" && (1..=128).contains(&owner.len()) && owner.bytes().all(|byte| byte.is_ascii_graphic())
            }
            Subject::Shared => true,
            Subject::Context(handle) => handle.len() == 32 && hexadecimal(handle),
            Subject::Token(token) => token.split_once('.').is_some_and(|(statement, signature)| {
                !statement.is_empty()
                    && statement.len() % 2 == 0
                    && hexadecimal(statement)
                    && signature.len() == 128
                    && hexadecimal(signature)
            }),
        };
        if !sound {
            return Err(invalid("the subject of the scope is malformed"));
        }
        let reserved = |text: &String| RESERVED_NAMES.contains(&text.to_ascii_uppercase().as_str());
        if self.label.as_ref().is_some_and(|label| !marking(label) || reserved(label)) {
            return Err(invalid("the label of the scope is malformed"));
        }
        if self.trust.as_ref().is_some_and(|trust| !name(trust) || reserved(trust)) {
            return Err(invalid("the trust level of the scope is malformed"));
        }
        if self.trust.is_some() && self.label.is_none() {
            return Err(invalid("a trust level needs a label"));
        }
        if self.label.is_some() && matches!(self.subject, Subject::Context(_) | Subject::Token(_)) {
            return Err(invalid("a context or token already carries its label"));
        }
        Ok(())
    }

    pub(crate) fn within(&self, outer: Option<&Self>) -> Result<()> {
        if outer.is_some_and(|outer| outer.subject != self.subject) {
            return Err(Error::new(
                Code::ScopeConflict,
                "a nested scope must keep the subject of the scope around it",
            ));
        }
        Ok(())
    }

    pub(crate) fn belongs_to(&self, expected: &str) -> bool {
        matches!(&self.subject, Subject::Owner(owner) if owner == expected)
    }

    pub(crate) fn has_label(&self) -> bool {
        self.label.is_some()
    }

    pub(crate) fn wire(&self) -> Vec<&str> {
        let mut words = vec!["LABEL", "AS"];
        words.extend(self.label.as_deref());
        if let Some(trust) = &self.trust {
            words.extend(["TRUST", trust]);
        }
        match &self.subject {
            Subject::Login => {}
            Subject::Owner(owner) => words.extend(["OWNER", owner]),
            Subject::Shared => words.push("SHARED"),
            Subject::Context(handle) => words.extend(["CONTEXT", handle]),
            Subject::Token(token) => words.extend(["TOKEN", token]),
        }
        words
    }

    pub fn token_statement(&self, audience: &str, expires_ms: u64) -> Result<Vec<u8>> {
        self.validate()?;
        let (Some(label), Subject::Login | Subject::Owner(_) | Subject::Shared) = (&self.label, &self.subject) else {
            return Err(invalid("a token statement needs a label and at most an owner or shared"));
        };
        if audience.is_empty() || !audience.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(invalid("the audience of a token is malformed"));
        }
        let mut lines = vec!["eski-label-token 1".to_owned(), format!("marking {label}")];
        lines.extend(self.trust.as_ref().map(|trust| format!("trust {trust}")));
        lines.push(format!("expires {expires_ms}"));
        lines.push(format!("audience {audience}"));
        match &self.subject {
            Subject::Owner(owner) => lines.push(format!("owner {owner}")),
            Subject::Shared => lines.push("shared".to_owned()),
            _ => {}
        }
        Ok(lines.join("\n").into_bytes())
    }
}

pub fn encode_token(statement: &[u8], signature: &[u8; 64]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(2 * statement.len() + 129);
    for byte in statement {
        let _ = write!(out, "{byte:02x}");
    }
    out.push('.');
    for byte in signature {
        let _ = write!(out, "{byte:02x}");
    }
    out
}
