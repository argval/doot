//! Relay mode (protocol v1): the core talks to the Doot relay instead of the providers. The
//! relay holds the provider keys, forwards each provider's frames unchanged, and refuses an
//! account with an `X-Doot-Error` code before the upgrade or a 44xx close code after it.
//! This module holds the URLs and the one mapping from relay refusals to `ProviderError`.

use crate::config::Secret;
use crate::event::AccountProblem;
use crate::provider::ProviderError;
use tokio_tungstenite::tungstenite::{self, http::HeaderValue, protocol::CloseFrame};

/// Checks a relay base URL: `https`, or `http` only for `localhost` and `127.0.0.1`; no query,
/// fragment, or credentials. Returns it without a trailing slash; `None` when it is not allowed.
pub fn check_url(url: &str) -> Option<String> {
    let parsed = reqwest::Url::parse(url.trim()).ok()?;
    let local = matches!(parsed.host_str(), Some("localhost" | "127.0.0.1"));
    let scheme = parsed.scheme() == "https" || (parsed.scheme() == "http" && local);
    let clean = parsed.query().is_none() && parsed.fragment().is_none() && parsed.username().is_empty() && parsed.password().is_none();
    (scheme && clean && parsed.has_host()).then(|| parsed.as_str().trim_end_matches('/').to_owned())
}

/// The relay URL for `path` ("/v1/live/gemini"). Live paths use the WebSocket scheme of the base.
pub(crate) fn url(base: &str, path: &str) -> String {
    let base = if path.starts_with("/v1/live/") {
        base.strip_prefix("https://").map(|rest| format!("wss://{rest}")).or_else(|| base.strip_prefix("http://").map(|rest| format!("ws://{rest}"))).unwrap_or_else(|| base.to_owned())
    } else {
        base.to_owned()
    };
    format!("{base}{path}")
}

/// `Authorization: Bearer <token>`, marked sensitive so it is never logged.
pub(crate) fn bearer(token: &Secret) -> Result<HeaderValue, ProviderError> {
    let mut value = HeaderValue::from_str(&format!("Bearer {}", token.expose())).map_err(|_| ProviderError::Rejected("the key or token contains characters a header cannot hold".into()))?;
    value.set_sensitive(true);
    Ok(value)
}

/// The error for a relay refusal code (the `X-Doot-Error` header, or a close reason).
/// `None` for a code this version does not know.
pub(crate) fn refusal(code: &str) -> Option<ProviderError> {
    Some(match code {
        "unauthorized" => ProviderError::Account(AccountProblem::SignInNeeded),
        "no_plan" => ProviderError::Account(AccountProblem::NoPlan),
        "minutes_used_up" => ProviderError::Account(AccountProblem::MinutesUsedUp),
        "replaced" => ProviderError::Account(AccountProblem::Replaced),
        "model_not_allowed" => ProviderError::Rejected("the Doot relay does not allow this model".into()),
        "bad_request" => ProviderError::Rejected("the Doot relay does not allow these settings".into()),
        "upstream_unavailable" => ProviderError::Connect("the speech service is not available through the Doot relay".into()),
        "rate_limited" => ProviderError::Connect("the Doot relay is rate limited".into()),
        _ => return None,
    })
}

/// A refused WebSocket upgrade: the `X-Doot-Error` code, or else the HTTP status (another 4xx
/// is permanent; 429 and 5xx are transient). `None` when the error is not an HTTP answer.
pub(crate) fn refused(error: &tungstenite::Error) -> Option<ProviderError> {
    let tungstenite::Error::Http(response) = error else { return None };
    let code = response.headers().get("x-doot-error").and_then(|value| value.to_str().ok()).and_then(refusal);
    let status = response.status().as_u16();
    Some(code.unwrap_or_else(|| match status {
        400..=499 if status != 429 => ProviderError::Rejected(format!("the Doot relay refused the connection (HTTP {status})")),
        _ => ProviderError::Connect(format!("Doot relay HTTP {status}")),
    }))
}

