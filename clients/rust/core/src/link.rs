//! The link of a pairing: the address, optional fallback routes (`"r"`),
//! the bootstrap token, the pin, the kind, and the name, as
//! `helyx-pair:1:<base64url JSON {"a","t","p","k","n","r"?}>`. The parse is
//! pure and checks every field, so a bad link is refused before a connection.
//! No error and no `Debug` form holds the token.

use crate::handshake::Token;
use crate::json::{Json, decode};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use std::net::{Ipv4Addr, Ipv6Addr};

/// The prefix of a link and its version.
pub const PREFIX: &str = "helyx-pair:1:";
/// The URL of an app that carries a pairing link in its query.
const PAIR_URL: &str = "helyx://pair?";
/// The bytes of a link: the longest link that the server makes, plus a
/// margin. The server's longest is under 700 bytes: a host name of 253
/// bytes, a token of 43, a pin of 43, the kind, and a name of 64, in JSON,
/// base64url. The bound is a margin of about three times, so a longer host
/// still fits.
pub const MAX_LINK_BYTES: usize = 2_048;
/// The bytes of the name of a peer, as `Helyx.Transport.WebSocket.Pairing.name_bytes/0`.
pub const MAX_NAME_BYTES: usize = 64;
/// The bytes of a pin.
pub const PIN_BYTES: usize = 32;
/// The kind of a link that a client app pairs with.
pub const KIND: &str = "client";
/// Maximum fallback routes accepted in `"r"` or persisted state.
pub const MAX_ROUTES: usize = 8;

/// A parsed link of the kind `client`.
#[derive(Clone, PartialEq, Eq)]
pub struct Link {
    /// The host that the link carries: a DNS name or an IP address, without
    /// brackets.
    pub host: String,
    pub port: u16,
    /// Optional fallback routes carried in the link's `"r"` array.
    pub routes: Vec<(String, u16)>,
    /// The bootstrap token of the link, as its text.
    pub token: Token,
    /// The pin of the server's certificate: the base64url, without padding,
    /// of the SHA-256 of the DER of its SubjectPublicKeyInfo.
    pub pin: String,
    pub name: String,
}

impl Link {
    /// Parses a link, or gives the fault of the first field that does not
    /// hold.
    pub fn parse(text: &str) -> Result<Link, ParseError> {
        if text.len() > MAX_LINK_BYTES {
            return Err(ParseError::Size);
        }
        let body = text.strip_prefix(PREFIX).ok_or(ParseError::Prefix)?;
        let bytes = URL_SAFE_NO_PAD
            .decode(body)
            .map_err(|_| ParseError::Base64)?;
        let text = std::str::from_utf8(&bytes).map_err(|_| ParseError::Json)?;
        let value = decode(text).map_err(|_| ParseError::Json)?;
        let address = string(&value, "a")?;
        let token = string(&value, "t")?;
        let pin = string(&value, "p")?;
        let kind = string(&value, "k")?;
        let name = string(&value, "n")?;
        if kind != KIND {
            return Err(ParseError::Kind);
        }
        if !name_ok(name) {
            return Err(ParseError::Name);
        }
        if !pin_ok(pin) {
            return Err(ParseError::Pin);
        }
        let (host, port) = parse_address(address)?;
        let routes = parse_routes(&value, &host, port);
        Ok(Link {
            host,
            port,
            routes,
            token: Token::new(token.to_owned()),
            pin: pin.to_owned(),
            name: name.to_owned(),
        })
    }

    /// Parses user input: either a raw pairing link or a `helyx://pair?link=`
    /// URL whose `link` parameter is percent-decoded.
    pub fn parse_input(text: &str) -> Result<Link, &'static str> {
        let text = text.trim();
        let decoded;
        let text = match text.strip_prefix(PAIR_URL) {
            Some(query) => {
                let value = (query.split('&'))
                    .find_map(|pair| pair.strip_prefix("link="))
                    .ok_or("the URL has no link")?;
                decoded = percent_decode(value).ok_or("the link is not valid")?;
                decoded.as_str()
            }
            None => text,
        };
        Link::parse(text).map_err(|fault| fault.text())
    }
}

/// `text` with each `%XX` as its byte, or none when an escape or the UTF-8 is
/// not valid.
fn percent_decode(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.as_bytes();
    while let Some((&byte, tail)) = rest.split_first() {
        match byte {
            b'%' => {
                let hex = std::str::from_utf8(tail.get(..2)?).ok()?;
                bytes.push(u8::from_str_radix(hex, 16).ok()?);
                rest = &tail[2..];
            }
            _ => {
                bytes.push(byte);
                rest = tail;
            }
        }
    }
    String::from_utf8(bytes).ok()
}

impl std::fmt::Debug for Link {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Link({}:{}, {})", self.host, self.port, self.name)
    }
}

/// Why a link does not parse. No value holds a part of the link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParseError {
    /// Another prefix or version.
    Prefix,
    /// The body is not base64url.
    Base64,
    /// The body is not JSON.
    Json,
    /// A field is missing, or is not a string: `"a"`, `"t"`, `"p"`, `"k"`,
    /// or `"n"`.
    Field(&'static str),
    /// The kind is not `client`.
    Kind,
    /// The name breaks the name rule.
    Name,
    /// The port is not 1 to 65,535.
    Port,
    /// The host is empty.
    Host,
    /// The pin is not the base64url of 32 bytes.
    Pin,
    /// The link is over `MAX_LINK_BYTES`.
    Size,
}

