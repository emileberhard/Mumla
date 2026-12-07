const BunWebSocket = WebSocket as unknown as new (
  url: string | URL,
  options: Bun.WebSocketOptions,
) => WebSocket;

export function pcm(samples: number) {
  return Buffer.alloc(samples * 2, 1);
}

export function streamDictation(
  origin: string,
  token: string,
  frames: (string | Buffer<ArrayBuffer>)[],
) {
  const socket = new BunWebSocket(
    new URL("/v1/dictations/stream", origin.replace("http", "ws")),
    { headers: { Authorization: `Bearer ${token}` } },
  );
  const messages: unknown[] = [];
  const closed = new Promise<unknown[]>((resolve) => {
    socket.addEventListener("message", (event) =>
      messages.push(JSON.parse(String(event.data))),
    );
    socket.addEventListener("close", () => resolve(messages));
  });
  socket.addEventListener("open", () => {
    for (const frame of frames) socket.send(frame);
  });
  return { socket, closed };
}

export const start = JSON.stringify({
  type: "start",
  languages: [],
  vocabulary: [],
});
export const finish = JSON.stringify({ type: "finish" });
