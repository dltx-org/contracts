# repay-with-collateral

The receiver contract, a helper of the strategy's AAVE V3 leg: one transaction that repays the leg's USDC debt out of its own
collateral — flash loan the debt amount, repay it, pull the leg's aTokens on the allowance it gave, withdraw, buy back the loan on Uniswap V3 with a hard input bound,
re-supply the rest (or return it when the pool refuses a supply), return the loan. A USDS debt
(`repayConvertedWithCollateral`) takes the same steps with a USDC flash loan sold first to Sky's PSM wrapper
for USDS (held to par less the caller's bound), always through the wrapper the deployment pins. Immutable,
ownerless, stateless; one deployment per (pool, router, wrapper; zero where no debt is converted).

| | |
|---|---|
| Toolchain | [Foundry](https://getfoundry.sh) (`forge`, `anvil`, `cast`), solc 0.8.38, `cancun`, no via-IR |
| Dependencies | `forge-std` only, vendored by soldeer into `dependencies/` (gitignored, pinned by `soldeer.lock`) |
| Tests | fork tests on the real pools: `node test.mjs`; they run when `ARBITRUM_RPC_URL` and `MAINNET_RPC_URL` are set and SKIP otherwise, when only the pin checks and the accounting model (`test/Accounting.t.sol`, mocks) run |
| Deploy | `script/Deploy.s.sol` — see its header: it lands through the deterministic deployer (salt `keccak256("dltx.repay-with-collateral")`), so the address is known first; its creation code hash and the expected Arbitrum address (AAVE V3 pool, SwapRouter02, no wrapper: `0x11b392AAa2B6a3f3a9043e9f44f20b1A4599f924`) are pinned in `test/Pinned.t.sol`. |
| Deployed | **Not yet.** It moves only what the call itself brought: it withdraws exactly the aTokens it pulled, counts only the flash loan towards the loan, and never moves a balance sent to it directly. |
| The caller's part | The receiver checks no price band and no health factor: the caller bounds the sale with `maxCollateralIn` (the strategy's AAVE V3 leg bounds its call against the oracle's reference price). The amount repaid is the amount flash-loaned, at most the live debt (the pool takes no more; the unused loan lowers the buy-back); the leg reads its debt in the same transaction. The aTokens are pulled on the caller's allowance: no permit. Plain `IERC20` calls, no SafeERC20: a token outside the tested routes (WETH or WBTC against USDC on AAVE Arbitrum, WETH against USDC on Spark; not USDT/USD₮0, rebasing or fee-on-transfer tokens) needs its own review first. `RepaidWithCollateral.collateralPulled` is the requested `maxCollateralIn`, not a measured amount. |

```bash
forge soldeer install   # once per clone
forge build
ARBITRUM_RPC_URL=… MAINNET_RPC_URL=… forge test -vv
```

Pools and routers: AAVE V3 Arbitrum `0x794a61358D6845594F94dc1DB02A252b5b4814aD`,
SparkLend Ethereum `0xC13e21B648A5Ee794902342038FF3aDAB66BE987`, Uniswap V3 SwapRouter02
`0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45` and QuoterV2 `0x61fFE014bA17989E743c5F6cB21bF9697530B21e` on both.
