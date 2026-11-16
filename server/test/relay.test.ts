import { expect, test } from "bun:test";
import { access, type Subscription } from "../src/plans.ts";
import { Refusal, UPSTREAMS, checkGeminiText, checkSarvamTranslate, openLive, parseFrame, pcmMs, type LiveRules, type Route } from "../src/relay.ts";

/** Base64 of `ms` milliseconds of silent 16-bit mono PCM. */
const pcm = (ms: number, rate: number) => Buffer.alloc((rate * ms * 2) / 1000).toString("base64");

function rules(route: Route, pathAndQuery: string): LiveRules | Refusal {
  const url = new URL(`http://relay${pathAndQuery}`);
  return openLive(route, url.pathname.replace(`/v1/live/${route}`, ""), url, "REAL-KEY", UPSTREAMS);
}

function open(route: Route, pathAndQuery: string): LiveRules {
  const result = rules(route, pathAndQuery);
  if (result instanceof Refusal) throw new Error(result.message);
  return result;
}

const code = (result: number | Refusal | LiveRules | null) => (result instanceof Refusal ? result.code : result);

// The messages below are the ones the Doot core sends (core/lib/src/gemini.rs, sarvam.rs, openai.rs).
const GEMINI_SETUP = {
  model: "models/gemini-3.5-live-translate-preview",
  inputAudioTranscription: {},
  outputAudioTranscription: {},
  sessionResumption: {},
  contextWindowCompression: { slidingWindow: {} },
  realtimeInputConfig: { automaticActivityDetection: { disabled: false } },
  generationConfig: { responseModalities: ["AUDIO"], translationConfig: { targetLanguageCode: "en", echoTargetLanguage: true } },
  systemInstruction: { parts: [{ text: "El Clásico" }] },
};
const geminiAudio = (ms: number, mimeType = "audio/pcm;rate=16000") => ({ realtimeInput: { audio: { data: pcm(ms, 16_000), mimeType } } });
const SARVAM = "/v1/live/sarvam?language_code=hi-IN&model=saaras%3Av4&mode=transcribe&stream_type=balanced&endpointing=vad&encoding=linear16&sample_rate=16000&prompt=IPL";

test("pcmMs counts 16-bit samples from the base64 length, with any padding", () => {
  expect(pcmMs(pcm(100, 16_000), 16_000)).toBe(100);
  expect(pcmMs(pcm(100, 24_000), 24_000)).toBe(100);
  expect(pcmMs(Buffer.alloc(4).toString("base64"), 16_000)).toBe(0.125); // "AAAAAA==": 4 bytes, 2 samples
  expect(pcmMs("", 16_000)).toBe(0);
});

test("pcmMs refuses base64 that a lenient decoder could read as more bytes", () => {
  for (const loose of ["AAA==", "AAAA=", "AA", "AAAA AAAA", "AAAA\nAAAA", "AA-_", "AAAA===="]) expect(pcmMs(loose, 16_000)).toBeNull();
  const live = open("sarvam", SARVAM);
  expect(code(live.check({ event: "audio_input", audio: "AAA==" }))).toBe("bad_request");
});

test("a frame is one JSON object; a repeated key keeps one value, which is the value that is forwarded", () => {
  expect(parseFrame("not json")).toBeNull();
  expect(parseFrame("[1]")).toBeNull();
  expect(parseFrame('"text"')).toBeNull();
  expect(JSON.stringify(parseFrame('{"event":"audio_input","audio":"AAAAAAAA","audio":"AAAA"}'))).toBe('{"event":"audio_input","audio":"AAAA"}');
});

test("Gemini: the core's messages pass and only audio is counted", () => {
  const live = open("gemini", "/v1/live/gemini");
  expect(live.url).toBe(`${UPSTREAMS.geminiLive}?key=REAL-KEY`);
  expect(live.check({ setup: GEMINI_SETUP })).toBe(0);
  expect(live.check(geminiAudio(100))).toBe(100);
  for (const mark of [{ activityStart: {} }, { activityEnd: {} }, { audioStreamEnd: true }]) expect(live.check({ realtimeInput: mark })).toBe(0);
});

