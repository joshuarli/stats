use project

test version_extraction_matches_first_version_line {
  assert (project.cargo_version("[package]\nversion = \"1.2.3\"\nversion = \"9.9.9\"\n") ?? "") == "1.2.3"
  assert project.cargo_version("[package]\nname = \"x\"\n") == null
  assert (project.cargo_version("rust-version = \"1.89\"\nversion = \"0.2.0\"\n") ?? "") == "0.2.0"
}