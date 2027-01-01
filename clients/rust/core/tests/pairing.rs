//! The link of a pairing, the key, the signature text, and the three `hello`
//! forms.

use base64::Engine;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use helyx_client_core::Broken;
use helyx_client_core::handshake::{Credential, Handshake, Step, Token, proof, signature_text};
use helyx_client_core::json::{Json, decode, object};
use helyx_client_core::key::{Key, verify, verify_url_safe};
use helyx_client_core::link::{Link, ParseError};

/// Base64url (no pad) of 32 zero bytes; nonce is 0x00..=0x1f.
const PIN: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const NONCE: [u8; 32] = [
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
];
/// Ed25519 public key and signature for seed `[7; 32]` (`PIN`, `client`, `phone`),
/// computed in `plugins/bundled` on 2026-11-12 via `:crypto` (`:ed25519`).
const PUBLIC_KEY: &str = "6kpsY+KcUgq+9VB7Ey7F+ZVHdq6+vnuSQh7qaRRG0iw=";
const SIGNATURE: &str =
    "bC/qU5O170MQnAYXPoO+6Q+YeaBIvB31GHOBtl59h8T03iWUao4SnYjATlqAwVTkB2Cj9hIndwQwtPUmFoEPAw==";

fn link_of(json: &str) -> String {
    format!("helyx-pair:1:{}", URL_SAFE_NO_PAD.encode(json))
}

fn pair(host: &str, port: &str, token: &str, pin: &str, kind: &str, name: &str) -> String {
    link_of(&format!(
        r#"{{"a":"{host}:{port}","t":"{token}","p":"{pin}","k":"{kind}","n":"{name}"}}"#
    ))
}

#[track_caller]
fn key() -> Key {
    Key::from_seed([7; 32]).unwrap()
}

#[track_caller]
fn hello(credential: Credential) -> Json {
    let challenge = decode(&format!(
        r#"{{"type":"challenge","nonce":"{}"}}"#,
        STANDARD.encode(NONCE)
    ))
    .unwrap();
    match Handshake::new(credential).step(&challenge) {
        Ok(Step::Send(hello)) => hello,
        other => panic!("{other:?}"),
    }
}

#[track_caller]
fn bad(link: &str, error: ParseError) {
    assert_eq!(Link::parse(link), Err(error), "{link}");
}

#[test]
fn a_good_link_parses() {
    let host = "example.test";
    let good = pair(host, "443", "tok-1", PIN, "client", "phone");
    let link = Link::parse(&good).unwrap();
    assert_eq!((link.host.as_str(), link.port), ("example.test", 443));
    assert_eq!((link.pin.as_str(), link.name.as_str()), (PIN, "phone"));
    assert_eq!(format!("{:?}", link.token), "Token(..)");
    // An IPv6 literal keeps its bare host.
    let v6 = pair("[::1]", "8443", "t", PIN, "client", "phone");
    let link = Link::parse(&v6).unwrap();
    assert_eq!((link.host.as_str(), link.port), ("::1", 8443));
    // A host of 253 bytes and a name of 64 still parse.
    let (h, t, n) = ("a".repeat(253), "t".repeat(43), "n".repeat(64));
    let long = pair(&h, "65535", &t, PIN, "client", &n);
    assert!(Link::parse(&long).is_ok());

    // Optional fallback routes ("r") parse, normalize, deduplicate, skip primary, and ignore invalid items.
    let with_routes = link_of(&format!(
        r#"{{"a":"192.168.1.10:7878","t":"tok","p":"{PIN}","k":"client","n":"phone","r":["192.168.1.10:7878","100.64.1.2:7878","[FD7A:115C:A1E0:0:0:0:0:1]:7878","[fd7a:115c:a1e0::1]:7878","Box.Local:7878","box.local:7878","0.0.0.0:7878","[::]:7878","[::ffff:0.0.0.0]:7878","bad host:7878","[box]:7878","a..b:7878","999.999.0.1:7878","bad:0",123]}}"#
    ));
    let parsed = Link::parse(&with_routes).unwrap();
    assert_eq!(
        parsed.routes,
        vec![
            ("100.64.1.2".to_owned(), 7878),
            ("fd7a:115c:a1e0::1".to_owned(), 7878),
            ("box.local".to_owned(), 7878),
        ]
    );
}

