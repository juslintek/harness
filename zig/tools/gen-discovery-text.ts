import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const output = fileURLToPath(
	new URL("../src/mcp/discovery_text_data.zig", import.meta.url),
);
const word = /[\p{L}\p{N}]/u;
const cased = /\p{Cased}/u;
const ignorable = /\p{Case_Ignorable}/u;
const scalars: number[] = [];
const properties: number[][] = [[], [], [], []];
const contextDifferences: number[] = [];
const mappings: [number, number[]][] = [];
const scalarHash = createHash("sha256");
const sigmaHash = createHash("sha256");
for (let cp = 0; cp <= 0x10ffff; cp++) {
	if (cp >= 0xd800 && cp <= 0xdfff) continue;
	scalars.push(cp);
	const character = String.fromCodePoint(cp);
	const lower = character.toLowerCase();
	const contextualIgnorable =
		`AΣ${character}`.toLowerCase()[1] === "ς" &&
		`AΣ${character}A`.toLowerCase()[1] === "σ";
	const flags = [
		word.test(character),
		cased.test(character),
		ignorable.test(character),
	];
	if (contextualIgnorable) properties[3].push(cp);
	if (contextualIgnorable !== flags[2]) contextDifferences.push(cp);
	flags.forEach((present, index) => {
		if (present) properties[index].push(cp);
	});
	if (lower !== character)
		mappings.push([
			cp,
			[...lower].map((value) => {
				const mapped = value.codePointAt(0);
				if (mapped === undefined) throw new Error("Empty lowercase character");
				return mapped;
			}),
		]);
	scalarHash.update(lower).update(Uint8Array.of(...flags.map(Number)));
	for (const value of [
		`A${character}Σ`,
		`AΣ${character}`,
		`${character}ΣA`,
		`AΣ${character}A`,
	])
		sigmaHash.update(value.toLowerCase()).update(Uint8Array.of(0xff));
}
function ranges(values: number[]) {
	const spans: number[][] = [];
	for (const value of values) {
		const last = spans.at(-1);
		if (last && last[1] + 1 === value) last[1] = value;
		else spans.push([value, value]);
	}
	return spans
		.map(
			([first, last]) =>
				`    .{ 0x${first.toString(16)}, 0x${last.toString(16)} },`,
		)
		.join("\n");
}
function literal(value: string) {
	return (
		'"' +
		[...Buffer.from(value)]
			.map((value) => `\\x${value.toString(16).padStart(2, "0")}`)
			.join("") +
		'"'
	);
}
let state = 0x6ab23d41;
function random() {
	state ^= state << 13;
	state ^= state >>> 17;
	state ^= state << 5;
	return state >>> 0;
}
const samples = [
	"İ",
	"ΟΣ",
	"AΣ\u0301",
	"AΣ\u0301B",
	"A\u200dΣ",
	"Σ",
	"Ꭰꭰ𐐀𐒰Ა",
	"中文१२𐒠",
	" A,a A!_İ İ ",
	"x\u0301y ©\ue000\u0378",
	"ßẞﬀ",
	"AΣ\uf870A",
	"A\uf870Σ",
	"AΣ\uf8b8A",
	"AΣ\u0345A",
];
for (let index = 0; index < 512; index++) {
	let value = "";
	for (let length = random() % 30; length > 0; length--)
		value += String.fromCodePoint(scalars[random() % scalars.length]);
	samples.push(value);
}
for (let index = 0; index < 256; index++) {
	const pool = [
		properties[0],
		properties[1],
		properties[2],
		mappings.map(([cp]) => cp),
		[0x3a3, 0x41, 0x130, 0xf870, 0x20, 0x2d],
	];
	let value = "";
	for (let length = 1 + (random() % 30); length > 0; length--) {
		const selected = pool[random() % pool.length];
		value += String.fromCodePoint(selected[random() % selected.length]);
	}
	samples.push(value);
}
const alphabet = "_-0123456789abcdefghijklmnopqrstuvwxyz";
function compare(left: string, right: string) {
	for (let index = 0; index < Math.min(left.length, right.length); index++) {
		const order =
			alphabet.indexOf(left[index]) - alphabet.indexOf(right[index]);
		if (order) return Math.sign(order);
	}
	return Math.sign(left.length - right.length);
}
state = 0x27fe5a12;
let compared = 0;
const collationHash = createHash("sha256");
function verify(left: string, right: string) {
	if (Math.sign(left.localeCompare(right)) !== compare(left, right))
		throw new Error(`collation mismatch: ${left} / ${right}`);
	collationHash.update(Uint8Array.of(Math.sign(left.localeCompare(right)) + 1));
	compared++;
}
const small = [""];
for (const first of "_-09az") {
	small.push(first);
	for (const second of "_-09az") {
		small.push(first + second);
		for (const third of "_-09az") small.push(first + second + third);
	}
}
for (const left of small) for (const right of small) verify(left, right);
for (let index = 0; index < 100000; index++) {
	const names = ["", ""];
	for (let part = 0; part < 2; part++)
		for (let length = 1 + (random() % 64); length > 0; length--)
			names[part] += alphabet[random() % alphabet.length];
	verify(names[0], names[1]);
}
const collationDigest = collationHash.digest("hex");
const digest = scalarHash.digest("hex");
const sigmaDigest = sigmaHash.digest("hex");
const source =
	`pub const runtime = ${JSON.stringify(`Bun ${Bun.version}; Unicode ${process.versions.unicode}; ICU ${process.versions.icu}; locale ${Intl.Collator().resolvedOptions().locale}`)};
pub const collation_digest = "${collationDigest}";
pub const scalar_digest = "${digest}";
pub const sigma_digest = "${sigmaDigest}";
pub const Range = [2]u21;
pub const Mapping = struct { cp: u21, lower: []const u21 };
${["word", "cased", "ignorable", "lower_ignorable"].map((name, index) => `pub const ${name} = [_]Range{\n${ranges(properties[index])}\n};`).join("\n")}
pub const mappings = [_]Mapping{
${mappings.map(([cp, lower]) => `    .{ .cp = 0x${cp.toString(16)}, .lower = &.{ ${lower.map((value) => `0x${value.toString(16)}`).join(", ")} } },`).join("\n")}
};
pub const Sample = struct { input: []const u8, lower: []const u8, terms: []const []const u8 };
pub const samples = [_]Sample{
${samples.map((input) => `    .{ .input = ${literal(input)}, .lower = ${literal(input.toLowerCase())}, .terms = &.{ ${[...new Set(input.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [])].map(literal).join(", ")} } },`).join("\n")}
};
`.replace(/&\.\{ ([^{}\n]*?) \}/g, (match, content) =>
		content.includes(",") ? match : `&.{${content.trim()}}`,
	);
writeFileSync(output, source);
console.log(
	JSON.stringify(
		{
			bun: Bun.version,
			versions: process.versions,
			locale: Intl.Collator().resolvedOptions(),
			scalars: scalars.length,
			mappings: mappings.length,
			propertyRanges: properties.map(
				(values) => ranges(values).split("\n").length,
			),
			samples: samples.length,
			collationPairs: compared,
			collationDigest,
			contextDifferences: contextDifferences.map((value) => value.toString(16)),
			scalarDigest: digest,
			sigmaDigest,
			dataSha256: createHash("sha256").update(source).digest("hex"),
		},
		null,
		2,
	),
);
