//! Deepgram live streaming ASR over WebSocket (`wss://api.deepgram.com/v1/listen`).
//! Protocol checked against the Deepgram docs: binary frames carry linear16 PCM,
//! text frames carry `KeepAlive` / `Finalize` / `CloseStream` control messages,
//! and the server sends `Results` (with `is_final`, `speech_final`,
//! `from_finalize`) and `UtteranceEnd` messages.

use crate::config::{EngineConfig, Secret};
use crate::traits::{AsrCommand, AsrConnection, AsrError, AsrEvent, AsrProvider};
use crate::util::join;
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;

pub struct DeepgramAsr {
    api_key: Secret,
    url: String,
}

impl DeepgramAsr {
    pub fn new(config: &EngineConfig) -> Self {
        // Deepgram streaming has no general auto-detect. `multi` (nova-3 code-switching)
        // covers only some languages. Checked in the docs; verify per language.
        let language = if config.src_lang == "auto" { "multi" } else { config.src_lang.as_str() };
        let clean = |s: &str| s.chars().filter(|c| c.is_ascii_alphanumeric() || "-_.".contains(*c)).collect::<String>();
        // utterance_end_ms needs interim_results and Deepgram advises >= 1000.
        let url = format!(
            "wss://api.deepgram.com/v1/listen?model={}&language={}&encoding=linear16&sample_rate=16000&channels=1\
             &interim_results=true&smart_format=true&endpointing={}&utterance_end_ms=1000",
            clean(&config.asr_model),
            clean(language),
            config.asr_endpointing_ms,
        );
        Self { api_key: config.asr_api_key.clone(), url }
    }
}

impl AsrProvider for DeepgramAsr {
    fn supports_finalize(&self) -> bool {
        true
    }

