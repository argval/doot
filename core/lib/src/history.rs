//! Saved caption sessions. Each session is one JSON Lines file: a header line,
//! then one line per finished caption. A rename appends a title line. The file
//! is appended to, so a crash loses at most the last line. Learned name fixes
//! replace the whole file through a temporary file (`HistoryWriter::rewrite`).
//! ponytail: `list` reads every file. Move to SQLite when that gets slow
//! (thousands of sessions).

use crate::text::normalize;
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HistorySegment {
    /// Source speech. Empty when the session only transcribes or none arrived.
    pub source: String,
    /// The caption shown: the translation, or the transcript when not translating.
    pub text: String,
    /// Audio time from the start of the session.
    pub start_ms: u64,
    pub end_ms: u64,
    /// Who spoke, counted from 1 in the order the voices were first heard. `None` = not known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speaker: Option<u8>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub overlapping: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HistorySummary {
    pub id: String,
    pub title: String,
    pub src_lang: String,
    /// `None` = the session only transcribed.
    pub dst_lang: Option<String>,
    /// Unix time in milliseconds.
    pub started_at_ms: u64,
    pub segment_count: u32,
    /// Start of the first caption.
    pub preview: String,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HistorySession {
    #[serde(flatten)]
    pub summary: HistorySummary,
    pub segments: Vec<HistorySegment>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportFormat {
    Txt,
    Srt,
    Vtt,
    Json,
}

#[derive(Debug, thiserror::Error)]
pub enum HistoryError {
    #[error("the session was not found")]
    NotFound,
    #[error("{0}")]
    Invalid(String),
    #[error("history storage failed: {0}")]
    Io(#[from] io::Error),
}

/// One line of a session file.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Line {
    Header { src_lang: String, dst_lang: Option<String>, started_at_ms: u64 },
    Segment(HistorySegment),
    Title(String),
}

/// Writes one session. The file appears with the first caption, so a session
/// without captions leaves nothing behind.
pub struct HistoryWriter {
    dir: PathBuf,
    header: Line,
    started_at_ms: u64,
    path: Option<PathBuf>,
}

impl HistoryWriter {
    pub fn new(dir: PathBuf, src_lang: &str, dst_lang: Option<&str>) -> Self {
        let started_at_ms = now_ms();
        let header = Line::Header { src_lang: src_lang.to_owned(), dst_lang: dst_lang.map(str::to_owned), started_at_ms };
        Self { dir, header, started_at_ms, path: None }
    }

    pub fn append(&mut self, segment: &HistorySegment) -> io::Result<()> {
        let path = match self.path.take() {
            Some(path) => path,
            None => self.create()?,
        };
        let path = self.path.insert(path);
        append_line(path, &Line::Segment(segment.clone()))
    }

    /// Applies `fix` to each caption line of this session's file. Only when a line changes, it
    /// writes a temporary file in the same folder and renames it over the old one, so a failure
    /// keeps the old file. Unchanged lines keep their bytes. Returns true when it rewrote the file.
    pub fn rewrite(&self, fix: impl Fn(&HistorySegment) -> HistorySegment) -> io::Result<bool> {
        let Some(path) = &self.path else { return Ok(false) };
        let raw = fs::read_to_string(path)?;
        let (mut out, mut changed) = (String::with_capacity(raw.len()), false);
        for line in raw.split_inclusive('\n') {
            if let Ok(Line::Segment(segment)) = serde_json::from_str(line)
                && let fixed = fix(&segment)
                && fixed != segment
            {
                out.push_str(&serde_json::to_string(&Line::Segment(fixed))?);
                out.push('\n');
                changed = true;
            } else {
                out.push_str(line);
            }
        }
        if !changed {
            return Ok(false);
        }
        let temp = path.with_extension("jsonl.tmp");
        let written = (|| {
            let mut file = fs::File::create(&temp)?;
            file.write_all(out.as_bytes())?;
            file.sync_all()?;
            // ponytail: a rename that lands between the read and here is caught by the length,
            // not prevented. Lock the file if renames during a capture become common.
            if fs::metadata(path)?.len() != raw.len() as u64 {
                return Err(io::Error::other("the session file changed while it was rewritten"));
            }
            fs::rename(&temp, path)
        })();
        if written.is_err() {
            let _ = fs::remove_file(&temp);
        }
        written.map(|()| true)
    }

    /// Creates the session file with its header. The start time is the id;
    /// `create_new` keeps two sessions apart.
    fn create(&self) -> io::Result<PathBuf> {
        fs::create_dir_all(&self.dir)?;
        let mut id = self.started_at_ms;
        let path = loop {
            let path = self.dir.join(format!("{id}.jsonl"));
            match OpenOptions::new().write(true).create_new(true).open(&path) {
                Ok(_) => break path,
                Err(e) if e.kind() == ErrorKind::AlreadyExists => id += 1,
                Err(e) => return Err(e),
            }
        };
        append_line(&path, &self.header)?;
        Ok(path)
    }
}

/// Unix time in milliseconds.
pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// Opens the file for each line, so a rename or delete never fights a held handle.
fn append_line(path: &Path, line: &Line) -> io::Result<()> {
    let mut text = serde_json::to_string(line)?;
    text.push('\n');
    OpenOptions::new().append(true).open(path)?.write_all(text.as_bytes())
}

/// The id becomes a file name. Digits only, so it cannot point outside `dir`.
fn session_path(dir: &Path, id: &str) -> Result<PathBuf, HistoryError> {
    if id.is_empty() || id.len() > 20 || !id.bytes().all(|b| b.is_ascii_digit()) {
        return Err(HistoryError::Invalid("the session id is not valid".into()));
    }
    Ok(dir.join(format!("{id}.jsonl")))
}

fn read(path: &Path) -> Result<HistorySession, HistoryError> {
    let raw = fs::read_to_string(path).map_err(|e| if e.kind() == ErrorKind::NotFound { HistoryError::NotFound } else { e.into() })?;
    let id = path.file_stem().and_then(|s| s.to_str()).unwrap_or_default().to_owned();
    let mut summary = None;
    let (mut title, mut segments) = (String::new(), Vec::new());
    // A crash can cut the last line. Lines that do not parse are skipped.
    for line in raw.lines().filter_map(|l| serde_json::from_str(l).ok()) {
        match line {
            Line::Header { src_lang, dst_lang, started_at_ms } => {
                summary = Some(HistorySummary { id: id.clone(), title: String::new(), src_lang, dst_lang, started_at_ms, segment_count: 0, preview: String::new() });
            }
            Line::Segment(segment) => segments.push(segment),
            Line::Title(text) => title = text,
        }
    }
    let mut summary = summary.ok_or_else(|| HistoryError::Invalid("the session file has no header".into()))?;
    // A sound cue is saved before a caption that started earlier and is still open. The sort is stable.
    segments.sort_by_key(|s| s.start_ms);
    summary.title = title;
    summary.segment_count = segments.len() as u32;
    summary.preview = segments.iter().map(caption).find(|t| !t.is_empty()).map(|t| t.chars().take(120).collect()).unwrap_or_default();
    Ok(HistorySession { summary, segments })
}

fn caption(segment: &HistorySegment) -> String {
    normalize(if segment.text.trim().is_empty() { &segment.source } else { &segment.text })
}

/// Sessions newest first. A non-empty `query` keeps sessions whose title,
/// languages, or caption text contain it (case ignored).
pub fn list(dir: &Path, query: &str) -> Result<Vec<HistorySummary>, HistoryError> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    let needle = query.trim().to_lowercase();
    let has = |text: &str| text.to_lowercase().contains(&needle);
    let mut sessions = Vec::new();
    for entry in entries {
        let path = entry?.path();
        if path.extension().is_none_or(|e| e != "jsonl") {
            continue;
        }
        let session = match read(&path) {
            Ok(session) => session,
            Err(e) => {
                tracing::warn!("skipping history file {}: {e}", path.display());
                continue;
            }
        };
        let s = &session.summary;
        if needle.is_empty()
            || has(&s.title)
            || has(&s.src_lang)
            || s.dst_lang.as_deref().is_some_and(has)
            || session.segments.iter().any(|seg| has(&seg.text) || has(&seg.source))
        {
            sessions.push(session.summary);
        }
    }
    sessions.sort_by(|a, b| b.started_at_ms.cmp(&a.started_at_ms).then_with(|| b.id.cmp(&a.id)));
    Ok(sessions)
}

pub fn load(dir: &Path, id: &str) -> Result<HistorySession, HistoryError> {
    read(&session_path(dir, id)?)
}

pub fn rename(dir: &Path, id: &str, title: &str) -> Result<(), HistoryError> {
    let title = title.trim();
    if title.chars().count() > 120 {
        return Err(HistoryError::Invalid("Enter a session name of 120 characters or fewer.".into()));
    }
    let path = session_path(dir, id)?;
    append_line(&path, &Line::Title(title.to_owned())).map_err(|e| if e.kind() == ErrorKind::NotFound { HistoryError::NotFound } else { e.into() })
}

pub fn delete(dir: &Path, id: &str) -> Result<(), HistoryError> {
    fs::remove_file(session_path(dir, id)?).map_err(|e| if e.kind() == ErrorKind::NotFound { HistoryError::NotFound } else { e.into() })
}

/// Deletes the sessions that started more than `max_age_days` days before `now_ms`
/// and returns how many it deleted. 0 days deletes nothing. A missing folder is empty.
pub fn prune(dir: &Path, max_age_days: u32, now_ms: u64) -> Result<u32, HistoryError> {
    if max_age_days == 0 {
        return Ok(0);
    }
    let cutoff = now_ms.saturating_sub(u64::from(max_age_days) * 86_400_000);
    let mut deleted = 0;
    for session in list(dir, "")?.into_iter().filter(|s| s.started_at_ms < cutoff) {
        match delete(dir, &session.id) {
            Ok(()) => deleted += 1,
            // Gone already, or a file this app did not name: keep going.
            Err(HistoryError::NotFound | HistoryError::Invalid(_)) => {}
            Err(e) => return Err(e),
        }
    }
    Ok(deleted)
}

/// The session as plain text, SubRip or WebVTT subtitles, or JSON. Captions without text are left out.
pub fn export(session: &HistorySession, format: ExportFormat) -> String {
    let captions = || session.segments.iter().filter(|s| !s.text.trim().is_empty());
    match format {
        ExportFormat::Txt => captions().map(|s| format!("{}\n", normalize(&s.text))).collect::<Vec<_>>().join("\n"),
        // WebVTT differs only in its header, the "." before milliseconds, and cues without numbers.
        // A caption without a span (a sound cue) shows for 1 s; players stack it over a caption it overlaps.
        ExportFormat::Srt | ExportFormat::Vtt => {
            let vtt = format == ExportFormat::Vtt;
            let cues = captions()
                .enumerate()
                .map(|(i, s)| {
                    let end = if s.end_ms > s.start_ms { s.end_ms } else { s.start_ms + 1_000 };
                    let number = if vtt { String::new() } else { format!("{}\n", i + 1) };
                    format!("{number}{} --> {}\n{}\n", cue_time(s.start_ms, vtt), cue_time(end, vtt), normalize(&s.text))
                })
                .collect::<Vec<_>>()
                .join("\n");
            if vtt { format!("WEBVTT\n\n{cues}") } else { cues }
        }
        // Plain strings and numbers: serialization cannot fail.
        ExportFormat::Json => serde_json::to_string_pretty(session).map(|json| json + "\n").unwrap_or_default(),
    }
}

fn cue_time(ms: u64, vtt: bool) -> String {
    let separator = if vtt { '.' } else { ',' };
    format!("{:02}:{:02}:{:02}{separator}{:03}", ms / 3_600_000, ms % 3_600_000 / 60_000, ms % 60_000 / 1_000, ms % 1_000)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("doot-history-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    fn segment(source: &str, text: &str, start_ms: u64, end_ms: u64) -> HistorySegment {
        HistorySegment { source: source.into(), text: text.into(), start_ms, end_ms, speaker: None, overlapping: false }
    }

    #[test]
    fn a_speaker_is_saved_only_when_known_and_old_files_still_load() {
        let dir = temp_dir("speaker");
        let mut writer = HistoryWriter::new(dir.clone(), "en", None);
        writer.append(&HistorySegment { speaker: Some(2), ..segment("", "Hello", 0, 1_000) }).unwrap();
        writer.append(&segment("", "Bye", 1_000, 2_000)).unwrap();
        let id = list(&dir, "").unwrap()[0].id.clone();
        let file = fs::read_dir(&dir).unwrap().next().unwrap().unwrap().path();
        let raw = fs::read_to_string(&file).unwrap();
        assert_eq!(raw.matches("\"speaker\"").count(), 1, "a line without a speaker has the same shape as before: {raw}");
        let speakers: Vec<_> = load(&dir, &id).unwrap().segments.iter().map(|s| s.speaker).collect();
        assert_eq!(speakers, vec![Some(2), None]);
        assert!(export(&load(&dir, &id).unwrap(), ExportFormat::Json).contains("\"speaker\": 2"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_session_is_written_listed_renamed_exported_and_deleted() {
        let dir = temp_dir("roundtrip");
        let mut writer = HistoryWriter::new(dir.clone(), "es", Some("en"));
        assert!(list(&dir, "").unwrap().is_empty(), "no folder and no captions: nothing saved");
        writer.append(&segment("Hola a todos", "Hello  everyone", 0, 1_500)).unwrap();
        writer.append(&segment("sin traducción", "", 2_000, 2_500)).unwrap();
        writer.append(&segment("", "Thanks for listening", 3_661_000, 3_661_000)).unwrap();

        let sessions = list(&dir, "").unwrap();
        assert_eq!(sessions.len(), 1);
        let id = sessions[0].id.clone();
        assert_eq!((sessions[0].segment_count, sessions[0].preview.as_str()), (3, "Hello everyone"));
        assert_eq!(list(&dir, "LISTENING").unwrap().len(), 1, "caption text is searched without case");
        assert_eq!(list(&dir, "todos").unwrap().len(), 1, "source text is searched");
        assert!(list(&dir, "nothing like this").unwrap().is_empty());

        rename(&dir, &id, "  Football  ").unwrap();
        writer.append(&segment("", "after the rename", 4_000_000, 4_001_000)).unwrap();
        let session = load(&dir, &id).unwrap();
        assert_eq!((session.summary.title.as_str(), session.segments.len()), ("Football", 4));

        assert_eq!(export(&session, ExportFormat::Txt), "Hello everyone\n\nThanks for listening\n\nafter the rename\n");
        let srt = export(&session, ExportFormat::Srt);
        assert!(srt.starts_with("1\n00:00:00,000 --> 00:00:01,500\nHello everyone\n\n2\n01:01:01,000 --> 01:01:02,000\nThanks for listening\n"), "{srt}");
        let vtt = export(&session, ExportFormat::Vtt);
        assert!(vtt.starts_with("WEBVTT\n\n00:00:00.000 --> 00:00:01.500\nHello everyone\n\n01:01:01.000 --> 01:01:02.000\nThanks for listening\n"), "{vtt}");
        assert!(export(&session, ExportFormat::Json).contains("\"title\": \"Football\""));

        delete(&dir, &id).unwrap();
        assert!(matches!(load(&dir, &id), Err(HistoryError::NotFound)));
        assert!(matches!(delete(&dir, &id), Err(HistoryError::NotFound)));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rows_saved_out_of_order_load_and_export_in_start_order() {
        let dir = temp_dir("order");
        let mut writer = HistoryWriter::new(dir.clone(), "en", None);
        writer.append(&segment("", "[applause]", 1_500, 1_500)).unwrap(); // saved while "Hello" was open
        writer.append(&segment("", "Hello", 1_000, 2_500)).unwrap();
        writer.append(&segment("", "[music]", 1_500, 1_500)).unwrap();
        let session = load(&dir, &list(&dir, "").unwrap()[0].id).unwrap();
        let texts: Vec<_> = session.segments.iter().map(|s| s.text.as_str()).collect();
        assert_eq!(texts, ["Hello", "[applause]", "[music]"], "equal start times keep their saved order");
        assert_eq!(session.summary.preview, "Hello");
        assert_eq!(export(&session, ExportFormat::Txt), "Hello\n\n[applause]\n\n[music]\n");
        assert_eq!(
            export(&session, ExportFormat::Srt),
            "1\n00:00:01,000 --> 00:00:02,500\nHello\n\n2\n00:00:01,500 --> 00:00:02,500\n[applause]\n\n3\n00:00:01,500 --> 00:00:02,500\n[music]\n"
        );
        assert!(export(&session, ExportFormat::Json).find("Hello") < export(&session, ExportFormat::Json).find("[applause]"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bad_ids_and_cut_lines_are_handled() {
        let dir = temp_dir("bad");
        for id in ["", "../secret", "12a", "1/2", "123456789012345678901"] {
            assert!(matches!(load(&dir, id), Err(HistoryError::Invalid(_))), "{id}");
            assert!(matches!(delete(&dir, id), Err(HistoryError::Invalid(_))), "{id}");
        }
        assert!(matches!(rename(&dir, "1", &"x".repeat(121)), Err(HistoryError::Invalid(_))));
        assert!(matches!(rename(&dir, "1", "ok"), Err(HistoryError::NotFound)));

        let mut writer = HistoryWriter::new(dir.clone(), "en", None);
        writer.append(&segment("", "kept", 0, 1)).unwrap();
        let path = writer.path.clone().unwrap();
        fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(b"{\"segment\":{\"source\":\"cut").unwrap();
        fs::write(dir.join("notes.txt"), "not a session").unwrap();
        fs::write(dir.join("5.jsonl"), "no header\n").unwrap();
        let sessions = list(&dir, "").unwrap();
        assert_eq!(sessions.len(), 1, "the broken file is skipped");
        assert_eq!((sessions[0].segment_count, sessions[0].dst_lang.clone()), (1, None));
        let _ = fs::remove_dir_all(&dir);
    }

    fn fix_names(saved: &HistorySegment) -> HistorySegment {
        HistorySegment { source: saved.source.replace("Embappe", "Mbappé"), text: saved.text.replace("Embappe", "Mbappé"), ..saved.clone() }
    }

    #[test]
    fn a_rewrite_changes_only_the_fixed_lines_and_only_when_one_changes() {
        let dir = temp_dir("rewrite");
        let mut writer = HistoryWriter::new(dir.clone(), "es", Some("en"));
        assert!(!writer.rewrite(fix_names).unwrap(), "no file yet: nothing to do");
        writer.append(&HistorySegment { speaker: Some(3), ..segment("Gol de Embappe", "Goal by Embappe", 1_000, 2_500) }).unwrap();
        writer.append(&segment("", "[applause]", 1_500, 1_500)).unwrap();
        let path = writer.path.clone().unwrap();
        rename(&dir, &path.file_stem().unwrap().to_string_lossy(), "Final").unwrap();
        fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(b"{\"segment\":{\"source\":\"cut").unwrap();
        let before = fs::read_to_string(&path).unwrap();

        assert!(writer.rewrite(fix_names).unwrap());
        let after = fs::read_to_string(&path).unwrap();
        let (old, new): (Vec<_>, Vec<_>) = (before.split_inclusive('\n').collect(), after.split_inclusive('\n').collect());
        assert_eq!(old.len(), new.len());
        for (i, (old, new)) in old.iter().zip(&new).enumerate() {
            if i == 1 {
                assert_eq!(*new, "{\"segment\":{\"source\":\"Gol de Mbappé\",\"text\":\"Goal by Mbappé\",\"start_ms\":1000,\"end_ms\":2500,\"speaker\":3}}\n");
            } else {
                assert_eq!(old, new, "line {i} keeps its bytes: header, cue, title, and a cut line");
            }
        }
        assert_eq!(load(&dir, &path.file_stem().unwrap().to_string_lossy()).unwrap().summary.title, "Final");

        let modified = fs::metadata(&path).unwrap().modified().unwrap();
        assert!(!writer.rewrite(fix_names).unwrap(), "no line changes: the file is not written");
        assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), modified);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "no temporary file is left");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_failed_rewrite_keeps_the_old_file() {
        let dir = temp_dir("rewrite-fail");
        let mut writer = HistoryWriter::new(dir.clone(), "en", None);
        writer.append(&segment("", "Goal by Embappe", 0, 1_000)).unwrap();
        let path = writer.path.clone().unwrap();
        let before = fs::read_to_string(&path).unwrap();
        fs::create_dir(path.with_extension("jsonl.tmp")).unwrap(); // the temporary file cannot be made
        assert!(writer.rewrite(fix_names).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), before);
        writer.append(&segment("", "still saved", 1_000, 2_000)).unwrap();
        assert_eq!(list(&dir, "").unwrap()[0].segment_count, 2, "later lines are still saved");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn prune_deletes_old_sessions_only() {
        let dir = temp_dir("prune");
        let day = 86_400_000;
        let now = 100 * day;
        assert_eq!(prune(&dir, 30, now).unwrap(), 0, "a missing folder is not an error");
        for started_at_ms in [now - 31 * day, now - 29 * day] {
            let header = Line::Header { src_lang: "en".into(), dst_lang: None, started_at_ms };
            HistoryWriter { dir: dir.clone(), header, started_at_ms, path: None }.append(&segment("", "kept", 0, 1)).unwrap();
        }
        assert_eq!(prune(&dir, 0, now).unwrap(), 0, "0 days deletes nothing");
        assert_eq!(list(&dir, "").unwrap().len(), 2);
        assert_eq!(prune(&dir, 30, now).unwrap(), 1);
        let left = list(&dir, "").unwrap();
        assert_eq!((left.len(), left[0].started_at_ms), (1, now - 29 * day), "the newer session is kept");
        let _ = fs::remove_dir_all(&dir);
    }
}
