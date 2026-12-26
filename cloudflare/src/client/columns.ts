import { isPresent, type ColumnView, type TableView } from "../binary/columns.ts";

export type Times = readonly number[];
export type Cells = readonly (number | null)[];

export interface Track {
  readonly times: Times;
  readonly values: Cells;
}

const axes = new WeakMap<Float64Array, Times>();

function numbers(column: ColumnView, rows: number): Cells {
  if (column.type === "u64") throw new Error("history columns are never u64");
  return Array.from({ length: rows }, (_, row) => (isPresent(column, row) ? column.values[row]! : null));
}

export function hostAxis(view: TableView): Times {
  const column = view.columns.find(candidate => candidate.name === "atMs");
  if (column === undefined) return [];
  if (column.type !== "f64") throw new Error("the time axis is not f64");
  let times = axes.get(column.values);
  if (times === undefined) {
    times = Array.from(column.values);
    axes.set(column.values, times);
  }
  return times;
}

export function gridAxis(rows: number, fromMs: number, stepMs: number): Times {
  return Array.from({ length: rows }, (_, row) => fromMs + row * stepMs);
}

/** A table of named numeric columns that share one time axis. Absent cells are null, never zero. */
export class Table<Field extends string> {
  readonly rows: number;
  readonly times: Times;
  private readonly columns: ReadonlyMap<string, ColumnView>;
  private readonly cache: Map<string, Cells>;
  private none: Cells | undefined;

  constructor(rows: number, times: Times, columns: ReadonlyMap<string, ColumnView>, cache: Map<string, Cells>) {
    this.rows = rows;
    this.times = times;
    this.columns = columns;
    this.cache = cache;
  }

  static from<Field extends string>(view: TableView, times: Times): Table<Field> {
    return new Table<Field>(view.rows, times, new Map(view.columns.map(column => [column.name, column])), new Map());
  }

  /** Copy just the retained interval and the new cells. Never chain references to old frames. */
  advance(fromMs: number, tail?: Table<Field>): Table<Field> {
    const offset = this.times.findIndex(time => time >= fromMs);
    if (offset < 0) return tail ?? new Table(0, [], new Map(), new Map());
    if (offset === 0 && !tail?.rows) return this;
    const times = this.times.slice(offset).concat(tail?.times ?? []);
    const columns = new Map<string, ColumnView>();
    for (const name of new Set([...this.names(), ...tail?.names() ?? []])) {
      const before = this.columns.get(name);
      const after = tail?.columns.get(name);
      const type = before?.type ?? after?.type;
      if (type !== "f64" && type !== "u8") throw new Error("invalid history column");
      const values = type === "f64" ? new Float64Array(times.length) : new Uint8Array(times.length);
      const validity = new Uint8Array(Math.ceil(times.length / 8));
      let count = 0;
      for (let i = 0; i < times.length; i++) {
        const old = i + offset < this.rows;
        const source = old ? before : after;
        const at = i + offset - (old ? 0 : this.rows);
        if (source === undefined || !isPresent(source, at)) continue;
        if (source.type !== type) throw new Error("history column changed type");
        values[i] = source.values[at]!;
        validity[i >> 3]! |= 1 << (i & 7);
        count++;
      }
      if (count === 0) continue;
      const mask = count === times.length ? null : validity;
      columns.set(name, values instanceof Float64Array ? { name, type: "f64", values, validity: mask }
        : { name, type: "u8", values, validity: mask });
    }
    return new Table(times.length, times, columns, new Map());
  }

  get storageBytes(): number {
    let bytes = this.times.length * 8;
    for (const column of this.columns.values()) bytes += column.values.byteLength + (column.validity?.byteLength ?? 0);
    return bytes;
  }

  has(field: Field): boolean {
    const column = this.columns.get(field);
    return column !== undefined && (column.validity === null ? this.rows > 0 : column.validity.some(byte => byte !== 0));
  }

  names(): string[] {
    return [...this.columns.keys()];
  }

  cells(field: Field): Cells {
    const known = this.cache.get(field);
    if (known !== undefined) return known;
    const column = this.columns.get(field);
    if (column === undefined) return (this.none ??= Array.from({ length: this.rows }, (): number | null => null));
    const made = numbers(column, this.rows);
    this.cache.set(field, made);
    return made;
  }

  at(field: Field, row: number): number | undefined {
    return this.cells(field)[row] ?? undefined;
  }

  track(field: Field): Track {
    return { times: this.times, values: this.cells(field) };
  }

  derived(key: string, make: (table: this) => Cells): Cells {
    const name = `derived:${key}`;
    const known = this.cache.get(name);
    if (known !== undefined) return known;
    const made = make(this);
    this.cache.set(name, made);
    return made;
  }
}
