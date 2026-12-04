const UTF8 = new TextDecoder("utf-8", { fatal: true });
const HEADER_UTF8 = new TextDecoder("utf-8", { fatal: true });

function readBlob(
  expectedOid: string,
  output: Uint8Array,
  offset: number,
): { blob: string; next: number } {
  const headerEnd = output.indexOf(10, offset);
  if (headerEnd < 0) throw new Error("git cat-file returned a truncated header");
  let header: string;
  try {
    header = HEADER_UTF8.decode(output.subarray(offset, headerEnd));
  } catch {
    throw new Error("git cat-file returned a malformed header");
  }
  const match = /^([0-9a-f]{40}|[0-9a-f]{64}) blob (0|[1-9][0-9]*)$/.exec(header);
  if (match === null || match[1] !== expectedOid)
    throw new Error("git cat-file returned an unexpected staged object");
  const size = Number(match[2]);
  if (!Number.isSafeInteger(size)) throw new Error("git cat-file returned an invalid blob size");
  const start = headerEnd + 1;
  const end = start + size;
  if (end >= output.length || output[end] !== 10)
    throw new Error("git cat-file returned a truncated blob");
  let blob: string;
  try {
    blob = UTF8.decode(output.subarray(start, end));
  } catch {
    throw new Error("git cat-file returned a non-UTF-8 note blob");
  }
  return { blob, next: end + 1 };
}

export function readCatFileBatch(oids: string[], output: Uint8Array): string[] {
  const blobs: string[] = [];
  let offset = 0;
  for (const oid of oids) {
    const blob = readBlob(oid, output, offset);
    blobs.push(blob.blob);
    offset = blob.next;
  }
  if (offset !== output.length) throw new Error("git cat-file returned trailing batch data");
  return blobs;
}
