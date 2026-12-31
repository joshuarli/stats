use batch

const CORPUS = p"../../fixtures/v2"
# These carry counters above Int's 2^63 - 1, which no Linux counter reaches in practice.
const BEYOND_INT = ["block-histogram", "disk-latency", "services-boundaries", "u64-boundaries"]

# The sources write a number as a decimal string; a fixed-point one becomes the Int without its point.
proc source(name: Str) [fs, error] -> Result[batch.Batch, Error] {
  let text = fp"{CORPUS}/sources/{name}.json".read_text()?
  let whole = rx"\x22([0-9]+)\.([0-9]{2,3})\x22".replace(text, with: "\"$1$2\"")
  let numbers = rx"(: |\n *)\x220*([0-9]+)\x22".replace(whole, with: "$1$2")
  json.decode(numbers)?.require_exact(batch.Batch)
}

test every_representable_source_matches_the_rust_frames {
  var beyond: List[Str] = []
  var compared = 0
  for entry in fs.children(fp"{CORPUS}/sources")? |> sort-by .name {
    let name = entry.name.replace(".json", with: "")
    if let Ok(input) = source(name) {
      let frame = batch.encode(input)?
      assert frame.samples == input.samples.len(), name
      assert frame.body == fp"{CORPUS}/frames/{name}.stb2".read_bytes()?, name
      assert batch.encode(input, delta: false)?.body == fp"{CORPUS}/frames/{name}.absolute.stb2".read_bytes()?, name
      compared += 1
    } else { beyond += [name] }
  }
  assert beyond == BEYOND_INT and compared > 30
}

test a_frame_carries_at_most_sixteen_samples {
  let input = source("minimal")?
  assert batch.encode({...input, samples: [input.samples[0] for _ in range(17)]})?.samples == 16
}

test a_frame_stops_before_the_sample_that_does_not_fit {
  let input = source("linux-backlog-16")?
  let full = batch.encode(input)?
  let short = batch.encode(input, cap: full.body.len() - 1)?
  assert short.samples == full.samples - 1 and short.body.len() < full.body.len()
  let alone = batch.encode({...input, samples: input.samples |> take(short.samples)})?
  assert short.body == alone.body
  assert batch.encode(input, cap: 40) is Err(_)
}

test a_later_sample_that_cannot_be_encoded_ends_the_frame {
  let input = source("minimal")?
  let bad = {...input.samples[0], filesystems: [batch.FileSystem(id: "/", type: "nfs", total: 1, available: 1)]}
  assert batch.encode({...input, samples: [input.samples[0], bad]})?.samples == 1
  assert batch.encode({...input, samples: [bad]}) is Err(_)
}

test refuses_invalid_identities_and_sizes {
  let input = source("minimal")?
  assert batch.encode({...input, hostId: "h_123"}) is Err(_)
  assert batch.encode({...input, hostId: input.hostId + "\n"}) is Err(_)
  assert batch.encode({...input, bootId: "bad"}) is Err(_)
  assert batch.encode({...input, samples: []}) is Err(_)
}
