import type { TimeWindow } from "../../chart-data.ts";
import type { AppEvent } from "./application-events.ts";

/** What the reader has narrowed the events to; every absent part lets all events through. */
export interface EventFilter {
  readonly result: string | null;
  readonly operation: string | null;
  readonly failed: boolean;
  readonly brush: TimeWindow | null;
}

export const EVERY_EVENT: EventFilter = { result: null, operation: null, failed: false, brush: null };

export function isFiltered(filter: EventFilter): boolean {
  return filter.result !== null || filter.operation !== null || filter.failed || filter.brush !== null;
}

/** The events a filter keeps; `without` names parts to ignore, so a control can show the choices beside its own. */
export function filterEvents(events: readonly AppEvent[], filter: EventFilter, ...without: readonly (keyof EventFilter)[]): readonly AppEvent[] {
  const { result, operation, failed, brush } = without.reduce<EventFilter>((kept, part) => ({ ...kept, [part]: EVERY_EVENT[part] }), filter);
  return events.filter(event => (result === null || event.result === result) && (operation === null || event.operation === operation)
    && (!failed || event.failed) && (brush === null || (event.atMs >= brush.fromMs && event.atMs < brush.toMs)));
}
