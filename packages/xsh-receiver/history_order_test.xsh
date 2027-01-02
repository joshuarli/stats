use history_order

test printable_ascii_matches_node_raw_and_rollup_device_order [fs, error] {
  let ascii = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
  let inputs: List[Str] = collect {
    yield ""
    for i in range(ascii.count_chars()) {
      let first = ascii[i..i + 1]
      yield first
      for j in range(ascii.count_chars()) { yield first + ascii[j..j + 1] }
    }
    for first in ["a", "A", "b", "B", "0", "1", "-", "_", ":", ".", "/", " "] {
      for second in ["a", "A", "b", "B", "0", "1", "-", "_", ":", ".", "/", " "] {
        for third in ["a", "A", "b", "B", "0", "1", "-", "_", ":", ".", "/", " "] { yield first + second + third }
      }
    }
    for value in ["8:1", "8:10", "8:2", "eth0", "eth0.10", "eth0_1", "eth0@x", "nvme0n1", "/", "/mnt/data", "/mnt/Data", "/mnt/data-2", "/mnt/data_2"] { yield value }
    var state = 17
    for _ in range(1024) {
      state = (state * 1103515245 + 12345) % 2147483648
      let length = state % 24 + 1
      var value = ""
      for _ in range(length) {
        state = (state * 1103515245 + 12345) % 2147483648
        let index = state % ascii.count_chars()
        value += ascii[index..index + 1]
      }
      yield value
    }
  }
  let names = inputs |> unique-by .
  let expected = json.decode(p"packages/xsh-receiver/fixtures/node/history_order_test/expected.json".read_text()?)?.require(List[Str])?
  assert history_order.ids(names)? == expected
}

test unsupported_relative_order_is_not_guessed {
  assert history_order.ids([])? == []
  assert history_order.ids(["b", "A", "a", "a"])? == ["a", "a", "A", "b"]
  assert history_order.ids(["é", "é"])? == ["é", "é"]
  assert history_order.ids(["\n", "\n"])? == ["\n", "\n"]
  assert history_order.ids(["é", "e"]) is Err(history_order.HistoryOrderError.Unsupported {..})
  assert history_order.ids(["é", "è"]) is Err(history_order.HistoryOrderError.Unsupported {..})
  assert history_order.ids(["a\n", "a"]) is Err(history_order.HistoryOrderError.Unsupported {..})
}
