#!/usr/bin/env node
/**
 * Contract size budget guard (Phase 4, P4-01/P4-02).
 *
 * Builds with the committed Foundry profile and fails when a production contract exceeds its
 * budget. The budget is stricter than EIP-170 (runtime 24,576 bytes) and EIP-3860 (initcode
 * 49,152 bytes) so that audit fixes keep deployable headroom. It never changes Foundry's own
 * code size limit; the absolute limits are checked as well.
 *
 * Usage: node scripts/check-contract-sizes.mjs [--json]
 * Read-only apart from Foundry's normal build output in out/ and cache/.
 */
import { execFileSync } from 'node:child_process';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const EIP170_RUNTIME = 24_576;
const EIP3860_INITCODE = 49_152;

/**
 * Budgets (ADR-79). GpuEscrow keeps at least 900 bytes of runtime headroom after the P4-01
 * refactor; PayRouter and ProviderRegistry keep at least 4 KiB. Raise a budget only with a
 * reviewed ADR, never to make a failing build pass.
 */
const BUDGETS = {
  GpuEscrow: { runtime: EIP170_RUNTIME - 900, init: EIP3860_INITCODE },
  PayRouter: { runtime: EIP170_RUNTIME - 4096, init: EIP3860_INITCODE },
  ProviderRegistry: { runtime: EIP170_RUNTIME - 4096, init: EIP3860_INITCODE },
};

const raw = execFileSync('forge', ['build', '--sizes', '--json'], {
  cwd: root,
  encoding: 'utf8',
  stdio: ['ignore', 'pipe', 'pipe'],
  maxBuffer: 16 * 1024 * 1024,
});
const start = raw.indexOf('{');
const sizes = JSON.parse(raw.slice(start));

const rows = [];
let failures = 0;
for (const [name, budget] of Object.entries(BUDGETS)) {
  const s = sizes[name];
  if (!s) {
    process.stderr.write(`missing size entry for ${name}\n`);
    failures++;
    continue;
  }
  const ok =
    s.runtime_size <= budget.runtime &&
    s.init_size <= budget.init &&
    s.runtime_size <= EIP170_RUNTIME &&
    s.init_size <= EIP3860_INITCODE;
  if (!ok) failures++;
  rows.push({
    contract: name,
    runtime: s.runtime_size,
    runtimeBudget: budget.runtime,
    runtimeHeadroomToEip170: EIP170_RUNTIME - s.runtime_size,
    init: s.init_size,
    initBudget: budget.init,
    status: ok ? 'OK' : 'OVER BUDGET',
  });
}

if (process.argv.includes('--json')) {
  process.stdout.write(`${JSON.stringify(rows, null, 2)}\n`);
} else {
  for (const r of rows) {
    process.stdout.write(
      `${r.status.padEnd(11)} ${r.contract.padEnd(17)} runtime ${r.runtime} / budget ${r.runtimeBudget} (EIP-170 headroom ${r.runtimeHeadroomToEip170}), init ${r.init} / ${r.initBudget}\n`,
    );
  }
}
if (failures) process.exit(1);
