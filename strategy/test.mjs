/**
 * `pnpm test` for the strategy contracts: the unit tests (no fork) run whenever forge is installed; the
 * fork tests against the real chains run when their RPC urls (`MAINNET_RPC_URL`, `ARBITRUM_RPC_URL`,
 * `HYPEREVM_RPC_URL`) are present and SKIP otherwise, so the tests stay green on a machine without
 * them. The urls come from the environment, or from a `.env` beside this file (gitignored; a value
 * already in the environment wins).
 *
 * One build target (`paris`, see foundry.toml). The run: every contract's size, the storage layout, the
 * pins (the kernel, the registry, the builder and every chain's logics and modules, by
 * `script/Pins.s.sol`), the ABI files, the gas snapshot, the unit tests, then the fork runs
 * (`FORK_RUNS`: Ethereum, Arbitrum, HyperEVM, the cross-chain unwind on Ethereum and Arbitrum, Spark,
 * the debt routes on Ethereum's AAVE and Spark, WBTC on both Ethereum markets, the key's lever on every
 * launch pool), one summary line
 * counting what ran and what skipped.
 *
 * `node test.mjs --pin` rewrites `pins/pins.json` (see `pinAll`); without it every pin is recomputed and
 * compared, and the run fails on any drift. `node test.mjs --pin-abi` rewrites `abi/<Name>.json`, the
 * built ABI of every pinned contract and every member's code (see `pinAbis`), which off-chain encoders
 * are held to; without it every file is compared with the build, and the run fails on any drift
 * (`checkAbis`).
 * `node test.mjs --pin-layout` writes the storage layout of the contracts' first release to
 * `layout/Strategy.json` and `layout/Slots.json` (before the first deployment only).
 * `node test.mjs --pin-release <n>` writes release `n`'s creation code, layout and slots to
 * `releases/<n>/` (see `pinRelease`), which every later run holds against its frozen hash and against
 * this build's layout (`checkReleases`), and `test/compat/` replays. `node test.mjs --snapshot`
 * rewrites `snapshots/strategy.json`, the gas of each operation (see `runGas`).
 */
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const wanted = ['ARBITRUM_RPC_URL', 'HYPEREVM_RPC_URL', 'MAINNET_RPC_URL']

// The urls a `.env` beside this file carries, when there is one; the environment's own values win.
const ENV_FILE = resolve(here, '.env')
if (existsSync(ENV_FILE)) process.loadEnvFile(ENV_FILE)

// EIP-170 and EIP-3860: what a chain accepts
const RUNTIME_LIMIT = 24_576
const INIT_LIMIT = 49_152
// the code that ships is held to 20,480 runtime bytes, 4,096 under EIP-170: room for a later release to
// grow a contract without a split first
const SHIPPED_RUNTIME_LIMIT = 20_480

/**
 * A chain refuses runtime code over 24,576 bytes and init code over 49,152, but forge's test EVM deploys
 * either without complaint, so the size of every contract is measured before any test: a contract that
 * ships (declared under `src/`) at most `SHIPPED_RUNTIME_LIMIT` runtime bytes, a test-only one within
 * EIP-170, every one within EIP-3860. Exits on a violation.
 */
export const checkSizes = () => {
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
    console.error('strategy: forge build --sizes gave no sizes')
    process.exit(built.status || 1)
  }
  const shipped = sourceContracts()
  const limitOf = (name) => (shipped.has(name) ? SHIPPED_RUNTIME_LIMIT : RUNTIME_LIMIT)
  const over = Object.entries(sizes).filter(
    ([name, s]) => s.runtime_size > limitOf(name) || s.init_size > INIT_LIMIT,
  )
  for (const [name, s] of over)
    console.error(
      `strategy: ${name} is over the size limit: runtime ${s.runtime_size} B (limit ${limitOf(name)}), init ${s.init_size} B (limit ${INIT_LIMIT})`,
    )
  if (over.length > 0 || built.status !== 0) process.exit(1)
  // the largest of the contracts that ship, never a test fixture
  const [largest, most] = Object.entries(sizes)
    .filter(([name]) => shipped.has(name))
    .sort(([, a], [, b]) => b.runtime_size - a.runtime_size)[0] ?? ['none', { runtime_size: 0 }]
  console.log(
    `strategy: every shipped contract within ${SHIPPED_RUNTIME_LIMIT} B, every contract within EIP-170 and EIP-3860; the largest shipped, ${largest}, ${most.runtime_size} B (margin ${SHIPPED_RUNTIME_LIMIT - most.runtime_size} B)`,
  )
}