/// In relay mode, the problem a relay close code reports. `None` for direct connections and for
/// any other code: those come from the provider and keep its own handling.
pub(crate) fn closed(relay: bool, frame: Option<&CloseFrame>) -> Option<ProviderError> {
    let code = match u16::from(frame?.code) {
        4400 => "bad_request",
        4402 => "minutes_used_up",
        4403 => "model_not_allowed",
        4409 => "replaced",
        _ => return None,
    };
    if relay { refusal(code) } else { None }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::config::{EngineConfig, Service};
    use crate::gemini::GeminiLive;
    use crate::gemini::tests::{ServerWs, next_json, say};
    use crate::openai::OpenAiRealtime;
    use crate::provider::{ProviderConnection, ProviderEvent, SpeechProvider};
    use crate::sarvam::SarvamRealtime;
    use serde_json::json;
    use tokio::sync::mpsc;
    use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
    use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

    /// The upgrade request a fake relay saw: path with query, and the `Authorization` header.
    pub(crate) struct Seen {
        pub(crate) uri: String,
        pub(crate) auth: Option<String>,
    }

    /// Loopback stand-in for the relay. Returns its base URL. Each socket comes with the request
    /// it was opened with. `refuse` answers every upgrade with that status and `X-Doot-Error` code.
    #[expect(clippy::result_large_err, reason = "tungstenite fixes the handshake callback's error type")]
    pub(crate) async fn fake_relay(refuse: Option<(u16, &'static str)>) -> (String, mpsc::Receiver<(Seen, ServerWs)>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let (tx, rx) = mpsc::channel(4);
        tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let mut seen = None;
                let accepted = tokio_tungstenite::accept_hdr_async(tcp, |request: &Request, response: Response| {
                    let auth = request.headers().get("authorization").map(|v| v.to_str().unwrap().to_owned());
                    seen = Some(Seen { uri: request.uri().to_string(), auth });
                    match refuse {
                        None => Ok(response),
                        Some((status, code)) => {
                            let body = Some(format!(r#"{{"error":"{code}","message":"Refused."}}"#));
                            let mut refusal = ErrorResponse::new(body);
                            *refusal.status_mut() = status.try_into().unwrap();
                            refusal.headers_mut().insert("X-Doot-Error", code.parse().unwrap());
                            Err(refusal)
                        }
                    }
                })
                .await;
                if let Ok(ws) = accepted
                    && tx.send((seen.take().unwrap(), ws)).await.is_err()
                {
                    return;
                }
            }
        });
        (base, rx)
    }

    /// A relay-mode config for `service` that sends to the fake relay at `base`.
    pub(crate) fn relay_config(base: &str, service: Service, dst: Option<&str>) -> EngineConfig {
        let mut config = EngineConfig::new("hi", dst.map(str::to_owned), Secret::new("doot-token-123"));
        config.service = service;
        config.relay = Some(base.to_owned());
        config
    }

    /// Connects the provider that `config.service` names.
    pub(crate) async fn connect(config: &EngineConfig) -> Result<ProviderConnection, ProviderError> {
        match config.service {
            Service::Gemini => GeminiLive::new(config).connect().await,
            Service::Sarvam => SarvamRealtime::new(config).connect().await,
            Service::OpenAi => OpenAiRealtime::new(config).connect().await,
        }
    }

    /// Plays the provider's side of the setup, so `connect` returns a session.
    pub(crate) async fn finish_setup(service: Service, server: &mut ServerWs) {
        match service {
            Service::Gemini => {
                next_json(server).await;
                say(server, json!({"setupComplete": {}})).await;
            }
            Service::Sarvam => say(server, json!({"event": "session.begin"})).await,
            Service::OpenAi => {
                say(server, json!({"type": "session.created"})).await;
                next_json(server).await;
                say(server, json!({"type": "session.updated"})).await;
            }
        }
    }

    #[tokio::test]
    async fn live_sessions_send_the_token_as_a_bearer_header_and_never_in_the_url() {
        let cases = [
            (Service::Gemini, Some("en"), "/v1/live/gemini"),
            (Service::Sarvam, None, "/v1/live/sarvam?language_code=hi-IN&"),
            (Service::OpenAi, None, "/v1/live/openai?intent=transcription"),
            (Service::OpenAi, Some("en"), "/v1/live/openai/translations?model=gpt-realtime-translate"),
        ];
        for (service, dst, path) in cases {
            let (base, mut sockets) = fake_relay(None).await;
            let config = relay_config(&base, service, dst);
            let connecting = tokio::spawn(async move { connect(&config).await });
            let (seen, mut server) = sockets.recv().await.unwrap();
            finish_setup(service, &mut server).await;
            assert!(connecting.await.unwrap().is_ok(), "{service:?}");
            assert_eq!(seen.auth.as_deref(), Some("Bearer doot-token-123"), "{service:?}");
            assert!(seen.uri.starts_with(path) && (path.contains('?') || seen.uri == path), "{service:?}: {}", seen.uri);
            assert!(!seen.uri.contains("doot-token") && !seen.uri.contains("key="), "{service:?}: {}", seen.uri);
        }
    }

    #[tokio::test]
    async fn a_refused_upgrade_is_read_from_the_doot_error_header() {
        let cases = [
            (Service::Gemini, 402, "minutes_used_up", ProviderError::Account(AccountProblem::MinutesUsedUp)),
            (Service::Sarvam, 401, "unauthorized", ProviderError::Account(AccountProblem::SignInNeeded)),
            (Service::OpenAi, 402, "no_plan", ProviderError::Account(AccountProblem::NoPlan)),
        ];
        for (service, status, code, expected) in cases {
            let (base, _sockets) = fake_relay(Some((status, code))).await;
            assert_eq!(connect(&relay_config(&base, service, None)).await.err(), Some(expected), "{service:?}");
        }
        let (base, _sockets) = fake_relay(Some((502, "upstream_unavailable"))).await;
        assert!(matches!(connect(&relay_config(&base, Service::Gemini, Some("en"))).await, Err(ProviderError::Connect(_))), "502 is transient");
    }

    #[tokio::test]
    async fn a_provider_close_code_keeps_its_own_handling_in_relay_mode() {
        let (base, mut sockets) = fake_relay(None).await;
        let config = relay_config(&base, Service::Gemini, Some("en"));
        let connecting = tokio::spawn(async move { connect(&config).await });
        let (_, mut server) = sockets.recv().await.unwrap();
        finish_setup(Service::Gemini, &mut server).await;
        let mut session = connecting.await.unwrap().unwrap();
        server.close(Some(CloseFrame { code: CloseCode::Policy, reason: "policy".into() })).await.unwrap();
        assert_eq!(session.events.recv().await, Some(ProviderEvent::Closed(Some("1008 policy".into()))), "mid-session: the engine reconnects, as today");

        let config = relay_config(&base, Service::Gemini, Some("en"));
        let connecting = tokio::spawn(async move { connect(&config).await });
        let (_, mut server) = sockets.recv().await.unwrap();
        next_json(&mut server).await;
        server.close(Some(CloseFrame { code: CloseCode::Policy, reason: "bad doot-token-123".into() })).await.unwrap();
        assert_eq!(connecting.await.unwrap().err(), Some(ProviderError::Rejected("1008 bad ***".into())), "during setup: a rejection without the token");
    }

    #[test]
    fn each_refusal_code_maps_to_one_error() {
        let account = |problem| Some(ProviderError::Account(problem));
        assert_eq!(refusal("unauthorized"), account(AccountProblem::SignInNeeded));
        assert_eq!(refusal("no_plan"), account(AccountProblem::NoPlan));
        assert_eq!(refusal("minutes_used_up"), account(AccountProblem::MinutesUsedUp));
        assert_eq!(refusal("replaced"), account(AccountProblem::Replaced));
        assert!(matches!(refusal("model_not_allowed"), Some(ProviderError::Rejected(m)) if m.contains("model")));
        assert!(matches!(refusal("bad_request"), Some(ProviderError::Rejected(m)) if m.contains("settings")));
        assert!(matches!(refusal("upstream_unavailable"), Some(ProviderError::Connect(_))));
        assert!(matches!(refusal("rate_limited"), Some(ProviderError::Connect(_))));
        assert_eq!(refusal("something_new"), None);

        let frame = |code: u16| CloseFrame { code: CloseCode::from(code), reason: "x".into() };
        assert_eq!(closed(true, Some(&frame(4402))), account(AccountProblem::MinutesUsedUp));
        assert_eq!(closed(true, Some(&frame(4409))), account(AccountProblem::Replaced));
        assert!(matches!(closed(true, Some(&frame(4403))), Some(ProviderError::Rejected(_))));
        assert!(matches!(closed(true, Some(&frame(4400))), Some(ProviderError::Rejected(_))));
        assert_eq!(closed(true, Some(&frame(1008))), None, "a provider code keeps the provider's handling");
        assert_eq!(closed(false, Some(&frame(4402))), None, "direct connections never use relay codes");
        assert_eq!(closed(true, None), None);
    }

    #[test]
    fn relay_urls_are_https_or_local_http_without_extras() {
        assert_eq!(check_url(" https://api.example.com/ ").as_deref(), Some("https://api.example.com"));
        assert_eq!(check_url("https://api.example.com/doot/").as_deref(), Some("https://api.example.com/doot"));
        assert_eq!(check_url("http://localhost:8787").as_deref(), Some("http://localhost:8787"));
        assert_eq!(check_url("http://127.0.0.1:8787/").as_deref(), Some("http://127.0.0.1:8787"));
        for bad in ["", "api.example.com", "http://api.example.com", "ws://localhost", "https://api.example.com/?token=x", "https://api.example.com/#x", "https://user:pw@api.example.com", "https://user@api.example.com", "http://[::1]:8787"] {
            assert_eq!(check_url(bad), None, "{bad}");
        }
        assert_eq!(url("https://api.example.com", "/v1/live/gemini"), "wss://api.example.com/v1/live/gemini");
        assert_eq!(url("http://localhost:8787", "/v1/live/sarvam"), "ws://localhost:8787/v1/live/sarvam");
        assert_eq!(url("https://api.example.com", "/v1/text/gemini"), "https://api.example.com/v1/text/gemini");
    }
}
