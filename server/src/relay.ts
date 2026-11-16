// What the relay lets a client send to each speech service, and how much audio each
// message carries. The rules allow only the messages the Doot core sends, so an account
// cannot use the provider keys for anything else. No network code is in this file.

export type Route = "gemini" | "sarvam" | "openai";

export function isRoute(value: string): value is Route {
  return value === "gemini" || value === "sarvam" || value === "openai";
}

/** Why the relay refuses a connection or a message. The codes are part of the protocol. */
export class Refusal {
  constructor(
    readonly code: "bad_request" | "model_not_allowed",
    readonly message: string,
  ) {}
}

/** The models the relay accepts. A model that is not listed here is refused. */
export const MODELS = {
  geminiLive: ["gemini-3.5-live-translate-preview", "gemini-3.5-transcribe-live"],
  /** The relay itself names this model in the upstream URL. */
  geminiText: "gemini-3.5-flash",
  sarvamLive: ["saaras:v4"],
  sarvamTranslate: ["mayura:v1", "sarvam-translate:v1"],
  openaiTranslate: ["gpt-realtime-translate"],
  openaiTranscribe: ["gpt-live-transcribe"],
  /** The source transcript inside an OpenAI translation session. */
  openaiSource: ["gpt-realtime-whisper"],
} as const;

/** Where the relay connects. Tests replace these with local servers. */
export type Upstreams = { geminiLive: string; geminiText: string; sarvamLive: string; sarvamTranslate: string; openaiLive: string };

export const UPSTREAMS: Upstreams = {
  geminiLive: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
  geminiText: `https://generativelanguage.googleapis.com/v1beta/models/${MODELS.geminiText}:generateContent`,
  sarvamLive: "wss://api.sarvam.ai/speech-to-text-realtime/ws",
  sarvamTranslate: "https://api.sarvam.ai/translate",
  openaiLive: "wss://api.openai.com/v1/realtime",
};

/** One live connection: where it goes upstream, and the check for each client message. */
export type LiveRules = {
  url: string;
  headers: Record<string, string>;
  /** Returns the milliseconds of audio in the message (0 for a control message), or a refusal. */
  check(message: Json): number | Refusal;
};

export type Json = Record<string, unknown>;

