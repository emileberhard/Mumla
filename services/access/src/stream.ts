import { randomUUID } from "node:crypto";
import {
  AccessError,
  exactKeys,
  parseJSON,
  record,
  sampleRate,
} from "./protocol";

const providerVocabularyTerms = 10_000;
const providerTermLength = 50;
const pauseBytes = 1024 * 1024;
const resumeBytes = 256 * 1024;
const splitsAtPauseAfterMs = 240_000;
const splitsAnywhereAfterMs = 265_000;
const splitSearchBytes = 5 * sampleRate * 2;
const frameBytes = (sampleRate / 10) * 2;
const pauseLengthBytes = 3 * frameBytes;
const pauseEnergyRatio = 0.05;
export const keptAudioSeconds = 600;
export const keptAudioBudgetBytes = 128 * 1024 * 1024;

export type Speakers = "onRequest" | "diarize";

export class KeptAudioBudget {
  private used = 0;

  constructor(private readonly limitBytes: number) {}

  reserve(bytes: number) {
    if (this.used + bytes > this.limitBytes) return false;
    this.used += bytes;
    return true;
  }

  release(bytes: number) {
    this.used -= bytes;
  }
}

function meanEnergy(audio: Buffer) {
  let energy = 0;
  for (let offset = 0; offset < audio.length; offset += 2)
    energy += audio.readInt16LE(offset) ** 2;
  return energy / (audio.length / 2);
}

function frames(audio: Buffer) {
  return Array.from(
    { length: Math.ceil(audio.length / frameBytes) },
    (_, index) => audio.subarray(index * frameBytes, (index + 1) * frameBytes),
  );
}

function quietestSplit(audio: Buffer) {
  const energies = frames(audio).map(meanEnergy);
  const quietest = energies.lastIndexOf(Math.min(...energies));
  return Math.min((quietest + 1) * frameBytes, audio.length);
}

class SpeechPauses {
  private energy = 0;
  private bytes = 0;
  private quietBytes = 0;

  get isPaused() {
    return this.quietBytes >= pauseLengthBytes;
  }

  hear(audio: Buffer) {
    for (const frame of frames(audio)) {
      const energy = meanEnergy(frame);
      this.energy += energy * frame.length;
      this.bytes += frame.length;
      const quiet = energy <= (this.energy / this.bytes) * pauseEnergyRatio;
      this.quietBytes = quiet ? this.quietBytes + frame.length : 0;
    }
  }
}

export interface ProviderRequest {
  contentType: string;
  body: ReadableStream<Uint8Array>;
  isComplete: boolean;
}

export interface StreamSocket {
  pause(): void;
  resume(): void;
}

function strings(value: unknown) {
  if (!Array.isArray(value) || value.some((item) => typeof item !== "string"))
    throw new AccessError(400, "invalid_message");
  return (value as string[]).map((item) => item.trim()).filter(Boolean);
}

function speakers(value: unknown): Speakers | undefined {
  if (value === undefined || value === "onRequest" || value === "diarize")
    return value;
  throw new AccessError(400, "invalid_message");
}

type TranscriptStyle = "clean" | "verbatim";

function transcriptStyle(value: unknown): TranscriptStyle {
  if (value === undefined) return "clean";
  if (value === "clean" || value === "verbatim") return value;
  throw new AccessError(400, "invalid_message");
}

function definition(
  languages: unknown,
  vocabulary: unknown,
  style: TranscriptStyle,
  diarized: boolean,
) {
  const hints = strings(languages);
  const phrases = strings(vocabulary)
    .filter((phrase) => [...phrase].length <= providerTermLength)
    .slice(0, providerVocabularyTerms);
  const locale = hints.length === 1 ? hints[0] : undefined;
  if (locale !== undefined && !/^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/.test(locale))
    throw new AccessError(400, "unsupported_transcription");
  return JSON.stringify({
    enhancedMode: {
      enabled: true,
      model: "MAI-Transcribe-2.5",
      modelOptions: {
        transcribeStyle: style,
        timestamps: diarized ? "word" : "none",
      },
    },
    profanityFilterMode: "None",
    ...(diarized ? { diarization: { enabled: true } } : {}),
    ...(phrases.length ? { phraseList: { phrases } } : {}),
    ...(locale ? { locales: [locale] } : {}),
  });
}

