// Independent offline oracle for Zig's model search. Never import Pi,
// read user configuration, or use network services. Node supplies its own
// Unicode data. This reference enumerates windows, not the native KMP walk.
import {createHash} from "node:crypto";
if (process.versions.unicode !== "17.0") throw Error("Expected Node with Unicode 17.0");

const digest = createHash("sha256");
const block = Buffer.alloc(9 * 4096);
let pos = 0;
for (let cp = 0; cp <= 0x10ffff; cp++) {
  if (cp >= 0xd800 && cp <= 0xdfff) continue;
  const s = String.fromCodePoint(cp), value = s.toLowerCase();
  const codes = [...value].map(c => c.codePointAt(0));
  if (codes.length > 2) throw Error("unanticipated expansion");
  block.writeUInt32LE(codes[0], pos);
  block.writeUInt32LE(codes[1] ?? 0, pos + 4);
  block[pos + 8] = Number(/[\p{L}\p{N}]/u.test(s))
    + 2 * Number(/\p{Cased}/u.test(s)) + 4 * Number(/\p{Case_Ignorable}/u.test(s));
  pos += 9;
  if (pos === block.length) { digest.update(block); pos = 0; }
}
digest.update(block.subarray(0, pos));
console.log(digest.digest("hex"));

function positionsCost(text, positions) {
  let cost = 0, run = 0, next = 0;
  for (const i of positions) {
    if (next === i) {
      run += 1;
      cost -= run * 50;
    } else {
      run = 0;
      if (next) cost += 20 * (i - next);
    }
    cost += i;
    if (i === 0 || /[\s:._/-]/u.test(text[i-1])) cost -= 100;
    next = i + 1;
  }
  return cost;
}

function score(text, word) {
  const indices = [];
  let offset = 0;
  for (const char of word) {
    const at = text.indexOf(char, offset);
    if (at < 0) return null;
    for (let i = 0; i < char.length; i++) indices.push(at + i);
    offset = at + char.length;
  }
  const costs = [positionsCost(text, indices)];
  for (let i = 0; i + word.length <= text.length; i++) {
    if (text.startsWith(word, i)) {
      costs.push(positionsCost(text, Array.from({length:word.length}, (_, j) => i + j)));
    }
  }
  return Math.min(...costs) - (text === word ? 1000 : 0);
}

function lookup(text, token) {
  const direct = score(text, token);
  if (direct !== null) return direct;
  const parts = /^([a-z]+)(\d+)$/.exec(token) ?? /^(\d+)([a-z]+)$/.exec(token);
  if (!parts) return null;
  const swapped = score(text, parts[2] + parts[1]);
  return swapped === null ? null : swapped + 50;
}

function distinct(item) {
  const split = s => s.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  const words = split(item.id);
  return split(item.name).some(w => words.includes(w) ? false :
    (w.length === 1 || !words.join("").includes(w))) ? item.name.trim() : null;
}

function compare(a, b) {
  const bytes = s => Buffer.from(s.replace(/[A-Z]/g, c => c.toLowerCase()));
  return Buffer.compare(bytes(a), bytes(b));
}

function search(items, query, style) {
  const terms = query.toLowerCase().split(/[\s/]+/u).filter(Boolean);
  const top = style === "selector" && query.trim() && "default".startsWith(query.trim().toLowerCase());
  const results = [];
  items.forEach(({provider:p,id,name,label,rank,is_default}, index) => {
    const fields = style === "list" ? [p,id,label] :
      [style === "scope" ? id : "",p,p+"/"+id,p,id,name,label,
       style === "selector" && is_default ? "default" : ""];
    const text = fields.filter(Boolean).join(" ").toLowerCase();
    const costs = terms.map(t => lookup(text, t));
    if (costs.includes(null)) return;
    const total = costs.reduce((x,y) => x+y, style !== "list" && terms.length ? rank * 50 : 0);
    results.push({index,total});
  });
  results.sort((x, y) => {
    const a = items[x.index], b = items[y.index];
    if (style === "list") return compare(a.provider,b.provider) || a.rank-b.rank || compare(a.id,b.id);
    if (top && (a.is_default || b.is_default)) return Number(b.is_default)-Number(a.is_default);
    return x.total-y.total;
  });
  return results;
}

let state = 0x1a4e2012;
function pick(values) {
  state ^= state << 13; state ^= state >>> 17; state ^= state << 5;
  return values[(state >>> 0) % values.length];
}
const providers = ["radius","openrouter","la-b","local","models","abc","lab_7"];
const ids = ["gpt-5.2-codex","mix/5ab","astral","gpt-astra","qwen3.8-27b","qwen3b","İstanbul","ΣΟΣ",
             "llama-3b","writer","opal-024.a","研发","opus","o-p-u-s","emoji😀3b","Ⱨ☃","𐐀-A","aabaaabaa","fireworks/firerouter"];
const names = ["","Llama 3B","Qwen3.8 27B","Gpt-5.2 Codex","研发","ΟΣ","Éma","I\u0307stanbul","𐐨 A","aab","αΣ\u0301","東京","2AB"];
const labels = ["","cpu","cpu:1","cache","qwen","a-a","Σ\u0301","MiXeD","🛰️","模型"];
const queries = ["","/","  ","qwen","a","ab5","3b","codex52","opUS","𐐨","研发","☃","AABA","LAB/7",
                 "sigma","ΣΟΣ","οΣ","😀","🛰️","DEf","I\u0307","qwen/3b","LoCAL\u00a0a","radius/a","a-a",
                 "cpu:1","fiRErOuTeR","astra","a\u2028a","\uFEFF模型","İ","MIXED","A/B/C"];
for (let n = 0; n < 384; n++) {
  const items = Array.from({length:6}, () => ({
    provider:pick(providers),id:pick(ids),name:pick(names),label:pick(labels),
    rank:pick([0,0,0,1,2,3,8]),is_default:pick([false,false,false,true]),
  }));
  const query = n < queries.length ? queries[n] : pick([...queries, pick(items).id, pick(items).name]);
  const row = {items, query, names:items.map(distinct)};
  for (const style of ["list","selector","scope"]) row[style] = search(items,query,style);
  console.log(JSON.stringify(row));
}