test("Gemini: other models, tools, text turns, and other audio rates are refused", () => {
  const first = (setup: object) => code(open("gemini", "/v1/live/gemini").check({ setup }));
  expect(first({ ...GEMINI_SETUP, model: "models/gemini-3.5-pro" })).toBe("model_not_allowed");
  expect(first({ ...GEMINI_SETUP, tools: [{ googleSearch: {} }] })).toBe("bad_request");
  expect(code(open("gemini", "/v1/live/gemini").check(geminiAudio(100)))).toBe("bad_request"); // audio before setup

  const live = open("gemini", "/v1/live/gemini");
  live.check({ setup: GEMINI_SETUP });
  expect(code(live.check({ clientContent: { turns: [{ role: "user", parts: [{ text: "hi" }] }] } }))).toBe("bad_request");
  expect(code(live.check({ realtimeInput: { text: "hi" } }))).toBe("bad_request");
  expect(code(live.check(geminiAudio(100, "audio/pcm;rate=8000")))).toBe("bad_request"); // would be billed as half
  expect(code(live.check({ realtimeInput: { audio: { data: pcm(100, 16_000), mimeType: "audio/pcm;rate=16000", rate: 8000 } } }))).toBe("bad_request");
  expect(code(rules("gemini", "/v1/live/gemini?key=x"))).toBe("bad_request");
});

test("Sarvam: the URL keeps its query and gets the key; audio is counted", () => {
  const live = open("sarvam", SARVAM);
  expect(live.url).toBe(`${UPSTREAMS.sarvamLive}${SARVAM.slice("/v1/live/sarvam".length)}`);
  expect(live.headers).toEqual({ "api-subscription-key": "REAL-KEY" });
  expect(live.check({ event: "audio_input", audio: pcm(250, 16_000) })).toBe(250);
  for (const event of [{ event: "ping" }, { event: "end" }, { event: "config.update", prompt: "IPL final" }]) expect(live.check(event)).toBe(0);
});

test("Sarvam: a wrong model, another rate, a repeated setting, and other events are refused", () => {
  expect(code(rules("sarvam", SARVAM.replace("saaras%3Av4", "saaras%3Av9")))).toBe("model_not_allowed");
  expect(code(rules("sarvam", SARVAM.replace("sample_rate=16000", "sample_rate=8000")))).toBe("bad_request");
  expect(code(rules("sarvam", `${SARVAM}&sample_rate=8000`))).toBe("bad_request"); // which one would Sarvam use?
  expect(code(rules("sarvam", `${SARVAM}&model=other`))).toBe("model_not_allowed");
  const live = open("sarvam", SARVAM);
  expect(code(live.check({ event: "audio_input", audio: pcm(100, 16_000), sample_rate: 8000 }))).toBe("bad_request");
  expect(code(live.check({ event: "text_input", text: "hi" }))).toBe("bad_request");
});

test("OpenAI translation: the model is in the URL and audio is 24 kHz", () => {
  const live = open("openai", "/v1/live/openai/translations?model=gpt-realtime-translate");
  expect(live.url).toBe(`${UPSTREAMS.openaiLive}/translations?model=gpt-realtime-translate`);
  expect(live.headers).toEqual({ Authorization: "Bearer REAL-KEY" });
  const update = { type: "session.update", session: { audio: { input: { transcription: { model: "gpt-realtime-whisper" } }, output: { language: "en" } } } };
  expect(live.check(update)).toBe(0);
  expect(live.check({ type: "session.input_audio_buffer.append", audio: pcm(100, 24_000) })).toBe(100);
  expect(live.check({ type: "session.close" })).toBe(0);
  expect(code(live.check({ type: "response.create" }))).toBe("bad_request");
  expect(code(rules("openai", "/v1/live/openai/translations?model=gpt-realtime"))).toBe("model_not_allowed");
  expect(code(rules("openai", "/v1/live/openai/translations?model=gpt-realtime-translate&x=1"))).toBe("bad_request");
});

