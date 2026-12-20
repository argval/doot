//! Audio stage: any-rate mono f32 in, 16 kHz chunks for the provider out.

use crate::provider::Timed;
use crate::queue::DropOldest;
use rubato::audioadapter_buffers::direct::InterleavedSlice;
use rubato::{Fft, FixedSync, Resampler};
use std::collections::VecDeque;
use std::mem::replace;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::sync::watch;
use tokio::time::Instant;

pub const SAMPLE_RATE: u32 = 16_000;

/// One `push_audio` call.
pub struct Chunk {
    pub captured: Instant,
    pub samples: Vec<f32>,
    pub sample_rate: u32,
}

const RESAMPLE_CHUNK: usize = 1024;

/// Mono resampler to 16 kHz. Rebuilt when the input rate changes (device change).
pub struct To16k {
    rate: u32,
    fft: Option<Fft<f32>>,
    pending: Vec<f32>,
    out_buf: Vec<f32>,
}

impl Default for To16k {
    fn default() -> Self {
        Self::new()
    }
}

impl To16k {
    pub fn new() -> Self {
        Self { rate: 0, fft: None, pending: Vec::new(), out_buf: Vec::new() }
    }

    pub fn process(&mut self, samples: &[f32], rate: u32) -> Vec<f32> {
        if rate == SAMPLE_RATE {
            return samples.to_vec();
        }
        if rate == 0 {
            return Vec::new();
        }
        if rate != self.rate {
            self.rate = rate;
            self.pending.clear();
            self.fft = match Fft::<f32>::new(rate as usize, SAMPLE_RATE as usize, RESAMPLE_CHUNK, 1, FixedSync::Input) {
                Ok(f) => Some(f),
                Err(e) => {
                    tracing::error!("cannot build resampler for {rate} Hz: {e}");
                    None
                }
            };
        }
        let Some(fft) = self.fft.as_mut() else { return Vec::new() };
        self.pending.extend_from_slice(samples);
        let mut out = Vec::new();
        while self.pending.len() >= fft.input_frames_next() {
            let n_in = fft.input_frames_next();
            let n_out = fft.output_frames_next();
            self.out_buf.resize(fft.output_frames_max().max(n_out), 0.0);
            let result = (|| {
                let input = InterleavedSlice::new(&self.pending[..n_in], 1, n_in).ok()?;
                let mut output = InterleavedSlice::new_mut(&mut self.out_buf[..n_out], 1, n_out).ok()?;
                fft.process_into_buffer(&input, &mut output, None).ok()
            })();
            match result {
                Some((consumed, produced)) => {
                    out.extend_from_slice(&self.out_buf[..produced]);
                    self.pending.drain(..consumed);
                }
                None => {
                    tracing::error!("resampler failed; dropping buffered audio");
                    self.pending.clear();
                    break;
                }
            }
        }
        out
    }
}

/// Root mean square level of a chunk. 0 for an empty chunk.
pub fn rms(samples: &[f32]) -> f32 {
    (samples.iter().map(|s| s * s).sum::<f32>() / samples.len().max(1) as f32).sqrt()
}

// ponytail: the three silence gate values are calibration guesses, not yet tuned
// on real audio. The level is far below speech (-40 dBFS): it is meant to catch
// "nothing is playing", not quiet speech.
/// A chunk below this level (about -54 dBFS) is quiet.
const GATE_RMS: f32 = 0.002;
/// Quiet this long closes the gate. Clearly longer than Gemini's 700 ms end of
/// speech, so the open caption finishes first.
const GATE_CLOSE_SAMPLES: usize = 2 * SAMPLE_RATE as usize;
/// Quiet audio kept while closed and sent first on reopening, so the first word is not clipped.
const GATE_PREROLL_SAMPLES: usize = SAMPLE_RATE as usize / 2;

