//! Translation stage: simultaneous (partial) translation with commit points,
//! rewrite damping, revisions, a final pass, and per-segment metrics.
//!
//! It is a plain state machine. The pipeline calls the `opened/stable/pause/
//! source_final/on_response` methods and sends out whatever `take_events`
//! returns. Translation calls run as spawned tasks and answer on a channel.
//!
//! Rules (see PLAN.md, behavior 3):
//! - At most one request in flight per segment. Triggers that fire meanwhile are
//!   coalesced into one follow-up request when the answer arrives. (Cancelling on
//!   every trigger would kill almost every request: LLM latency > trigger gap.)
//! - A request is cancelled only when the segment gets its final.
//! - Committed text is never rewritten. Later requests translate only the tail.
//! - The final pass replaces everything; late results for a finished segment are dropped.

use crate::config::EngineConfig;
use crate::event::{CaptionEvent, TranslationStatus};
use crate::traits::{ContextPair, PassKind, TranslateError, TranslateRequest, Translator};
use crate::util::{ends_clause, join, rewrite_fraction, split_words, word_distance};
use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::task::AbortHandle;
use tokio::time::Instant;

/// Answer of one spawned translation call.
pub struct Resp {
    id: u64,
    version: u64,
    covers: usize,
    kind: PassKind,
    started: Instant,
    result: Result<String, TranslateError>,
}

struct InFlight {
    abort: AbortHandle,
}

struct Tr {
    id: u64,
    t0: Instant,
    first_partial_at: Instant,
    /// Whole stable source prefix (display words).
    stable: Vec<String>,
    committed_words: usize,
    committed_src: String,
    committed_dst: String,
    /// Last EMITTED tentative tail and the stable-word index it covers.
    tent_dst: String,
    tent_covers: usize,
    /// A damped update was held; the next one is always emitted.
    held: bool,
    revision: u32,
    /// Bumped on every request and on final; answers with another version are stale.
    version: u64,
    in_flight: Option<InFlight>,
    requested_upto: usize,
    last_req_at: Option<Instant>,
    pause_target: Option<usize>,
    final_text: Option<String>,
    final_attempts: u32,
    // metrics
    first_tentative_at: Option<Instant>,
    source_final_at: Option<Instant>,
    calls: u32,
    churn_words: usize,
}

impl Tr {
    fn new(id: u64, t0: Instant, now: Instant) -> Self {
        Self {
            id,
            t0,
            first_partial_at: now,
            stable: Vec::new(),
            committed_words: 0,
            committed_src: String::new(),
            committed_dst: String::new(),
            tent_dst: String::new(),
            tent_covers: 0,
            held: false,
            revision: 0,
            version: 0,
            in_flight: None,
            requested_upto: 0,
            last_req_at: None,
            pause_target: None,
            final_text: None,
            final_attempts: 0,
            first_tentative_at: None,
            source_final_at: None,
            calls: 0,
            churn_words: 0,
        }
    }
}

pub struct Captions<T: Translator> {
    cfg: Arc<EngineConfig>,
    translator: Arc<T>,
    resp_tx: mpsc::Sender<Resp>,
    segs: HashMap<u64, Tr>,
    history: VecDeque<ContextPair>,
    outbox: Vec<CaptionEvent>,
    call_times: VecDeque<Instant>,
    last_error_at: Option<Instant>,
    last_cap_notice_at: Option<Instant>,
}

fn ms(a: Instant, b: Instant) -> i64 {
    b.saturating_duration_since(a).as_millis() as i64
}

impl<T: Translator> Captions<T> {
    pub fn new(cfg: Arc<EngineConfig>, translator: Arc<T>) -> (Self, mpsc::Receiver<Resp>) {
        let (resp_tx, resp_rx) = mpsc::channel(64);
        let this = Self {
            cfg,
            translator,
            resp_tx,
            segs: HashMap::new(),
            history: VecDeque::new(),
            outbox: Vec::new(),
            call_times: VecDeque::new(),
            last_error_at: None,
            last_cap_notice_at: None,
        };
        (this, resp_rx)
    }

