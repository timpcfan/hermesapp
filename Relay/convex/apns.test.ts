// @vitest-environment node
import { EventEmitter } from "node:events";
import http2 from "node:http2";
import { afterEach, expect, test, vi } from "vitest";
import { postToApns } from "./apns";

afterEach(() => vi.restoreAllMocks());

function fakeConnection(open: () => void, finish: (stream: EventEmitter) => void) {
  const client = Object.assign(new EventEmitter(), {
    setTimeout() {},
    request() {
      open();
      const stream = new EventEmitter();
      return Object.assign(stream, {
        setEncoding() {},
        setTimeout() {},
        end() { finish(stream); },
      });
    },
  });
  vi.spyOn(http2, "connect").mockReturnValue(client as unknown as http2.ClientHttp2Session);
}

test("a stream reset after sending the body never resubmits a push", async () => {
  let submissions = 0;
  fakeConnection(() => {}, (stream) => {
    submissions++;
    stream.emit("error", new Error("stream reset"));
  });
  await expect(postToApns("https://reset.invalid", {}, "{}")).rejects.toThrow("stream reset");
  expect(submissions).toBe(1);
});

test("can reconnect before opening a stream and returns a definite token rejection once", async () => {
  let attempts = 0;
  let submissions = 0;
  fakeConnection(() => {
    if (++attempts === 1) throw new Error("connection closed");
  }, (stream) => {
    submissions++;
    stream.emit("response", { ":status": 400 });
    stream.emit("data", '{"reason":"BadDeviceToken"}');
    stream.emit("end");
  });
  expect(await postToApns("https://closed.invalid", {}, "{}")).toEqual({ status: 400, reason: "BadDeviceToken" });
  expect(submissions).toBe(1);
});
