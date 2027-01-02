use block_metrics

type ExpectedPoint = {count: Str, totalUs: Str, minUs: Str, maxUs: Str, p50Us: Str, p95Us: Str, p99Us: Str}
type Case = {input: Str, valid: Bool, canonical: Str?, point: ExpectedPoint?}

test node_histograms_and_boundaries [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/block_metrics_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 30
  for item in cases {
    let parsed = json.decode(item.input)?.require_exact(block_metrics.Block)
    match parsed {
      Err(_) => assert !item.valid
      Ok(block) => {
        assert block_metrics.valid(block)? == item.valid
        if item.valid {
          assert block_metrics.encode(block)? == item.canonical
          let actual = block_metrics.point(42, block)?
          if item.point == null {
            assert actual == null
          } else {
            assert actual != null
            assert actual.atMs == 42
            assert actual.count == item.point.count as Float
            assert actual.totalUs == item.point.totalUs as Float
            assert actual.minUs == item.point.minUs as Float
            assert actual.maxUs == item.point.maxUs as Float
            assert actual.p50Us == item.point.p50Us as Float
            assert actual.p95Us == item.point.p95Us as Float
            assert actual.p99Us == item.point.p99Us as Float
          }
        } else {
          assert block_metrics.encode(block) is Err(_)
          assert block_metrics.point(42, block) is Err(_)
        }
      }
    }
  }
  assert block_metrics.point(42, null)? == null
}
