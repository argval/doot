import DootCore
import Foundation

// This development-only executable shares the app's WAV feed and callback checks.
let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2, let key = environment["GEMINI_API_KEY"], !key.isEmpty
else {
  fputs(
    "Usage: GEMINI_API_KEY=… DootSmoke file.wav\nOptional: SMOKE_SRC_LANG and SMOKE_DST_LANG\n",
    stderr)
  exit(2)
}
let target = environment["SMOKE_DST_LANG"].flatMap { $0.isEmpty ? nil : $0 }
let settings = EngineSettings(
  srcLang: environment["SMOKE_SRC_LANG"] ?? "en", dstLang: target,
  apiKey: key, service: .gemini, historyDir: nil)
let journal = EventJournal { print($0) }
do {
  try WAVSession.run(
    url: URL(fileURLWithPath: CommandLine.arguments[1]), settings: settings, journal: journal
  ) { print($0) }
  print("PASS: real WAV, Gemini Live, Swift callbacks, and event order.")
} catch {
  fputs("FAIL: \(error.localizedDescription)\n", stderr)
  exit(1)
}
