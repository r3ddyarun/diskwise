// Shared response helpers. Nothing here reads request headers.

const BASE_HEADERS = { "Cache-Control": "no-store" } as const;

export function empty(status: number, extra: Record<string, string> = {}): Response {
  return new Response(null, { status, headers: { ...BASE_HEADERS, ...extra } });
}

export function json(status: number, body: unknown, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...BASE_HEADERS, "Content-Type": "application/json", ...extra },
  });
}

export function error(status: number, message: string, extra: Record<string, string> = {}): Response {
  return json(status, { error: message }, extra);
}

/**
 * Reads the body as UTF-8, giving up as soon as it passes `limit` bytes.
 * Returns "too_large" or "bad_encoding" instead of throwing. Content-Length is
 * deliberately not consulted: the stream itself is the source of truth.
 */
export async function readCappedText(
  request: Request,
  limit: number,
): Promise<string | "too_large" | "bad_encoding"> {
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > limit) {
      await reader.cancel().catch(() => {});
      return "too_large";
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    bytes.set(c, offset);
    offset += c.byteLength;
  }
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return "bad_encoding";
  }
}
