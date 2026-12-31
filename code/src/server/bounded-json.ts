export type BoundedJson = { body: unknown } | { error: "invalid" | "too_large" };

const MAX_DEPTH = 128;

function isSupportedJson(raw: string): boolean {
  let depth = 0;
  for (const [token] of raw.matchAll(/"(?:[^"\\]|\\.)*"|[[\]{}]/gsu)) {
    if (token.startsWith('"')) {
      if (token.includes("\\u") && !(JSON.parse(token) as string).isWellFormed()) return false;
    } else if (token === "[" || token === "{") {
      if (++depth > MAX_DEPTH) return false;
    } else {
      depth--;
    }
  }
  return true;
}

export async function readBoundedJson(request: Request, maxBytes: number): Promise<BoundedJson> {
  const contentLength = request.headers.get("content-length");
  if (contentLength && /^\d+$/.test(contentLength) && Number(contentLength) > maxBytes) {
    return { error: "too_large" };
  }
  const stream = request.body;
  if (!stream) return { error: "invalid" };
  const reader = stream.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  const buffer = new Uint8Array(maxBytes);
  let bytes = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (bytes + value.byteLength > maxBytes) {
        void reader.cancel().catch(() => {});
        return { error: "too_large" };
      }
      buffer.set(value, bytes);
      bytes += value.byteLength;
    }
    const raw = decoder.decode(buffer.subarray(0, bytes));
    const body: unknown = JSON.parse(raw);
    return isSupportedJson(raw) ? { body } : { error: "invalid" };
  } catch {
    void reader.cancel().catch(() => {});
    return { error: "invalid" };
  } finally {
    reader.releaseLock();
  }
}
