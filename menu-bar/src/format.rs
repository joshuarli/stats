//! Text for measured values. "--" stands for a value the collector does not currently support.

pub fn percent(value: Option<f64>) -> String {
    value.map_or_else(|| "--".to_owned(), |value| format!("{:.0}%", value.clamp(0.0, 1.0) * 100.0))
}

fn trimmed(value: f64, decimals: usize) -> String {
    let text = format!("{value:.decimals$}");
    if decimals == 0 { text } else { text.trim_end_matches('0').trim_end_matches('.').to_owned() }
}

pub fn bytes(value: u64) -> String {
    let kib = value as f64 / 1024.0;
    match kib {
        ..1000.0 => format!("{} KB", trimmed(kib, 0)),
        ..1_024_000.0 => format!("{} MB", trimmed(kib / 1024.0, 1)),
        _ => format!("{} GB", trimmed(kib / 1_048_576.0, 2)),
    }
}

pub fn optional_bytes(value: Option<u64>) -> String {
    value.map_or_else(|| "--".to_owned(), bytes)
}

/// Bytes per second as a number and its unit.
pub fn speed(value: Option<f64>) -> (String, &'static str) {
    match value {
        None => ("--".to_owned(), ""),
        Some(..1e3) => ("0".to_owned(), "KB/s"),
        Some(value @ ..1e6) => (format!("{:.0}", value / 1e3), "KB/s"),
        Some(value @ ..1e8) => (format!("{:.1}", value / 1e6), "MB/s"),
        Some(value @ ..1e9) => (format!("{:.0}", value / 1e6), "MB/s"),
        Some(value) => (format!("{:.1}", value / 1e9), "GB/s"),
    }
}

pub fn speed_text(value: Option<f64>) -> String {
    let (number, unit) = speed(value);
    if unit.is_empty() { number } else { format!("{number} {unit}") }
}

pub fn age(milliseconds: u64) -> String {
    match milliseconds / 1_000 {
        seconds @ ..60 => format!("{seconds} s"),
        seconds @ ..3_600 => format!("{} min", seconds / 60),
        seconds => format!("{} h", seconds / 3_600),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_change_unit_before_they_outgrow_their_column() {
        assert_eq!([0, 2_048, 805_306_368, 1_610_612_736, 256_124_000_000].map(bytes), ["0 KB", "2 KB", "768 MB", "1.5 GB", "238.53 GB"]);
        assert_eq!([0.0, 999.0, 301_000.0, 1_500_000.0, 250_000_000.0, 2_000_000_000.0].map(|value| speed_text(Some(value))), ["0 KB/s", "0 KB/s", "301 KB/s", "1.5 MB/s", "250 MB/s", "2.0 GB/s"]);
        assert_eq!((speed_text(None), percent(None), percent(Some(0.655))), ("--".to_owned(), "--".to_owned(), "66%".to_owned()));
        assert_eq!([59_999, 60_000, 7_200_000].map(age), ["59 s", "1 min", "2 h"]);
    }
}