/// Decides which audio leaves the machine. It closes on a pause, or (with the
/// silence gate on) after `GATE_CLOSE_SAMPLES` of quiet audio. Closing emits one
/// end marker (a frame with no samples); audio after a pause, or audible audio, reopens it.
pub struct Gate {
    silence_gate: bool,
    closed: bool,
    quiet: usize,
    preroll: VecDeque<Timed>,
    preroll_samples: usize,
}

impl Gate {
    pub fn new(silence_gate: bool) -> Self {
        Self { silence_gate, closed: false, quiet: 0, preroll: VecDeque::new(), preroll_samples: 0 }
    }

    pub fn is_closed(&self) -> bool {
        self.closed
    }

    /// The frames to send for one chunk. While `paused`, `frame` is ignored and nothing is kept.
    pub fn push(&mut self, paused: bool, frame: Timed) -> Vec<Timed> {
        if paused {
            self.quiet = 0;
            self.preroll.clear();
            self.preroll_samples = 0;
            return self.close();
        }
        if frame.1.is_empty() {
            return Vec::new();
        }
        let quiet = self.silence_gate && rms(&frame.1) < GATE_RMS;
        if self.closed {
            if quiet {
                self.preroll_samples += frame.1.len();
                self.preroll.push_back(frame);
                while self.preroll_samples > GATE_PREROLL_SAMPLES && let Some((_, old)) = self.preroll.pop_front() {
                    self.preroll_samples -= old.len();
                }
                return Vec::new();
            }
            self.closed = false;
            self.quiet = 0;
            self.preroll_samples = 0;
            return self.preroll.drain(..).chain([frame]).collect();
        }
        self.quiet = if quiet { self.quiet + frame.1.len() } else { 0 };
        let mut out = vec![frame];
        if self.quiet >= GATE_CLOSE_SAMPLES {
            out.extend(self.close());
        }
        out
    }

    fn close(&mut self) -> Vec<Timed> {
        if replace(&mut self.closed, true) { Vec::new() } else { vec![(Instant::now(), Vec::new())] }
    }
}

