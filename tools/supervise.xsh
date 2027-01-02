##! Restart-delay and status formatting helpers for the agent supervisor.

## The restart delay used before the next wait.
export pure next_delay(elapsed: Int, delay: Int) -> Int {
  if elapsed > 60 { 5 } else { delay }
}

## The backoff delay after a wait completes.
export pure doubled_delay(delay: Int) -> Int {
  let next = delay * 2
  if next <= 60 { next } else { 60 }
}

## The supervisor's stderr status line.
export pure exit_message(status: Int, elapsed: Int, delay: Int) -> Str {
  f"stats exited with {status} after {elapsed}s; restarting in {delay}s"
}