    pub fn take_events(&mut self) -> Vec<CaptionEvent> {
        std::mem::take(&mut self.outbox)
    }

    fn partials_on(&self) -> bool {
        self.cfg.dst_lang.is_some() && self.cfg.translate_partials
    }

    // ---------- inputs from the segmenter ----------

    /// `t0` = estimated start of the speech, used only for metrics.
    pub fn opened(&mut self, id: u64, t0: Instant, now: Instant) {
        self.segs.insert(id, Tr::new(id, t0, now));
    }

    pub fn stable(&mut self, id: u64, words: &[String], now: Instant) {
        let Some(tr) = self.segs.get_mut(&id) else { return };
        tr.stable = words.to_vec();
        if tr.last_req_at.is_none() {
            tr.last_req_at = Some(now); // the first request waits for N words or T ms from here
        }
        self.maybe_request(id, now);
    }

    /// The VAD saw a pause: commit what is translated so far.
    pub fn pause(&mut self, id: u64, now: Instant) {
        if !self.partials_on() {
            return;
        }
        let Some(mut tr) = self.segs.remove(&id) else { return };
        let n = tr.stable.len();
        if tr.final_text.is_none() && n > tr.committed_words {
            tr.pause_target = Some(n);
            if tr.tent_covers >= n && !tr.tent_dst.is_empty() {
                let (covers, text) = (tr.tent_covers, tr.tent_dst.clone());
                self.commit(&mut tr, covers, text);
                self.segs.insert(id, tr);
                return;
            }
        }
        self.segs.insert(id, tr);
        self.maybe_request(id, now);
    }

    /// The source segment ended. Start the final pass, or just log metrics.
    pub fn source_final(&mut self, id: u64, text: String, now: Instant) {
        let Some(mut tr) = self.segs.remove(&id) else { return };
        tr.source_final_at = Some(now);
        if self.cfg.dst_lang.is_none() {
            self.log_metrics(&tr, None, 0, now);
            return;
        }
        if let Some(f) = tr.in_flight.take() {
            f.abort.abort();
        }
        tr.version += 1;
        tr.pause_target = None;
        tr.final_text = Some(text);
        tr.final_attempts = 1;
        self.start_final(&mut tr, now);
        self.segs.insert(id, tr);
    }

    /// The segment ended with nothing shown.
    pub fn discard(&mut self, id: u64) {
        if let Some(f) = self.segs.remove(&id).and_then(|tr| tr.in_flight) {
            f.abort.abort();
        }
    }

    // ---------- requests ----------

    fn maybe_request(&mut self, id: u64, now: Instant) {
        if !self.partials_on() {
            return;
        }
        let Some(tr) = self.segs.get(&id) else { return };
        if tr.final_text.is_some() || tr.in_flight.is_some() {
            return;
        }
        let n = tr.stable.len();
        if n <= tr.committed_words {
            return;
        }
        let need_pause = tr.pause_target.is_some_and(|t| tr.tent_covers < t);
        if n <= tr.requested_upto && !need_pause {
            return;
        }
        let from = tr.requested_upto.max(tr.committed_words);
        let new_words = n.saturating_sub(from);
        let boundary = (from..n).rev().find(|&i| ends_clause(&tr.stable[i]));
        let due = tr.last_req_at.is_some_and(|t| now.duration_since(t) >= Duration::from_millis(self.cfg.trigger_ms));
        if !(boundary.is_some() || new_words >= self.cfg.trigger_words || due || need_pause) {
            return;
        }
        // Cover up to the last clause boundary so the answer can be committed.
        let covers = if need_pause { n } else { boundary.map_or(n, |i| i + 1) };
        let Some(mut tr) = self.segs.remove(&id) else { return };
        self.start_tentative(&mut tr, covers, now);
        self.segs.insert(id, tr);
    }

