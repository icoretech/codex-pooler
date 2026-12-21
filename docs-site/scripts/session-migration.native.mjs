import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";

const windows = process.platform === "win32";
const unixScript = fileURLToPath(new URL("../public/clients/codex/migrate-sessions.pl", import.meta.url));
const script = readFileSync(new URL("../public/clients/codex/migrate-sessions.ps1", import.meta.url), "utf8");
const guide = readFileSync(new URL("../src/content/docs/clients/codex-cli-desktop.mdx", import.meta.url), "utf8");
const preview = guide.match(/^```powershell\r?\n(Move-CodexSessions .+)\r?\n```/m)?.[1];
const apply = preview + " -Apply";

test("the guide previews each migration before applying", () => {
  assert.equal(preview, "Move-CodexSessions -ToProvider codex-pooler-ws");
  assert.ok(guide.includes(`\`${apply}\``));
  assert.match(script, /^function Move-CodexSessions \{/);
  assert.ok(guide.includes("/usr/bin/perl ./migrate-sessions.pl --to codex-pooler-ws"));
  assert.ok(guide.includes("\nperl ./migrate-sessions.pl --to codex-pooler-ws"));
  assert.doesNotMatch(script, /[^\x00-\x7f]/, "Windows PowerShell reads unmarked scripts using the active code page");
});

function fixture(t, engine, external = false) {
  const home = mkdtempSync(join(tmpdir(), "sessions [test] 東京 "));
  const dbRoot = external ? join(home, "index") : home;
  mkdirSync(dbRoot, { recursive: true });
  const db = new DatabaseSync(join(dbRoot, "state_5.sqlite"));
  t.after(() => {
    db.close();
    rmSync(home, { recursive: true, force: true });
  });
  db.exec("PRAGMA journal_mode=WAL; CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, model_provider TEXT NOT NULL);");
  const add = (id, provider = "openai", archived = false) => {
    const dir = archived ? join(home, "archived_sessions") : join(home, "sessions", "2026", "01", "01");
    mkdirSync(dir, { recursive: true });
    const path = join(dir, `rollout-${id}.jsonl`);
    const bytes = `\uFEFF{"type":"session_meta","payload":{"id":"${id}","model_provider" : "${provider}"}}\n` +
      '{"type":"event_msg","payload":{"metadata":{"model_provider":"openai","label":"東京"}}}\r\n';
    writeFileSync(path, bytes);
    db.prepare("INSERT INTO threads VALUES (?, ?, ?)").run(id, path, provider);
    return { path, bytes };
  };
  function run(command, expected = 0, target = "codex-pooler-ws") {
    const env = { ...process.env, CODEX_HOME: home, CODEX_SQLITE_HOME: external ? dbRoot : "" };
    const args = windows
      ? ["-NoProfile", "-NonInteractive", "-Command", "-"]
      : [unixScript, "--to", target, ...(command === apply ? ["--apply"] : [])];
    const result = spawnSync(engine, args, {
      env, encoding: "utf8", timeout: 30000,
      input: windows ? `& {\n$ErrorActionPreference = 'Stop'\n${script}\n${command.replace("codex-pooler-ws", target)}\n}\n\n` : undefined,
    });
    assert.ifError(result.error);
    assert.ok(result.status !== null, result.signal);
    assert.equal(result.status === 0, expected === 0, result.stderr || result.stdout);
    return result.stdout + result.stderr;
  }
  const provider = (id) => db.prepare("SELECT model_provider FROM threads WHERE id=?").get(id).model_provider;
  const backups = () => readdirSync(home).filter((entry) => entry.startsWith("provider-backup-"));
  return { home, db, add, run, provider, backups };
}

for (const engine of windows ? ["powershell.exe", "pwsh.exe"] : ["/usr/bin/perl"]) {
  test(`${engine} migrates active and archived headers once, preserving other bytes and providers`, (t) => {
    const { db, add, run, provider, backups, home } = fixture(t, engine, true);
    const active = add("active");
    const archive = add("archive", "openai", true);
    const other = add("other", "another");
    const stamp = statSync(other.path).mtimeMs;
    writeFileSync(active.path + ".tmp", "existing");
    assert.match(run(preview), /Preview only/);
    assert.equal(backups().length, 0);
    assert.equal(provider("active"), "openai");
    assert.equal(readFileSync(active.path, "utf8"), active.bytes);
    assert.match(run(apply), /Migration verified/);
    for (const [id, file] of [["active", active], ["archive", archive]]) {
      assert.equal(provider(id), "codex-pooler-ws");
      assert.equal(readFileSync(file.path, "utf8"), file.bytes.replace('"openai"', '"codex-pooler-ws"'));
      assert.equal(readFileSync(join(home, backups()[0], `thread-${id}.jsonl`), "utf8"), file.bytes);
    }
    assert.equal(readFileSync(active.path + ".tmp", "utf8"), "existing");
    assert.equal(readFileSync(other.path, "utf8"), other.bytes);
    assert.equal(statSync(other.path).mtimeMs, stamp);
    assert.equal(provider("other"), "another");
    const migrated = statSync(active.path).mtimeMs;
    assert.match(run(apply), /0 sessions/);
    assert.equal(statSync(active.path).mtimeMs, migrated);
    assert.equal(backups().length, 1);
    assert.equal(db.prepare("PRAGMA integrity_check").get().integrity_check, "ok");
  });

  test(`${engine} refuses a locked database and restores files after a failed commit`, (t) => {
    const { db, add, run, provider, backups } = fixture(t, engine);
    const first = add("first");
    const last = add("last", "openai", true);
    db.exec("BEGIN IMMEDIATE");
    assert.match(run(apply, 1), /locked/);
    db.exec("ROLLBACK");
    assert.equal(backups().length, 0);
    // A read transaction in DELETE mode allows BEGIN IMMEDIATE and UPDATE but blocks COMMIT.
    db.exec("PRAGMA journal_mode=DELETE; BEGIN; SELECT * FROM threads");
    assert.match(run(apply, 1), /locked/);
    db.exec("ROLLBACK");
    assert.equal(backups().length, 1);
    for (const [id, file] of [["first", first], ["last", last]]) {
      assert.equal(provider(id), "openai");
      assert.equal(readFileSync(file.path, "utf8"), file.bytes);
    }
  });

  test(`${engine} rejects compressed sessions, a missing index row and wrong database paths`, (t) => {
    const { home, add, run, provider, db, backups } = fixture(t, engine);
    const active = add("active");
    const zst = active.path + ".zst";
    writeFileSync(zst, "");
    assert.match(run(apply, 1), /Compressed sessions/);
    rmSync(zst);
    db.exec("UPDATE threads SET rollout_path='unrelated'");
    assert.match(run(apply, 1), /differs from the index/);
    assert.equal(provider("active"), "openai");
    db.exec("DELETE FROM threads");
    assert.match(run(apply, 1), /Missing thread/);
    writeFileSync(join(home, "config.toml"), 'sqlite_home = "external"');
    assert.match(run(apply, 1), /Pass the sqlite_home/);
    assert.equal(backups().length, 0);
    assert.equal(readFileSync(active.path, "utf8"), active.bytes);
  });

  test(`${engine} finishes interrupted changes in either direction with the wizard provider ID`, (t) => {
    const { add, run, provider, db } = fixture(t, engine);
    const fileOnly = add("file-first", "codex-pooler");
    const rowOnly = add("row-first");
    db.exec("UPDATE threads SET model_provider='openai' WHERE id='file-first'; UPDATE threads SET model_provider='codex-pooler' WHERE id='row-first'");
    const stamp = statSync(fileOnly.path).mtimeMs;
    assert.match(run(apply, 0, "codex-pooler"), /Migration verified/);
    assert.equal(provider("file-first"), "codex-pooler");
    assert.equal(provider("row-first"), "codex-pooler");
    assert.equal(statSync(fileOnly.path).mtimeMs, stamp);
    assert.equal(readFileSync(rowOnly.path, "utf8"), rowOnly.bytes.replace('"openai"', '"codex-pooler"'));
  });

  test(`${engine} rolls back a rejected SQL update and refuses a missing file`, (t) => {
    const { add, run, provider, db } = fixture(t, engine);
    const file = add("test");
    db.exec("CREATE TRIGGER blocked BEFORE UPDATE ON threads BEGIN SELECT RAISE(ABORT, 'rejected'); END;");
    assert.match(run(apply, 1), /rejected/);
    assert.equal(readFileSync(file.path, "utf8"), file.bytes);
    rmSync(file.path);
    assert.match(run(apply, 1), /Missing session files/);
    assert.equal(provider("test"), "openai");
  });
}
