import DootCore

/// A scripted run of real `CaptionEvent` values for the sample caption preview. It follows the
/// engine's event order: source partials, growing tentative translations, the finals, then the speaker.
/// As in the engine, words that an earlier partial showed are committed and the newest are tentative.
enum DemoCaptions {
  struct Step {
    let delay: Duration
    let event: DootCore.CaptionEvent
  }

  /// Spanish speech and its English translation. Without translation, the English is the source.
  private static let lines: [(spanish: String, english: String)] = [
    ("Buenas noches a todos, y bienvenidos al partido de hoy.", "Good evening everyone, and welcome to today's match."),
    ("El equipo local necesita una victoria para seguir en la lucha.", "The home team needs a win to stay in the fight."),
    ("Y ahí va el primer ataque de la noche por la banda derecha.", "And there goes the first attack of the night down the right wing."),
  ]
  private static let wordsPerPartial = 2
  /// Translated words that stay tentative behind the newest words.
  private static let tentativeWords = 2

  /// Builds the steps for one run. `translating` matches the setting of a real capture. With
  /// `speakers`, each line has its own speaker, so the run shows the three speaker colours.
  static func script(translating: Bool, speakers: Bool = false) -> [Step] {
    var steps: [Step] = []
    for (offset, line) in lines.enumerated() {
      let segment = UInt64(offset + 1)
      let source = (translating ? line.spanish : line.english).split(separator: " ").map(String.init)
      let target = line.english.split(separator: " ").map(String.init)
      var revision: UInt32 = 0
      var shown = 0
      while shown < source.count {
        let stable = shown
        shown = min(source.count, shown + wordsPerPartial)
        let pause: Duration = stable == 0 ? .milliseconds(offset == 0 ? 600 : 1_300) : .milliseconds(450)
        steps.append(Step(delay: pause, event: .sourcePartial(
          segment: segment, committed: source[..<stable].joined(separator: " "),
          tentative: (stable > 0 ? " " : "") + source[stable..<shown].joined(separator: " "))))
        guard translating else { continue }
        let known = target.count * shown / source.count
        let committed = max(0, known - tentativeWords)
        revision += 1
        steps.append(Step(delay: .milliseconds(120), event: .translation(
          segment: segment, committed: target[..<committed].joined(separator: " "),
          tentative: (committed > 0 ? " " : "") + target[committed..<known].joined(separator: " "),
          status: .tentative, revision: revision)))
      }
      steps.append(Step(delay: .milliseconds(500), event: .sourceFinal(segment: segment, text: source.joined(separator: " "))))
      if translating {
        steps.append(Step(delay: .milliseconds(250), event: .translation(
          segment: segment, committed: target.joined(separator: " "), tentative: "",
          status: .final, revision: revision + 1)))
      }
      if speakers {
        // A real speaker label comes after the line finishes, so the sample shows the delay too.
        steps.append(Step(delay: .milliseconds(700), event: .speaker(segment: segment, speaker: UInt8(offset + 1))))
      }
    }
    return steps
  }
}