    /// Spend cap: tentative calls pause above `max_llm_calls_per_min`.
    fn within_budget(&mut self, now: Instant) -> bool {
        self.prune_calls(now);
        if self.call_times.len() >= self.cfg.max_llm_calls_per_min {
            if self.last_cap_notice_at.is_none_or(|t| now.duration_since(t) > Duration::from_secs(60)) {
                self.last_cap_notice_at = Some(now);
                self.outbox.push(CaptionEvent::Status {
                    message: "LLM call cap reached: partial translation is paused until calls drop below the cap".into(),
                });
            }
            return false;
        }
        true
    }

    /// Keeps only the last minute of call times. Called on every call, so the
    /// window stays bounded even when no tentative pass runs.
    fn prune_calls(&mut self, now: Instant) {
        while self.call_times.front().is_some_and(|t| now.duration_since(*t) > Duration::from_secs(60)) {
            self.call_times.pop_front();
        }
    }

    fn start_tentative(&mut self, tr: &mut Tr, covers: usize, now: Instant) {
        if !self.within_budget(now) {
            tr.last_req_at = Some(now); // postpone the next trigger, avoids a hot loop
            return;
        }
        tr.version += 1;
        let req = TranslateRequest {
            text: tr.stable[tr.committed_words..covers].join(" "),
            kind: PassKind::Tentative,
            src_lang: self.cfg.src_lang.clone(),
            dst_lang: self.cfg.dst_lang.clone().unwrap_or_default(),
            context: self.history.iter().cloned().collect(),
            committed_src: tr.committed_src.clone(),
            committed_dst: tr.committed_dst.clone(),
            glossary: self.cfg.glossary.clone(),
        };
        let abort = self.spawn(tr.id, tr.version, covers, req, now);
        tr.in_flight = Some(InFlight { abort });
        tr.requested_upto = covers;
        tr.last_req_at = Some(now);
        tr.calls += 1;
        self.call_times.push_back(now);
    }

    fn start_final(&mut self, tr: &mut Tr, now: Instant) {
        let Some(text) = tr.final_text.clone() else { return };
        let req = TranslateRequest {
            text,
            kind: PassKind::Final,
            src_lang: self.cfg.src_lang.clone(),
            dst_lang: self.cfg.dst_lang.clone().unwrap_or_default(),
            context: self.history.iter().cloned().collect(),
            committed_src: String::new(),
            committed_dst: String::new(),
            glossary: self.cfg.glossary.clone(),
        };
        let abort = self.spawn(tr.id, tr.version, 0, req, now);
        tr.in_flight = Some(InFlight { abort });
        tr.calls += 1;
        self.prune_calls(now);
        self.call_times.push_back(now); // final calls count toward the cap but are never blocked by it
    }

    fn spawn(&self, id: u64, version: u64, covers: usize, req: TranslateRequest, started: Instant) -> AbortHandle {
        let (translator, tx, kind) = (self.translator.clone(), self.resp_tx.clone(), req.kind);
        tokio::spawn(async move {
            let result = translator.translate(req).await;
            let _ = tx.send(Resp { id, version, covers, kind, started, result }).await;
        })
        .abort_handle()
    }

    // ---------- answers ----------

