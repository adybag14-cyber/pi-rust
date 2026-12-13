// Optional offline differential check. The upstream editor uses Intl.Segmenter.
// Generate inert hex records, not source code or untrusted prompt content.
import process from "node:process";

if (process.versions.unicode !== "17.0") {
  throw new Error("Use a Node build with Unicode 17.0 to match the pinned tables.");
}
const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const points = [
  0, 10, 13, 32, 65, 97, 0x301, 0x600, 0x915, 0x937, 0x93e, 0x94d,
  0x995, 0x9cd, 0x1100, 0x1160, 0x11a8, 0x200c, 0x200d, 0x20e3,
  0xac00, 0xac02, 0xfe0f, 0x1f1ec, 0x1f1e7, 0x1f1e6, 0x1f1f7,
  0x1f3fd, 0x1f469, 0x1f52c, 0x1f680, 0xe0067, 0xe007f,
];
let seed = 0x50495a47;
function choose(n) {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  return Math.floor((seed / 0x100000000) * n);
}
const rows = [];
for (let i = 0; i < 8192; i++) {
  const text = Array.from({ length: 2 + choose(26) }, () => {
    const cp = choose(8) ? points[choose(points.length)] : choose(0x110000);
    return String.fromCodePoint(cp >= 0xd800 && cp <= 0xdfff ? 0xfffd : cp);
  }).join("");
  rows.push(Array.from(segmenter.segment(text), ({ segment }) =>
    Array.from(segment, c => c.codePointAt(0).toString(16)).join("-")).join(" "));
}
process.stdout.write(rows.join("\n") + "\n");
