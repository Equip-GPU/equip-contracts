#!/usr/bin/env node
/**
 * Storage layout guard for the upgradeable EQUIP contracts (Phase 4, P4-01/P4-02, 4.8).
 *
 * GpuEscrow and PayRouter keep their state in ERC-7201 namespaced structs, which
 * `forge inspect <Contract> storageLayout` does not show. The compile-only probes in
 * test/utils/LayoutProbes.sol declare those structs as ordinary state so the compiler
 * reports every member (slot, offset, type), recursively for nested structs.
 *
 * Usage:
 *   node scripts/check-storage-layout.mjs          # compare with layout/*.json (exit 1 on drift)
 *   node scripts/check-storage-layout.mjs --write  # record a new snapshot (only after a reviewed, upgrade-safe change)
 *
 * Read-only apart from --write. Requires Foundry (`forge`) on PATH.
 */
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const contractsDir = root;
const layoutDir = resolve(contractsDir, 'layout');
const PROBES = [
  { probe: 'GpuEscrowLayoutProbe', file: 'GpuEscrow.EscrowStorage.json' },
  { probe: 'PayRouterLayoutProbe', file: 'PayRouter.RouterStorage.json' },
];

/** Drops compiler AST ids (for example `t_struct(Params)14228_storage`) so snapshots are stable. */
const normType = (t) => t.replace(/\)\d+/g, ')');

function describe(typeId, types, seen = new Set()) {
  const t = types[typeId];
  if (!t) return { type: normType(typeId) };
  const out = { type: normType(typeId), label: t.label, encoding: t.encoding, numberOfBytes: t.numberOfBytes };
  if (Array.isArray(t.members) && !seen.has(typeId)) {
    const next = new Set(seen).add(typeId);
    out.members = t.members.map((m) => ({
      label: m.label,
      slot: m.slot,
      offset: m.offset,
      ...describe(m.type, types, next),
    }));
  }
  if (t.key) out.key = describe(t.key, types, seen);
  if (t.value) out.value = describe(t.value, types, seen);
  if (t.base) out.base = describe(t.base, types, seen);
  return out;
}

function layoutOf(probe) {
  const raw = execFileSync('forge', ['inspect', probe, 'storageLayout', '--json'], {
    cwd: contractsDir,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const json = JSON.parse(raw);
  const root = json.storage.find((s) => s.label === 's');
  if (!root || root.slot !== '0' || root.offset !== 0) throw new Error(`${probe}: unexpected probe layout`);
  return describe(root.type, json.types);
}

const write = process.argv.includes('--write');
let drift = 0;
for (const { probe, file } of PROBES) {
  const current = `${JSON.stringify(layoutOf(probe), null, 2)}\n`;
  const target = resolve(layoutDir, file);
  if (write) {
    mkdirSync(layoutDir, { recursive: true });
    writeFileSync(target, current);
    process.stdout.write(`wrote layout/${file}\n`);
    continue;
  }
  if (!existsSync(target)) {
    process.stderr.write(`missing snapshot layout/${file} (run with --write after review)\n`);
    drift++;
    continue;
  }
  if (readFileSync(target, 'utf8') !== current) {
    process.stderr.write(`STORAGE LAYOUT DRIFT: ${file} differs from the compiled layout. An upgrade could corrupt state.\n`);
    drift++;
  } else {
    process.stdout.write(`layout OK: ${file}\n`);
  }
}
if (drift) process.exit(1);
