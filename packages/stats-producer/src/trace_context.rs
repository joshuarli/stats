#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TraceParent {
    pub trace_id: String,
    pub parent_span_id: String,
    pub trace_flags: String,
}

fn valid_hex_id(text: &str, width: usize) -> bool {
    text.len() == width
        && text
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        && text.bytes().any(|byte| byte != b'0')
}

/// Parses a version 00 W3C traceparent header, rejecting unsafe or unsupported forms.
pub fn parse_traceparent(value: &str) -> Option<TraceParent> {
    if value.len() != 55 {
        return None;
    }
    let mut parts = value.split('-');
    let version = parts.next()?;
    let trace_id = parts.next()?;
    let parent_span_id = parts.next()?;
    let trace_flags = parts.next()?;
    if parts.next().is_some() || version != "00" {
        return None;
    }
    if !valid_hex_id(trace_id, 32)
        || !valid_hex_id(parent_span_id, 16)
        || trace_flags.len() != 2
        || !trace_flags
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return None;
    }
    Some(TraceParent {
        trace_id: trace_id.to_owned(),
        parent_span_id: parent_span_id.to_owned(),
        trace_flags: trace_flags.to_owned(),
    })
}

/// Whether the W3C `sampled` bit (the lowest bit of the flags byte) is set: the keep decision of the trace's root.
pub fn trace_flags_sampled(trace_flags: &str) -> bool {
    trace_flags.len() == 2
        && trace_flags.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        && u8::from_str_radix(trace_flags, 16).is_ok_and(|flags| flags & 1 == 1)
}

/// The flags byte a root sends downstream for its own keep decision.
pub fn sampled_trace_flags(sampled: bool) -> &'static str {
    if sampled {
        "01"
    } else {
        "00"
    }
}

/// Formats a version 00 traceparent for a new child span, carrying the incoming flags unchanged.
pub fn format_traceparent(trace_id: &str, span_id: &str, trace_flags: &str) -> Option<String> {
    if !valid_hex_id(trace_id, 32)
        || !valid_hex_id(span_id, 16)
        || trace_flags.len() != 2
        || !trace_flags
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return None;
    }
    Some(format!("00-{trace_id}-{span_id}-{trace_flags}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use deser::Deserialize;

    #[derive(Debug, Deserialize)]
    struct ParseVector {
        input: String,
        result: Option<ParseResult>,
    }

    #[derive(Debug, Deserialize)]
    struct ParseResult {
        #[deser(rename = "traceId")]
        trace_id: String,
        #[deser(rename = "parentSpanId")]
        parent_span_id: String,
        #[deser(rename = "traceFlags")]
        trace_flags: String,
    }

    #[derive(Debug, Deserialize)]
    struct FormatVector {
        #[deser(rename = "traceId")]
        trace_id: String,
        #[deser(rename = "spanId")]
        span_id: String,
        #[deser(rename = "traceFlags")]
        trace_flags: String,
        result: Option<String>,
    }

    #[derive(Debug, Deserialize)]
    struct Vectors {
        parse: Vec<ParseVector>,
        format: Vec<FormatVector>,
    }

    const VECTORS: &str = include_str!("../../../fixtures/observe-ingest/trace-context.json");

    #[test]
    fn traceparent_vectors_match_the_shared_fixture() {
        let vectors: Vectors = deser_json::from_str(VECTORS).unwrap();
        assert!(!vectors.parse.is_empty());
        assert!(!vectors.format.is_empty());
        for vector in vectors.parse {
            let expected = vector.result.map(|result| TraceParent {
                trace_id: result.trace_id,
                parent_span_id: result.parent_span_id,
                trace_flags: result.trace_flags,
            });
            assert_eq!(parse_traceparent(&vector.input), expected, "{}", vector.input);
        }
        for vector in vectors.format {
            assert_eq!(
                format_traceparent(&vector.trace_id, &vector.span_id, &vector.trace_flags),
                vector.result,
                "{} {} {}",
                vector.trace_id,
                vector.span_id,
                vector.trace_flags
            );
        }
    }
}