function isRecord(value: unknown): value is Json {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * Reads one client frame as a JSON object, or `null`. The relay checks this object and forwards
 * `JSON.stringify` of it, so the provider can never read a frame differently than the relay did
 * (for example a repeated key).
 */
export function parseFrame(frame: string): Json | null {
  try {
    const value: unknown = JSON.parse(frame);
    return isRecord(value) ? value : null;
  } catch {
    return null;
  }
}

const bad = (message: string) => new Refusal("bad_request", message);
const badModel = (model: unknown) => new Refusal("model_not_allowed", `The model ${JSON.stringify(model)} is not available.`);

function includes(list: readonly string[], value: unknown): boolean {
  return typeof value === "string" && list.includes(value);
}

/** The first key of `value` that is not in `allowed`. */
function extraKey(value: Json, allowed: readonly string[]): string | undefined {
  return Object.keys(value).find((key) => !allowed.includes(key));
}

const BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/;

/**
 * Milliseconds of 16-bit mono PCM in a base64 string, from its length alone. `null` when the
 * string is not canonical base64: a lenient decoder at the provider could then read more bytes
 * than the relay counts.
 */
export function pcmMs(base64: string, rate: number): number | null {
  if (!BASE64.test(base64)) return null;
  const padding = base64.endsWith("==") ? 2 : base64.endsWith("=") ? 1 : 0;
  return (((base64.length * 3) / 4 - padding) / 2 / rate) * 1000;
}

/** The audio of one message, counted at `rate`, or a refusal when it is not canonical base64. */
function counted(base64: string, rate: number): number | Refusal {
  return pcmMs(base64, rate) ?? bad("The audio must be canonical base64.");
}

/** The value of a query parameter that must be given exactly once. A repeat could hide a second value. */
function single(query: URLSearchParams, name: string): string | null {
  const values = query.getAll(name);
  return values.length === 1 ? (values[0] ?? null) : null;
}

const GEMINI_SETUP = ["model", "generationConfig", "inputAudioTranscription", "outputAudioTranscription", "sessionResumption", "contextWindowCompression", "realtimeInputConfig", "systemInstruction"];
const GEMINI_INPUT = ["audio", "activityStart", "activityEnd", "audioStreamEnd"];

/** Gemini Live: one `setup` with an allowed model and no tools, then only audio and speech marks. */
function gemini(key: string, upstreams: Upstreams): LiveRules {
  let ready = false;
  return {
    url: `${upstreams.geminiLive}?key=${encodeURIComponent(key)}`,
    headers: {},
    check(message) {
      if (Object.keys(message).length !== 1) return bad("A message must have one field.");
      if (!ready) {
        const setup = message.setup;
        if (!isRecord(setup)) return bad("The first message must be setup.");
        const extra = extraKey(setup, GEMINI_SETUP);
        if (extra) return bad(`setup.${extra} is not allowed.`);
        const model = typeof setup.model === "string" ? setup.model.replace(/^models\//, "") : setup.model;
        if (!includes(MODELS.geminiLive, model)) return badModel(setup.model);
        ready = true;
        return 0;
      }
      const input = message.realtimeInput;
      if (!isRecord(input)) return bad("Only realtimeInput is allowed after setup.");
      const extra = extraKey(input, GEMINI_INPUT);
      if (extra) return bad(`realtimeInput.${extra} is not allowed.`);
      if (input.audio === undefined) return 0;
      const audio = input.audio;
      if (!isRecord(audio) || typeof audio.data !== "string" || audio.mimeType !== "audio/pcm;rate=16000" || extraKey(audio, ["data", "mimeType"])) return bad("Audio must be 16 kHz PCM.");
      return counted(audio.data, 16_000);
    },
  };
}

/** Sarvam realtime: the model and the audio format are in the URL, then audio and control events. */
function sarvam(key: string, request: URL, upstreams: Upstreams): LiveRules | Refusal {
  const query = request.searchParams;
  if (single(query, "sample_rate") !== "16000" || single(query, "encoding") !== "linear16") return bad("Audio must be 16 kHz linear16.");
  const model = single(query, "model");
  if (!includes(MODELS.sarvamLive, model)) return badModel(model);
  return {
    url: `${upstreams.sarvamLive}${request.search}`,
    headers: { "api-subscription-key": key },
    check(message) {
      switch (message.event) {
        case "audio_input":
          if (typeof message.audio !== "string" || extraKey(message, ["event", "audio"])) return bad("audio_input takes only the audio.");
          return counted(message.audio, 16_000);
        case "end":
        case "ping":
        case "config.update":
          return 0;
        default:
          return bad(`The event ${JSON.stringify(message.event)} is not allowed.`);
      }
    },
  };
}

/** The `session.audio.input` object of an OpenAI `session.update`, or `null`. */
function openaiInput(message: Json): Json | null {
  const session = message.session;
  const audio = isRecord(session) ? session.audio : null;
  const input = isRecord(audio) ? audio.input : null;
  return isRecord(input) ? input : null;
}

/**
 * OpenAI Realtime, in one of two modes fixed by the URL. Translation: `/translations?model=…`.
 * Transcription: `?intent=transcription`, with the model in `session.update`. Audio is 24 kHz.
 */
function openai(key: string, rest: string, request: URL, upstreams: Upstreams): LiveRules | Refusal {
  const query = request.searchParams;
  const headers = { Authorization: `Bearer ${key}` };
  const append = (message: Json) => (typeof message.audio === "string" && !extraKey(message, ["type", "audio"]) ? counted(message.audio, 24_000) : bad("An append takes only the audio."));

  if (rest === "/translations") {
    const model = single(query, "model");
    if ([...query.keys()].length !== 1) return bad("Translation takes only the model.");
    if (!includes(MODELS.openaiTranslate, model)) return badModel(model);
    return {
      url: `${upstreams.openaiLive}/translations?model=${encodeURIComponent(model ?? "")}`,
      headers,
      check(message) {
        switch (message.type) {
          case "session.update": {
            const transcription = openaiInput(message)?.transcription;
            const source = isRecord(transcription) ? transcription.model : undefined;
            return source === undefined || includes(MODELS.openaiSource, source) ? 0 : badModel(source);
          }
          case "session.input_audio_buffer.append":
            return append(message);
          case "session.close":
            return 0;
          default:
            return bad(`The message ${JSON.stringify(message.type)} is not allowed.`);
        }
      },
    };
  }

  if (rest !== "" || request.search !== "?intent=transcription") return bad("Unknown OpenAI endpoint.");
  return {
    url: `${upstreams.openaiLive}?intent=transcription`,
    headers,
    check(message) {
      switch (message.type) {
        case "session.update": {
          const session = message.session;
          const input = openaiInput(message);
          if (!isRecord(session) || session.type !== "transcription" || !input) return bad("The session must be a transcription session.");
          const format = input.format;
          if (!isRecord(format) || format.type !== "audio/pcm" || format.rate !== 24_000) return bad("Audio must be 24 kHz PCM.");
          const transcription = input.transcription;
          const model = isRecord(transcription) ? transcription.model : undefined;
          return includes(MODELS.openaiTranscribe, model) ? 0 : badModel(model);
        }
        case "input_audio_buffer.append":
          return append(message);
        case "input_audio_buffer.commit":
          return 0;
        default:
          return bad(`The message ${JSON.stringify(message.type)} is not allowed.`);
      }
    },
  };
}

/**
 * The rules for one live connection. `rest` is the path after `/v1/live/<route>`.
 * Returns a refusal when the URL alone is not allowed.
 */
export function openLive(route: Route, rest: string, request: URL, key: string, upstreams: Upstreams): LiveRules | Refusal {
  if (route === "openai") return openai(key, rest, request, upstreams);
  if (rest !== "") return bad("Unknown endpoint.");
  if (route === "sarvam") return sarvam(key, request, upstreams);
  return request.search === "" ? gemini(key, upstreams) : bad("Gemini takes no query.");
}

/** Most tokens one name-learning reply can have. The core asks for 512. */
const MAX_OUTPUT_TOKENS = 1024;

/** True for Gemini content that holds text parts only: no audio, image, or file reference. */
function textOnly(content: unknown): boolean {
  if (!isRecord(content) || extraKey(content, ["role", "parts"]) || !Array.isArray(content.parts)) return false;
  return content.parts.every((part) => isRecord(part) && typeof part.text === "string" && !extraKey(part, ["text"]));
}

/**
 * Name learning: a `generateContent` body with text only, the core's generation settings, and a
 * small reply. Media parts would be unmetered transcription, and tools (Google Search) are billed
 * for each use, so both are refused.
 */
export function checkGeminiText(body: unknown): Refusal | null {
  if (!isRecord(body)) return bad("The body must be a JSON object.");
  const extra = extraKey(body, ["systemInstruction", "contents", "generationConfig"]);
  if (extra) return bad(extra === "tools" ? "Google Search is not available." : `${extra} is not allowed.`);
  if (body.systemInstruction !== undefined && !textOnly(body.systemInstruction)) return bad("systemInstruction must be text only.");
  if (!Array.isArray(body.contents) || !body.contents.every(textOnly)) return bad("contents must be text only.");
  const config = body.generationConfig;
  if (!isRecord(config) || extraKey(config, ["temperature", "maxOutputTokens", "responseMimeType", "thinkingConfig"])) return bad("generationConfig has a setting that is not allowed.");
  if (typeof config.maxOutputTokens !== "number" || config.maxOutputTokens > MAX_OUTPUT_TOKENS) return bad(`maxOutputTokens must be at most ${MAX_OUTPUT_TOKENS}.`);
  return null;
}

/** Sarvam text translation with an allowed model. */
export function checkSarvamTranslate(body: unknown): Refusal | null {
  if (!isRecord(body)) return bad("The body must be a JSON object.");
  return includes(MODELS.sarvamTranslate, body.model) ? null : badModel(body.model);
}