/** Every contract and library declared under `src/` (interfaces aside): the code that ships. */
const sourceContracts = () => {
  const names = new Set()
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const p = resolve(dir, entry.name)
      if (entry.isDirectory()) walk(p)
      else if (entry.name.endsWith('.sol'))
        for (const m of readFileSync(p, 'utf8').matchAll(
          /^\s*(?:abstract\s+)?(?:contract|library)\s+(\w+)/gm,
        ))
          names.add(m[1])
    }
  }
  walk(resolve(here, 'src'))
  return names
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)

/**
 * A contract's sequential storage as `forge inspect` gives it, normalised so two builds compare by
 * shape alone: the AST ids in type names are dropped and every type is expanded to its members.
 */
export const layoutOf = (name) => {
  const out = spawnSync('forge', ['inspect', name, 'storageLayout', '--json'], {
    cwd: here,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  })
  if (out.status !== 0) {
    process.stderr.write(out.stderr)
    console.error(`strategy: forge inspect ${name} storageLayout failed`)
    process.exit(1)
  }
  const raw = JSON.parse(out.stdout.slice(out.stdout.indexOf('{')))
  const norm = (t) => t.replace(/\)\d+(_storage|_memory_ptr|_calldata_ptr)?/g, ')$1')
  const expand = (t, seen = []) => {
    const d = raw.types[t]
    const e = { type: norm(t), encoding: d.encoding, bytes: d.numberOfBytes }
    if (seen.includes(t)) return e
    if (d.members)
      e.members = d.members.map((m) => ({
        label: m.label,
        slot: m.slot,
        offset: m.offset,
        ...expand(m.type, [...seen, t]),
      }))
    if (d.key) e.key = expand(d.key, [...seen, t])
    if (d.value) e.value = expand(d.value, [...seen, t])
    if (d.base) e.base = expand(d.base, [...seen, t])
    return e
  }
  // forge 1.10 also lists every ERC-7201 namespace a contract reaches, field by field, as entries typed
  // `erc7201(<id>)::…`: those are not sequential storage, and their slots are checked by the namespace
  // ids (`namespaceSlots`), so they are dropped here and the pinned layout keeps its meaning
  return (raw.storage ?? [])
    .filter((v) => !v.type.startsWith('erc7201('))
    .map((v) => ({
      label: v.label,
      slot: v.slot,
      offset: v.offset,
      ...expand(v.type),
    }))
}

const pinnedLayoutFile = resolve(here, 'layout/Strategy.json')
// the first release's file is frozen by its hash: re-pinning it is a decision, never a side effect
const LAYOUT_SHA256 = '672299eb8b5647506201db7eb36aebf161d52c780df070114964297890492234'

const pinnedSlotsFile = resolve(here, 'layout/Slots.json')
// the namespace ids and slots of the shared storage, the portfolio-margin leg's namespace included,
// frozen by their hash as the layout is
const SLOTS_SHA256 = 'a244b70800067c961e06ffdfe12ba554bde9d9db8e1c81da07e9f193a24e2b77'

/**
 * Every ERC-7201 namespace declared under `src/`: its id (`@custom:storage-location erc7201:<id>`) and
 * the `SLOT` constant of the library declaring it, by id, in id order.
 */
export const namespaceSlots = () => {
  const slots = {}
  const walk = (dir) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const p = resolve(dir, entry.name)
      if (entry.isDirectory()) walk(p)
      else if (entry.name.endsWith('.sol'))
        for (const lib of readFileSync(p, 'utf8')
          .split(/^library /m)
          .slice(1)) {
          const id = /@custom:storage-location erc7201:([\w.-]+)/.exec(lib)?.[1]
          const slot = /bytes32 internal constant SLOT = (0x[0-9a-fA-F]{64});/.exec(lib)?.[1]
          if (id && slot) slots[id] = slot.toLowerCase()
        }
    }
  }
  walk(resolve(here, 'src'))
  return Object.fromEntries(Object.entries(slots).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))
}

