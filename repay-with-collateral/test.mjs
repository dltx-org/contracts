/**
 * `pnpm test` for the receiver: Foundry fork tests against the real pools. They run when the RPC urls
 * (`ARBITRUM_RPC_URL`, `MAINNET_RPC_URL`) are present and SKIP otherwise, so the tests stay green on a
 * machine without them. The urls come from the environment, or from a `.env` beside this file
 * (gitignored; a value already in the environment wins).
 */
import { spawnSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const wanted = ['ARBITRUM_RPC_URL', 'MAINNET_RPC_URL']

// The urls a `.env` beside this file carries, when there is one; the environment's own values win.
const ENV_FILE = resolve(here, '.env')
if (existsSync(ENV_FILE)) process.loadEnvFile(ENV_FILE)

if (spawnSync('forge', ['--version'], { stdio: 'ignore' }).status !== 0) {
  console.log('repay-with-collateral: tests skipped — forge is not installed')
  process.exit(0)
}
if (!existsSync(resolve(here, 'dependencies'))) {
  const dep = spawnSync('forge', ['soldeer', 'install'], { cwd: here, stdio: 'inherit' })
  if (dep.status !== 0) process.exit(dep.status ?? 1)
}
// EIP-170 and EIP-3860: a chain refuses runtime code over 24,576 bytes and init code over 49,152, but
// forge's test EVM deploys either without complaint, so a contract can pass every test here and still
// revert on deployment. Every contract's size is measured before any test, with or without the RPC urls.
const RUNTIME_LIMIT = 24_576
const INIT_LIMIT = 49_152
const built = spawnSync('forge', ['build', '--sizes', '--json'], {
  cwd: here,
  encoding: 'utf8',
  maxBuffer: 64 * 1024 * 1024,
})
let sizes
try {
  sizes = JSON.parse(built.stdout.slice(Math.max(0, built.stdout.indexOf('{'))))
} catch {
  process.stderr.write(built.stdout + built.stderr)
  console.error('repay-with-collateral: forge build --sizes gave no sizes')
  process.exit(built.status || 1)
}
const over = Object.entries(sizes).filter(
  ([, s]) => s.runtime_size > RUNTIME_LIMIT || s.init_size > INIT_LIMIT,
)
for (const [name, s] of over)
  console.error(
    `repay-with-collateral: ${name} is over the size limit: runtime ${s.runtime_size} B (limit ${RUNTIME_LIMIT}), init ${s.init_size} B (limit ${INIT_LIMIT})`,
  )
if (over.length > 0 || built.status !== 0) process.exit(1)
const [largest, most] = Object.entries(sizes).sort(
  ([, a], [, b]) => b.runtime_size - a.runtime_size,
)[0]
console.log(
  `repay-with-collateral: every contract within EIP-170 and EIP-3860; the largest, ${largest}, ${most.runtime_size} B (margin ${RUNTIME_LIMIT - most.runtime_size} B)`,
)
const missing = wanted.filter((k) => !process.env[k])
if (missing.length > 0) {
  // the pinned build needs no fork: a source or profile change must still fail here, not at the deploy;
  // nor does the accounting model (mock tokens, pool and router), nor the converted debt on its mocks
  console.log(
    `repay-with-collateral: fork tests skipped — ${missing.join(', ')} not set; the pin checks, the accounting model and the converted debt's mocks run`,
  )
  const pins = spawnSync(
    'forge',
    [
      'test',
      '--match-contract',
      '^(PinnedTest|AccountingTest|ConvertedTest)$',
      '--no-match-test',
      'arbitrum',
    ],
    { cwd: here, stdio: 'inherit' },
  )
  process.exit(pins.status ?? 1)
}
const run = spawnSync('forge', ['test', '-vv'], { cwd: here, stdio: 'inherit' })
process.exit(run.status ?? 1)
