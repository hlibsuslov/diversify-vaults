# diversify vault contracts

Non-custodial vaults for the hosted diversify service ([docs/NON_CUSTODIAL.md](../docs/NON_CUSTODIAL.md)). Each user gets
their own vault per EVM chain, owned by their wallet. The service holds only an **operator** key, and everything that key
can do is limited by an on-chain policy that only the owner can change.

**Status: unaudited. Local anvil and testnets only.** Nothing here is deployed anywhere. No mainnet deployment without an
external audit and the owner's explicit decision (see "Before mainnet" in the spec).

## Contracts

| File | What it is |
|---|---|
| `src/DiversifyVault.sol` | Vault logic, used as an EIP-1167 clone. `initialize` runs once; the implementation itself is locked. No proxy upgrades, no admin key. |
| `src/DiversifyVaultFactory.sol` | Deploys one clone per `(owner, salt)` with `CREATE2`. `predict(owner, salt)` gives the deposit address before the vault exists. Only the owner can create their own vault, so nobody can deploy it with different parameters. The factory deploys the implementation in its constructor, so the verified factory source is the whole trust base. |
| `src/libraries/TickMath.sol` | `getSqrtPriceAtTick`, ported from Uniswap v4-core (MIT, Solidity 0.8). Source and commit are in the file header. |
| `src/interfaces/IDex.sol` | The few DEX calls the vault makes. |
| `script/Deploy.s.sol` | Factory deployment. Refuses every chain except anvil (31337), Sepolia (11155111) and BSC testnet (97). |
| `script/export-abi.mjs` | Writes `apps/server/src/chains/evm/vault-abi.ts` from `forge build` output. |

## Roles and threat model

