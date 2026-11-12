//! Audio stage: any-rate mono f32 in, 16 kHz chunks for the provider out.

use crate::provider::Timed;
use crate::queue::DropOldest;
use rubato::audioadapter_buffers::direct::InterleavedSlice;
use rubato::{Fft, FixedSync, Resampler};
use std::sync::Arc;
use std::time::Duration;
use tokio::time::Instant;

pub const SAMPLE_RATE: u32 = 16_000;

/// One `push_audio` call.
pub struct Chunk {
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

/// Drains `ingest`, resamples, and forwards 16 kHz audio to the provider queue.
/// Ends (and closes the provider queue) when `ingest` closes.
/// ponytail: silence is forwarded too, and the provider bills it. Add a loudness
/// gate here if idle capture time costs too much.
pub async fn run_audio(ingest: Arc<DropOldest<Chunk>>, out: Arc<DropOldest<Timed>>) {
    let mut resampler = To16k::new();
    let (mut last_report, mut reported) = (Instant::now(), 0u64);
    while let Some(chunk) = ingest.recv().await {
        let samples = resampler.process(&chunk.samples, chunk.sample_rate);
        if !samples.is_empty() {
            out.push((Instant::now(), samples));
        }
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
