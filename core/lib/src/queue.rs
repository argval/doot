//! Bounded queue where a push into a full queue evicts the OLDEST item.
//! `tokio::mpsc::try_send` would drop the newest item, which is the wrong
//! choice for live audio: stale audio is worth less than fresh audio.

use crossbeam_queue::ArrayQueue;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use tokio::sync::Notify;

pub struct DropOldest<T> {
    queue: ArrayQueue<T>,
    notify: Notify,
    closed: AtomicBool,
    dropped: AtomicU64,
}

impl<T> DropOldest<T> {
    pub fn new(capacity: usize) -> Self {
        Self {
            queue: ArrayQueue::new(capacity),
            notify: Notify::new(),
            closed: AtomicBool::new(false),
            dropped: AtomicU64::new(0),
        }
    }

    /// Never blocks and never allocates beyond the item itself, so it is safe
    /// to call from any thread, including a non-async FFI caller.
    pub fn push(&self, item: T) {
        if self.queue.force_push(item).is_some() {
            self.dropped.fetch_add(1, Ordering::Relaxed);
        }
        self.notify.notify_one();
    }

    pub fn pop(&self) -> Option<T> {
        self.queue.pop()
    }

    /// Single consumer only. Returns `None` once the queue is closed and empty.
    pub async fn recv(&self) -> Option<T> {
        loop {
            if let Some(item) = self.queue.pop() {
                return Some(item);
            }
            if self.closed.load(Ordering::Acquire) {
                return self.queue.pop();
            }
            // notify_one stores a permit, so a push between the pop above and
            // this await is not lost.
            self.notify.notified().await;
        }
    }

    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.notify.notify_one();
    }

    /// Resolves once the queue is closed. Only the single consumer may wait
    /// here, and not while it waits in `recv`.
    pub async fn closed(&self) {
        while !self.is_closed() {
            self.notify.notified().await;
        }
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    /// Number of items evicted because the consumer was too slow.
    pub fn dropped(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_queue_drops_oldest_and_counts() {
        let q = DropOldest::new(3);
        for i in 0..5 {
            q.push(i);
        }
        assert_eq!(q.dropped(), 2);
        assert_eq!(q.pop(), Some(2));
        assert_eq!(q.pop(), Some(3));
        assert_eq!(q.pop(), Some(4));
        assert_eq!(q.pop(), None);
    }

    #[tokio::test]
    async fn recv_waits_for_push_and_ends_on_close() {
        let q = std::sync::Arc::new(DropOldest::new(4));
        let q2 = q.clone();
        let task = tokio::spawn(async move {
            let mut got = vec![];
            while let Some(x) = q2.recv().await {
                got.push(x);
            }
            got
        });
        q.push(1);
        q.push(2);
        tokio::task::yield_now().await;
        q.close();
        assert_eq!(task.await.unwrap(), vec![1, 2]);
    }
}
