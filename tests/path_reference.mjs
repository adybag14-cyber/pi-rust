// Independent reference for Pi-style filename candidates, using native Node
// URL/path/ICU semantics. No disk lookup, imports from Pi or third-party code.
import process from "node:process";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

if (process.versions.unicode !== "17.0") throw Error("Node with Unicode 17.0 required");
const win = process.platform === "win32";
const cwd = win ? "C:\\work\u00a0dir" : "/work\u00a0dir";
const home = win ? "C:\\home\u3000dir" : "/home\u3000dir";
function placements(raw) {
  const url = raw.startsWith("file://");
  const decoded = url ? fileURLToPath(raw) : raw;
  const seen = new Map();
  for (const text of [decoded, decoded.replace(/[\u00a0\u2000-\u200a\u202f\u205f\u3000]/gu, " ")]) {
    const nfd = text.normalize("NFD");
    const names = [text, text.replace(/ (am|pm)\./gi, "\u202f$1."), nfd,
      ...[text, nfd].map(s => s.replaceAll("'", "\u2019"))];
    for (const name of names) {
      const value = name.startsWith("~/") ? path.join(home, name.slice(2)) : name;
      const full = path.resolve(cwd, value);
      if (seen.has(full)) continue;
      const spelling = !url ? name : name === decoded ? raw :
        "file://" + (win ? "/" : "") + name.split(path.sep)
          .map(s => encodeURIComponent(s).replace(/%3a/gi, ":")).join("/");
      seen.set(full, { spelling, full });
    }
  }
  return { cwd, home, raw, paths: [...seen.values()] };
}

const spaces = [" ", "\u00a0", "\u202f", "\u205f", "\u3000",
  ...Array.from({ length: 11 }, (_, i) => String.fromCharCode(0x2000 + i))];
const names = ["@types", "Café", "e\u0301", "가", "a\u0301\u0323", "d'écran", "d’é", "a%#b"];
const cases = [];
for (const gap of spaces) {
  for (const prefix of ["", "~/", "sibling/../", "dir" + gap + "name/"]) {
    for (const name of names) {
      for (const marker of ["AM.", "pM."]) {
        const filename = name + gap + "10 " + marker + "txt";
        cases.push(placements(prefix + filename));
        const p = path.join(cwd, prefix, filename);
        cases.push(placements(pathToFileURL(p).href));
      }
    }
  }
}
process.stdout.write(cases.map(row => JSON.stringify(row)).join("\n") + "\n");