impl ParseError {
    /// The fault, for a line of the host.
    pub fn text(&self) -> &'static str {
        match self {
            ParseError::Prefix => "the link does not start with helyx-pair:1:",
            ParseError::Base64 => "the link body is not base64url",
            ParseError::Json => "the link body is not JSON",
            ParseError::Field("a") => "the link address is missing or not a string",
            ParseError::Field("t") => "the link token is missing or not a string",
            ParseError::Field("p") => "the link pin is missing or not a string",
            ParseError::Field("k") => "the link kind is missing or not a string",
            ParseError::Field(_) => "the link name is missing or not a string",
            ParseError::Kind => "the link is not for a client",
            ParseError::Name => "the link name is not 1 to 64 bytes of a-z, 0-9, and _",
            ParseError::Port => "the link port is not 1 to 65535",
            ParseError::Host => "the link host is empty",
            ParseError::Pin => "the link pin is not the base64url of 32 bytes",
            ParseError::Size => "the link is over its size",
        }
    }
}

/// Whether `name` is 1 to `MAX_NAME_BYTES` bytes of a-z, 0-9, and `_`, the
/// one name rule of the wire.
pub fn name_ok(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= MAX_NAME_BYTES
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

/// Whether `pin` is the base64url, without padding, of 32 bytes.
pub fn pin_ok(pin: &str) -> bool {
    URL_SAFE_NO_PAD
        .decode(pin)
        .is_ok_and(|bytes| bytes.len() == PIN_BYTES)
}

fn string<'a>(value: &'a Json, key: &'static str) -> Result<&'a str, ParseError> {
    value
        .get(key)
        .and_then(Json::as_str)
        .ok_or(ParseError::Field(key))
}

fn parse_routes(value: &Json, primary_host: &str, primary_port: u16) -> Vec<(String, u16)> {
    let Some(items) = value.get("r").and_then(Json::as_array) else {
        return Vec::new();
    };
    let mut routes = Vec::new();
    for item in items {
        if routes.len() >= MAX_ROUTES {
            break;
        }
        let Some(raw) = item.as_str() else {
            continue;
        };
        if let Ok((host, port)) = parse_address(raw)
            && (host.as_str(), port) != (primary_host, primary_port)
            && !routes.iter().any(|(h, p)| h == &host && *p == port)
        {
            routes.push((host, port));
        }
    }
    routes
}

/// Parses and canonicalizes `host:port` (or `[ipv6]:port`). Rejects wildcards,
/// multicast addresses, malformed brackets, whitespace, and bogus numeric IPs.
pub fn parse_address(text: &str) -> Result<(String, u16), ParseError> {
    let (raw_host, port_str) = text.rsplit_once(':').ok_or(ParseError::Field("a"))?;
    let host = parse_host(raw_host)?;
    let digits = !port_str.is_empty() && port_str.bytes().all(|b| b.is_ascii_digit());
    let port: u32 = port_str.parse().map_err(|_| ParseError::Port)?;
    if !digits || !(1..=65_535).contains(&port) {
        return Err(ParseError::Port);
    }
    Ok((host, port as u16))
}

fn parse_host(raw_host: &str) -> Result<String, ParseError> {
    if let Some(bare) = raw_host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
        let ip: Ipv6Addr = bare.parse().map_err(|_| ParseError::Host)?;
        if !valid_ipv6(ip) {
            return Err(ParseError::Host);
        }
        return Ok(ip.to_string());
    }
    if raw_host.is_empty()
        || raw_host.len() > 253
        || raw_host.contains(['[', ']', ':'])
        || !raw_host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return Err(ParseError::Host);
    }
    if let Ok(ip) = raw_host.parse::<Ipv4Addr>() {
        if !valid_ipv4(ip) {
            return Err(ParseError::Host);
        }
        return Ok(ip.to_string());
    }
    if !valid_dns_host(raw_host) {
        return Err(ParseError::Host);
    }
    Ok(raw_host.to_ascii_lowercase())
}

fn valid_ipv4(ip: Ipv4Addr) -> bool {
    !ip.is_unspecified() && !ip.is_multicast()
}

fn valid_ipv6(ip: Ipv6Addr) -> bool {
    if ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    !ip.to_ipv4_mapped().is_some_and(|v4| !valid_ipv4(v4))
}

fn valid_dns_host(host: &str) -> bool {
    let mut labels = host.split('.').peekable();
    let mut all_numeric_or_hex = true;
    let mut last_all_digits = false;
    while let Some(label) = labels.next() {
        if label.is_empty() || label.starts_with('-') || label.ends_with('-') {
            return false;
        }
        let is_digits = label.bytes().all(|b| b.is_ascii_digit());
        let is_hex = label
            .strip_prefix("0x")
            .or_else(|| label.strip_prefix("0X"))
            .is_some_and(|rest| !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_hexdigit()));
        if !is_digits && !is_hex {
            all_numeric_or_hex = false;
        }
        if labels.peek().is_none() {
            last_all_digits = is_digits;
        }
    }
    !all_numeric_or_hex && !last_all_digits
}
