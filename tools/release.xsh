##! Checksum manifests for release assets.

## Add a release's published checksum lines to the new ones. A new digest replaces the published one for the same name.
export pure merge(published: Str, current: Map[Str]) -> Str {
  var digests: Map[Str] = {}
  for line in published.lines() {
    let fields = line.fields()
    if fields.len() == 2 { digests[fields[1]] = fields[0] }
  }
  for {key, value} in current { digests[key] = value }
  var text = ""
  for {key, value} in digests { text += f"{value}  {key}\n" }
  text
}
