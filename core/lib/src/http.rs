//! HTTPS client for text calls (Sarvam translation, Gemini context learning).
//! TLS uses `ring` and the webpki roots, as the WebSocket connections do; reqwest's
//! own default would need aws-lc-rs and panics without it.

use std::sync::Arc;
use std::time::Duration;

/// A client with a connect timeout. Each call sets its own overall deadline.
#[cfg_attr(not(test), expect(dead_code, reason = "the Sarvam and context steps use it; remove this line then"))]
pub(crate) fn client() -> reqwest::Client {
    let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.into() };
    let tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .expect("ring supports the default TLS versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .connect_timeout(Duration::from_secs(5))
        .build()
        .expect("a preconfigured rustls client always builds")
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_client_builds_without_a_global_crypto_provider() {
        let _ = super::client();
    }
}
