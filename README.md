# DLTX contracts

The smart contracts behind [DLTX](https://dltx.org): delta-neutral strategies held in contracts the
user's own wallet owns, which DLTX operates within on-chain limits and the user can always exit without
DLTX.

| Project | What it is | License |
|---|---|---|
| [`strategy`](strategy) | the DLTX contracts: the kernel, the registry and the builder (one address on every chain), and a strategy's hub, on its long's chain, with its AAVE V3 family and Hyperliquid legs, owned by the user's wallet, owner-upgradeable | DLTX Source License 1.0 |
| [`repay-with-collateral`](repay-with-collateral) | a flash-loan receiver repaying an AAVE V3 debt from its collateral | MIT |

How the contracts fit together, every function, and the deployed addresses:
[docs.dltx.org/contracts](https://docs.dltx.org/contracts).

**License.** The strategy contracts are under the DLTX Source License 1.0 ([`LICENSE`](LICENSE)): you
may read, audit and test them, and compare them with the deployed contracts; you may not deploy them,
or a work derived from them, in production. They become MIT five years after their first mainnet
deployment. `repay-with-collateral` is MIT.

**Security.** Report a vulnerability privately, never in a public issue: see [`SECURITY.md`](SECURITY.md).

Exported from DLTX's development repository at `da0568886`.
