##! Checkout metadata shared by the build helpers.

## The first version assignment of a Cargo manifest, as the shell extraction found it.
export pure cargo_version(text: Str) -> Str? {
  for line in text.lines() {
    if line.starts_with("version") {
      let found = rx"""version = "(.*)"$""".captures(line)
      if found.len() == 2 { return found[1] }
      return null
    }
  }
  null
}

## The Rust toolchain channel declared in rust-toolchain.toml.
export pure rust_channel(text: Str) -> Str? {
  for line in text.lines() {
    if line.starts_with("channel") {
      let found = rx"""channel = "(.*)"$""".captures(line)
      if found.len() == 2 { return found[1] }
      return null
    }
  }
  null
}
