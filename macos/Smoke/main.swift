import DootCore
import Foundation

// This development-only executable shares the app's WAV feed and callback checks.
let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2, let key = environment["DEEPGRAM_API_KEY"], !key.isEmpty
else {
  fputs(
    "Usage: DEEPGRAM_API_KEY=… DootSmoke file.wav\nOptional: SMOKE_DST_LANG and the LLM_* settings from .env.example\n",
    stderr)
  exit(2)
}
let target = environment["SMOKE_DST_LANG"].flatMap { $0.isEmpty ? nil : $0 }
let settings = EngineSettings(
  srcLang: environment["SMOKE_SRC_LANG"] ?? "en", dstLang: target,
  asrApiKey: key, asrModel: environment["ASR_MODEL"] ?? "nova-3",
  llmApiKey: environment["LLM_API_KEY"] ?? environment["OPENAI_API_KEY"] ?? "",
  llmBaseUrl: environment["LLM_BASE_URL"] ?? "https://api.openai.com/v1",
  llmTentativeModel: environment["LLM_TENTATIVE_MODEL"] ?? "",
  llmFinalModel: environment["LLM_FINAL_MODEL"] ?? "",
  llmReasoningEffort: environment["LLM_REASONING_EFFORT"], translatePartials: true,
  glossary: environment["SMOKE_GLOSSARY"] ?? "",
  maxSegmentMs: environment["SMOKE_MAX_SEGMENT_MS"].flatMap { UInt32($0) } ?? 8_000)
let journal = EventJournal { print($0) }
do {
  try WAVSession.run(
    url: URL(fileURLWithPath: CommandLine.arguments[1]), settings: settings, journal: journal
  ) { print($0) }
  print("PASS: real WAV, Silero/ONNX Runtime, Swift callbacks, and event order.")
} catch {
  fputs("FAIL: \(error.localizedDescription)\n", stderr)
  exit(1)
}