| Role | Set by | Can | Cannot |
|---|---|---|---|
| **Owner** (user's wallet; two-step transfer, renounce disabled) | factory `create` caller | Withdraw anything anywhere, anytime (also while paused); pause/unpause; set/revoke operator and guardian; edit tokens, caps, routers, **pools**, destinations, slippage, TWAP window, unchecked-routes flag, gas-refund caps | Change `wrappedNative`, `feeBps`, `feeRecipient` (fixed at creation); exceed `MAX_FEE_BPS = 100` |
| **Operator** (hosted service key; one address, owner can revoke with `setOperator(0)`) | owner | `wrapNative`; `swapV3` / `swapV2` between allowed tokens through allowed routers within caps and the TWAP guard; `forward` bought tokens to the owner or a registered destination; receive the capped gas refund | Withdraw, send to any other address, call arbitrary contracts, buy unlisted tokens, spend bought tokens, change policy, pause, unpause, act while paused |
| **Guardian** (optional, owner sets it) | owner | `pause` only | Unpause, move funds, change anything |
| Anyone | n/a | Send tokens or native coin to the vault; read | Everything else |

What each guard stops:

| Attack with a stolen operator key | Stopped by |
|---|---|
| Send funds to the attacker | Only `forward`, only `allowOut` tokens, only to owner or registered destinations. Swaps pay the vault itself (`recipient = address(this)`), and the vault checks its own balance grew. |
| "Buy" a token the attacker controls | Last token must be `allowOut`; every middle token must be listed by the owner (`allowHop`, `allowIn` or `allowOut`). |
| Sandwich with `minOut = 0` | `minOut` must be at least the TWAP-implied output minus pool fees minus `maxSlippageBps`, else `MinOutBelowTwapFloor`. |
| Route through a thin or self-seeded pool (another fee tier of the same pair, or a pool for an allowed pair that the attacker created and moved) so that its manipulated TWAP lets a bad `minOut` pass | **Pool allowlist.** Every hop's pool (`factory.getPool(a, b, fee)`) must be in `allowedPool`, set by the owner at creation or with `setPools`. Anything else reverts `PoolNotAllowed`. |
| Oracle with too little history, or garbage | `observe` revert, wrong shape or a mean tick outside the tick range ends in `OracleUnavailable(pool)`: swaps fail closed. |
| Drain through many swaps | `maxPerTrade` and `maxPerDay` per input token (gross of fee, UTC calendar day). Worst case is the caps times the slippage the owner allowed. |
| Router that pays someone else, or short-changes | Vault balance delta of the output token must be at least `minOut` (fee-on-transfer safe). Allowance is exact and reset to 0 after each swap. |
| Re-enter the vault from a router/token | `nonReentrant` on every state-changing function, first modifier. |
| Unpause after the owner paused | `unpause` is owner-only. |
| Take over policy | All setters are `onlyOwner`. Invariant tests assert the policy digest never changes under operator calls. |
| Drain native coin | Only through the gas refund: per-tx and per-day caps, default 0. |
| Wrapped-native token that mints less (or more) than paid | `initialize` requires `wrappedNative` to be a contract; `wrapNative` requires the wrapped balance to grow by exactly `amount`. |

Open risks, stated plainly:

- **`allowUncheckedRoutes` must stay `false` in production.** It enables `swapV2`, which has NO price floor: V2 pairs have no
  TWAP, so only the operator's own non-zero `minOut`, the caps and the token lists apply. A stolen operator key could then
  sandwich every trade up to the caps. The hosted service always creates vaults with it off; it exists for owners who
  knowingly accept that.
- **TWAP quality depends on the pools the owner allowlists.** Allow deep pools only, with a window of 30 minutes or more
  and conservative caps. A pool the owner approved can still be moved at real cost to an attacker, and the caps bound that
  loss. Revoke a pool with `setPools([pool], false)` if its liquidity dries up. The guard fails closed when a pool has too
  little oracle history (`OracleUnavailable`).
- **Allowed routers are trusted code.** Allowlist only the canonical immutable routers. A router cannot take more than the
  approved input, and the output check holds, but a hostile router inside the allowlist could always return exactly `minOut`.
- **Registered destinations are fully trusted** for bought tokens and uncapped.
- **`allowUncheckedRoutes` (V2) removes the price guard.** Only the operator's own `minOut` applies. Off by default.
- **Day caps are calendar buckets,** so up to twice the cap can move within 24 hours across UTC midnight. Accepted.
- **Gas refund is an estimate:** `(gas used since entry + 21000 + 16 * calldata bytes) * tx.gasprice`, capped (every
  calldata byte is counted at 16 gas, zero bytes cost less on chain). A stolen operator can collect up to the caps in native
  coin. Accepted.
- **Native deposits** must be sent with `call`. Clones need more than the 2300 gas of `transfer`/`send`, and WETH9/WBNB `withdraw`
  uses `transfer`, so wrapped native cannot be unwrapped into the vault. The owner withdraws the wrapped token and unwraps in
  their wallet.
- Rebasing and ERC-777 style tokens are not supported. Fee-on-transfer inputs are accounted at the nominal amount.
- Contracts are immutable. A new version is a new factory; users migrate by withdrawing.

## How the TWAP guard works

For each hop `(a, fee, b)` of the packed V3 path: `pool = factory.getPool(a, b, fee)` (the factory the router reports, read once
in `setRouter`), which must be an owner-allowlisted pool (`allowedPool`); then the mean tick over `twapWindow` from `pool.observe([window, 0])` (rounded towards negative infinity), price at that
tick, minus the pool fee. The hop outputs chain. `floor = ceil(expectedOut * (10000 - maxSlippageBps) / 10000)`. Same-block
manipulation does not move the oracle, because observations record the tick from before a block's swaps.

The engine can ask the vault what it will accept before sending a transaction:
`quoteV3(router, path, amountIn)` returns `(expectedOut, minOutFloor)` for a gross `amountIn` (fee already deducted). Pick
`minOut = max(quoterOut * (1 - engineSlippage), minOutFloor)`. If that exceeds what the pool will pay, the market is off the TWAP:
skip the trade.

## Router kinds

`RouterKind` selects the `exactInput` struct shape. The router addresses in `apps/server/src/chains/evm/dexes.ts` are:

| Router | Kind | Note |
|---|---|---|
| Uniswap V3 `SwapRouter02` (Ethereum) | `V3Router02` (1) | Struct without deadline. |
| PancakeSwap V3 `SwapRouter` `0x1b81...eB14` (BSC), the one in `dexes.ts` | `V3Classic` (2) | Struct **with** deadline (the vault passes `block.timestamp`). The brief assumed the SmartRouter shape; the verified address is the classic router, so both shapes are supported. |
| PancakeSwap `SmartRouter` `0x13f4...8Dd4` (BSC), V3 part | `V3Router02` (1) | Not in `dexes.ts`; `factory()` was read on-chain and matches the Pancake V3 factory. Covered by a fork test. |
| Uniswap V2 / PancakeSwap V2 router | `V2` (3) | Needs `allowUncheckedRoutes`. |

## Build and test

Foundry 1.x, Solidity 0.8.28 (shanghai), OpenZeppelin Contracts v5.7.0 and forge-std vendored in `lib/` (no submodules).

```bash
export PATH="$HOME/.foundry/bin:$PATH"     # Windows Git Bash
cd contracts
forge build
forge test                                  # unit, fuzz, invariant; fork tests skip without RPC env
forge test --gas-report

# Fork tests (live pools). Any archive-less public endpoint works at the latest block:
FORK_BSC_RPC=https://bsc-rpc.publicnode.com \
FORK_ETH_RPC=https://ethereum-rpc.publicnode.com \
forge test --match-path test/DiversifyVault.fork.t.sol -vv
# optional: FORK_BSC_BLOCK / FORK_ETH_BLOCK (needs an archive endpoint)
```

| Suite | What it covers |
|---|---|
| `test/DiversifyVault.t.sol` | Pool allowlist (same pair at another fee tier, a rigged pool, a revoked pool, every hop of a multi-hop route), exact wrapped-native minting, oracle failures, every authorization path (operator, guardian, stranger, owner), pause, revoke, two-step ownership, initialize-once, caps and UTC day rollover, TWAP guard boundaries (one wei below the floor reverts), multi-hop, fee, gas refund, V2, fee-on-transfer output, USDT-style approvals, forward allowlist, withdrawals, reentrancy. |
| `test/DiversifyVaultFactory.t.sol` | Predicted address equals deployed address (fuzzed), owner-only creation, deposits before deployment survive, clone bytecode, locked implementation. |
| `test/DiversifyVault.invariant.t.sol` | Random sequences of operator calls, owner-only call attempts, pauses, price moves and time: no policy violation, no token reaches a non-allowlisted address, value only leaves through TWAP-guarded swaps, policy digest unchanged, daily caps hold, no standing approvals. One handler route crosses a real but unlisted pool of an allowed pair and must never succeed. |
| `test/TickMath.t.sol` | Reference values computed with 120-digit decimals, bounds, monotonicity. |
| `test/DiversifyVault.fork.t.sol` | Real swaps on BSC (Pancake V3 SwapRouter and SmartRouter, USDT to CAKE, and USDT to WBNB to CAKE) and Ethereum (Uniswap V3 SwapRouter02, USDC to WETH) with `minOut` from the on-chain quoter. Sandwichable `minOut` values and a too-loose `minOut` under tight slippage revert with the guard error; a real liquid pool of the same pair at another fee tier reverts `PoolNotAllowed` until the owner approves it. TWAP expectation agrees with the quoter within 2%; TickMath agrees with live `slot0`. |
| `test/Deploy.t.sol` | The deploy script refuses mainnets. |

## Deploy (testnets and local anvil only)

```bash
anvil
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil dev key>

# testnet: use a keystore account, never a key on the command line
forge script script/Deploy.s.sol --rpc-url $SEPOLIA_RPC --broadcast --account <keystore name>
```

Then, from the owner's wallet: `factory.create(owner, salt, params)`. The deposit address is `factory.predict(owner, salt)`.

## ABI for the server

```bash
forge build && node script/export-abi.mjs
```

Writes `apps/server/src/chains/evm/vault-abi.ts` (`diversifyVaultAbi`, `diversifyVaultFactoryAbi` as `as const` arrays, plus
`VAULT_ROUTER_KIND`). Do not edit it by hand. `InitParams` ends with `pools` (the allowed V3 pool addresses).

## Gas

Measured with `forge test --gas-report` and the fork tests (fork numbers include the real router and pools):

| Operation | Gas |
|---|---|
| `DiversifyVault` implementation runtime size | 20,051 bytes (limit 24,576) |
| Deploy factory (also deploys the implementation) | 4.89M |
| `factory.create` with 7 token policies, 3 routers, 1 destination, 5 pools | about 741k (clone plus `initialize`) |
| `swapV3`, BSC, Pancake `SwapRouter`, 1 hop USDT to CAKE | about 330-345k first swap, about 270-310k with warm slots (varies with pool state) |
| `swapV3`, same swap straight on the router from an EOA | about 180-220k, so the vault adds about 110-150k |
| `swapV3`, BSC, 2 hops USDT to WBNB to CAKE | about 580k |
| `swapV3`, Ethereum, Uniswap `SwapRouter02`, USDC to WETH | about 320-350k |
| `quoteV3` (view) | about 26k median in unit tests |

Most of the overhead is the `observe` call per hop, the exact allowance set and reset, the output balance check, the pool
allowlist read and the cap bookkeeping.

## Vendored sources

OpenZeppelin Contracts v5.7.0 (`lib/openzeppelin-contracts/contracts` only, MIT), forge-std (`lib/forge-std/src` only),
Uniswap v4-core `TickMath.getSqrtPriceAtTick` at commit `bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6` (MIT). The price-at-tick
quote is the same arithmetic as Uniswap's `OracleLibrary.getQuoteAtTick` (written here with a 512-bit `mulDiv`, not copied).
