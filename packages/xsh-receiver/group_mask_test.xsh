use frame_error
use group_mask
use varint

test masks_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/group_mask_test/cases.json".read_text()?)?.require(List[List[Any]])?
  assert cases.len() == 3193
  for item in cases {
    let present_decimal = item[0].require(Str)?
    let unavailable_decimal = item[1].require(Str)?
    let data = bytes.from_ints(item[2].require(List[Int])?)?
    let expected_text = item[3].require(Str)?
    let message_text = item[4].require(Str)?
    let present = varint.U64(hi: item[5].require(Int)?, lo: item[6].require(Int)?)
    let unavailable = varint.U64(hi: item[7].require(Int)?, lo: item[8].require(Int)?)
    let read_present = varint.read(data, 0)?
    let read_unavailable = varint.read(data, read_present.offset)?
    assert read_unavailable.offset == data.len()
    assert read_present.value == present
    assert read_unavailable.value == unavailable
    assert varint.decimal(read_present.value) == present_decimal
    assert varint.decimal(read_unavailable.value) == unavailable_decimal
    assert varint.add(read_present.value, varint.U64(hi: 0, lo: 0))? == read_present.value
    match group_mask.decode(read_present.value, read_unavailable.value) {
      Ok(values) => {
        assert message_text == ""
        assert expected_text != ""
        assert json.encode(values)? == expected_text
        assert group_mask.valid(values) == !values.is_empty()
        assert json.decode(expected_text)?.require_exact(List[group_mask.Group])? == values
      }
      Err(frame_error.FrameError.InvalidFrame {message}) => {
        assert expected_text == ""
        assert message == message_text
      }
      Err(_) => fail "wrong error family"
    }
  }
}

test storage_canonical_order_and_exact_json [error] {
  let all: List[group_mask.Group] = [.Cpu, .Load, .Mem, .Uptime, .Disks, .Nets, .Psi, .Filesystems, .Gpu, .Power, .Services]
  let encoded = """["cpu","load","mem","uptime","disks","nets","psi","filesystems","gpu","power","services"]"""
  assert json.encode(all)? == encoded
  assert json.decode(encoded)?.require_exact(List[group_mask.Group])? == all
  assert group_mask.valid(all)
  assert !group_mask.valid([])
  assert !group_mask.valid([@all, .Cpu])
  let names = ["\"cpu\"", "\"load\"", "\"mem\"", "\"uptime\"", "\"disks\"", "\"nets\"", "\"psi\"", "\"filesystems\"", "\"gpu\"", "\"power\"", "\"services\""]
  for i in range(all.len()) {
    assert group_mask.valid([all[i]])
    assert json.encode(all[i])? == names[i]
    assert json.decode(names[i])?.require_exact(group_mask.Group)? == all[i]
    assert !group_mask.valid([all[i], all[i]])
    for j in range(i) { assert !group_mask.valid([all[i], all[j]]) }
  }
  for bad in ["\"CPU\"", "\"cpuCount\"", "\"block\"", "\"unknown\"", "null", "1", "{}"] {
    assert json.decode(bad)?.require_exact(group_mask.Group) is Err(_)
  }
}

test malformed_limbs_reject_as_reserved [error] {
  let zero = varint.U64(hi: 0, lo: 0)
  for invalid in [varint.U64(hi: -1, lo: 0), varint.U64(hi: 0, lo: -1), varint.U64(hi: 0, lo: 4294967296), varint.U64(hi: 4294967296, lo: 0)] {
    assert group_mask.decode(invalid, zero) is Err(frame_error.FrameError.InvalidFrame {..})
    assert group_mask.decode(zero, invalid) is Err(frame_error.FrameError.InvalidFrame {..})
  }
  assert group_mask.decode(zero, zero)? == []
}