    pub fn on_response(&mut self, r: Resp, now: Instant) {
        let id = r.id;
        let Some(mut tr) = self.segs.remove(&id) else { return }; // segment finished: drop late result
        if r.version != tr.version {
            self.segs.insert(id, tr); // stale answer
            return;
        }
        tr.in_flight = None;
        match r.kind {
            PassKind::Tentative => {
                match r.result {
                    Err(e) => self.report_error(&e, now, false),
                    Ok(text) => self.on_tentative(&mut tr, r.covers, text.trim().to_owned(), now),
                }
                self.segs.insert(id, tr);
                self.maybe_request(id, now); // coalesced follow-up for words that arrived meanwhile
            }
            PassKind::Final => match r.result {
                Ok(text) => {
                    tr.revision += 1;
                    let shown = split_words(&join(&tr.committed_dst, &tr.tent_dst));
                    let distance = word_distance(&shown, &split_words(&text));
                    self.outbox.push(CaptionEvent::Translation {
                        segment: id,
                        committed: text.clone(),
                        tentative: String::new(),
                        status: TranslationStatus::Final,
                        revision: tr.revision,
                    });
                    if let Some(src) = tr.final_text.clone() {
                        self.history.push_back(ContextPair { source: src, translation: text });
                        while self.history.len() > 3 {
                            self.history.pop_front();
                        }
                    }
                    self.log_metrics(&tr, Some(ms(r.started, now)), distance, now);
                }
                Err(e) if tr.final_attempts < 2 => {
                    tracing::warn!(segment = id, "final translation failed, retrying once: {e}");
                    tr.final_attempts += 1;
                    tr.version += 1;
                    self.start_final(&mut tr, now);
                    self.segs.insert(id, tr);
                }
                Err(e) => {
                    self.report_error(&e, now, true);
                    self.log_metrics(&tr, None, 0, now);
                }
            },
        }
    }

    fn on_tentative(&mut self, tr: &mut Tr, covers: usize, text: String, now: Instant) {
        if text.is_empty() || covers == 0 || covers > tr.stable.len() {
            return;
        }
        tr.first_tentative_at.get_or_insert(now);
        let at_pause = tr.pause_target.is_some_and(|t| covers >= t);
        if ends_clause(&tr.stable[covers - 1]) || at_pause {
            self.commit(tr, covers, text);
            return;
        }
        let fraction = rewrite_fraction(&tr.tent_dst, &text);
        if !tr.tent_dst.is_empty() && !tr.held && fraction > self.cfg.damping_fraction {
            tr.held = true; // too big a rewrite: hold it for one update
            return;
        }
        tr.churn_words += (fraction * split_words(&tr.tent_dst).len() as f32).round() as usize;
        tr.tent_dst = text;
        tr.tent_covers = covers;
        tr.held = false;
        self.emit(tr, TranslationStatus::Tentative);
    }

    /// Freeze `text` as the translation of stable words up to `covers`.
    fn commit(&mut self, tr: &mut Tr, covers: usize, text: String) {
        let src = tr.stable[tr.committed_words..covers].join(" ");
        tr.committed_src = join(&tr.committed_src, &src);
        tr.committed_dst = join(&tr.committed_dst, &text);
        tr.committed_words = covers;
        tr.tent_dst.clear();
        tr.tent_covers = covers;
        tr.held = false;
        if tr.pause_target.is_some_and(|t| covers >= t) {
            tr.pause_target = None;
        }
        self.emit(tr, TranslationStatus::Committed);
    }

    fn emit(&mut self, tr: &mut Tr, status: TranslationStatus) {
        tr.revision += 1;
        let tentative = if status == TranslationStatus::Tentative { tr.tent_dst.clone() } else { String::new() };
        self.outbox.push(CaptionEvent::Translation {
            segment: tr.id,
            committed: tr.committed_dst.clone(),
            tentative,
            status,
            revision: tr.revision,
        });
    }

    fn report_error(&mut self, e: &TranslateError, now: Instant, always: bool) {
        tracing::warn!("translation error: {e}");
        if always || self.last_error_at.is_none_or(|t| now.duration_since(t) > Duration::from_secs(5)) {
            self.last_error_at = Some(now);
            self.outbox.push(CaptionEvent::Error { message: e.to_string() });
        }
    }

    // ---------- timer ----------

    /// When the next time-based trigger is due, if any.
    pub fn next_deadline(&self) -> Option<Instant> {
        if !self.partials_on() {
            return None;
        }
        self.segs
            .values()
            .filter(|tr| {
                tr.final_text.is_none()
                    && tr.in_flight.is_none()
                    && tr.stable.len() > tr.requested_upto.max(tr.committed_words)
            })
            .filter_map(|tr| tr.last_req_at)
            .map(|t| t + Duration::from_millis(self.cfg.trigger_ms))
            .min()
    }

