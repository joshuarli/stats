//! A recording bundle: JSON lines appended by one recorder and any number of `--mark` calls.
//! Every line is one [`Entry`]; the first is always `start`.

use crate::model::{Sample, ServiceUsage, SystemInfo};
use deser::{Deserialize, Serialize};
use std::fmt;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

pub const FORMAT: u32 = 1;
pub const MAX_BUNDLE_BYTES: u64 = 1 << 30;
const LABEL_LIMIT: usize = 64;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Entry {
    Start(Start),
    Sample(Box<Reading>),
    Container(Container),
    Mark(Mark),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Start {
    pub format: u32,
    pub at_ms: u64,
    pub interval_ms: u64,
    pub system: SystemInfo,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Reading {
    pub host: Sample,
    pub groups: Vec<Group>,
    pub processes: Vec<Process>,
}

/// One leaf cgroup, named by its path below the cgroup root.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Group {
    pub path: String,
    pub usage: ServiceUsage,
    pub stalled: Stalled,
}

/// Total microseconds in which at least one task waited for the resource.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stalled {
    pub cpu_us: Option<u64>,
    pub memory_us: Option<u64>,
    pub io_us: Option<u64>,
}

/// A process whose CPU time changed since the previous sample. `start` tells reused pids apart.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Process {
    pub pid: u32,
    pub start: u64,
    pub name: String,
    pub cpu_ms: u64,
    pub rss_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Container {
    pub path: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Mark {
    pub at_ms: u64,
    pub label: String,
}

#[derive(Debug)]
pub enum BundleError {
    Io(&'static str, std::io::Error),
    Encode(String),
    NotABundle,
    Format(u32),
    Label,
    Full,
}

impl fmt::Display for BundleError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(action, error) => write!(formatter, "could not {action} the bundle: {error}"),
            Self::Encode(error) => write!(formatter, "could not encode a bundle entry: {error}"),
            Self::NotABundle => write!(formatter, "not a stats recording: the first line is not a start entry"),
            Self::Format(found) => write!(formatter, "bundle format {found} is not supported; this version reads format {FORMAT}"),
            Self::Label => write!(formatter, "a label is 1-{LABEL_LIMIT} characters without control characters"),
            Self::Full => write!(formatter, "the bundle reached {MAX_BUNDLE_BYTES} bytes; recording stopped"),
        }
    }
}

impl std::error::Error for BundleError {}

#[derive(Debug)]
pub struct Writer {
    file: File,
}

impl Writer {
    pub fn create(path: &Path, start: Start) -> Result<Self, BundleError> {
        let file = OpenOptions::new().append(true).create_new(true).mode(0o600).open(path).map_err(|error| BundleError::Io("create", error))?;
        let mut writer = Self { file };
        if let Err(error) = writer.append(&Entry::Start(start)) {
            let _ = std::fs::remove_file(path);
            return Err(error);
        }
        Ok(writer)
    }

    pub fn append(&mut self, entry: &Entry) -> Result<(), BundleError> {
        let line = encode(entry)?;
        let held = self.file.metadata().map_err(|error| BundleError::Io("read", error))?.len();
        if held + line.len() as u64 > MAX_BUNDLE_BYTES {
            return Err(BundleError::Full);
        }
        self.file.write_all(&line).map_err(|error| BundleError::Io("write", error))
    }
}

fn encode(entry: &Entry) -> Result<Vec<u8>, BundleError> {
    let mut line = deser_json::to_string(entry).map_err(|error| BundleError::Encode(error.to_string()))?.into_bytes();
    line.push(b'\n');
    Ok(line)
}

pub fn mark(path: &Path, at_ms: u64, label: &str) -> Result<(), BundleError> {
    if label.trim().is_empty() || label.chars().count() > LABEL_LIMIT || label.chars().any(char::is_control) {
        return Err(BundleError::Label);
    }
    let file = OpenOptions::new().read(true).append(true).open(path).map_err(|error| BundleError::Io("open", error))?;
    Bundle::read(file.try_clone().map_err(|error| BundleError::Io("open", error))?)?;
    Writer { file }.append(&Entry::Mark(Mark { at_ms, label: label.to_owned() }))
}

#[derive(Debug)]
pub struct Bundle {
    pub start: Start,
    reader: BufReader<File>,
    line: Vec<u8>,
    pub damaged_lines: u64,
}

impl Bundle {
    pub fn open(path: &Path) -> Result<Self, BundleError> {
        Self::read(File::open(path).map_err(|error| BundleError::Io("open", error))?)
    }

    fn read(file: File) -> Result<Self, BundleError> {
        let mut reader = BufReader::new(file);
        let mut line = Vec::new();
        reader.read_until(b'\n', &mut line).map_err(|error| BundleError::Io("read", error))?;
        match decode(&line) {
            Some(Entry::Start(start)) if start.format == FORMAT => Ok(Self { start, reader, line, damaged_lines: 0 }),
            Some(Entry::Start(start)) => Err(BundleError::Format(start.format)),
            _ => Err(BundleError::NotABundle),
        }
    }

    /// The next readable entry. A recorder killed mid-write leaves a partial line, which is counted and skipped.
    pub fn next_entry(&mut self) -> Result<Option<Entry>, BundleError> {
        loop {
            self.line.clear();
            if self.reader.read_until(b'\n', &mut self.line).map_err(|error| BundleError::Io("read", error))? == 0 {
                return Ok(None);
            }
            match decode(&self.line) {
                Some(entry) => return Ok(Some(entry)),
                None => self.damaged_lines += 1,
            }
        }
    }
}

fn decode(line: &[u8]) -> Option<Entry> {
    deser_json::from_str(std::str::from_utf8(line).ok()?).ok()
}