    async fn connect(&self) -> Result<AsrConnection, AsrError> {
        let mut request = self.url.as_str().into_client_request().map_err(|e| AsrError::Connect(e.to_string()))?;
        let auth = HeaderValue::from_str(&format!("Token {}", self.api_key.expose()))
            .map_err(|_| AsrError::Connect("API key contains invalid characters".into()))?;
        request.headers_mut().insert("Authorization", auth);
        let (ws, _) = tokio_tungstenite::connect_async(request)
            .await
            .map_err(|e| AsrError::Connect(e.to_string()))?; // tungstenite errors never include headers
        let (commands, cmd_rx) = mpsc::channel(64);
        let (event_tx, events) = mpsc::channel(32);
        tokio::spawn(run_session(ws, cmd_rx, event_tx));
        Ok(AsrConnection { commands, events })
    }
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn run_session(ws: Ws, mut cmds: mpsc::Receiver<AsrCommand>, events: mpsc::Sender<AsrEvent>) {
    let (mut sink, mut stream) = ws.split();
    let mut state = DgState::default();
    let reason = loop {
        tokio::select! {
            cmd = cmds.recv() => {
                let message = match cmd {
                    Some(AsrCommand::Audio(samples)) => Message::Binary(to_pcm16(&samples).into()),
                    Some(AsrCommand::Finalize) => Message::Text(r#"{"type":"Finalize"}"#.into()),
                    Some(AsrCommand::KeepAlive) => Message::Text(r#"{"type":"KeepAlive"}"#.into()),
                    None => {
                        // Host dropped the connection on purpose: close politely, no Closed event.
                        let _ = sink.send(Message::Text(r#"{"type":"CloseStream"}"#.into())).await;
                        let _ = sink.close().await;
                        return;
                    }
                };
                if let Err(e) = sink.send(message).await {
                    break Some(e.to_string());
                }
            }
            msg = stream.next() => match msg {
                Some(Ok(Message::Text(text))) => {
                    for event in state.on_message(&text) {
                        if events.send(event).await.is_err() {
                            return;
                        }
                    }
                }
                Some(Ok(Message::Close(frame))) => break frame.map(|f| format!("{} {}", f.code, f.reason)),
                Some(Ok(_)) => {}
                Some(Err(e)) => break Some(e.to_string()),
                None => break None,
            }
        }
    };
    let _ = events.send(AsrEvent::Closed(reason)).await;
}

fn to_pcm16(samples: &[f32]) -> Vec<u8> {
    samples
        .iter()
        .flat_map(|s| ((s.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes())
        .collect()
}

/// Joins Deepgram's per-chunk results into one hypothesis per utterance.
/// `is_final` closes a chunk, `speech_final` (or `from_finalize`, or an
/// `UtteranceEnd`) closes the utterance.
#[derive(Default)]
pub struct DgState {
    finalized: String,
}

impl DgState {
    pub fn on_message(&mut self, raw: &str) -> Vec<AsrEvent> {
        let Ok(v) = serde_json::from_str::<Value>(raw) else { return Vec::new() };
        match v.get("type").and_then(Value::as_str) {
            Some("Results") => self.on_results(&v),
            Some("UtteranceEnd") => {
                // last_word_end == -1: the words were already finalized, ignore.
                if v.get("last_word_end").and_then(Value::as_f64) == Some(-1.0) {
                    return Vec::new();
                }
                self.end_utterance()
            }
            _ => Vec::new(), // Metadata, SpeechStarted, ...
        }
    }

    fn on_results(&mut self, v: &Value) -> Vec<AsrEvent> {
        let transcript = v["channel"]["alternatives"][0]["transcript"].as_str().unwrap_or("").trim();
        let flag = |k: &str| v.get(k).and_then(Value::as_bool).unwrap_or(false);
        let (start, duration) = (v["start"].as_f64(), v["duration"].as_f64());
        tracing::trace!(
            is_final = flag("is_final"),
            speech_final = flag("speech_final"),
            from_finalize = flag("from_finalize"),
            start,
            duration,
            transcript,
            "deepgram results"
        );
        if !flag("is_final") {
            if transcript.is_empty() {
                return Vec::new();
            }
            return vec![AsrEvent::Partial(join(&self.finalized, transcript))];
        }
        let had_text = !transcript.is_empty();
        if had_text {
            self.finalized = join(&self.finalized, transcript);
        }
        if flag("speech_final") || flag("from_finalize") {
            self.end_utterance()
        } else if had_text {
            vec![AsrEvent::Partial(self.finalized.clone())]
        } else {
            Vec::new()
        }
    }

    fn end_utterance(&mut self) -> Vec<AsrEvent> {
        let text = std::mem::take(&mut self.finalized);
        if text.is_empty() { Vec::new() } else { vec![AsrEvent::Final(text)] }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn results(text: &str, is_final: bool, speech_final: bool, from_finalize: bool) -> String {
        format!(
            r#"{{"type":"Results","channel":{{"alternatives":[{{"transcript":"{text}"}}]}},"is_final":{is_final},"speech_final":{speech_final},"from_finalize":{from_finalize}}}"#
        )
    }

    #[test]
    fn interim_results_become_partials() {
        let mut s = DgState::default();
        assert_eq!(s.on_message(&results("hello wor", false, false, false)), vec![AsrEvent::Partial("hello wor".into())]);
        assert!(s.on_message(&results("", false, false, false)).is_empty(), "empty interim is noise");
    }

    #[test]
    fn chunks_are_joined_until_speech_final() {
        let mut s = DgState::default();
        // First chunk finalized, utterance continues.
        assert_eq!(s.on_message(&results("Hello world,", true, false, false)), vec![AsrEvent::Partial("Hello world,".into())]);
        // Interim for the next chunk is prefixed with the finalized text.
        assert_eq!(s.on_message(&results("how are", false, false, false)), vec![AsrEvent::Partial("Hello world, how are".into())]);
        // Last chunk closes the utterance.
        assert_eq!(s.on_message(&results("how are you?", true, true, false)), vec![AsrEvent::Final("Hello world, how are you?".into())]);
        // State is clean for the next utterance.
        assert_eq!(s.on_message(&results("next", false, false, false)), vec![AsrEvent::Partial("next".into())]);
    }

    #[test]
    fn finalize_response_ends_the_utterance() {
        let mut s = DgState::default();
        assert_eq!(s.on_message(&results("tail words", true, false, true)), vec![AsrEvent::Final("tail words".into())]);
    }

    #[test]
    fn utterance_end_flushes_pending_text_but_ignores_minus_one() {
        let mut s = DgState::default();
        s.on_message(&results("left over", true, false, false));
        let ev = s.on_message(r#"{"type":"UtteranceEnd","channel":[0,1],"last_word_end":2.4}"#);
        assert_eq!(ev, vec![AsrEvent::Final("left over".into())]);
        s.on_message(&results("again", true, false, false));
        assert!(s.on_message(r#"{"type":"UtteranceEnd","channel":[0,1],"last_word_end":-1}"#).is_empty());
    }

    #[test]
    fn unknown_or_broken_messages_are_ignored() {
        let mut s = DgState::default();
        assert!(s.on_message(r#"{"type":"Metadata","request_id":"x"}"#).is_empty());
        assert!(s.on_message("not json").is_empty());
    }

    #[test]
    fn pcm_conversion_clamps() {
        assert_eq!(to_pcm16(&[0.0, 1.0, -1.0, 2.0]), vec![0, 0, 0xFF, 0x7F, 0x01, 0x80, 0xFF, 0x7F]);
    }
}