/**
 * The storage: no member keeps sequential storage (every field lives in an ERC-7201 namespace), and the
 * first release's namespaces, expanded by `test/LayoutProbe.sol`, equal the pinned file, each at the slot
 * pinned for its id (`layout/Slots.json`). `--pin-layout` writes both pinned files and exits. Exits on a
 * failure.
 */
export const checkLayout = () => {
  const probe = layoutOf('LayoutProbe')
  const slots = namespaceSlots()
  if (process.argv.includes('--pin-layout')) {
    mkdirSync(dirname(pinnedLayoutFile), { recursive: true })
    const text = `${JSON.stringify(probe, null, 2)}\n`
    writeFileSync(pinnedLayoutFile, text)
    const slotsText = `${JSON.stringify(slots, null, 2)}\n`
    writeFileSync(pinnedSlotsFile, slotsText)
    const sha = createHash('sha256').update(text).digest('hex')
    const slotsSha = createHash('sha256').update(slotsText).digest('hex')
    console.log(
      `strategy: the first release's layout pinned in layout/Strategy.json and layout/Slots.json; set LAYOUT_SHA256 to ${sha} and SLOTS_SHA256 to ${slotsSha}`,
    )
    process.exit(0)
  }
  const failures = MEMBER_CODE.filter((c) => layoutOf(c).length !== 0).map(
    (c) => `${c} has sequential storage`,
  )
  const text = existsSync(pinnedLayoutFile) ? readFileSync(pinnedLayoutFile, 'utf8') : ''
  if (createHash('sha256').update(text).digest('hex') !== LAYOUT_SHA256)
    failures.push("layout/Strategy.json is not the first release's pinned layout")
  else if (!same(JSON.parse(text), probe))
    failures.push("the namespaces differ from the first release's pinned layout")
  const slotsText = existsSync(pinnedSlotsFile) ? readFileSync(pinnedSlotsFile, 'utf8') : ''
  if (createHash('sha256').update(slotsText).digest('hex') !== SLOTS_SHA256)
    failures.push("layout/Slots.json is not the first release's pinned namespace slots")
  else {
    const pinned = JSON.parse(slotsText)
    for (const [id, slot] of Object.entries(pinned))
      if (slots[id] !== slot) failures.push(`namespace ${id} is not at its pinned slot ${slot}`)
    for (const id of Object.keys(slots))
      if (!(id in pinned)) failures.push(`namespace ${id} is not pinned (run --pin-layout)`)
  }
  for (const f of failures) console.error(`strategy: layout: ${f}`)
  if (failures.length > 0) process.exit(1)
  console.log(
    `strategy: no member keeps sequential storage; namespaces equal the first release's pinned layout (${probe.length}), each at its pinned slot (${Object.keys(slots).length})`,
  )
}

const releasesDir = resolve(here, 'releases')

/**
 * The code of a release, as `--pin-release` writes it: every logic and module of every member type (the
 * kernel, the registry and the builder are fixed, never released). Each is pinned as its creation code:
 * the constructor's arguments (the chain's USDC, the venue's addresses, each module's address and code
 * hash) are baked into the runtime code as immutables, so a release is replayed by deploying its
 * creation code with the arguments of the world that replays it.
 */
export const RELEASE_CODE = [
  'Hub',
  'HubFee',
  'HubUnwind',
  'HubOwner',
  'HubValue',
  'AaveV3Leg',
  'AaveV3LegMarket',
  'AaveV3LegUnwindDebt',
  'AaveV3LegUnwindResidue',
  'AaveV3LegReadings',
  'AaveV3LegRewards',
  'AaveV3LegLever',
  'HyperliquidLeg',
  'HyperliquidLegRoute',
  'HyperliquidLegUnwind',
  'HyperliquidLegMargin',
  'LegOwner',
]

/**
 * The code of a member type written after the last release: in no release yet, so pinned by none, and
 * checked like a release's until a release takes it (then it moves to `RELEASE_CODE`).
 */
export const UNRELEASED_CODE = [
  'HyperliquidPortfolioMarginLeg',
  'HyperliquidPortfolioMarginLegRoute',
  'HyperliquidPortfolioMarginLegUnwind',
  'HyperliquidPortfolioMarginLegMargin',
]

/**
 * The members' code: none may keep sequential storage (a proxy runs it). The kernel runs in every
 * member's storage; each logic and its modules (every release's code, so a module a release adds is
 * checked without a second list, and the code no release holds yet) run under it.
 */
