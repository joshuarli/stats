##! Summary-history columns for pressure averages.
use psi_metrics

## Column names in the binary history schema order.
export pure names() -> List[Str] {
  ["psi", "psi.cpu", "psi.cpu.some10", "psi.cpu.some60", "psi.cpu.some300", "psi.cpu.full10", "psi.cpu.full60", "psi.cpu.full300", "psi.memory", "psi.memory.some10", "psi.memory.some60", "psi.memory.some300", "psi.memory.full10", "psi.memory.full60", "psi.memory.full300", "psi.io", "psi.io.some10", "psi.io.some60", "psi.io.some300", "psi.io.full10", "psi.io.full60", "psi.io.full300"]
}

pure resource(value: psi_metrics.Group?) -> List[Float?] {
  return [null, null, null, null, null, null, null] when value == null
  [1.0, value.some10 as Float, value.some60 as Float, value.some300 as Float,
   if value.full10 == null { null } else { value.full10 as Float },
   if value.full60 == null { null } else { value.full60 as Float },
   if value.full300 == null { null } else { value.full300 as Float }]
}

## Project a validated PSI value onto the ordered columns.
export pure point(value: psi_metrics.Psi?) -> List[Float?] {
  return [null] + resource(null) + resource(null) + resource(null) when value == null
  [1.0] + resource(value.cpu) + resource(value.memory) + resource(value.io)
}
