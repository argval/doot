//! Voice gate: decides which audio is worth sending to the (paid) ASR and tells
//! the pipeline when speech starts, pauses and ends. It never assigns segment IDs.

use crate::traits::Vad;
use std::collections::VecDeque;
use voice_activity_detector::VoiceActivityDetector;

pub const SAMPLE_RATE: u32 = 16_000;

/// Silero VAD v5 (model bundled in the `voice_activity_detector` crate, which
/// runs it through `ort`/ONNX Runtime). 16 kHz allows only 512-sample frames.
pub struct SileroVad(VoiceActivityDetector);

impl SileroVad {
    pub fn new() -> Result<Self, voice_activity_detector::Error> {
        VoiceActivityDetector::builder()
            .sample_rate(SAMPLE_RATE as i64)
            .chunk_size(512usize)
            .build()
            .map(Self)
    }
}

impl Vad for SileroVad {
    fn frame_len(&self) -> usize {
        512
    }
    fn speech_probability(&mut self, frame: &[f32]) -> f32 {
        self.0.predict(frame.iter().copied())
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum GateOut {
    /// Speech started; the next `Audio` starts with the pre-roll.
    Opened,
    /// Audio to send to the ASR.
    Audio(Vec<f32>),
    /// Silence lasted `commit_pause_ms` while the gate is still open.
    Pause,
    /// Silence lasted the full hangover: the gate closed.
    Closed,
}

pub struct VadGate<V: Vad> {
    vad: V,
    threshold: f32,
    preroll: VecDeque<Vec<f32>>,
    preroll_frames: usize,
    pause_frames: usize,
    hangover_frames: usize,
    open: bool,
    silence_frames: usize,
    pause_sent: bool,
}

impl<V: Vad> VadGate<V> {
    pub fn new(vad: V, threshold: f32, pre_roll_ms: u32, commit_pause_ms: u64, hangover_ms: u32) -> Self {
        let frame_ms = (vad.frame_len() as f64 * 1000.0 / f64::from(SAMPLE_RATE)).max(1.0);
        let frames = |ms: f64| (ms / frame_ms).ceil() as usize;
        Self {
            vad,
            threshold,
            preroll: VecDeque::new(),
            preroll_frames: frames(f64::from(pre_roll_ms)),
            pause_frames: frames(commit_pause_ms as f64).max(1),
            hangover_frames: frames(f64::from(hangover_ms)).max(1),
            open: false,
            silence_frames: 0,
            pause_sent: false,
        }
    }

    pub fn frame_len(&self) -> usize {
        self.vad.frame_len()
    }

    /// Feed exactly one frame. Returns what the pipeline should do, in order.
    pub fn push_frame(&mut self, frame: Vec<f32>) -> Vec<GateOut> {
        let speech = self.vad.speech_probability(&frame) >= self.threshold;
        let mut out = Vec::new();
        if !self.open {
            self.preroll.push_back(frame);
            if speech {
                self.open = true;
                self.silence_frames = 0;
                self.pause_sent = false;
                out.push(GateOut::Opened);
                out.push(GateOut::Audio(self.preroll.drain(..).flatten().collect()));
            } else {
                while self.preroll.len() > self.preroll_frames {
                    self.preroll.pop_front();
                }
            }
            return out;
        }
        out.push(GateOut::Audio(frame));
        if speech {
            self.silence_frames = 0;
            self.pause_sent = false;
            return out;
        }
        self.silence_frames += 1;
        if self.silence_frames >= self.pause_frames && !self.pause_sent {
            self.pause_sent = true;
            out.push(GateOut::Pause);
        }
        if self.silence_frames >= self.hangover_frames {
            self.open = false;
            self.preroll.clear();
            out.push(GateOut::Closed);
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Replays a fixed list of speech probabilities, one per frame. 16-sample
    /// frames at 16 kHz = 1 ms per frame, so frame counts equal milliseconds.
    struct Scripted(VecDeque<f32>);
    impl Vad for Scripted {
        fn frame_len(&self) -> usize {
            16
        }
        fn speech_probability(&mut self, _: &[f32]) -> f32 {
            self.0.pop_front().unwrap_or(0.0)
        }
    }

    fn run(script: &[f32], pre_roll: u32, pause: u64, hang: u32) -> Vec<GateOut> {
        let mut gate = VadGate::new(Scripted(script.iter().copied().collect()), 0.5, pre_roll, pause, hang);
        let mut all = vec![];
        for (i, _) in script.iter().enumerate() {
            all.extend(gate.push_frame(vec![i as f32; 16]));
        }
        all
    }

    fn tags(out: &[GateOut]) -> Vec<&'static str> {
        out.iter()
            .map(|o| match o {
                GateOut::Opened => "open",
                GateOut::Audio(_) => "audio",
                GateOut::Pause => "pause",
                GateOut::Closed => "close",
            })
            .collect()
    }

    #[test]
    fn silence_is_not_forwarded() {
        assert!(run(&[0.0; 50], 5, 3, 6).is_empty());
    }

    #[test]
    fn opens_with_pre_roll_then_pauses_then_closes() {
        // 10 silent frames, 2 speech frames, 8 silent frames. Pre-roll 3 ms.
        let mut s = vec![0.0; 10];
        s.extend([1.0, 1.0]);
        s.extend([0.0; 8]);
        let out = run(&s, 3, 3, 6);
        // Opening audio = 3 pre-roll frames (kept after trimming: 4 incl. the speech frame).
        let GateOut::Audio(first) = &out[1] else { panic!("expected audio") };
        assert_eq!(first.len(), 16 * 4, "pre-roll plus the first speech frame");
        let t = tags(&out);
        assert_eq!(t[0], "open");
        assert_eq!(t.iter().filter(|x| **x == "pause").count(), 1);
        assert_eq!(t.last(), Some(&"close"));
        let pause_at = t.iter().position(|x| *x == "pause").unwrap();
        let close_at = t.iter().position(|x| *x == "close").unwrap();
        assert!(pause_at < close_at, "pause comes before close");
    }

    #[test]
    fn speech_during_hangover_keeps_gate_open() {
        let mut s = vec![1.0];
        s.extend([0.0; 4]);
        s.push(1.0);
        s.extend([0.0; 2]);
        let t = tags(&run(&s, 0, 3, 6));
        assert!(!t.contains(&"close"));
        assert_eq!(t.iter().filter(|x| **x == "open").count(), 1);
    }
}