export const MEMBER_CODE = ['Kernel', ...RELEASE_CODE, ...UNRELEASED_CODE]

/** Every member type's logic: each release holds all three. */
const RELEASE_LOGICS = ['Hub', 'AaveV3Leg', 'HyperliquidLeg']

/**
 * Each pinned release, frozen by the hash of its files (`releaseHash`): a release is history, and
 * re-pinning one is a decision, never a side effect.
 */
const RELEASES = {
  1: '8d5023d1ce67e85e0a1604e95a43c052a0b61484c76c85fdd261753f49072b9b',
  2: 'c4093d85a813ee9ba86a072848ce0acc3d294e877dd58306fac88735beddfbb7',
}

/** The sha256 of a release's files, by name, in name order. */
const releaseHash = (dir) => {
  const h = createHash('sha256')
  for (const name of readdirSync(dir).sort())
    h.update(`${name}\n`).update(readFileSync(resolve(dir, name)))
  return h.digest('hex')
}

/**
 * `--pin-release <n>`: release `n`'s files from this build, into `releases/<n>/`: each contract's
 * creation code (`<Contract>.hex`), the list (`manifest.json`), the namespaces' layout and slots as the
 * layout check computes them (`layout.json`, `slots.json`). Builds, writes and exits; refuses a release
 * already pinned.
 */
const pinRelease = (n) => {
  if (!/^[1-9]\d*$/.test(n ?? '')) {
    console.error('strategy: --pin-release needs a release number')
    process.exit(1)
  }
  const dir = resolve(releasesDir, n)
  if (existsSync(dir)) {
    console.error(`strategy: releases/${n} is pinned already; a release is never re-pinned`)
    process.exit(1)
  }
  const built = spawnSync('forge', ['build'], { cwd: here, encoding: 'utf8' })
  if (built.status !== 0) {
    process.stderr.write(built.stdout + built.stderr)
    process.exit(built.status || 1)
  }
  mkdirSync(dir, { recursive: true })
  for (const name of RELEASE_CODE) {
    const artifact = JSON.parse(readFileSync(resolve(here, `out/${name}.sol/${name}.json`), 'utf8'))
    const code = artifact.bytecode.object
    if (!/^0x([0-9a-f]{2})+$/.test(code)) {
      console.error(`strategy: ${name}'s creation code is not plain hex (a library to link?)`)
      process.exit(1)
    }
    writeFileSync(resolve(dir, `${name}.hex`), `${code}\n`)
  }
  writeFileSync(
    resolve(dir, 'manifest.json'),
    `${JSON.stringify({ release: Number(n), contracts: RELEASE_CODE }, null, 2)}\n`,
  )
  writeFileSync(
    resolve(dir, 'layout.json'),
    `${JSON.stringify(layoutOf('LayoutProbe'), null, 2)}\n`,
  )
  writeFileSync(resolve(dir, 'slots.json'), `${JSON.stringify(namespaceSlots(), null, 2)}\n`)
  console.log(
    `strategy: release ${n} pinned in releases/${n}; set RELEASES[${n}] to ${releaseHash(dir)}`,
  )
  process.exit(0)
}

/**
 * Every pinned release against its frozen hash and against this build: its files exactly its manifest's
 * contracts (each parsing as creation code) and its layout and slots, every member type's logic among
 * them; and its layout a prefix of today's: each of its namespaces still at its slot, with its fields,
 * in order, the first fields of today's. `probe` is today's layout. Exits on a failure.
 */
