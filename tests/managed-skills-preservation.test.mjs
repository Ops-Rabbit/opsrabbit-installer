import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

test("the updater preserves verified package bytes and fails closed on corrupt source or active state", async () => {
  const temp = await fs.mkdtemp(path.join(os.tmpdir(), "opsrabbit-preservation-test-"));
  try {
    const source = path.join(temp, "source");
    const data = path.join(temp, "volume");
    const validator = path.join(temp, "validator.mjs");
    const skill = "opsrabbit/fixture";
    const relative = path.join(skill, "SKILL.md");
    const sourceFile = path.join(source, relative);
    const body = "Synthetic verification fixture\n";
    await fs.mkdir(path.dirname(sourceFile), { recursive: true });
    await fs.writeFile(sourceFile, body);
    const manifest = {
      schema_version: 1,
      publisher: "applied-ai-consulting",
      skills: [{
        name: skill,
        version: "1.0.0",
        archive_sha256: "a".repeat(64),
        files: { "SKILL.md": createHash("sha256").update(body).digest("hex") },
      }],
    };
    await fs.writeFile(path.join(source, "manifest.json"), JSON.stringify(manifest));
    // Test the exact installer body with the previous image's verifier boundary
    // at disposable paths. The verifier independently checks every file digest.
    await fs.writeFile(validator, `
      import fs from "node:fs";
      import path from "node:path";
      import { createHash } from "node:crypto";
      export function loadBundledSkills(root) {
        const manifest = JSON.parse(fs.readFileSync(path.join(root, "manifest.json"), "utf8"));
        for (const skill of manifest.skills) {
          for (const [name, hash] of Object.entries(skill.files)) {
            const bytes = fs.readFileSync(path.join(root, skill.name, name));
            if (createHash("sha256").update(bytes).digest("hex") !== hash) throw new Error("checksum mismatch");
          }
        }
        return manifest;
      }
    `);
    const installer = await fs.readFile(new URL("../bundle/scripts/releases.sh", import.meta.url), "utf8");
    const script = installer.match(/daemon --input-type=module - <<'NODE'[^\n]*\n([\s\S]*?)\nNODE\n/)[1]
      .replace('"/opt/opsrabbit/resources/oob-skills"', JSON.stringify(source))
      .replace('"/opt/opsrabbit/apps/backend/dist/services/bundled-skills.js"', JSON.stringify(pathToFileURL(validator).href));
    const run = (volume) => spawnSync(process.execPath, ["--input-type=module", "-"], {
      env: { ...process.env, OPSRABBIT_NODE_DATA_DIR: volume },
      input: script, encoding: "utf8", timeout: 120_000,
    });
    const active = path.join(data, "managed-skills", "active");
    const first = run(data);
    assert.equal(first.status, 0, first.stderr);
    const generation = await fs.readlink(active);
    assert.equal(await fs.readFile(path.join(active, relative), "utf8"), body);
    assert.deepEqual(JSON.parse(await fs.readFile(path.join(active, "manifest.json"), "utf8")), manifest);
    assert.equal(run(data).status, 0);
    assert.equal(await fs.readlink(active), generation);

    await fs.unlink(path.join(active, relative));
    assert.notEqual(run(data).status, 0);
    await fs.appendFile(sourceFile, "Corruption\n");
    const failed = path.join(temp, "failed");
    assert.notEqual(run(failed).status, 0);
    await assert.rejects(fs.readlink(path.join(failed, "managed-skills", "active")), { code: "ENOENT" });
    await fs.unlink(path.join(source, "manifest.json"));
    assert.equal(run(path.join(temp, "omitted")).status, 0);
  } finally {
    await fs.rm(temp, { recursive: true, force: true });
  }
});