export interface VoicePhrase {
  speaker: number;
  text: string;
  words: [number, number][];
}

function isCount(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

export function voicePhrases(
  result: Record<string, unknown>,
): VoicePhrase[] | undefined {
  if (!Array.isArray(result.phrases)) return undefined;
  const phrases: VoicePhrase[] = [];
  for (const item of result.phrases) {
    if (!item || typeof item !== "object") return undefined;
    const { speaker, text, words = [] } = item as Record<string, unknown>;
    if (!isCount(speaker) || typeof text !== "string" || !Array.isArray(words))
      return undefined;
    const spans: [number, number][] = [];
    for (const word of words) {
      if (!word || typeof word !== "object") return undefined;
      const { offsetMilliseconds, durationMilliseconds } = word as Record<
        string,
        unknown
      >;
      if (!isCount(offsetMilliseconds) || !isCount(durationMilliseconds))
        return undefined;
      spans.push([offsetMilliseconds, durationMilliseconds]);
    }
    phrases.push({ speaker, text, words: spans });
  }
  return phrases;
}

export function wavHeader(dataBytes = 0xffff_ffff) {
  const header = Buffer.alloc(44);
  header.write("RIFF");
  header.writeUInt32LE(
    dataBytes === 0xffff_ffff ? dataBytes : 36 + dataBytes,
    4,
  );
  header.write("WAVEfmt ", 8);
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(sampleRate * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36);
  header.writeUInt32LE(dataBytes, 40);
  return header;
}

export function multipart(definition: string, header: Buffer) {
  const boundary = randomUUID();
  const prefix = Buffer.concat([
    Buffer.from(
      `--${boundary}\r\nContent-Disposition: form-data; name="definition"\r\n\r\n${definition}\r\n--${boundary}\r\nContent-Disposition: form-data; name="audio"; filename="recording.wav"\r\nContent-Type: audio/wav\r\n\r\n`,
    ),
    header,
  ]);
  return {
    prefix,
    suffix: Buffer.from(`\r\n--${boundary}--\r\n`),
    contentType: `multipart/form-data; boundary=${boundary}`,
  };
}

export class StreamUpload {
  private readonly abort = new AbortController();
  private readonly stopped: AbortSignal;
  private readonly queue: Buffer[] = [];
  private queuedBytes = 0;
  private receivedBytes = 0;
  private audioBytes = 0;
  private definition: string | undefined;
  private diarizedDefinition: string | undefined;
  private finished = false;
  private paused = false;
  private wake: (() => void) | undefined;
  private readonly progressTimer: ReturnType<typeof setInterval>;
  private readonly headerTimer: ReturnType<typeof setTimeout>;
  private waitingSince: number | undefined = performance.now();
  private clientWaitMs = 0;
  private clientWaitInterrupted = false;
  private validationError: AccessError | undefined;
  private handedOff = false;
  private readonly pauses = new SpeechPauses();
  private finishedAt: number | undefined;
  private mode: Speakers | undefined;
  private kept: Buffer[] | undefined;
  private keptBytes = 0;
  private readonly voices = Promise.withResolvers<void>();
  private voicesWanted = false;

  constructor(
    private readonly socket: StreamSocket,
    private readonly limitSamples: number,
    signal: AbortSignal,
    private readonly budget: KeptAudioBudget,
  ) {
    this.headerTimer = setTimeout(() => {
      if (!this.definition || this.receivedBytes < 2)
        this.fail(new AccessError(408, "upload_header_timeout"));
    }, 3000);
    this.headerTimer.unref();
    this.progressTimer = setInterval(() => {
      if (
        this.waitingSince !== undefined &&
        this.receivedBytes / 2 <
          (((this.clientWaitMs + performance.now() - this.waitingSince) / 1000 -
            10) *
            sampleRate) /
            2
      )
        this.fail(new AccessError(408, "upload_too_slow"));
    }, 1000);
    this.progressTimer.unref();
    const combined = AbortSignal.any([signal, this.abort.signal]);
    const stop = () => {
      this.clientWaitInterrupted ||= this.waitingSince !== undefined;
      this.signalInput();
    };
    combined.addEventListener("abort", stop, { once: true });
    if (combined.aborted) stop();
    this.stopped = combined;
  }

  get samples() {
    return Math.floor(this.audioBytes / 2);
  }
  get failure() {
    return this.validationError;
  }
  get bodyHandedOff() {
    return this.handedOff;
  }
  get interruptedWhileWaitingForClient() {
    return this.clientWaitInterrupted;
  }
  get audioEndedAt() {
    return this.finishedAt;
  }
  get speakers() {
    return this.mode;
  }
  get diarized() {
    return this.mode === "diarize";
  }
  get voicesRequest() {
    return this.voices.promise;
  }
  get keptAudio() {
    return this.kept;
  }

  get voicesDefinition() {
    return this.diarizedDefinition;
  }

  receive(message: string | Buffer) {
    try {
      if (typeof message !== "string") {
        if (!this.stopped.aborted) this.append(message);
        return;
      }
      const value = record(parseJSON(message));
      if (value.type === "voices") this.requestVoices(value);
      else if (!this.stopped.aborted) this.control(value);
    } catch (error) {
      if (this.stopped.aborted) return;
      this.fail(
        error instanceof AccessError
          ? error
          : new AccessError(400, "invalid_message"),
      );
    }
  }

  private requestVoices(value: Record<string, unknown>) {
    exactKeys(value, ["type"]);
    if (this.mode !== "onRequest" || !this.finished || this.voicesWanted)
      throw new AccessError(400, "invalid_message");
    this.voicesWanted = true;
    this.voices.resolve();
  }

  private control(value: Record<string, unknown>) {
    if (value.type === "start" && this.definition === undefined) {
      exactKeys(value, [
        "type",
        "languages",
        "vocabulary",
        "speakers",
        "style",
      ]);
      const style = transcriptStyle(value.style);
      this.mode = speakers(value.speakers);
      this.definition = definition(
        value.languages,
        value.vocabulary,
        style,
        this.diarized,
      );
      if (this.mode === "onRequest") {
        this.diarizedDefinition = definition(
          value.languages,
          value.vocabulary,
          style,
          true,
        );
        this.kept = [];
      }
    } else if (
      value.type === "finish" &&
      this.definition !== undefined &&
      !this.finished
    ) {
      exactKeys(value, ["type"]);
      this.finished = true;
      this.finishedAt = performance.now();
    } else throw new AccessError(400, "invalid_message");
    this.signalInput();
  }

  private append(audio: Buffer) {
    if (
      this.definition === undefined ||
      this.finished ||
      audio.length === 0 ||
      audio.length % 2 !== 0
    )
      throw new AccessError(400, "invalid_audio");
    this.receivedBytes += audio.length;
    if (this.receivedBytes > this.limitSamples * 2)
      throw new AccessError(413, "audio_limit_exceeded");
    const copy = Buffer.from(audio);
    this.queue.push(copy);
    this.queuedBytes += audio.length;
    if (this.kept) this.keep(copy);
    if (this.queuedBytes >= pauseBytes && !this.paused) {
      this.paused = true;
      this.socket.pause();
    }
    this.signalInput();
  }

  private keep(audio: Buffer) {
    if (
      this.keptBytes + audio.length > keptAudioSeconds * sampleRate * 2 ||
      !this.budget.reserve(audio.length)
    )
      return this.releaseKeptAudio();
    this.kept?.push(audio);
    this.keptBytes += audio.length;
  }

  releaseKeptAudio() {
    this.budget.release(this.keptBytes);
    this.keptBytes = 0;
    this.kept = undefined;
  }

  private fail(error: AccessError) {
    this.validationError ??= error;
    this.abort.abort(error);
  }

  private signalInput() {
    const wake = this.wake;
    this.wake = undefined;
    wake?.();
  }

  private async waitForClient(ready: () => boolean) {
    this.waitingSince ??= performance.now();
    try {
      while (!ready()) {
        if (this.stopped.aborted)
          throw this.validationError ?? new Error("input_stopped");
        await new Promise<void>((resolve) => {
          this.wake = resolve;
        });
      }
      if (this.stopped.aborted)
        throw this.validationError ?? new Error("input_stopped");
    } finally {
      this.clientWaitMs += performance.now() - this.waitingSince;
      this.waitingSince = undefined;
    }
  }

  private take() {
    const chunk = this.queue.shift();
    if (!chunk) return undefined;
    this.queuedBytes -= chunk.length;
    if (this.paused && this.queuedBytes <= resumeBytes) {
      this.paused = false;
      this.socket.resume();
    }
    return chunk;
  }

  get signal() {
    return this.abort.signal;
  }

  async *requests(onDispatch: () => void): AsyncGenerator<ProviderRequest> {
    await this.waitForClient(
      () =>
        this.definition !== undefined &&
        (this.queue.length > 0 || this.finished),
    );
    if (this.queue.length === 0) throw new AccessError(400, "invalid_audio");
    clearTimeout(this.headerTimer);
    while (this.queue.length > 0) {
      const ended = Promise.withResolvers<void>();
      yield this.request(onDispatch, ended.resolve);
      await ended.promise;
      await this.waitForClient(() => this.queue.length > 0 || this.finished);
    }
    clearInterval(this.progressTimer);
  }

  private splitsRequest(ageMs: number) {
    return (
      !this.diarized && ageMs >= splitsAtPauseAfterMs && this.pauses.isPaused
    );
  }

  private async takeToQuietestSplit() {
    const held: Buffer[] = [];
    let heldBytes = 0;
    while (heldBytes < splitSearchBytes) {
      const chunk = this.take();
      if (chunk) {
        held.push(chunk);
        heldBytes += chunk.length;
        continue;
      }
      if (this.finished) return Buffer.concat(held);
      await this.waitForClient(() => this.queue.length > 0 || this.finished);
    }
    const audio = Buffer.concat(held);
    const split = quietestSplit(audio);
    if (split < audio.length) {
      this.queue.unshift(audio.subarray(split));
      this.queuedBytes += audio.length - split;
    }
    return audio.subarray(0, split);
  }

  private request(onDispatch: () => void, onEnd: () => void): ProviderRequest {
    if (!this.definition) throw new AccessError(400, "invalid_audio");
    const { prefix, suffix, contentType } = multipart(
      this.definition,
      wavHeader(),
    );
    const self = this;
    async function* body() {
      if (!self.handedOff) onDispatch();
      self.handedOff = true;
      const startedAt = performance.now();
      yield prefix;
      while (!self.splitsRequest(performance.now() - startedAt)) {
        if (
          !self.diarized &&
          performance.now() - startedAt >= splitsAnywhereAfterMs
        ) {
          const last = await self.takeToQuietestSplit();
          self.audioBytes += last.length;
          if (last.length > 0) yield last;
          break;
        }
        const chunk = self.take();
        if (chunk) {
          self.audioBytes += chunk.length;
          self.pauses.hear(chunk);
          yield chunk;
          continue;
        }
        if (self.finished) break;
        await self.waitForClient(() => self.queue.length > 0 || self.finished);
      }
      request.isComplete = true;
      yield suffix;
      onEnd();
    }
    const outgoing = body();
    const request: ProviderRequest = {
      contentType,
      isComplete: false,
      body: new ReadableStream<Uint8Array>(
        {
          async pull(controller) {
            try {
              const next = await outgoing.next();
              if (next.done) controller.close();
              else controller.enqueue(next.value);
            } catch (error) {
              controller.error(error);
            }
          },
          cancel() {
            self.abort.abort();
          },
        },
        { highWaterMark: 0 },
      ),
    };
    return request;
  }

  async close() {
    clearTimeout(this.headerTimer);
    clearInterval(this.progressTimer);
    this.abort.abort();
    this.queue.length = 0;
    this.queuedBytes = 0;
    if (this.paused) {
      this.paused = false;
      this.socket.resume();
    }
  }
}