export const checkReleases = (probe = layoutOf('LayoutProbe')) => {
  const failures = []
  const pinned = existsSync(releasesDir) ? readdirSync(releasesDir).sort((a, b) => Number(a) - Number(b)) : []
  for (const n of Object.keys(RELEASES))
    if (!pinned.includes(n)) failures.push(`release ${n} is not pinned in releases/${n}`)
  // releases 1 to n, none missing: the scripts count them up from 1 and would stop at a gap
  pinned.forEach((n, i) => {
    if (n !== String(i + 1)) failures.push(`releases/ is not 1 to ${pinned.length}: ${pinned.join(', ')}`)
  })
  const slots = namespaceSlots()
  for (const n of pinned) {
    const dir = resolve(releasesDir, n)
    if (!(n in RELEASES)) {
      failures.push(`releases/${n} is not frozen in RELEASES (set it to ${releaseHash(dir)})`)
      continue
    }
    if (releaseHash(dir) !== RELEASES[n])
      failures.push(`releases/${n} is not release ${n} as pinned`)
    let manifest, layout, relSlots
    try {
      manifest = JSON.parse(readFileSync(resolve(dir, 'manifest.json'), 'utf8'))
      layout = JSON.parse(readFileSync(resolve(dir, 'layout.json'), 'utf8'))
      relSlots = JSON.parse(readFileSync(resolve(dir, 'slots.json'), 'utf8'))
    } catch {
      failures.push(`releases/${n}: its manifest, layout or slots do not parse`)
      continue
    }
    const want = [
      ...manifest.contracts.map((c) => `${c}.hex`),
      'layout.json',
      'manifest.json',
      'slots.json',
    ]
    if (manifest.release !== Number(n) || !same(readdirSync(dir).sort(), want.sort()))
      failures.push(`releases/${n}: its files are not its manifest's`)
    for (const logic of RELEASE_LOGICS)
      if (!manifest.contracts.includes(logic)) failures.push(`releases/${n}: no ${logic}`)
    for (const c of manifest.contracts) {
      const file = resolve(dir, `${c}.hex`)
      if (existsSync(file) && !/^0x([0-9a-f]{2})+\n$/.test(readFileSync(file, 'utf8')))
        failures.push(`releases/${n}/${c}.hex is not creation code`)
    }
    for (const [id, slot] of Object.entries(relSlots))
      if (slots[id] !== slot) failures.push(`releases/${n}: namespace ${id} moved from ${slot}`)
    for (const ns of layout) {
      const now = probe.find((v) => v.label === ns.label)
      if (!now || now.type !== ns.type) {
        failures.push(`releases/${n}: namespace ${ns.label} is gone or changed type`)
        continue
      }
      const fields = ns.members ?? []
      if (!same(fields, (now.members ?? []).slice(0, fields.length)))
        failures.push(`releases/${n}: namespace ${ns.label}'s fields are not a prefix of today's`)
    }
  }
  for (const f of failures) console.error(`strategy: releases: ${f}`)
  if (failures.length > 0) process.exit(1)
  console.log(`strategy: releases in step: ${pinned.join(', ')}, each a prefix of today's layout`)
}

const pinsFile = resolve(here, 'pins/pins.json')

/**
 * The pins as `script/Pins.s.sol` computes them from this build and the launch profiles' files: its
 * `PIN <name> <value>` lines as an object, a dotted name nested, a `[…]` value a list. Runs on no chain.
 */
