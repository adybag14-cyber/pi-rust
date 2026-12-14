// Optional, deterministic byte-for-byte comparison. The oracle constructs
// separate original/replacement fragments with known source boundaries rather
// than searching normalized input or calling Pi. No filesystem or network.
import process from "node:process";

if (process.versions.unicode !== "17.0") throw Error("Node with Unicode 17.0 required");
let state = 0xc10cface;
function pick(values) {
  state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
  return values[Math.floor(state / 0x100000000 * values.length)];
}
const endings = ["\n", "\r", "\r\n", ""];
const line = () => pick(endings);
const fragments = ["x", " ” ", "L…", "ß ", "ä", "🥝", "ﬁ ", "\u2000", "\t", ""];
const filler = () => pick(fragments) + line() + pick(fragments) + line();
const labels = ["A", "ﬃ", "Ω", "Ｃ", "각", "x\u0301\u0323", "Café", "e\u0301",
  "\u00a0", "—", "−", "‘quote’", "“name”", "\u202f", "ﬁeld", "X²"];
const replacements = ["", "\n", "\nY", "V\n", "x\r\ny", "X\rY\rZ", "σｓ", "1\n2\n3\n"];
const lf = s => s.replace(/\r\n?/g, "\n");
const fold = s => s.normalize("NFKC").split("\n").map(v => v.trimEnd()).join("\n")
  .replace(/[\u2018-\u201b]/g, "'").replace(/[\u201c-\u201f]/g, '"')
  .replace(/[\u2010-\u2015\u2212]/g, "-")
  .replace(/[\u00a0\u2002-\u200a\u202f\u205f\u3000]/g, " ");

// Resolve a terminator from the physical line through the start position,
// falling back to the last LF style or a CR-only file.
function endingAt(source, at) {
  const lines = [...source.matchAll(/\r?\n/g)];
  const current = lines.find(m => m.index + m[0].length > at) ?? lines.at(-1);
  return current?.[0] ?? (source.includes("\r") ? "\r" : "\n");
}
function make(i) {
  const fuzzy = i % 2 === 1;
  const bom = i % 7 ? "" : "\ufeff";
  const count = i % 3 + 1;
  const parts = [];
  let source = "";
  for (let n = 0; n < count; n++) {
    const kept = filler();
    // ASCII boundaries and distinct markers isolate each target, even if
    // the rest of the line contains extraneous lookalike characters.
    const target = "[" + n + pick(labels) + "]";
    const oldText = fuzzy ? fold(target) : target;
    const newText = pick(replacements);
    source += kept;
    parts.push({ kept, at: source.length, edit: { oldText, newText } });
    source += target;
  }
  const tail = filler();
  source += tail;
  let expected = "";
  function append(text) {
    if (expected.endsWith("\r") && text.startsWith("\n")) expected += "\n";
    expected += text;
  }
  for (const part of parts) {
    append(part.kept);
    append(lf(part.edit.newText).replaceAll("\n", endingAt(source, part.at)));
  }
  append(tail);
  return { source: bom + source, edits: parts.reverse().map(v => v.edit), fuzzy, expected: bom + expected };
}
process.stdout.write(Array.from({length: 3000}, (_, i) => JSON.stringify(make(i))).join("\n") + "\n");