/// Drains `ingest`, resamples, and forwards 16 kHz audio to the provider queue
/// through the `Gate`. `closed` tells the provider task when no audio flows.
/// Ends (and closes the provider queue) when `ingest` closes.
pub async fn run_audio(ingest: Arc<DropOldest<Chunk>>, out: Arc<DropOldest<Timed>>, silence_gate: bool, paused: Arc<AtomicBool>, closed: watch::Sender<bool>) {
    let mut resampler = To16k::new();
    let mut gate = Gate::new(silence_gate);
    let (mut last_report, mut reported) = (Instant::now(), 0u64);
    while let Some(chunk) = ingest.recv().await {
        let paused = paused.load(Ordering::Relaxed);
        // A resampler output can start with the previous chunk's unconsumed samples.
        let buffered = if resampler.rate == chunk.sample_rate && chunk.sample_rate > 0 {
            Duration::from_secs_f64(resampler.pending.len() as f64 / f64::from(chunk.sample_rate))
        } else {
            Duration::ZERO
        };
        let samples = if paused { Vec::new() } else { resampler.process(&chunk.samples, chunk.sample_rate) };
        let captured = chunk.captured.checked_sub(buffered).unwrap_or(chunk.captured);
        for frame in gate.push(paused, (captured, samples)) {
            out.push(frame);
        }
        let now_closed = gate.is_closed();
        closed.send_if_modified(|c| replace(c, now_closed) != now_closed);
        if last_report.elapsed() >= Duration::from_secs(5) {
            last_report = Instant::now();
            let dropped = ingest.dropped() + out.dropped();
            if dropped != reported {
                reported = dropped;
                tracing::warn!(dropped_chunks = dropped, "audio queues are dropping the oldest audio");
            }
        }
    }
    out.close();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn resampling_keeps_the_first_sample_time_even_if_ingest_is_late() {
        let input = Arc::new(DropOldest::new(2));
        let output = Arc::new(DropOldest::new(2));
        let captured = Instant::now() - Duration::from_secs(1);
        for ms in [0, 10] {
            input.push(Chunk { captured: captured + Duration::from_millis(ms), samples: vec![0.1; 480], sample_rate: 48_000 });
        }
        input.push(Chunk { captured: captured + Duration::from_millis(20), samples: vec![0.1; 960], sample_rate: 48_000 });
        input.close();
        run_audio(input, output.clone(), false, Arc::default(), watch::channel(false).0).await;
        assert_eq!(output.pop().unwrap().0, captured + Duration::from_millis(10), "the first chunk was evicted");
    }

    #[tokio::test(start_paused = true)]
    async fn send_delay_window_preserves_queued_time_and_drops_old_samples() {
        let delays = crate::provider::SendDelays::default();
        let now = Instant::now();
        for i in 0..300 {
            delays.record(now - Duration::from_millis(i));
        }
        let samples = delays.snapshot();
        assert_eq!(samples.len(), 256);
        assert_eq!((samples[0], samples[255]), (44, 299));
    }

    #[test]
    fn resamples_48k_to_about_16k() {
        let mut r = To16k::new();
        let mut total = 0;
        for _ in 0..50 {
            total += r.process(&vec![0.1; 960], 48_000).len(); // 50 x 20 ms = 1 s
        }
        // Resampler delay and chunking leave a few hundred samples buffered.
        assert!((14_000..=16_100).contains(&total), "got {total}");
    }

    #[test]
    fn passes_16k_through_and_survives_rate_change() {
        let mut r = To16k::new();
        assert_eq!(r.process(&[0.5; 100], 16_000).len(), 100);
        assert!(r.process(&vec![0.1; 4410], 44_100).len() <= 1600);
        assert_eq!(r.process(&[0.5; 10], 0).len(), 0);
    }

    /// Lengths of the frames sent; 0 is the end marker.
    fn sent(out: Vec<Timed>) -> Vec<usize> {
        out.into_iter().map(|(_, samples)| samples.len()).collect()
    }

    #[test]
    fn the_gate_closes_after_quiet_and_reopens_with_the_preroll_first() {
        let tenth = SAMPLE_RATE as usize / 10; // 100 ms
        let now = Instant::now;
        let mut gate = Gate::new(true);
        assert_eq!(sent(gate.push(false, (now(), vec![0.1; tenth]))), [tenth]);
        assert_eq!(sent(gate.push(false, (now(), vec![0.005; tenth]))), [tenth], "quiet speech is not silence");
        let quiet: Vec<usize> = (0..30).flat_map(|_| sent(gate.push(false, (now(), vec![0.0; tenth])))).collect();
        assert_eq!(quiet.len(), 21, "2 s of quiet is sent, then one end marker, then nothing");
        assert_eq!(quiet.iter().filter(|&&n| n == 0).count(), 1);
        assert_eq!(quiet.last(), Some(&0));
        assert!(gate.is_closed());
        assert_eq!(sent(gate.push(false, (now(), vec![0.1; 7]))), [tenth, tenth, tenth, tenth, tenth, 7], "the last 500 ms of quiet goes first");
        assert!(!gate.is_closed());

        // A pause closes at once, sends nothing, and forgets the pre-roll.
        assert_eq!(sent(gate.push(true, (now(), Vec::new()))), [0]);
        assert!(gate.push(true, (now(), Vec::new())).is_empty(), "one marker per close");
        assert_eq!(sent(gate.push(false, (now(), vec![0.1; 7]))), [7], "resume sends only new audio");

        let mut off = Gate::new(false);
        assert!((0..50).all(|_| sent(off.push(false, (now(), vec![0.0; tenth]))) == [tenth]), "without the gate, silence is sent");
        assert_eq!(sent(off.push(true, (now(), Vec::new()))), [0]);
        assert_eq!(sent(off.push(false, (now(), vec![0.0; 7]))), [7], "without the gate, any audio resumes");
    }
}
