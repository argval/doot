#!/bin/sh
# Generates synthetic speech test clips with macOS `say` + `afconvert` (16 kHz mono 16-bit WAV).
# Synthetic speech is cleaner than real speech: latency and accuracy numbers are optimistic.
# Real clips can be dropped into /testdata next to these. Safe to re-run.
set -eu
out="$(cd "$(dirname "$0")/.." && pwd)/testdata"
mkdir -p "$out"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

make() { # name voice text
  say -v "$2" -o "$tmp/$1.aiff" "$3"
  afconvert -f WAVE -d LEI16@16000 -c 1 "$tmp/$1.aiff" "$out/$1.wav"
}

make en "Samantha" "Hello everyone, and welcome to the show. Today we are going to talk about how computers learn to understand speech. It is a hard problem, but it is also a very interesting one. Thank you for listening."
make de "Anna" "Guten Tag zusammen, und willkommen zur Sendung. Heute sprechen wir darüber, wie Computer lernen, Sprache zu verstehen. Das ist ein schwieriges Problem, aber auch ein sehr spannendes. Vielen Dank fürs Zuhören."
make es "Flo (Spanish (Spain))" "Hola a todos, y bienvenidos al programa. Hoy vamos a hablar de cómo aprenden los ordenadores a entender el habla. Es un problema difícil, pero también muy interesante. Gracias por escuchar."
make hi "Lekha (Hindi (India))" "नमस्ते दोस्तों, कार्यक्रम में आपका स्वागत है। आज हम बात करेंगे कि कंप्यूटर हमारी भाषा कैसे समझते हैं। सुनने के लिए धन्यवाद।"
# Two parts with 4 s of digital silence between them, long enough to close the silence gate.
make gap "Flo (Spanish (Spain))" "Hola a todos, y bienvenidos al programa. [[slnc 4000]] Hoy vamos a hablar de cómo aprenden los ordenadores a entender el habla."
ls -l "$out"