#[test]
fn every_fault_of_a_link_is_its_own_error() {
    use ParseError::{Base64, Field, Host, Json, Kind, Name, Pin, Port, Prefix, Size};

    for (raw, err) in [
        ("helyx-pair:2:abc", Prefix),
        ("other:1:abc", Prefix),
        ("helyx-pair:1:!!!!", Base64),
    ] {
        bad(raw, err);
    }
    let oversized = format!("helyx-pair:1:{}", "A".repeat(2_048));
    bad(&oversized, Size);
    bad(&link_of("not json"), Json);
    bad(&link_of("[1,2]"), Field("a"));

    let fields = [
        ("a", r#""h:1""#),
        ("t", r#""t""#),
        ("p", r#""p""#),
        ("k", r#""client""#),
        ("n", r#""phone""#),
    ];
    for (missing, _) in fields {
        let body: Vec<_> = fields
            .iter()
            .filter(|(k, _)| *k != missing)
            .map(|(k, v)| format!(r#""{k}":{v}"#))
            .collect();
        let json = format!("{{{}}}", body.join(","));
        bad(&link_of(&json), Field(missing));
    }
    let non_str_a = r#"{"a":1,"t":"t","p":"p","k":"client","n":"phone"}"#;
    bad(&link_of(non_str_a), Field("a"));

    bad(&pair("h", "1", "t", PIN, "hands", "phone"), Kind);
    bad(&pair("", "1", "t", PIN, "client", "phone"), Host);
    let long_name = "n".repeat(65);
    for name in ["", "Phone", "a-b", &long_name] {
        bad(&pair("h", "1", "t", PIN, "client", name), Name);
    }
    for p in ["0", "65536", "x"] {
        bad(&pair("h", p, "t", PIN, "client", "phone"), Port);
    }
    let long_pin = "A".repeat(44);
    for pin in ["AAAA", &long_pin] {
        bad(&pair("h", "1", "t", pin, "client", "phone"), Pin);
    }
}

#[test]
fn no_error_or_debug_form_holds_the_token_or_the_key() {
    let token = "tok-9c41e7";
    let good = pair("h", "1", token, PIN, "client", "phone");
    let dbg = format!("{:?}", Link::parse(&good).unwrap());
    assert!(!dbg.contains(token) && !dbg.contains(PIN), "{dbg}");
    for text in [
        pair("h", "0", token, PIN, "client", "phone"),
        pair("h", "1", token, PIN, "hands", "phone"),
        pair("h", "1", token, "AAAA", "client", "phone"),
        link_of(&format!(r#"{{"t":"{token}""#)),
    ] {
        let err = Link::parse(&text).unwrap_err();
        assert!(!format!("{err:?}").contains(token), "{text}");
        assert!(!err.text().contains(token), "{text}");
    }

    let key = key();
    let pk = key.public_key();
    let seed = format!("{:?}", key.seed());
    let kdbg = format!("{key:?}");
    assert!(!kdbg.contains(&pk) && !kdbg.contains(&seed), "{kdbg}");

    let handshake = Handshake::new(Credential::Pair {
        token: Token::new("tok-1".into()),
        pin: PIN.into(),
        name: "phone".into(),
        key: key.clone(),
    });
    let shown = format!("{handshake:?}");
    let seed_b64 = URL_SAFE_NO_PAD.encode(key.seed());
    for secret in ["tok-1", &pk, &seed_b64] {
        assert!(!shown.contains(secret), "{shown}");
    }
    let credential = Credential::Paired {
        pin: PIN.into(),
        name: "phone".into(),
        key,
    };
    assert_eq!(format!("{credential:?}"), "Credential(..)");
}

/// Exact bytes of `Helyx.Transport.WebSocket.Pairing.signature_text/4`.
#[test]
fn the_signature_text_is_the_bytes_of_the_server() {
    let text = signature_text(PIN, "client", "phone", &NONCE);
    let hex: String = text.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(
        hex,
        "0000001268656c79782d68616e647368616b652d7631\
         00000020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\
         0000002b41414141414141414141414141414141414141414141414141414141414141414141414141414141414141\
         00000006636c69656e74\
         0000000570686f6e65"
    );
    assert_eq!(text.len(), 4 + 18 + 4 + 32 + 4 + 43 + 4 + 6 + 4 + 5);
}

#[test]
fn all_hello_forms_match_the_server() {
    let p_sec = proof("secret", &NONCE);
    let p_boot = proof("bootstrap-token-fixed", &NONCE);
    let cases = [
        (
            Credential::token("secret"),
            format!(r#"{{"type":"hello","protocol":1,"proof":"{p_sec}"}}"#),
        ),
        (
            Credential::none(),
            r#"{"type":"hello","protocol":1}"#.into(),
        ),
        (
            Credential::Pair {
                token: Token::new("bootstrap-token-fixed".into()),
                pin: PIN.into(),
                name: "phone".into(),
                key: key(),
            },
            format!(
                r#"{{"client":"phone","pair":{{"proof":"{p_boot}","public_key":"{PUBLIC_KEY}","signature":"{SIGNATURE}"}},"protocol":1,"role":"client","type":"hello"}}"#
            ),
        ),
        (
            Credential::Paired {
                pin: PIN.into(),
                name: "phone".into(),
                key: key(),
            },
            format!(
                r#"{{"client":"phone","protocol":1,"role":"client","signature":"{SIGNATURE}","type":"hello"}}"#
            ),
        ),
    ];
    for (cred, expected) in cases {
        assert_eq!(hello(cred).encode(), expected, "{expected}");
    }
}

#[test]
fn the_key_signs_the_text_and_a_peer_checks_it() {
    let key = key();
    let text = signature_text(PIN, "client", "phone", &NONCE);
    let other = signature_text(PIN, "client", "other", &NONCE);
    let signature = key.sign(&text);
    assert!(verify(&key.public_key(), &text, &signature));
    assert!(!verify(&key.public_key(), &other, &signature));
    // The seed is the key: the same seed signs the same bytes.
    let again = Key::from_seed(key.seed()).unwrap();
    assert_eq!(again.public_key(), key.public_key());
    assert_eq!(again.sign(&text), signature);

    // URL-safe base64url (no padding) verification matches signed mobile OTA manifests.
    let pk_url = URL_SAFE_NO_PAD.encode(STANDARD.decode(key.public_key()).unwrap());
    let sig_url = URL_SAFE_NO_PAD.encode(STANDARD.decode(&signature).unwrap());
    assert!(verify_url_safe(&pk_url, &text, &sig_url));
    assert!(!verify_url_safe(&pk_url, &other, &sig_url));
}

#[test]
fn handshake_matches_wire_fixtures_and_token_proof_vector() {
    // base64(HMAC-SHA256(SHA-256("secret"), 32 zero bytes))
    assert_eq!(
        proof("secret", &[0; 32]),
        "4S4uSYUrpAhYdX9/8bK9oHO08/6IFKJIHMUaRdEiUyQ="
    );
    let challenge =
        decode(r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#)
            .unwrap();
    let mut authed = Handshake::new(Credential::token("secret"));
    let Ok(Step::Send(hello)) = authed.step(&challenge) else {
        panic!("expected hello");
    };
    assert_eq!(
        hello.encode(),
        r#"{"type":"hello","protocol":1,"proof":"4S4uSYUrpAhYdX9/8bK9oHO08/6IFKJIHMUaRdEiUyQ="}"#
    );
    assert!(authed.step(&challenge).is_err());

    let fixture = decode(include_str!(
        "../../../../test/fixtures/wire/server_frames.json"
    ))
    .unwrap();
    let cases = fixture.get("handshake").and_then(Json::as_array).unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        let name = case.get("name").and_then(Json::as_str).unwrap();
        let frames = case.get("frames").and_then(Json::as_array).unwrap();
        let expect = case.get("expect").unwrap();
        let mut handshake = Handshake::new(Credential::none());
        let mut outcome = Ok(None);
        for sent in frames {
            outcome = handshake.step(sent).map(Some);
            if !matches!(outcome, Ok(Some(Step::Send(_)))) {
                break;
            }
        }
        let got = match outcome {
            Ok(Some(Step::Welcome(_))) => Json::from("welcome"),
            Ok(Some(Step::Refused(n))) => object([("refused", n.into())]),
            Err(Broken(_)) => Json::from("broken"),
            other => panic!("{name}: {other:?}"),
        };
        assert_eq!(&got, expect, "{name}");
    }
}
