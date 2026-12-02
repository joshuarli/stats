import type { Sample } from "./protocol.ts";

export const HOST_BYTE_FIELDS = ["diskReadBytes", "diskWriteBytes", "netRxBytes", "netTxBytes"] as const;
type ByteField = (typeof HOST_BYTE_FIELDS)[number];
export type ByteTotals = Readonly<Partial<Record<ByteField, string>>>;

export interface HostVolume {
  readonly window: ByteTotals;
  readonly boundaryLimited: boolean;
  readonly sinceBoot: ByteTotals;
  readonly uptimeMs?: string;
}

export class VolumeSum {
  private readSectors: bigint | undefined;
  private writeSectors: bigint | undefined;
  private rxBytes: bigint | undefined;
  private txBytes: bigint | undefined;

  disk({ readSectors, writeSectors }: { readonly readSectors?: string; readonly writeSectors?: string }): void {
    if (readSectors !== undefined) this.readSectors = (this.readSectors ?? 0n) + BigInt(readSectors);
    if (writeSectors !== undefined) this.writeSectors = (this.writeSectors ?? 0n) + BigInt(writeSectors);
  }

  net({ rxBytes, txBytes }: { readonly rxBytes?: string; readonly txBytes?: string }): void {
    if (rxBytes !== undefined) this.rxBytes = (this.rxBytes ?? 0n) + BigInt(rxBytes);
    if (txBytes !== undefined) this.txBytes = (this.txBytes ?? 0n) + BigInt(txBytes);
  }

  bytes(): ByteTotals {
    const { readSectors, writeSectors, rxBytes, txBytes } = this;
    return {
      ...(readSectors === undefined ? {} : { diskReadBytes: (readSectors * 512n).toString() }),
      ...(writeSectors === undefined ? {} : { diskWriteBytes: (writeSectors * 512n).toString() }),
      ...(rxBytes === undefined ? {} : { netRxBytes: rxBytes.toString() }),
      ...(txBytes === undefined ? {} : { netTxBytes: txBytes.toString() })
    };
  }
}

export function sinceBootVolume(sample: Sample | undefined): Pick<HostVolume, "sinceBoot" | "uptimeMs"> {
  const totals = new VolumeSum();
  for (const disk of sample?.disks ?? []) totals.disk(disk);
  for (const net of sample?.nets ?? []) totals.net(net);
  const uptimeMs = sample?.uptimeMs;
  return { sinceBoot: totals.bytes(), ...(uptimeMs === undefined ? {} : { uptimeMs }) };
}