    pub fn on_deadline(&mut self, now: Instant) {
        let ids: Vec<u64> = self.segs.keys().copied().collect();
        for id in ids {
            self.maybe_request(id, now);
        }
    }

    // ---------- metrics ----------

    fn log_metrics(&self, tr: &Tr, translation_ms: Option<i64>, edit_distance: usize, now: Instant) {
        let opt = |a: Option<Instant>| a.map_or(-1, |t| ms(tr.t0, t));
        tracing::info!(
            target: "metrics",
            segment = tr.id,
            time_to_first_partial_ms = ms(tr.t0, tr.first_partial_at),
            time_to_final_ms = opt(tr.source_final_at),
            time_to_first_tentative_ms = opt(tr.first_tentative_at),
            translation_ms = translation_ms.unwrap_or(-1),
            total_delay_ms = ms(tr.t0, now),
            revisions = tr.revision,
            llm_calls = tr.calls,
            churn_words = tr.churn_words,
            final_vs_tentative_edit_distance = edit_distance,
            "segment metrics"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    /// Translator whose answer and delay come from a script, like a slow LLM.
    /// Unit tests only: the CLI and the integration test use the real LLM.
    type ScriptFn = dyn Fn(&TranslateRequest, usize) -> (u64, Result<String, TranslateError>) + Send + Sync;

    struct Scripted {
        script: Box<ScriptFn>,
        calls: Mutex<Vec<TranslateRequest>>,
    }

    impl Translator for Scripted {
        // Records the call when it is made (not when the future is first polled),
        // so tests can count calls right after a trigger.
        fn translate(&self, req: TranslateRequest) -> impl std::future::Future<Output = Result<String, TranslateError>> + Send {
            let n = {
                let mut calls = self.calls.lock().unwrap();
                calls.push(req.clone());
                calls.len()
            };
            let (delay_ms, result) = (self.script)(&req, n);
            async move {
                tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                result
            }
        }
    }

    /// Answers "T<n>:<text>" after `delay` ms.
    fn echo(delay: u64) -> Arc<Scripted> {
        Arc::new(Scripted {
            script: Box::new(move |req, n| (delay, Ok(format!("T{n}:{}", req.text)))),
            calls: Mutex::new(Vec::new()),
        })
    }

    struct H {
        caps: Captions<Scripted>,
        rx: mpsc::Receiver<Resp>,
        tr: Arc<Scripted>,
    }

    impl H {
        fn new(tr: Arc<Scripted>, tweak: impl FnOnce(&mut EngineConfig)) -> Self {
            let mut cfg = EngineConfig::new(
                "en",
                Some("de".into()),
                crate::config::Secret::new("x"),
                crate::config::Secret::new("x"),
                "m1",
                "m2",
            );
            tweak(&mut cfg);
            let (caps, rx) = Captions::new(Arc::new(cfg), tr.clone());
            Self { caps, rx, tr }
        }

        /// Lets freshly spawned translation tasks start, then counts their calls.
        async fn calls(&self) -> usize {
            for _ in 0..5 {
                tokio::task::yield_now().await;
            }
            self.tr.calls.lock().unwrap().len()
        }

        fn call(&self, i: usize) -> TranslateRequest {
            self.tr.calls.lock().unwrap()[i].clone()
        }

        /// Move virtual time forward, let spawned calls finish, deliver their answers.
        async fn advance(&mut self, ms: u64) {
            // Let spawned calls start and register their timers before time moves.
            for _ in 0..5 {
                tokio::task::yield_now().await;
            }
            tokio::time::advance(Duration::from_millis(ms)).await;
            for _ in 0..5 {
                tokio::task::yield_now().await;
            }
            while let Ok(r) = self.rx.try_recv() {
                self.caps.on_response(r, Instant::now());
            }
        }

        fn events(&mut self) -> Vec<CaptionEvent> {
            self.caps.take_events()
        }
    }

    fn w(s: &str) -> Vec<String> {
        s.split_whitespace().map(str::to_owned).collect()
    }

    fn tr_event(e: &CaptionEvent) -> (&str, &str, TranslationStatus, u32) {
        match e {
            CaptionEvent::Translation { committed, tentative, status, revision, .. } => {
                (committed.as_str(), tentative.as_str(), *status, *revision)
            }
            other => panic!("not a translation event: {other:?}"),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn first_request_waits_for_words_or_time() {
        let mut h = H::new(echo(100), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("Hello world"), t);
        assert_eq!(h.calls().await, 0, "2 words, no punctuation, no time yet");
        assert_eq!(h.caps.next_deadline(), Some(t + Duration::from_millis(400)));
        tokio::time::advance(Duration::from_millis(400)).await;
        h.caps.on_deadline(Instant::now());
        assert_eq!(h.calls().await, 1);
        assert_eq!(h.call(0).text, "Hello world");
        assert_eq!(h.call(0).kind, PassKind::Tentative);
    }

    #[tokio::test(start_paused = true)]
    async fn word_count_triggers_immediately() {
        let mut h = H::new(echo(100), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("one two three four"), t);
        assert_eq!(h.calls().await, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn clause_boundary_commits_and_later_requests_translate_only_the_tail() {
        let mut h = H::new(echo(100), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("Hello world,"), t);
        assert_eq!(h.calls().await, 1, "punctuation triggers at once");
        h.advance(100).await;
        let ev = h.events();
        assert_eq!(tr_event(&ev[0]), ("T1:Hello world,", "", TranslationStatus::Committed, 1));

        h.caps.stable(1, &w("Hello world, how are you doing"), Instant::now());
        assert_eq!(h.calls().await, 2);
        let req = h.call(1);
        assert_eq!(req.text, "how are you doing", "only the uncommitted tail");
        assert_eq!((req.committed_src.as_str(), req.committed_dst.as_str()), ("Hello world,", "T1:Hello world,"));
        h.advance(100).await;
        let ev = h.events();
        let (committed, tentative, status, rev) = tr_event(&ev[0]);
        assert_eq!((committed, tentative, status, rev), ("T1:Hello world,", "T2:how are you doing", TranslationStatus::Tentative, 2));
    }

    #[tokio::test(start_paused = true)]
    async fn one_request_in_flight_and_triggers_coalesce() {
        let mut h = H::new(echo(1000), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d"), t);
        assert_eq!(h.calls().await, 1);
        h.advance(300).await;
        h.caps.stable(1, &w("a b c d e f g h"), Instant::now());
        assert_eq!(h.calls().await, 1, "still one in flight, nothing cancelled");
        h.advance(700).await; // first answer arrives, follow-up starts at once
        assert_eq!(h.calls().await, 2);
        assert_eq!(h.call(1).text, "a b c d e f g h");
        let ev = h.events();
        assert_eq!(tr_event(&ev[0]).2, TranslationStatus::Tentative);
        h.advance(1000).await;
        assert_eq!(tr_event(&h.events()[0]).1, "T2:a b c d e f g h");
    }

    #[tokio::test(start_paused = true)]
    async fn pause_commits_the_accepted_tentative_without_a_new_call() {
        let mut h = H::new(echo(100), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("one two three four"), t);
        h.advance(100).await;
        h.events();
        h.caps.pause(1, Instant::now());
        assert_eq!(h.calls().await, 1, "already covered, no new call");
        let ev = h.events();
        assert_eq!(tr_event(&ev[0]), ("T1:one two three four", "", TranslationStatus::Committed, 2));
    }

    #[tokio::test(start_paused = true)]
    async fn pause_requests_a_translation_when_the_tail_is_not_covered() {
        let mut h = H::new(echo(100), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("one two three four"), t);
        h.advance(100).await;
        h.events();
        h.caps.stable(1, &w("one two three four five"), Instant::now()); // 1 new word: below trigger
        assert_eq!(h.calls().await, 1);
        h.caps.pause(1, Instant::now());
        assert_eq!(h.calls().await, 2, "pause forces a request for the uncovered word");
        h.advance(100).await;
        let ev = h.events();
        let (committed, tentative, status, _) = tr_event(&ev[0]);
        assert_eq!(status, TranslationStatus::Committed);
        assert_eq!(tentative, "");
        // Nothing was committed yet, so the pause request covers the whole tail.
        assert_eq!(h.call(1).text, "one two three four five");
        assert_eq!(committed, "T2:one two three four five");
    }

    #[tokio::test(start_paused = true)]
    async fn final_cancels_in_flight_and_late_answers_are_dropped() {
        let mut h = H::new(echo(1000), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d"), t);
        assert_eq!(h.calls().await, 1);
        h.advance(100).await;
        h.caps.source_final(1, "A b c d.".into(), Instant::now());
        assert_eq!(h.calls().await, 2, "final pass started");
        assert_eq!(h.call(1).kind, PassKind::Final);
        assert_eq!(h.call(1).text, "A b c d.");
        // A stale tentative answer for the old version must be ignored.
        h.caps.on_response(
            Resp { id: 1, version: 1, covers: 4, kind: PassKind::Tentative, started: Instant::now(), result: Ok("stale".into()) },
            Instant::now(),
        );
        assert!(h.events().is_empty());
        h.advance(1000).await;
        let ev = h.events();
        assert_eq!(ev.len(), 1);
        assert_eq!(tr_event(&ev[0]), ("T2:A b c d.", "", TranslationStatus::Final, 1));
        // After the final, the segment is gone: any late answer is dropped.
        h.caps.on_response(
            Resp { id: 1, version: 99, covers: 4, kind: PassKind::Tentative, started: Instant::now(), result: Ok("late".into()) },
            Instant::now(),
        );
        assert!(h.events().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn final_replaces_committed_text_and_feeds_the_context() {
        let mut h = H::new(echo(50), |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("Hello world,"), t);
        h.advance(50).await;
        h.caps.source_final(1, "Hello world, bye.".into(), Instant::now());
        h.advance(50).await;
        let ev = h.events();
        let last = ev.last().unwrap();
        assert_eq!(tr_event(last), ("T2:Hello world, bye.", "", TranslationStatus::Final, 2));
        // The next segment sees the finished one as context.
        h.caps.opened(2, Instant::now(), Instant::now());
        h.caps.stable(2, &w("next one here now"), Instant::now());
        assert_eq!(h.calls().await, 3);
        let ctx = h.call(2).context;
        assert_eq!(ctx.len(), 1);
        assert_eq!((ctx[0].source.as_str(), ctx[0].translation.as_str()), ("Hello world, bye.", "T2:Hello world, bye."));
    }

    #[tokio::test(start_paused = true)]
    async fn damping_holds_one_big_rewrite_then_emits_the_next() {
        // Answers: call 1 short, call 2 totally different, call 3 totally different again.
        let tr = Arc::new(Scripted {
            script: Box::new(|_, n| {
                let text = match n {
                    1 => "alpha beta gamma delta",
                    2 => "one two three four five",
                    _ => "red green blue yellow white pink",
                };
                (10, Ok(text.to_owned()))
            }),
            calls: Mutex::new(Vec::new()),
        });
        let mut h = H::new(tr, |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d"), t);
        h.advance(10).await;
        assert_eq!(h.events().len(), 1, "first tentative is shown");
        h.caps.stable(1, &w("a b c d e f g h"), Instant::now());
        h.advance(10).await;
        assert!(h.events().is_empty(), "100% rewrite is held");
        h.caps.stable(1, &w("a b c d e f g h i j k l"), Instant::now());
        h.advance(10).await;
        let ev = h.events();
        assert_eq!(ev.len(), 1, "the next result is always emitted");
        assert_eq!(tr_event(&ev[0]).1, "red green blue yellow white pink");
    }

    #[tokio::test(start_paused = true)]
    async fn committed_text_is_never_rewritten_and_revisions_count_up_by_one() {
        let mut h = H::new(echo(20), |_| {});
        let mut all = vec![];
        let t = Instant::now();
        h.caps.opened(1, t, t);
        let mut text = String::new();
        for word in ["Hi,", "this", "is", "a", "test.", "And", "more", "words", "follow", "now"] {
            text = if text.is_empty() { word.into() } else { format!("{text} {word}") };
            h.caps.stable(1, &w(&text), Instant::now());
            h.advance(30).await;
            all.extend(h.events());
        }
        h.caps.pause(1, Instant::now());
        h.advance(30).await;
        h.caps.source_final(1, text.clone(), Instant::now());
        h.advance(30).await;
        all.extend(h.events());

        let mut prev_committed = String::new();
        for (i, e) in all.iter().enumerate() {
            let (committed, _, _, rev) = tr_event(e);
            assert_eq!(rev as usize, i + 1, "revision grows by exactly one");
            if tr_event(e).2 != TranslationStatus::Final {
                assert!(committed.starts_with(&prev_committed), "committed text only grows: {prev_committed:?} -> {committed:?}");
            }
            prev_committed = committed.to_owned();
        }
        assert_eq!(tr_event(all.last().unwrap()).2, TranslationStatus::Final);
    }

    #[tokio::test(start_paused = true)]
    async fn transcription_only_makes_no_calls() {
        let mut h = H::new(echo(10), |c| c.dst_lang = None);
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d e f"), t);
        h.caps.pause(1, t);
        h.caps.source_final(1, "a b c d e f".into(), t);
        assert_eq!(h.calls().await, 0);
        assert!(h.caps.next_deadline().is_none());
        assert!(h.events().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn partials_flag_off_only_runs_the_final_pass() {
        let mut h = H::new(echo(10), |c| c.translate_partials = false);
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d e f"), t);
        assert_eq!(h.calls().await, 0);
        h.caps.source_final(1, "a b c d e f".into(), t);
        assert_eq!(h.calls().await, 1);
    }

    #[tokio::test(start_paused = true)]
    async fn final_failure_retries_once_then_reports_an_error() {
        let tr = Arc::new(Scripted {
            script: Box::new(|_, _| (10, Err(TranslateError::Http { status: 500, message: "boom".into() }))),
            calls: Mutex::new(Vec::new()),
        });
        let mut h = H::new(tr, |_| {});
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.source_final(1, "hello".into(), t);
        h.advance(10).await;
        assert_eq!(h.calls().await, 2, "one retry");
        assert!(h.events().is_empty(), "no error yet");
        h.advance(10).await;
        let ev = h.events();
        assert!(matches!(&ev[0], CaptionEvent::Error { message } if message.contains("500")));
    }

    #[tokio::test(start_paused = true)]
    async fn spend_cap_pauses_tentative_calls_and_says_so() {
        let mut h = H::new(echo(10), |c| c.max_llm_calls_per_min = 1);
        let t = Instant::now();
        h.caps.opened(1, t, t);
        h.caps.stable(1, &w("a b c d"), t);
        h.advance(10).await;
        h.events();
        h.caps.stable(1, &w("a b c d e f g h"), Instant::now());
        assert_eq!(h.calls().await, 1, "second tentative call is blocked by the cap");
        assert!(matches!(&h.events()[0], CaptionEvent::Status { message } if message.contains("cap")));
        // The final pass is never blocked.
        h.caps.source_final(1, "a b c d e f g h".into(), Instant::now());
        assert_eq!(h.calls().await, 2);
    }
}
