const words = [
  "alpha",
  "bravo",
  "cedar",
  "delta",
  "ember",
  "falcon",
  "garnet",
  "harbor",
  "island",
  "juniper",
];
const wordSeconds = 0.4;
const toneSeconds = 0.36;
const frequency = (word: number) => 500 + 300 * word;

export const spoken = words;

export function speech(phrase = spoken) {
  const sampleRate = 48_000;
  const frequencies = phrase.map((word) => frequency(words.indexOf(word)));
  const perWord = Math.round(wordSeconds * sampleRate);
  const samples = new Int16Array(perWord * phrase.length);
  for (let index = 0; index < samples.length; index++) {
    const offset = index % perWord;
    if (offset >= toneSeconds * sampleRate) continue;
    const word = Math.floor(index / perWord);
    samples[index] =
      12_000 * Math.sin((2 * Math.PI * frequencies[word] * offset) / sampleRate);
  }
  const pcm = Buffer.from(samples.buffer);
  const header = Buffer.alloc(44);
  header.write("RIFF");
  header.writeUInt32LE(36 + pcm.length, 4);
  header.write("WAVEfmt ", 8);
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(sampleRate * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36);
  header.writeUInt32LE(pcm.length, 40);
  return Buffer.concat([header, pcm]);
}

function power(frame: Int16Array, hertz: number, sampleRate: number) {
  const turn = 2 * Math.cos((2 * Math.PI * hertz) / sampleRate);
  let previous = 0;
  let last = 0;
  for (const sample of frame) {
    const next = sample + turn * last - previous;
    previous = last;
    last = next;
  }
  return (
    (last * last + previous * previous - turn * last * previous) /
    frame.length ** 2
  );
}

export function transcribe(pcm: Buffer, sampleRate = 16_000) {
  const samples = new Int16Array(
    Uint8Array.from(pcm).buffer,
    0,
    pcm.length >> 1,
  );
  const size = sampleRate / 50;
  const heard: string[] = [];
  let run = { word: -1, frames: 0 };
  for (let start = 0; start + size <= samples.length; start += size) {
    const frame = samples.subarray(start, start + size);
    const powers = words.map((_, word) =>
      power(frame, frequency(word), sampleRate),
    );
    const loudest = Math.max(...powers);
    const word = loudest > 1_000_000 ? powers.indexOf(loudest) : -1;
    run = { word, frames: word === run.word ? run.frames + 1 : 1 };
    const name = words[word];
    if (name && run.frames === 4) heard.push(name);
  }
  return heard;
}
