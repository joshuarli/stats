# Runs the producer for cloudflare/test/producer/xsh-producer.test.ts: drive.xsh CONFIG INPUT prints one JSON object.
use stats_producer

type Input = {
  now_ms: Int?,
  deadline_ms: Int,
  operations: List[stats_producer.Operation],
  events: List[stats_producer.Event],
}

type Made = {event: stats_producer.Event?, code: Str?}

type Told = {ids: List[Str], answer: Str, accepted: Int?, duplicate: Int?, code: Str?, id: Str?}

pure told(batch: stats_producer.Batch, answer: stats_producer.Answer) -> Told {
  let blank = Told(ids: batch.ids, answer: "", accepted: null, duplicate: null, code: null, id: null)
  match answer {
    stats_producer.Acknowledged(stored) => {
      ...blank,
      answer: "acknowledged",
      accepted: stored.accepted,
      duplicate: stored.duplicate,
    }
    stats_producer.Conflict(refusal) => {...blank, answer: "conflict", code: refusal.code, id: refusal.id}
    stats_producer.Refused(refusal) => {...blank, answer: "refused", code: refusal.code, id: refusal.id}
    stats_producer.RateLimited => {...blank, answer: "rate limited"}
    stats_producer.Misconfigured(code) => {...blank, answer: "misconfigured", code: code}
    stats_producer.Uncertain(code) => {...blank, answer: "uncertain", code: code}
  }
}

pure built(config: stats_producer.Config, operation: stats_producer.Operation, now_ms: Int) -> Result[Made, Error] {
  match stats_producer.build(config, operation, now_ms) {
    Ok(event) => Ok(Made(event:, code: null))
    Err(stats_producer.EventError.Refused {code, ..}) => Ok(Made(event: null, code:))
    Err(failure) => Err(failure)
  }
}

let config = stats_producer.load(Path(args[0]))?

if config == null {
  print "{\"configured\":false}"
  exit 0
}

let input = json.read(Path(args[1]))?.require(Input)?
let now_ms = input.now_ms ?? time.now()
let made = [built(config, operation, now_ms)? for operation in input.operations]
var answers: List[Told] = []

for batch in stats_producer.batches(input.events)? {
  answers += [told(batch, stats_producer.send(config, batch, deadline: 1ms * input.deadline_ms))]
}

print (json.encode({configured: true, made: made, answers: answers})?)