test("OpenAI transcription: only a transcription session with an allowed model", () => {
  const session = (change: object = {}) => ({
    type: "session.update",
    session: { type: "transcription", audio: { input: { format: { type: "audio/pcm", rate: 24_000 }, transcription: { model: "gpt-live-transcribe", delay: "low" }, turn_detection: null } }, ...change },
  });
  const live = open("openai", "/v1/live/openai?intent=transcription");
  expect(live.url).toBe(`${UPSTREAMS.openaiLive}?intent=transcription`);
  expect(live.check(session())).toBe(0);
  expect(live.check({ type: "input_audio_buffer.append", audio: pcm(100, 24_000) })).toBe(100);
  expect(live.check({ type: "input_audio_buffer.commit" })).toBe(0);
  expect(code(live.check(session({ type: "realtime" })))).toBe("bad_request");
  expect(code(live.check(session({ audio: { input: { format: { type: "audio/pcm", rate: 24_000 }, transcription: { model: "gpt-realtime" } } } })))).toBe("model_not_allowed");
  expect(code(live.check(session({ audio: { input: { format: { type: "audio/pcm", rate: 8000 }, transcription: { model: "gpt-live-transcribe" } } } })))).toBe("bad_request");
  expect(code(live.check({ type: "response.create" }))).toBe("bad_request");
  expect(code(rules("openai", "/v1/live/openai"))).toBe("bad_request");
  expect(code(rules("openai", "/v1/live/openai?model=gpt-realtime"))).toBe("bad_request");
});

test("text calls: name learning without tools and with a small reply; Sarvam with an allowed model", () => {
  const body = { systemInstruction: { parts: [{ text: "s" }] }, contents: [{ parts: [{ text: "p" }] }], generationConfig: { temperature: 0, maxOutputTokens: 512 } };
  expect(checkGeminiText(body)).toBeNull();
  expect(checkGeminiText({ ...body, tools: [{ googleSearch: {} }] })?.message).toBe("Google Search is not available.");
  expect(code(checkGeminiText({ ...body, generationConfig: { maxOutputTokens: 100_000 } }))).toBe("bad_request");
  expect(code(checkGeminiText({ ...body, generationConfig: {} }))).toBe("bad_request");
  expect(code(checkGeminiText([]))).toBe("bad_request");
  // Audio or a file in a text call would be transcription that uses no minutes.
  const media = [{ inlineData: { mimeType: "audio/wav", data: "AAAA" } }, { fileData: { fileUri: "https://example.com/a.wav" } }, { text: "p", inlineData: {} }];
  for (const part of media) {
    expect(code(checkGeminiText({ ...body, contents: [{ parts: [part] }] }))).toBe("bad_request");
    expect(code(checkGeminiText({ ...body, systemInstruction: { parts: [part] } }))).toBe("bad_request");
  }
  expect(code(checkGeminiText({ ...body, contents: "p" }))).toBe("bad_request");
  expect(code(checkGeminiText({ ...body, generationConfig: { maxOutputTokens: 512, responseModalities: ["AUDIO"] } }))).toBe("bad_request");
  expect(checkGeminiText({ ...body, generationConfig: { temperature: 0, maxOutputTokens: 512, responseMimeType: "application/json", thinkingConfig: { thinkingBudget: 0 } } })).toBeNull();
  expect(checkSarvamTranslate({ input: "नमस्ते", model: "mayura:v1" })).toBeNull();
  expect(code(checkSarvamTranslate({ input: "x", model: "sarvam-m" }))).toBe("model_not_allowed");
});

test("access: only a paid, current period with minutes left", () => {
  const plan: Subscription = { plan: "plus", status: "active", allowanceMs: 60_000, periodStart: 1_000, periodEnd: 2_000, billingId: null };
  expect(access(plan, 0, 1_500)).toEqual({ kind: "ok", remainingMs: 60_000 });
  expect(access({ ...plan, status: "canceled_until_period_end" }, 59_999, 1_500)).toEqual({ kind: "ok", remainingMs: 1 });
  expect(access(plan, 60_000, 1_500).kind).toBe("minutes_used_up");
  expect(access(plan, 0, 2_000).kind).toBe("no_plan"); // the period is over
  expect(access(plan, 0, 999).kind).toBe("no_plan");
  expect(access({ ...plan, status: "past_due" }, 0, 1_500).kind).toBe("no_plan");
  expect(access({ ...plan, status: "revoked" }, 0, 1_500).kind).toBe("no_plan");
  expect(access(null, 0, 1_500).kind).toBe("no_plan");
});
