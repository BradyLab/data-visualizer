// Runs the real shiny/preprocess/cluster/cluster-clean-logs.sh and cluster-trim-log.sh (bash, find, awk) on temporary folders, to check what they
// delete and what they cut: old job output files go but the token, the scratch folder and recent files stay, and a trimmed log never starts in
// the middle of a Slurm job summary
import { test, beforeEach, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, mkdir, readFile, readdir, rm, stat, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const cleanScript = path.resolve(import.meta.dirname, "../../shiny/preprocess/cluster/cluster-clean-logs.sh");
const trimScript = path.resolve(import.meta.dirname, "../../shiny/preprocess/cluster/cluster-trim-log.sh");
const root = await mkdtemp(path.join(os.tmpdir(), "cluster-logs-test-"));
const DAY = 24 * 3600 * 1000;
let dir: string;

after(() => rm(root, { recursive: true, force: true }));
beforeEach(async () => {
    dir = await mkdtemp(path.join(root, "case-"));
});

const run = (script: string, args: string[], env: Record<string, string> = {}) =>
    new Promise<{ code: number | null; output: string }>((resolve, reject) => {
        const child = spawn("bash", [script, ...args], {
            env: { PATH: process.env.PATH, ...env } as unknown as NodeJS.ProcessEnv,
        });
        let output = "";
        child.stdout.on("data", (d) => (output += d));
        child.stderr.on("data", (d) => (output += d));
        child.on("error", reject);
        child.on("close", (code) => resolve({ code, output }));
    });

const names = async () => (await readdir(dir)).sort();
const makeFile = async (name: string, daysOld: number) => {
    const file = path.join(dir, name);
    await writeFile(file, "x\n");
    const when = new Date(Date.now() - daysOld * DAY);
    await utimes(file, when, when);
};

// What Slurm leaves after each job: a one-line check message, then a header, 19 lines and a second header with 30 lines
const jobBlock = (i: number) =>
    [
        "[check x] Nothing is waiting",
        `############### Job ${i} summary from  ###############`,
        ...Array.from({ length: 19 }, (_, k) => `line ${k}`),
        `############### Job ${i} info ###############`,
        ...Array.from({ length: 30 }, (_, k) => `  info ${k}`),
    ].join("\n") + "\n";
const lines = (text: string) => text.split("\n").filter((l, i, all) => l !== "" || i < all.length - 1);

// ---- cluster-clean-logs.sh ----

test("clean deletes old dv-worker and dv-test job output and keeps recent ones", async () => {
    await makeFile("dv-worker-111.out", 40);
    await makeFile("dv-test-5.out", 40);
    await makeFile("dv-worker-222.out", 2);
    const { code, output } = await run(cleanScript, [dir, "30"]);
    assert.equal(code, 0);
    assert.match(output, /deleted 2 file\(s\)/);
    assert.deepEqual(await names(), ["dv-worker-222.out"]);
});

test("clean leaves everything else alone, however old: the token, the scratch folder, the check log, other files", async () => {
    for (const name of [
        "dv-worker-token",
        "dv-check.log",
        "dv-clean.log",
        "dv-worker-111.out.bak",
        "dv-worker-abc.out",
        "notes.txt",
        "cluster-worker.sh",
    ]) {
        await makeFile(name, 400);
    }
    await mkdir(path.join(dir, "dv-worker-scratch"));
    await mkdir(path.join(dir, "dv-worker-7.out.d"));
    const before = await names();
    const { code } = await run(cleanScript, [dir, "30"]);
    assert.equal(code, 0);
    assert.deepEqual(await names(), before);
});

test("clean does not go into subfolders", async () => {
    await mkdir(path.join(dir, "sub"));
    await writeFile(path.join(dir, "sub", "dv-worker-9.out"), "x\n");
    await utimes(path.join(dir, "sub", "dv-worker-9.out"), new Date(Date.now() - 400 * DAY), new Date(Date.now() - 400 * DAY));
    await run(cleanScript, [dir, "30"]);
    assert.deepEqual(await readdir(path.join(dir, "sub")), ["dv-worker-9.out"]);
});

test("clean with DRY_RUN=1 lists what it would delete and deletes nothing", async () => {
    await makeFile("dv-worker-111.out", 40);
    const { code, output } = await run(cleanScript, [dir, "30"], { DRY_RUN: "1" });
    assert.equal(code, 0);
    assert.match(output, /dv-worker-111\.out/);
    assert.match(output, /would delete 1 file/);
    assert.deepEqual(await names(), ["dv-worker-111.out"]);
});

test("clean takes the folder and the age from LOG_RETENTION_DAYS and DV_WORKER_DIR when no arguments are given", async () => {
    await makeFile("dv-worker-111.out", 10);
    await makeFile("dv-worker-222.out", 3);
    const { code } = await run(cleanScript, [], { DV_WORKER_DIR: dir, LOG_RETENTION_DAYS: "5" });
    assert.equal(code, 0);
    assert.deepEqual(await names(), ["dv-worker-222.out"]);
});

test("clean refuses a wrong age or a missing folder and deletes nothing", async () => {
    await makeFile("dv-worker-111.out", 400);
    for (const days of ["0", "-1", "abc", "1.5"]) {
        const { code } = await run(cleanScript, [dir, days]);
        assert.equal(code, 2, `days=${days}`);
    }
    assert.equal((await run(cleanScript, [path.join(dir, "nope"), "30"])).code, 1);
    assert.deepEqual(await names(), ["dv-worker-111.out"]);
});

// ---- cluster-trim-log.sh ----

test("trim cuts a long log to about the limit and starts at a Slurm header, never mid-summary", async () => {
    const file = path.join(dir, "dv-check.log");
    await writeFile(file, Array.from({ length: 100 }, (_, i) => jobBlock(i)).join("")); // 5100 lines
    const { code } = await run(trimScript, [file, "1000"]);
    assert.equal(code, 0);
    const kept = lines(await readFile(file, "utf8"));
    assert.ok(kept.length <= 1000 && kept.length > 900, `kept ${kept.length}`);
    assert.match(kept[0] ?? "", /^############### Job \d+ (summary|info)/);
    assert.match(kept.at(-1) ?? "", /^ {2}info 29$/); // the newest output is the part that is kept
});

test("trim leaves a log that is within the limit untouched", async () => {
    const file = path.join(dir, "dv-check.log");
    const text = jobBlock(1);
    await writeFile(file, text);
    const { code, output } = await run(trimScript, [file, "1000"]);
    assert.equal(code, 0);
    assert.match(output, /nothing to trim/);
    assert.equal(await readFile(file, "utf8"), text);
});

test("trim falls back to the plain last lines when the log has no Slurm headers", async () => {
    const file = path.join(dir, "plain.log");
    await writeFile(file, Array.from({ length: 50 }, (_, i) => `row ${i}`).join("\n") + "\n");
    const { code } = await run(trimScript, [file, "10"]);
    assert.equal(code, 0);
    assert.deepEqual(
        lines(await readFile(file, "utf8")),
        Array.from({ length: 10 }, (_, i) => `row ${40 + i}`)
    );
});

test("trim with DRY_RUN=1 says what it would do and changes nothing", async () => {
    const file = path.join(dir, "dv-check.log");
    const text = Array.from({ length: 20 }, (_, i) => jobBlock(i)).join("");
    await writeFile(file, text);
    const { code, output } = await run(trimScript, [file, "100"], { DRY_RUN: "1" });
    assert.equal(code, 0);
    assert.match(output, /would cut/);
    assert.equal(await readFile(file, "utf8"), text);
});

test("trim keeps the same file (same inode), so a job that has it open for appending keeps writing to it", async () => {
    const file = path.join(dir, "dv-check.log");
    await writeFile(file, Array.from({ length: 20 }, (_, i) => jobBlock(i)).join(""));
    const inode = (await stat(file)).ino;
    await run(trimScript, [file, "100"]);
    assert.equal((await stat(file)).ino, inode);
    assert.deepEqual((await readdir(dir)).sort(), ["dv-check.log"]); // and no temporary file is left behind
});

test("trim takes the limit from MAX_LINES, treats a missing file as nothing to do, and refuses wrong arguments", async () => {
    const file = path.join(dir, "plain.log");
    await writeFile(file, Array.from({ length: 50 }, (_, i) => `row ${i}`).join("\n") + "\n");
    assert.equal((await run(trimScript, [file], { MAX_LINES: "5" })).code, 0);
    assert.equal(lines(await readFile(file, "utf8")).length, 5);

    assert.equal((await run(trimScript, [path.join(dir, "missing.log"), "10"])).code, 0);
    assert.equal((await run(trimScript, [])).code, 2);
    for (const max of ["0", "abc", "-5"]) {
        assert.equal((await run(trimScript, [file, max])).code, 2, `max=${max}`);
    }
});
