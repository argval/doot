//! Audio stage: any-rate mono f32 in, 16 kHz frames through the VAD gate out.

use crate::gate::{GateOut, SAMPLE_RATE, VadGate};
use crate::queue::DropOldest;
use crate::traits::Vad;
use rubato::audioadapter_buffers::direct::InterleavedSlice;
use rubato::{Fft, FixedSync, Resampler};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::Instant;

/// One `push_audio` call.
pub struct Chunk {
    pub samples: Vec<f32>,
    pub sample_rate: u32,
}

/// Gated 16 kHz audio with the time it left the gate, so stale audio can be skipped.
pub type Gated = (Instant, Vec<f32>);

/// What the VAD gate tells the segmenter, with wall-clock time for metrics.
#[derive(Debug, Clone, Copy)]
pub enum GateEvent {
    Opened(Instant),
    Pause,
    Closed,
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

/// Drains `ingest`, resamples, frames, runs the gate, and forwards speech audio
/// to the ASR queue. Ends (and closes the ASR queue) when `ingest` closes.
pub async fn run_audio<V: Vad>(
    ingest: Arc<DropOldest<Chunk>>,
    asr_audio: Arc<DropOldest<Gated>>,
    gate_tx: mpsc::Sender<GateEvent>,
    mut gate: VadGate<V>,
) {
    let mut resampler = To16k::new();
    let mut buf: Vec<f32> = Vec::new();
    let frame_len = gate.frame_len();
    let (mut last_report, mut reported) = (Instant::now(), 0u64);

    'outer: while let Some(chunk) = ingest.recv().await {
        buf.extend(resampler.process(&chunk.samples, chunk.sample_rate));
        while buf.len() >= frame_len {
            let frame: Vec<f32> = buf.drain(..frame_len).collect();
            for out in gate.push_frame(frame) {
                let event = match out {
                    GateOut::Audio(a) => {
                        asr_audio.push((Instant::now(), a));
                        continue;
                    }
                    GateOut::Opened => GateEvent::Opened(Instant::now()),
                    GateOut::Pause => GateEvent::Pause,
                    GateOut::Closed => GateEvent::Closed,
                };
                tracing::debug!(?event, "vad gate");
                if gate_tx.send(event).await.is_err() {
                    break 'outer;
                }
            }
        }
        if last_report.elapsed() >= Duration::from_secs(5) {
            last_report = Instant::now();
            let dropped = ingest.dropped() + asr_audio.dropped();
            if dropped != reported {
                reported = dropped;
                tracing::warn!(dropped_frames = dropped, "audio queues are dropping the oldest audio");
            }
        }
    }
    asr_audio.close();
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
