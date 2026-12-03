# strategy

The DLTX contracts: the kernel, the registry and the builder (one address on every chain), and
a strategy's members on them: its hub, on the chain its kind names, and its legs (the AAVE V3 family leg, the Hyperliquid
leg). A strategy is owned directly by the user's wallet. One Foundry project. The function reference
is published on docs.dltx.org. Not yet deployed.

One build target (`paris`, `foundry.toml`): the same bytes on Ethereum, Arbitrum and HyperEVM.

## The contracts

| Contract | Runs on | What it is |
|---|---|---|
| `Kernel` (`src/kernel`) | every chain, one address | The one fixed upgrade mechanism under every member: immutable, it runs in the member's storage behind a `MemberProxy`, holds the member's owner, registry, line and release, answers its own selectors (initialise, an upgrade or a registry migration, the owner's Stop, the transfer of the member's ownership) and delegates every other call to the member's current logic under a guard that reverts any change to the implementation slot or to its five fixed words (the owner, the creator and the owner's generation among them). Owner-only, applied when the owner calls or its signature is relayed; a migration only to a registry that has not stopped the member's group; a transfer only with the new owner's signature too. |
| `MemberProxy` (`src/kernel`) | every chain | The fixed ERC-1967 proxy of every member: no constructor argument, its implementation the kernel for good. `ProxyInitCode.sol` pins its init code. |
| `Registry` (`src/registry`) | every chain, one address | The generic registry: entries (kinds, releases, profiles, successors, any other category a reader names) listed by the admin in one call, plus execution keys, check-ins and the fee address. It interprets no entry and starts empty. |
| `Builder` (`src/builder`) | every chain, one address | Creates every member of every kind at `CREATE2(builder, keccak256(abi.encode(owner, configHash, index)), proxy init-code hash)`. `create` (the hub's chain, the owner's own transaction, signed `Create(configHash, Run)` with run 1) creates the local members, relays the run and its signature to each leg among them, funds the hub in the token its named logic answers (`fundingToken()`, its chain's USDC; a permit tried first) and starts its first run in the run's group; `createRemote(owner, c, index)` (anyone, every other chain of the kind) creates one remote member a call, so a chain holding several legs never needs more than half its smallest block for one, and the same run is relayed to those legs. A kind with a member off the hub's chain takes only the owner's ECDSA signature; a kind on one chain also its ERC-1271. |
| `Hub` + `HubFee`, `HubUnwind`, `HubOwner`, `HubValue` | Ethereum and Arbitrum (none on HyperEVM: a hub there is over the gas bar), built with the chain's USDC and sequencer feed | The strategy's account: no market position; it adds capital to the legs, stores their reports, values the strategy, charges the performance fee (DLTX's one fee) within its cap, and pays only the owner's wallet. The value module holds the valuation (the pins, the snapshot, the value, the preview, the price reads) and the hub's views; the fee module the fees, the collect and the profile; the unwind module the stop and the unwind; the owner module the owner's calls and signed messages at the hub (capital, withdrawal requests, its Allow, its settings and the profile switch, the payout settings), and every selector the others do not claim. |
| `AaveV3Leg` + `AaveV3LegMarket`, `AaveV3LegUnwindDebt`, `AaveV3LegUnwindResidue`, `AaveV3LegReadings`, `AaveV3LegRewards` | Arbitrum and Ethereum | The long: an AAVE V3 position, one code for every AAVE V3 family market and every asset. The market is deployment data (`AaveDeployment`), the asset its section of the profile, the Uniswap pools its sales may use the owner's signed pool set, and its debt the owner's signed debt route: USDC borrowed as it is (`DIRECT`), or USDS converted to and from USDC at par through Sky's PSM wrapper (`PSM`). It runs on Arbitrum (member type 2, with its rewards path and sequencer feed), and on Ethereum as two deployments of the same code: AAVE V3 (type 4) and Spark (type 5, no virtual accounting), each with its own receiver and a 100 bp ceiling on the owner's oracle bound. |
| `HyperliquidLeg` + `HyperliquidLegRoute`, `HyperliquidLegUnwind`, `HyperliquidLegMargin` | HyperEVM | The short: the contract is the Hyperliquid account, trading only through its own CoreWriter (no trading agent; at most the keyless referral's agent, if the owner opted in), IOC within bands, a leverage cap and a daily growth budget. |
| `LegOwner` | every leg chain, one code | The legs' owner module, the default module of both leg types: the owner's run, its Allow and the leg's own settings, beside its hub or on another chain alike, each by the owner's call on the leg's chain or by a signed message anyone relays. |
| `MemberBase`, `MemberState` | every chain | What every member shares: its initialisation by the kernel (`kernelInit`), readiness, runs and stops, money between members, Circle's messages, the escape hatch, and the module routing. |

## Decisions, in plain words

- **The owner is one wallet at a time.** The kernel holds it. A member obeys it by call on its own chain
  (the hub: `addCapital(amount, group)`, `requestWithdraw`, `allow`, `setSetting`, `setPayout`; a leg:
  `recordRunByOwner`, `allow`, `setSetting`), by a signed message anyone relays (each of those but
  `addCapital` and `setPayout` at the hub, every one at a leg: named to one member on its chain at its
  owner generation, before its deadline, a nonce above the last used there, but the run's, whose run
  number is its stream) and through the
  kernel (upgrades, and the Stop, by call or signature). It pays only its members, its venues, DLTX's fee
  address within the compiled caps and (the hub only) the owner's wallet.
- **One owner Stop, at every member, through the kernel.** One signature names any members, each at the
  run it records, its count of stops and its owner generation; anyone relays it, or the owner calls
  `ownerStop()`. A member already stopped, or a leg with no run, refuses it; a Stop applied raises the
  count, so it acts once, and an Allow (which keeps the count) makes the next Stop act. It takes no owner
  nonce.
- **One owner rule at every member.** Each member checks its owner itself, beside its hub or on another
  chain alike: the hub's `allow` and `setSetting` act at the hub only, each leg takes its own. The Allow
  is one rule everywhere (`allow(runEpoch, stopCount)` by call, `allowSigned` relayed): the member's
  recorded run (`WrongRun`), its count of stops now (`StaleStop`), the owner nonce. The one change that
  reaches several members is the profile switch: the hub's `PROFILE` setting moves the hub's pins and
  every AAVE V3 family leg on the hub's chain, only when each has the hub's owner and owner generation,
  each leg checking the hub's in turn (`OwnersDiffer`); a leg beside its hub refuses its own `PROFILE`.
- **Five members at most.** `MAX_MEMBERS` (`Types.sol`) is 5: the hub and up to 4 legs, any number of
  them on the hub's chain. The builder refuses a larger kind, and every fixed array a member keeps per
  link is sized by it, so the hub's loops over its legs stay bounded.
- **The owner can change, by two signatures.** A `Transfer` naming the hub and every member, signed by
  the owner and the new wallet (by ECDSA, or by ERC-1271 for a strategy on one chain), switches each
  member on its own, one owner generation higher: every message signed for an earlier generation dies
  there, a transfer back included. The hub drops the withdraw request. A member's creator, and so its
  address, never changes; the owner nonce and the upgrade nonce go on.
- **Create is one transaction** on the hub's chain. The configuration names a kind, a profile and each
  member's release; every local member's named release must be its line's newest, and each remote member
  starts on exactly its named release. Each logic validates itself in `kernelInit` (its type, its chain,
  its section of the profile, its parameters), each leg beside the hub checks and records the creation's
  run, and any refusal reverts the whole creation. The hub is initialised last, with its funding token
  (the one its logic answers) already moved to it.
- **The group is chosen at each funding from empty**: the creation's run (`run.group`) and
  `addCapital(amount, group)`;
  it must equal the running group otherwise, and the builder refuses a group with no execution key.
- **No open or closed state.** A strategy is reusable. `revoked`: the execution key may not act, lifted
  only by the owner. `unwinding`: anyone may drive a reduce-only unwind whose money goes only home; it
  clears itself once settled. A stop sets both. Capital added to an empty strategy starts a new run.
- **The run is the owner's message.** A leg learns its run and its group only from its owner: one signed
  `Run(hub, members, runEpoch, group, deadline)` naming every leg on its chain at its owner generation,
  relayed to each leg by anyone (`recordRun`; the creation's first run within the creation's own
  signature, `Create(configHash, Run)`), or the owner's call at the leg (`recordRunByOwner`). The leg
  checks the deadline, exactly one item naming it, the generation, its hub, a run above its own (any
  step up: a leg that missed a run catches up at once), no position open (no debt at an AAVE leg; no perp
  position and nothing in flight at the Hyperliquid leg; idle tokens never count), its group not stopped
  and the owner's signature; a refusal reverts and uses nothing. The hub tells no leg its run, so a leg
  and its hub may be one run apart; every stop still reaches the leg: a leg not yet revoked stops the run
  it records whatever run the hub's stop names, and the hub acts on a leg's stop of its own run or a
  later one. A run never lifts a stop: a leg still revoked tells its hub a stop of the run it records.
- **The hub's chain is the kind's.** No chain is special: `create` runs on the chain the kind names for its
  hub, and a leg on another chain (a remote leg) reaches its hub by Circle: USDC by CCTP V2
  burns only the addressee can complete, and messages (`READY`, `STOP`, `REPORT`) that carry no run, no
  group and no authority but a stop. The hub's `STOP` of any run stops a leg not yet revoked (its
  recorded run) and never moves it. The owner acts there directly: its run, its Stop through the kernel,
  Allow (bound to the leg's count of stops, so a later stop voids it) and its own settings. A late or
  forged `STOP` forces an unwind.
- **Owner-only upgrades, forward only.** A member moves only to its line's newest release, by its owner,
  when the owner calls or its signed envelope is relayed to it; each member named moves on its own item. A
  migration moves only into a registry that keys the group of the member's run, read as the hatch reads
  it (bounded gas, a failed read counts as stopped), so no one can stop the member there at once, and
  only to a successor listed by its address and code hash (`abi.encode(address, bytes32)`), its code
  unchanged since and no EIP-7702 delegation.
- **Settled** is strict: nothing but dust at the hub, every leg settled, and nothing in flight between any
  two members (each pair's sent and received counts agree).
- **Late arrivals go home.** Nothing binds the residue: what reaches the hub after its run ended is paid to
  the owner's wallet by anyone's `payHome()`, as a payout (fee-free up to the mark, its part above it
  paying the performance fee).
- **The local exit, once DLTX is gone.** At every leg type, once the registry stopped the leg's group
  (the escape hatch's own read: bounded gas, a failed read counts as stopped; else `GroupNotStopped`), the
  leg is revoked and flat by its type's `exitReady()` (an AAVE V3 family leg: no debt; the Hyperliquid
  leg: no position, nothing in flight and no move of money in its window), anyone's `localExit()` pays
  the owner everything the leg holds on its chain, each token whole and best-effort, no bridge, no fee,
  nothing counted toward the hub: an AAVE V3 family leg's USDC, aUSDC, asset, aToken, reward pair and
  USDS (`LocalExitPaid`); the Hyperliquid leg's HyperEVM USDC and HYPE (`LocalExitPaid`, HYPE as token 0)
  and, by CoreWriter `sendAsset` to the owner's own HyperCore account, DEX 0's withdrawable USDC and the
  spot USDC, HYPE and three pinned stablecoins (`LocalExitSent`), each send recorded as a move, so a
  second call waits out HyperCore's window and then sends what is still there. `localExitToken(token)`
  pays one named ERC-20 the same way. From the first local exit until a new run the leg's unwind moves
  no money of its own. It settles nothing at the hub, which waits for a fresh report from the leg (or
  the owner's `releaseDebtReserve()`). While the group runs the exit is shut, so a quarantine the owner
  alone could bring about (a pool pushed beyond the band around each attempt) never takes the long
  fee-free.
- **A run starts only in a group the registry has not stopped** (`GroupStopped`, at the builder, at
  the hub and at each leg), its fee cap's window from its start, and with no withdraw request carried over.
- **The owner's own call voids its older signature:** each call of an entry that also takes a signed
  message uses the next owner nonce, but the run's (its run number is its stream).
- **The owner's settings apply when set.** Each member's own, by the owner's `setSetting` at that member:
  the hub's fast fee cap, fee budget and profile; an AAVE V3 family leg's health floor, oracle bound,
  daily loss budget, fast fee cap and debt conversions' cap, and its profile on another chain than its
  hub; the Hyperliquid leg's order bound, two bands, fast fee cap, fee budget and leverage cap. Each is
  checked against the creation's bounds and the member's other settings as they stand, and in force from
  that call on; nothing changes while unwinding. Every other parameter is fixed for the member's life.
- **DLTX's fee.** The performance fee (there is no management fee, and no builder fee on Hyperliquid):
  the registry's admin sets its rate within its compiled cap. A cut applies at once; a raise is due at once but applies only from the first charge on a value
  snapshotted in a later block than the raise that leaves no earlier profit uncharged, so it never reaches
  profit earned before it; a stop drops a raise not yet applied, and no raise is taken while unwinding.
- **Collect or compound.** The owner's payout setting (`setPayout(collect)`, at once): compound keeps the
  profit invested (`crystallize` charges the fee); collect has the key pay the owner's wallet the profit
  its charge counted, net of every fee (`collect`); when and how much is the server's.
- **The fee at payout.** Every payout to the owner is gross: fee-free up to the mark, its part above the
  mark paying the performance fee then and there. The mark is never below 0.
- **No exit path depends on the registry.** Its two reads an exit makes, the hatch's `stopped(group)` and
  `feeAddress()`, are capped at 30,000 gas and fail safe: a registry that reverts, burns its gas or answers
  malformed reads as stopped and as no fee address (the fee deferred or forgiven), and a caller who leaves
  too little gas for the read gets `LowGas`.
- **Capital only as the hub sees it.** USDC that reaches the hub outside its counted moves is the owner's
  capital; every other dollar, wherever it lands (a stranger's mint or transfer to a leg included), is the
  strategy's cash, profit above the mark. No report moves the mark. Money enters a strategy only through
  the hub.
- **Reports finalized, at most 40 minutes old.** A valuation takes every remote leg's latest report
  observed 1 to 3 minutes after the hub's snapshot.
- **Profiles with sections.** A profile is its underlying, the hub's two price pins and one section per
  member type; each member reads only its own section and checks its holding; the hub checks every
  section's holding is priced by a pin.
- **The Hyperliquid leg** sets its account to the standard mode (CoreWriter 16) at every deposit of the
  key; its unwind's bands widen every 6 hours to at most 10 %; a pinned token unfilled after 3 offers at
  the widest band over 24 hours is quarantined; USDC under 1 USDC, on HyperEVM or on spot, neither holds
  it unsettled nor moves; a perp whose position can't be read holds none while DEX 0 shows no notional.
- **The keyless referral.** If the owner signed `hyperliquidReferral`, the run's key may, before the leg's
  first order, approve an agent no one holds a key for (`prepareAndApproveReferral(salt)`, at most 3
  attempts, each agent its salt's);
  its one known signature is `setReferrer {code: "DLTX"}`.
- **The AAVE leg's pool set** is the owner's: 1 to 4 Uniswap V3 asset / USDC pools, signed in its
  parameters, checked at creation and never changed after.
- **No call to a target its input chooses,** and, once created, never a call to the builder.
- **Every call within half the smallest block of its chain.** HyperEVM 1,500,000 gas (half its small
  block's 3,000,000, the most a wallet sends without the big-block opt-in); Arbitrum 16,000,000 (half the
  32,000,000 one transaction may use there); Ethereum 16,777,216 (one transaction's cap, under half its
  block). Each figure is the least gas limit a transaction needs from cold, its intrinsic gas included,
  with every capped read spending its whole allowance and every admission floor met
  (`test/fixtures/GasBar.sol`), for five members with 0 to 4 legs beside the hub, four reports stored at
  16 holdings. So that no chain ever needs more for a creation, `createRemote` makes one member a call.
  A hub on HyperEVM does not fit (its creation alone, a report stored, its unwind's step): no kind with
  its hub on HyperEVM is listed. An AAVE V3 family leg's unwind step is sent with at least its floor
  (3,500,000; 5,900,000 with a rewards path), within the bar.

## Files

- `src/ProxyInitCode.sol`: the member proxy's pinned init code and its hash, every member's address formula.
- `src/lib/KeylessReferral.sol`: the keyless referral's construction; `test/KeylessReferral.t.sol` holds it
  to Hyperliquid's scheme and to the two actions Hyperliquid accepted on mainnet.
- `profiles/<id>.json`: the six launch profiles (ETH and BTC on Arbitrum's AAVE, on Ethereum's AAVE and on
  Spark), each one `Profile` with every field's provenance; the id is the registry's entry id,
  `keccak256(abi.encode(uint8(3), bytes32(0), abi.encode(profile)))`, and the file's name. None is listed
  at deployment. `test/Pins.t.sol` holds them equal to the fork suite's (`script/Chains.sol`).
- `layout/Strategy.json`, `layout/Slots.json`: the first release's storage namespaces (the kernel's and
  every member's) and their slots, frozen by their hashes in `test.mjs`.
- `releases/<n>/`: release `n` of every member type, for the compatibility floor and the deployments:
  each logic's and module's creation code (`<Contract>.hex`; its immutables come from the constructor's arguments, so a
  replay deploys it with its own world's), the list (`manifest.json`) and the namespaces' layout and slots
  then (`layout.json`, `slots.json`). Written once by `node test.mjs --pin-release <n>`, frozen by its hash
  in `test.mjs`, which also holds each release's layout a prefix of today's. `test/compat/` replays
  release 1: a strategy made on it upgrades to the current build in every member order, with messages and
  mints in flight across releases, and each drill is shown failing against a mutated release.
- `pins/pins.json`: the admin key, the proxy's init-code hash, the launch profiles' ids, the kernel, the
  registry and the builder (`KERNEL`, `REGISTRY`, `BUILDER`), and on each chain the kernel's, the
  registry's and the builder's address and code hash, then every release's pieces, complete, under
  `releases.<n>` (a piece a release keeps is pinned at the address an earlier release placed it).
- `abi/<Name>.json`: the built ABI of every pinned contract and module (the `abi` array of its build,
  in a fixed order, nothing else), what off-chain encoders and decoders are held to on any machine without a
  build. Written by `node test.mjs --pin-abi`; a drift fails `node test.mjs`.
- `snapshots/strategy.json`: the gas of each operation on forks; a drift fails `node test.mjs`.
- `snapshots/exit.json`, `snapshots/bar.json`, `snapshots/bar-fork.json`: the gas bar's figures (each the
  least gas limit a transaction needs from cold): the Hyperliquid leg's exit calls at their worst inputs
  (`test/ExitGas.t.sol`) and every layout's life (`test/BlockBarLayouts.t.sol`), named `mock_` (the unit
  world: Circle, AAVE, Uniswap, the feeds and HyperCore's precompiles are mocks; CoreWriter runs the
  real one's code), and the calls on Ethereum's and Arbitrum's real chains (`test/ForkEthereumGasBar.t.sol`,
  `test/ForkArbitrumGasBar.t.sol`), named `fork_`. Written by forge as the tests run, never checked: each
  test holds its figures to the bar itself.
- `script/Chains.sol` (the chains' facts, the AAVE deployments, the launch profiles' parts),
  `script/Answers.sol` (what the AAVE pools answer the legs' constructors, placed only in a throwaway
  state), `script/Pinning.sol` (the pieces and the profile files), `script/Deploy.s.sol`, `script/Pins.s.sol`.

## Pinning and deploying

Every piece is CREATE2 through the deterministic deployer with salt `keccak256("dltx.<name>")`. The
kernel, the registry and the builder come from this build; every member logic and module from a release
(`releases/<n>/<Contract>.hex`), so a deployed release stays deployable and checkable as it was deployed
whatever the sources become. A piece keeps its name, and so its salt, in every release: a piece a release
leaves unchanged byte for byte lands at the address it already has, and a changed one (or a logic naming
a changed module) at a new one. Each release:
on every chain the kernel, the registry (`ADMIN`) and the builder (the registry, the kernel), the legs'
owner module, on Ethereum and Arbitrum the hub after its modules (built with the chain's USDC and its L2
sequencer feed, Arbitrum's only; none on HyperEVM); then each chain's leg logics, each after its modules (Ethereum: the AAVE leg and Spark's;
Arbitrum: the AAVE leg; HyperEVM: the Hyperliquid leg). No piece names another chain's, and the registry starts empty. Every
logic records the chain id it is built on, and the AAVE logics carry what their pools answer: the pins
measure each on its chain's id, against `script/Answers.sol`, and the deployment checks the real code
hash against the pin. `node test.mjs --pin` writes `pins/pins.json`; without the flag every pin is
recomputed and compared. A deployed release's pins never change: only a new release adds pins.

```bash
# from this folder, after the pins are final
forge script script/Deploy.s.sol --rpc-url <chain> --broadcast --verify --account <keystore name>
```

Deploy with `--account` (an encrypted keystore) or `--ledger`, never a private key on the command line, on
Ethereum, Arbitrum and HyperEVM. The repay-with-collateral receivers the AAVE deployments name
(`Pinning.receiverOf`) are deployed first by their own project (`../repay-with-collateral`); the
script refuses without them. The script deploys every release in order, each piece skipped when already
there, so a new release is deployed by running it again: only its changed pieces are sent. It refuses
unless every address and code hash equals `pins/pins.json` (`REHEARSAL=1` skips the comparison in a test,
a dry run or a local anvil node only). The Hyperliquid leg is over a small HyperEVM block's 3,000,000 gas:
deploy on HyperEVM from a big-block sender (`--disable-block-gas-limit`). Afterwards, from the admin (a
Safe) on each registry: list each launch kind, each launch profile and each kind member's releases on
every chain the kind touches, set each group's execution key and the fee address.

## Listing the entries

The registry starts empty. `script/Listing.sol` computes each chain's entries from the pinned data alone:
the three launch kinds (the hub on Ethereum, an AAVE V3 family long, the Hyperliquid short), the profile
files and each member logic's releases as `pins/pins.json` pins them. On each chain a kind has a member
on, its `KIND` entry and its long's profiles are listed, and each member living there gets its releases on
its line: release 1, then each later release that changes its logic, numbered with the release's number. The admin is a Safe, so the listing script never sends anything:

```bash
forge script script/List.s.sol --fork-url <chain>     # SAFE=<address> to require that admin
```

Against a fork holding the deployment, it lists every missing entry as the impersonated admin, checks the
registry's state (every entry open with its data, a release the line's later pinned release replaces
allowed to stay retired, and each line's newest exactly its last pinned release, deployed with its code
hash; it lists a release only onto the release pinned before it on its line, that one the line's newest
or retired with the line holding none) and writes
Safe
Transaction Builder batch files, `listing/<CHAIN>-<n>.json`, each under `BATCH_GAS` (2,000,000 by default on
HyperEVM, 10,000,000 elsewhere). The admin loads each file in its Safe's Transaction Builder, checks it and
signs it. Run against the live chain afterwards, it finds nothing to list, passes its checks and writes no
file.

Before broadcasting on any chain, dry-run all three chains' deployments (the same command without
`--broadcast`, against each chain's RPC). If one chain's dry run fails, nothing is sent on any chain until
it is fixed and re-pinned.

## A later release

A release is `releases/<n>/`, written once by `node test.mjs --pin-release <n>` and frozen by its hash in
`test.mjs`, then pinned by `node test.mjs --pin`. It is deployed by `script/Deploy.s.sol` and listed by
`script/List.s.sol`, the same commands as above: each places and lists only what is missing. A release's
number is the one its changed logics are listed under; a strategy created afterwards starts on it, and a
strategy already running moves to it only when its owner upgrades the member.

Release 2 changes the Hyperliquid leg alone: its unwind module adds `unwindStepAtMost(maxSteps)`, the
unwind step with its close capped at a size the caller names, and the leg names that module beside
release 1's route, margin and owner modules, at their release-1 addresses. On Ethereum and Arbitrum it
changes nothing: no piece is sent and nothing is listed there.

## Running the tests

```bash
node test.mjs                 # sizes (20,480 B per shipped contract), layout, pins, ABI files, gas, units, forks
node test.mjs --pin           # rewrite pins/pins.json
node test.mjs --pin-abi       # rewrite abi/<Name>.json from this build (after any change to a contract's ABI)
node test.mjs --pin-layout    # rewrite the first release's layout (before the first deployment only)
node test.mjs --pin-release 2 # write releases/<n> from this build (once per release; never re-pinned)
node test.mjs --snapshot      # rewrite the gas snapshot from the forks (Ethereum and Arbitrum urls)
```

Every `--pin*` command first rebuilds from scratch (`forge build --force`): an incremental via-IR build may
emit other bytecode than a clean one, and a pin must be the clean build's.

Fork tests (`test/Fork*.t.sol`) run after the units with the RPC urls (`MAINNET_RPC_URL`, `ARBITRUM_RPC_URL`,
`HYPEREVM_RPC_URL`) and skip otherwise: each chain at a pinned
block, the kernel, the registry and the builder through the chain's real deterministic deployer
(`test/fixtures/ForkDeployment.sol`), Circle's real CCTP with a test attester (`test/fixtures/ForkCircle.sol`),
HyperCore's read precompiles etched from the node's answers (`test/fixtures/ForkWorld.sol`), the
cross-chain unwind on Ethereum and Arbitrum at once, and the AAVE leg on Ethereum's AAVE and on Spark.

The gas snapshot runs on the Ethereum and Arbitrum forks and is skipped, loudly, without their urls.
Measured: a strategy created and funded in one transaction 856,237 gas with no Ethereum leg, 1,530,233
with Ethereum's AAVE leg beside the hub, 1,574,666 with Spark's; `addCapital` 106,399 while a run holds
money, 200,136 from empty (both remote legs told); a cold delegated call through the proxy and the kernel
31,533; an AAVE leg's cold `status()` 94,069 within the hub's 150,000 read cap (Spark's 93,338).