export const pinsFromScript = () => {
  const out = spawnSync('forge', ['script', 'script/Pins.s.sol'], {
    cwd: here,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
  const pins = {}
  for (const line of out.stdout.split('\n')) {
    const m = /^\s*PIN ([A-Za-z0-9_.]+) (\S+)\s*$/.exec(line)
    if (!m) continue
    const path = m[1].split('.')
    const list = /^\[(.*)\]$/.exec(m[2])
    let at = pins
    for (const key of path.slice(0, -1)) {
      at[key] ??= {}
      at = at[key]
    }
    at[path.at(-1)] = list ? (list[1] === '' ? [] : list[1].split(',')) : m[2]
  }
  if (out.status !== 0 || pins.BUILDER === undefined) {
    process.stderr.write(out.stdout + out.stderr)
    console.error('strategy: script/Pins.s.sol failed')
    process.exit(out.status || 1)
  }
  return pins
}

/** `--pin`: every piece's address and code hash and the profiles' ids, into `pins/pins.json`. */
const pinAll = () => {
  const pins = pinsFromScript()
  mkdirSync(dirname(pinsFile), { recursive: true })
  writeFileSync(pinsFile, `${JSON.stringify(pins, null, 2)}\n`)
  console.log(
    `strategy: pins/pins.json written: the kernel ${pins.KERNEL}, the registry ${pins.REGISTRY}, the builder ${pins.BUILDER}`,
  )
}

/** The pins against what the sources build, recomputed on every run. Writes nothing; exits on a difference. */
export const checkPins = () => {
  const pins = pinsFromScript()
  const pinned = existsSync(pinsFile) ? JSON.parse(readFileSync(pinsFile, 'utf8')) : {}
  const stale = []
  const walk = (want, got, at) => {
    for (const [k, v] of Object.entries(want)) {
      const name = at ? `${at}.${k}` : k
      if (v && typeof v === 'object' && !Array.isArray(v)) walk(v, got?.[k], name)
      else if (!same(got?.[k], v)) stale.push(`pins/pins.json ${name} is not ${JSON.stringify(v)}`)
    }
    for (const k of Object.keys(got ?? {}))
      if (!(k in want)) stale.push(`pins/pins.json has an unknown pin ${at ? `${at}.${k}` : k}`)
  }
  walk(pins, pinned, '')
  for (const f of stale) console.error(`strategy: pins stale: run node test.mjs --pin (${f})`)
  if (stale.length > 0) process.exit(1)
  console.log(
    `strategy: pins in step: the kernel ${pins.KERNEL}, the registry ${pins.REGISTRY}, the builder ${pins.BUILDER}, ${pins.PROFILES.length} profiles`,
  )
}

const abiDir = resolve(here, 'abi')

/**
 * Every contract the pins name, once each, in name order: a chain's entry, shared or in one of its
 * `releases`, is a contract's name, or a deployment of one for a market, named with the market's suffix
 * (`AaveV3LegEthereum`, `AaveV3LegMarketSpark`). Exits on an
 * entry that names no contract under `src/`.
 */
export const pinnedContracts = () => {
  const pins = JSON.parse(readFileSync(pinsFile, 'utf8'))
  const source = sourceContracts()
  const names = new Set()
  for (const chain of Object.values(pins)) {
    if (!chain || typeof chain !== 'object' || Array.isArray(chain)) continue
    const { releases = {}, ...shared } = chain
    const entries = [shared, ...Object.values(releases)].flatMap((pieces) => Object.keys(pieces))
    for (const entry of entries) {
      const name = source.has(entry) ? entry : entry.replace(/(Ethereum|Spark)$/, '')
      if (!source.has(name)) {
        console.error(`strategy: abi: the pin ${entry} names no contract under src/`)
        process.exit(1)
      }
      names.add(name)
    }
  }
  return [...names].sort()
}

/**
 * Every contract whose ABI is committed: the pinned contracts and every member's code, once each, in
 * name order. Off-chain encoders need calls for every member's code, deployed or not; the pins say
 * what is deployed.
 */
export const abiContracts = () => [...new Set([...pinnedContracts(), ...MEMBER_CODE])].sort()

/** A built ABI as the committed file holds it: the `abi` array alone, in a fixed order. */
const abiText = (name) => {
  const artifact = JSON.parse(readFileSync(resolve(here, `out/${name}.sol/${name}.json`), 'utf8'))
  const keyOf = (item) => `${item.type} ${item.name ?? ''} ${JSON.stringify(item.inputs ?? [])}`
  // by code point, not by locale: the same bytes on every machine
  const abi = [...artifact.abi].sort((a, b) =>
    keyOf(a) < keyOf(b) ? -1 : keyOf(a) > keyOf(b) ? 1 : 0,
  )
  return `${JSON.stringify(abi, null, 2)}\n`
}

/** `--pin-abi`: each contract's ABI from this build, into `abi/<Name>.json`, and nothing else. */
const pinAbis = () => {
  const names = abiContracts()
  mkdirSync(abiDir, { recursive: true })
  for (const file of readdirSync(abiDir))
    if (!names.includes(file.replace(/\.json$/, ''))) rmSync(resolve(abiDir, file))
  for (const name of names) writeFileSync(resolve(abiDir, `${name}.json`), abiText(name))
  console.log(`strategy: abi/ written: ${names.length} contracts`)
}

/**
 * `test_abi_files_match_build`: the committed ABI files, what off-chain encoders are held to, against
 * this build: one per contract, each equal to its built ABI. Writes nothing; exits on a
 * difference.
 */
export const checkAbis = () => {
  const names = abiContracts()
  const files = existsSync(abiDir) ? readdirSync(abiDir).sort() : []
  const stale = []
  for (const name of names) {
    const file = resolve(abiDir, `${name}.json`)
    if (!existsSync(file)) stale.push(`abi/${name}.json is missing`)
    else if (readFileSync(file, 'utf8') !== abiText(name))
      stale.push(`abi/${name}.json differs from the build`)
  }
  for (const file of files)
    if (!names.includes(file.replace(/\.json$/, ''))) stale.push(`abi/${file} names no contract`)
  for (const f of stale)
    console.error(`strategy: test_abi_files_match_build: ${f} (run node test.mjs --pin-abi)`)
  if (stale.length > 0) process.exit(1)
  console.log(`strategy: ABI files in step: ${names.length} contracts`)
}

const snapshotFile = resolve(here, 'snapshots/strategy.json')

/**
 * The gas of each operation (`test/Gas.t.sol`, on the three real chains at once, each external call its
 * own transaction), checked against `snapshots/strategy.json`: any difference fails the run.
 * `--snapshot` rewrites the file and exits. Skipped, loudly, without the Ethereum and Arbitrum urls
 * (HyperEVM falls back to its public endpoint). Prints the creation and the Circle send gas figures.
 */
export const runGas = () => {
  const rewrite = process.argv.includes('--snapshot')
  const missing = ['MAINNET_RPC_URL', 'ARBITRUM_RPC_URL'].filter((u) => !process.env[u])
  if (missing.length > 0) {
    if (rewrite) {
      console.error(`strategy: --snapshot needs ${missing.join(', ')}`)
      process.exit(1)
    }
    console.log(`strategy: gas: skipped, no fork url (${missing.join(', ')})`)
    return
  }
  // forge writes the group's file with whatever the run measured, a failed or partial run included: the
  // file is kept as it was unless a --snapshot run measured every operation
  const before = readFileSync(snapshotFile, 'utf8')
  const keep = () => writeFileSync(snapshotFile, before)
  const out = spawnSync(
    'forge',
    [
      'test',
      '--match-contract',
      '^StrategyGas',
      '--isolate',
      '--gas-snapshot-check',
      rewrite ? 'false' : 'true',
    ],
    { cwd: here, encoding: 'utf8', env: process.env, maxBuffer: 256 * 1024 * 1024 },
  )
  const text = hideUrls(`${out.stdout ?? ''}${out.stderr ?? ''}`)
  const counts = [...text.matchAll(/(\d+) tests passed, (\d+) failed, (\d+) skipped/g)].at(-1)
  if (out.status !== 0 || !counts) {
    process.stdout.write(`${text.split('\n').filter(keepLine).join('\n')}\n`)
    keep()
    console.error('strategy: the gas snapshot failed (snapshots/strategy.json left as it was)')
    process.exit(out.status || 1)
  }
  if (Number(counts[1]) === 0) {
    // every test skipped itself: a chain's node did not answer
    keep()
    if (rewrite) {
      console.error('strategy: --snapshot needs all three chains to answer')
      process.exit(1)
    }
    console.log('strategy: gas: skipped, a chain did not answer')
    return
  }
  if (rewrite && Number(counts[3]) > 0) {
    // a chain skipped part of the run: its operations would be missing from the file
    keep()
    console.error(
      'strategy: --snapshot needs every gas test to run (snapshots/strategy.json left as it was)',
    )
    process.exit(1)
  }
  if (rewrite) {
    console.log('strategy: snapshots/strategy.json rewritten')
    process.exit(0)
  }
  keep()
  const figures = JSON.parse(readFileSync(snapshotFile, 'utf8'))
  const create = Number(figures.create_hub) + Number(figures.create_remote_aave)
  console.log(
    `strategy: gas snapshot in step (${Object.keys(figures).length} operations); create_hub + create_remote_aave ${create}; hub_send_cctp ${figures.hub_send_cctp} (standard)`,
  )
}

/** The flags that write a pinned file. */
const PIN_FLAGS = ['--pin', '--pin-abi', '--pin-layout', '--pin-release']

const main = () => {
  if (spawnSync('forge', ['--version'], { stdio: 'ignore' }).status !== 0) {
    console.log('strategy: tests skipped — forge is not installed')
    process.exit(0)
  }
  if (!existsSync(resolve(here, 'dependencies'))) {
    const dep = spawnSync('forge', ['soldeer', 'install'], { cwd: here, stdio: 'inherit' })
    if (dep.status !== 0) process.exit(dep.status ?? 1)
  }

  // a pin is written from a clean build: an incremental via-IR build may emit other bytecode
  if (PIN_FLAGS.some((flag) => process.argv.includes(flag))) {
    const clean = spawnSync('forge', ['build', '--force'], { cwd: here, encoding: 'utf8' })
    if (clean.status !== 0) {
      process.stderr.write(clean.stdout + clean.stderr)
      process.exit(clean.status || 1)
    }
  }
  if (process.argv.includes('--pin-release'))
    pinRelease(process.argv[process.argv.indexOf('--pin-release') + 1])
  checkSizes()
  if (process.argv.includes('--pin-abi')) {
    pinAbis()
    process.exit(0)
  }
  checkLayout()
  checkReleases()
  if (process.argv.includes('--pin')) {
    pinAll()
    process.exit(0)
  }
  checkPins()
  checkAbis()
  runGas()

  const unit = spawnSync('forge', ['test', '-vv', '--no-match-contract', 'Fork|Gas'], {
    cwd: here,
    stdio: 'inherit',
  })
  if (unit.status !== 0) process.exit(unit.status ?? 1)
  process.exit(runForks())
}

/**
 * The fork runs, each its chains' urls: a run whose url is missing still runs, and its tests skip
 * themselves (as they do when a node does not answer at the pinned block). HyperEVM falls back to its
 * public endpoint in the tests; Ethereum has no fallback, since its public node serves no archive state.
 */
export const FORK_RUNS = [
  { name: 'Ethereum', match: '^ForkEthereum', urls: ['MAINNET_RPC_URL'] },
  { name: 'Arbitrum', match: '^ForkArbitrum', urls: ['ARBITRUM_RPC_URL'] },
  { name: 'HyperEVM', match: '^ForkHyperEvm', urls: [] },
  {
    name: 'Ethereum + Arbitrum',
    match: '^ForkUnwind',
    urls: ['MAINNET_RPC_URL', 'ARBITRUM_RPC_URL'],
  },
  { name: 'Spark', match: '^ForkSpark', urls: ['MAINNET_RPC_URL'] },
  { name: 'Debt routes', match: '^ForkDebtRoutes', urls: ['MAINNET_RPC_URL'] },
  { name: "Ethereum's AAVE", match: '^ForkAaveEthereum', urls: ['MAINNET_RPC_URL'] },
  { name: 'WBTC on Ethereum', match: '^ForkWbtc', urls: ['MAINNET_RPC_URL'] },
  { name: 'The lever', match: '^ForkLever', urls: ['MAINNET_RPC_URL', 'ARBITRUM_RPC_URL'] },
]

/** A line of forge's output the fork runs keep: not the deployment script's own log of each piece. */
const keepLine = (line) =>
  !/^\s+(\w+ (already )?deployed at 0x[0-9a-fA-F]{40}|chain \d+|now, from ADMIN.*|\w+ 0x[0-9a-fA-F]{40})$/.test(
    line,
  )

/** Every url in `text` hidden: the environment's own, and any other. */
export const hideUrls = (text) => {
  let out = text
  const secrets = new Set([...wanted.map((name) => process.env[name]).filter(Boolean)])
  for (const value of secrets) out = out.split(value).join('<url>')
  return out.replace(/\b(?:https?|wss?):\/\/[^\s"'<>]+/gi, '<url>')
}

/** Runs every fork run in `runs` (`FORK_RUNS` by default); prints one summary line; returns the exit
 *  status. */
export const runForks = (runs = FORK_RUNS) => {
  let ran = 0
  let skipped = 0
  let failed = false
  const notes = []
  for (const run of runs) {
    const missing = run.urls.filter((u) => !process.env[u])
    const out = spawnSync('forge', ['test', '-vv', '--match-contract', run.match], {
      cwd: here,
      encoding: 'utf8',
      env: process.env,
      maxBuffer: 256 * 1024 * 1024,
    })
    const text = hideUrls(`${out.stdout ?? ''}${out.stderr ?? ''}`)
    process.stdout.write(`${text.split('\n').filter(keepLine).join('\n')}\n`)
    const counts = [...text.matchAll(/(\d+) tests passed, (\d+) failed, (\d+) skipped/g)].at(-1)
    if (out.status !== 0 || !counts) failed = true
    const [passed, failures, skips] = counts ? counts.slice(1).map(Number) : [0, 0, 0]
    ran += passed + failures
    skipped += skips
    notes.push(
      `${run.name}: ${passed + failures} run, ${skips} skipped${missing.length ? ` (no ${missing.join(', ')})` : ''}`,
    )
  }
  console.log(`strategy: fork tests: ${ran} run, ${skipped} skipped; ${notes.join('; ')}`)
  return failed ? 1 : 0
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main()
