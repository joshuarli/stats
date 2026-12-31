##! Small kernel files. Each reader returns null for one that is absent, unreadable or too large.
use parse

## Reads a whole file of at most `limit` bytes.
export proc text(path: Path, limit: Int) [fs] -> Str? {
  guard let content = path.read_text() else { return null }
  if content.byte_len() > limit { null } else { content }
}

## Reads a file that holds one canonical counter.
export proc value(path: Path) [fs] -> Int? {
  let content = text(path, 64)
  if content == null { null } else { parse.counter(content.trim()) }
}

## Lists the entries of a directory.
export proc names(directory: Path) [fs] -> List[Str]? {
  guard let found = try { [entry.name for entry in fs.children(directory)?] } else { return null }
  found
}
