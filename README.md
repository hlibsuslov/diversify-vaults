# diversify-vaults

Non-custodial vault contracts for diversify: your wallet owns the funds, the service can only trade inside rules you set
on-chain.

> [!CAUTION]
> **Unaudited. Local anvil and testnets only. Not deployed on any mainnet.** Do not put real funds into these contracts
> before an external audit. The deploy script refuses every chain except anvil, Sepolia and BSC testnet.

[diversify](https://github.com/hlibsuslov/diversify) is a self-hosted DCA engine: deposits buy a basket of tokens on DEXes.
In its own mode it holds hot-wallet keys on your server. A hosted service cannot work that way, because users must never
hand over keys. This repository holds the contracts for the hosted, non-custodial mode: a factory and one vault per user
and chain, their tests, and the ABI files the diversify server uses. The self-hosted mode does not depend on anything here.

[Why a vault](#why-a-vault) · [How it works](#how-it-works) · [Roles](#roles) · [One deposit](#one-deposit-step-by-step) ·
[What every swap checks](#what-every-swap-checks) · [States](#states) · [Price protection](#price-protection) ·
[Known limits](#known-limits) · [How diversify uses the vault](#how-diversify-uses-the-vault) · [Events](#events) ·
[Errors](#errors) · [Build and test](#build-and-test) · [ABI artifacts](#abi-artifacts) · [Deploying](#deploying) ·
[Security](#security) · [History](#history) · [License](#license)

## Why a vault

A hosted service needs to trade for you without being able to take your money. The options:

| Option | Verdict |
|---|---|
| Upload a seed phrase or private key | Custodial. diversify's self-hosted mode only. |
| ERC-20 `approve` to a router or to the service | Unlimited exfiltration risk, no native coin, no policy. Rejected. |
| A vault contract per user (factory plus clones) | **Chosen for EVM.** Works with every wallet, the whole policy is on-chain, the deposit address is known before deployment (`CREATE2`). |
| EIP-7702 delegation of the user's own account | Later: same policy code, funds stay in the account, but wallets restrict arbitrary 7702 delegation today. |
| Wallet-specific permissions (ERC-7710, session keys) | Tied to particular smart-account vendors. Possible adapters later. |
| Solana: a program with a PDA vault | Later, same policy model. |

The design note behind this choice, with the user flow: [docs/NON_CUSTODIAL.md](docs/NON_CUSTODIAL.md).

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/media/how-it-works-dark.svg">
  <img alt="How a vault works. 1, your wallet is the owner and sets the rules. It calls 2, the factory, which creates 3, your vault: a minimal clone at an address known in advance, holding your funds and the on-chain policy. The service's operator key signs swaps that the vault sends to 4, a DEX, only through allowed pools and above a price floor; the bought tokens come back into the vault. The operator then forwards them to 5, you or an address you allowed. The owner can withdraw everything at any time, even when the vault is paused. The operator can trade and forward only inside the policy and cannot withdraw." src="docs/media/how-it-works.svg">
</picture>

1. **Your wallet** is the vault's owner. Only the owner changes the policy: which tokens the vault may spend and buy, how
   much per trade and per day, which routers and pools it may use, where bought tokens may go.
2. **The factory** creates the vault with `create(owner, salt, params)`. Only the owner can create their own vault. The
   address comes from `CREATE2`, so `predict(owner, salt)` gives the deposit address before the vault exists.
3. **Your vault** is an EIP-1167 clone of one implementation: no proxy upgrades, no admin key. It holds your funds and the
   policy.
4. **A DEX swap.** The service holds only the *operator* key. It signs `swapV3`, and the vault calls an allowed router
   through allowed pools, with a minimum output that must pass a TWAP price floor. The router pays the vault itself:
   bought tokens stay in the vault.
5. **Destination.** The operator `forward`s bought tokens to the owner or to an address the owner registered. Nothing else.

The owner can `withdraw` any token to any address at any time, also while the vault is paused (the dashed line). The
operator has no withdraw function.

| File | What it is |
|---|---|
| `src/DiversifyVault.sol` | Vault logic, used as an EIP-1167 clone. `initialize` runs once; the implementation itself is locked. |
| `src/DiversifyVaultFactory.sol` | Deploys one clone per `(owner, salt)` with `CREATE2`. It deploys the implementation in its own constructor, so the verified factory source is the whole trust base. The factory has no owner and no settings. |
| `src/libraries/TickMath.sol` | `getSqrtPriceAtTick`, ported from Uniswap v4-core (MIT). Source and commit are in the file header. |
| `src/interfaces/IDex.sol` | The few DEX calls the vault makes. |
| `script/Deploy.s.sol` | Factory deployment; refuses every chain except anvil (31337), Sepolia (11155111) and BSC testnet (97). |
| `script/export-abi.mjs` | Writes the ABI artifacts in `abi/` from `forge build` output. |
| `scripts/diagrams.py` | Draws the pictures in `docs/media/` (`python3 scripts/diagrams.py`). |

## Roles

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/media/roles-dark.svg">
  <img alt="Three roles. 1, Owner: can withdraw anything, pause and unpause, set the operator and the guardian, edit the policy; cannot change the fee or renounce ownership. 2, Operator: can wrap native coin, swap within caps, forward to allowed addresses and receive a capped gas refund; cannot withdraw, send elsewhere, call other contracts, change the policy or act while paused. 3, Guardian: can pause; cannot unpause, move funds or change anything." src="docs/media/roles.svg">
</picture>

1. **Owner**: the user's wallet. Full control, also while paused. The fee is fixed at creation, and ownership cannot be
   renounced (a vault without an owner would lock the funds).
2. **Operator**: the hosted service's key. Trades only inside the policy; the owner revokes it with
   `setOperator(address(0))`.
3. **Guardian**: optional, for example a monitoring bot. It can only pause, so a stolen guardian key can stop trading but
   never move funds.

| Role | Set by | Functions it can call | Cannot |
|---|---|---|---|
| **Owner** (two-step transfer, renounce disabled) | the `factory.create` caller | `withdraw`, `withdrawNative`, `withdrawAll` (any token, any address, also while paused); `pause`, `unpause`; `setOperator`, `setGuardian`; `setTokenPolicies`, `setRouter`, `setPools`, `setDestination`, `setMaxSlippageBps`, `setTwapWindow`, `setAllowUncheckedRoutes`, `setGasRefundCaps`; `transferOwnership` (the new owner calls `acceptOwnership`) | change `wrappedNative`, `feeBps`, `feeRecipient` (fixed at creation; `feeBps` ≤ `MAX_FEE_BPS` = 100, that is 1%); `renounceOwnership` (reverts `RenounceDisabled`) |
| **Operator** (one address) | owner | `wrapNative`; `swapV3`, and `swapV2` only if the owner enabled it; `forward`; receives the gas refund inside `swapV3` and `swapV2` | withdraw, send to any other address, call arbitrary contracts, buy unlisted tokens, change the policy, pause, unpause, act while paused |
| **Guardian** (optional) | owner | `pause` | unpause, move funds, change anything |
| Anyone | n/a | send tokens or native coin to the vault; read state (`tokenPolicy`, `spentToday`, `quoteV3`, …) | everything else |

## One deposit, step by step

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/media/fee-and-limits-dark.svg">
  <img alt="One deposit with example numbers. 1, 100 USDC arrive at the vault. 2, the per-trade and per-day caps are checked on the full 100. 3, the service fee, at most 1% and fixed when the vault was created, goes to the fee recipient: 1 USDC. 4, the remaining 99 USDC are swapped, and the TWAP floor is computed for 99. 5, the operator forwards the bought tokens to you or an allowed address. A gas refund to the operator is capped per transaction and per day." src="docs/media/fee-and-limits.svg">
</picture>

1. **Deposit.** Anyone can send tokens to the vault's address, also before the vault is created.
2. **Caps.** `swapV3` checks the input token's `maxPerTrade` and `maxPerDay` against the full amount, gross of the fee.
3. **Service fee.** `fee = amountIn × feeBps / 10000`, sent to `feeRecipient` during the swap. `feeBps` is at most 100
   (1%) and fixed at creation; with 0 there is no fee. diversify creates vaults with no fee.
4. **Swap.** The router gets `amountIn − fee`, and the TWAP floor is computed for that net amount.
5. **Forward.** A separate operator call, `forward(token, amount, to)`.

The gas refund pays the operator for the swap's gas from the vault's native coin, capped per transaction and per UTC day
by the owner (0 by default: no refund). The numbers in the picture are an example.

<details>
<summary>The same as a sequence of calls</summary>

```mermaid
sequenceDiagram
    actor Owner as Owner wallet
    participant F as Factory
    participant V as Vault
    actor Op as Operator (service)
    participant R as Router and pools
    Owner->>F: predict(owner, salt)
    F-->>Owner: deposit address
    Owner->>V: send tokens (before or after create)
    Owner->>F: create(owner, salt, params)
    Note over Owner,F: only the owner (NotVaultOwner), only once (VaultAlreadyDeployed)
    F->>V: clone and initialize(owner, params), once
    Op->>V: swapV3(router, path, amountIn, minOut)
    V->>V: checks, caps, fee to feeRecipient
    V->>R: exactInput(amountIn - fee, recipient = vault)
    R-->>V: bought tokens
    V-->>Op: capped gas refund
    Op->>V: forward(token, amount, to)
    V->>Owner: bought tokens (or to an allowed destination)
    Owner->>V: withdraw or withdrawAll, any time
```

</details>

## What every swap checks

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/media/swap-checks-dark.svg">
  <img alt="Six checks in the order the contract runs them. 1, who: the caller is the operator and the vault is not paused. 2, where: the router is allowed and the path has at most 4 hops. 3, what: the output token and every middle token are allowed. 4, how much: the input token is allowed and the amount fits the per-trade and per-day caps. 5, price: every pool on the path is allowed and the minimum output is at least the TWAP floor. 6, result: the vault received at least the minimum output. Any failed check reverts the whole transaction, so nothing moves. After all six, the swap is done." src="docs/media/swap-checks.svg">
</picture>

1. **Who.** Only the operator, and only while not paused (`NotOperator`, `EnforcedPause`).
2. **Where.** The router must be allowed with a V3 kind (`RouterNotAllowed`); the path must be well formed with 1 to 4
   hops (`InvalidPath`).
3. **What.** Input and output must differ (`SameToken`); the output token must be allowed to buy (`TokenOutNotAllowed`);
   every middle token must be listed by the owner (`HopTokenNotAllowed`).
4. **How much.** A non-zero amount (`ZeroAmount`) of an allowed input token (`TokenInNotAllowed`) within the per-trade cap
   (`ExceedsMaxPerTrade`) and what is left of today's cap (`ExceedsMaxPerDay`). The spend is recorded and the fee is paid
   here.
5. **Price.** Each hop's pool must exist (`PoolNotFound`) and be on the owner's list (`PoolNotAllowed`), with enough
   oracle history (`OracleUnavailable`); the operator's `minOut` must be at least the TWAP floor (`MinOutBelowTwapFloor`).
6. **Result.** After the router call, the vault's balance of the output token must have grown by at least `minOut`
   (`InsufficientOutput`). The approval is reset to 0.

A failed check reverts the whole transaction, the fee from step 4 included. `swapV2` checks `UncheckedRoutesDisabled`
first, then a V2 router kind, a non-zero `minOut` and the path length, then steps 3, 4 and 6, with **no price step**.

<details>
<summary>Flowchart with the exact errors</summary>

```mermaid
flowchart TD
    A["swapV3(router, path, amountIn, minOut)"] --> B{"caller is operator,<br/>not paused?"}
    B -- no --> E1["NotOperator / EnforcedPause"]
    B -- yes --> C{"router of a V3 kind,<br/>path of 1 to 4 hops?"}
    C -- no --> E2["RouterNotAllowed / InvalidPath"]
    C -- yes --> D{"tokens differ, output allowed,<br/>middle tokens listed?"}
    D -- no --> E3["SameToken / TokenOutNotAllowed /<br/>HopTokenNotAllowed"]
    D -- yes --> S{"amount above 0, input allowed,<br/>per-trade and per-day caps?"}
    S -- no --> E4["ZeroAmount / TokenInNotAllowed /<br/>ExceedsMaxPerTrade / ExceedsMaxPerDay"]
    S -- yes --> P{"pools exist and allowed, oracle ok,<br/>minOut at least the TWAP floor?"}
    P -- no --> E5["PoolNotFound / PoolNotAllowed /<br/>OracleUnavailable / MinOutBelowTwapFloor"]
    P -- yes --> R{"received at least minOut?"}
    R -- no --> E6["InsufficientOutput"]
    R -- yes --> OK["Swapped, then the capped gas refund"]
```

</details>

## States

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/media/lifecycle-dark.svg">
  <img alt="The life of a vault. 1, Predicted: the address is known but there is no code yet. Create makes it 2, Active: the operator trades inside the policy. The owner or the guardian can pause it, giving 3, Paused, and only the owner unpauses. setOperator with the zero address gives 4, Operator revoked: the service is off and the funds stay. transferOwnership gives 5, Ownership pending, a two-step transfer. The owner can withdraw in every state; a predicted vault has to be created first." src="docs/media/lifecycle.svg">
</picture>

1. **Predicted.** `predict(owner, salt)` gives the address. Deposits sent there are kept and belong to the vault once it
   is created.
2. **Active.** After `create`. The operator trades inside the policy.
3. **Paused.** `pause`, by the owner or the guardian, blocks every operator function. Only the owner can `unpause`.
4. **Operator revoked.** `setOperator(address(0))` turns the service off; `address(0)` can never act as operator. The
   owner can set a new operator later.
5. **Ownership pending.** `transferOwnership(newOwner)` names a pending owner; nothing changes until that address calls
   `acceptOwnership`. From then on, forwarding "to the owner" goes to the new owner.

The owner can withdraw in every state. A predicted vault has no code yet: the owner calls `create` first, and the deposits
are there.

## Price protection

For each hop `(a, fee, b)` of the packed V3 path the vault reads `pool = factory.getPool(a, b, fee)` from the factory that
the router reports (read once, in `setRouter`). The pool must be on the owner's `allowedPool` list. The vault takes the
mean tick over `twapWindow` from `pool.observe([window, 0])`, rounded towards negative infinity like Uniswap's
`OracleLibrary`, converts the hop's amount at that tick and subtracts the pool fee. The hops chain. Then:

`floor = ceil(expectedOut × (10000 − maxSlippageBps) / 10000)`, and `minOut` must be at least `floor`.

- `MIN_TWAP_WINDOW` is 60 seconds; choose **30 minutes or more**. A longer window is harder to move.
- **Allow deep pools only.** The pool list exists because another fee tier of a pair, or a fresh pool an attacker seeded,
  could have a TWAP the attacker controls. A pool the owner approved can still be moved, at real cost, and the caps bound
  that loss. Remove a pool whose liquidity dries up with `setPools([pool], false)`.
- Same-block manipulation does not move the oracle: observations record the tick from before a block's swaps.
- A pool with too little history, or an oracle that answers nonsense, ends in `OracleUnavailable`: swaps fail closed.
- `quoteV3(router, path, amountIn)` returns `(expectedOut, minOutFloor)` for a gross `amountIn`, so a caller can check
  before sending a transaction.

`RouterKind` selects the `exactInput` struct shape:

| Router | Kind | Note |
|---|---|---|
| Uniswap V3 `SwapRouter02` (Ethereum) | `V3Router02` (1) | Struct without a deadline. |
| PancakeSwap V3 `SwapRouter` (BSC), the one diversify uses | `V3Classic` (2) | Struct with a deadline; the vault passes `block.timestamp`. |
| PancakeSwap `SmartRouter` (BSC), its V3 part | `V3Router02` (1) | Covered by a fork test. |
| Uniswap V2 or PancakeSwap V2 router | `V2` (3) | Only with `allowUncheckedRoutes`, see below. |

## Known limits

- **Daily caps are UTC calendar days** (`block.timestamp / 1 days`), not a rolling 24 hours: up to twice a cap can move
  within 24 hours across midnight. The same holds for the gas refund's daily cap.
- **The gas refund is an estimate:** `(gas used since the function started + 21000 + 16 × calldata bytes) × tx.gasprice`,
  then capped by the per-transaction cap, what is left of the daily cap and the vault's native balance. Zero bytes of
  calldata cost less on chain than the 16 counted. A stolen operator key can collect up to the caps.
- **V2 has no price check.** `swapV2` is off unless the owner sets `allowUncheckedRoutes`. With it on, only the operator's
  own non-zero `minOut`, the caps and the token lists apply, so a stolen operator key could sandwich every trade up to the
  caps. diversify always creates vaults with it off.
- **Allowed routers are trusted code.** Allow only the canonical immutable routers. A router cannot take more than the
  approved input and the output check holds, but a hostile router on the list could always return exactly `minOut`.
- **Registered destinations are fully trusted** for bought tokens, without caps.
- **Native coin.** Send it with `call`: clones need more than the 2300 gas of `transfer` and `send`. WETH9 and WBNB
  `withdraw` use `transfer`, so wrapped native cannot be unwrapped into the vault; the owner withdraws the wrapped token
  and unwraps it in the wallet.
- **Tokens.** Rebasing and ERC-777 style tokens are not supported. Fee-on-transfer inputs count at the nominal amount;
  fee-on-transfer outputs are measured by the balance change.
- **Immutable.** A new version is a new factory; users move by withdrawing.

## How diversify uses the vault

The diversify server ([`apps/server/src/chains/evm/vault.ts`](https://github.com/hlibsuslov/diversify/blob/v0.3.0-rc.1/apps/server/src/chains/evm/vault.ts)
at v0.3.0-rc.1) never holds the owner's key. Owner actions (`create`, policy changes, `pause`, `withdrawAll`) are built as
unsigned transactions for the user's wallet. Operator actions (`wrapNative`, `swapV3`, `forward`) are signed with the
service's operator key. It creates every vault with no service fee, `allowUncheckedRoutes` off and only the chain's V3
routers. Before each swap it reads `quoteV3` and uses `minOut = max(DEX quote × (1 − slippage), minOutFloor)`; when that
is above what the pool pays now, the market is off its average and the trade waits.

<details>
<summary>Sequence: diversify and a vault</summary>

```mermaid
sequenceDiagram
    actor U as Owner wallet
    participant P as diversify panel
    participant S as diversify server
    participant V as Vault
    U->>P: connect, choose basket and caps
    S->>V: predict(owner, salt) through the factory
    P-->>U: deposit address
    U->>V: deposit
    P->>U: unsigned create(owner, salt, params)
    U->>V: signs and sends create
    S->>V: watches deposits
    S->>V: quoteV3(router, path, amountIn)
    S->>V: swapV3(...) signed with the operator key
    S->>V: forward(token, amount, owner)
    U->>V: pause or withdrawAll, from the panel or an explorer
```

</details>

The server pins this repository's ABI from a release: `pnpm sync:vault-abi <tag>` (see [ABI artifacts](#abi-artifacts)).

## Events

| Event | Emitted when |
|---|---|
| `VaultInitialized(owner, operator, guardian, wrappedNative, feeRecipient, feeBps)` | `initialize`, once |
| `NativeReceived(from, amount)` | native coin arrives (`receive`) |
| `OperatorSet(previousOperator, newOperator)`, `GuardianSet(previousGuardian, newGuardian)` | `initialize`, `setOperator`, `setGuardian` |
| `TokenPolicySet(token, allowIn, allowOut, allowHop, maxPerTrade, maxPerDay)` | `initialize`, `setTokenPolicies` |
| `RouterSet(router, kind, factory)`, `PoolSet(pool, allowed)`, `DestinationSet(destination, allowed)` | `initialize` and the matching setters |
| `MaxSlippageSet`, `TwapWindowSet`, `AllowUncheckedRoutesSet`, `GasRefundCapsSet` | `initialize` and the matching setters |
| `NativeWrapped(amount)` | `wrapNative` |
| `Swapped(router, tokenIn, tokenOut, amountIn, feeAmount, amountOut)` | a successful swap; `amountIn` is gross |
| `GasRefunded(operator, amount)` | a non-zero gas refund |
| `Forwarded(token, to, amount)` | `forward` |
| `Withdrawn(token, to, amount)`, `NativeWithdrawn(to, amount)` | `withdraw`, `withdrawAll`, `withdrawNative` |
| `Paused(account)`, `Unpaused(account)` (OpenZeppelin) | `pause`, `unpause` |
| `OwnershipTransferStarted`, `OwnershipTransferred` (OpenZeppelin) | `transferOwnership`, `acceptOwnership`, `initialize` |
| Factory: `VaultCreated(owner, vault, salt, operator)` | `create` |

## Errors

| Error | When | What to do |
|---|---|---|
| `NotOperator` | the caller is not the operator | Send from the operator's address; the owner sets it with `setOperator`. |
| `NotOwnerOrGuardian` | `pause` from someone else | Pause from the owner's wallet or the guardian. |
| `OwnableUnauthorizedAccount` (OpenZeppelin) | an owner-only function from someone else | Send from the owner's wallet. |
| `EnforcedPause` (OpenZeppelin) | an operator function while paused | Wait until the owner unpauses. |
| `RenounceDisabled` | `renounceOwnership` is disabled | Transfer ownership instead (`transferOwnership`, then `acceptOwnership`). |
| `ZeroAddress` | a required address is zero (owner, wrapped native, token, router, pool, destination, recipient) | Pass a real address. |
| `NotAContract(account)` | `wrappedNative` has no code | Pass the chain's wrapped native token contract. |
| `InvalidFee` | `feeBps` above 100, or a fee without a recipient | Use `feeBps` ≤ 100, and a `feeRecipient` when `feeBps` is above 0. |
| `InvalidSlippage` | `maxSlippageBps` above 10000 | Use a value from 0 to 10000. |
| `InvalidTwapWindow` | a TWAP window below 60 seconds | Use 60 seconds or more; 30 minutes or more is recommended. |
| `InvalidRouter(router)` | a V3 router whose `factory()` cannot be read or is zero | Register the canonical router of that DEX, with the right kind. |
| `RouterNotAllowed(router)` | the router is not allowed for this kind of swap | The owner adds it with `setRouter(router, kind)`. |
| `UncheckedRoutesDisabled` | `swapV2` while `allowUncheckedRoutes` is off | Use `swapV3`. Turning V2 on removes the price check (see [Known limits](#known-limits)). |
| `InvalidPath` | a malformed path or more than 4 hops | Pass a packed V3 path (token, fee, token, …) with 1 to 4 hops. |
| `SameToken` | input and output are the same token | Swap between two different tokens. |
| `TokenInNotAllowed(token)`, `TokenOutNotAllowed(token)`, `HopTokenNotAllowed(token)` | the token is not allowed in that position | The owner updates the list with `setTokenPolicies`. |
| `ZeroAmount` | a zero `amountIn` or `amount`, or a zero `minOut` for `swapV2` | Pass a non-zero amount (and a non-zero `minOut` for V2). |
| `ExceedsMaxPerTrade(amount, cap)` | over the per-trade cap | Trade less, or the owner raises `maxPerTrade`. |
| `ExceedsMaxPerDay(amount, remaining)` | over what is left of today's cap | Trade at most `remaining`, wait for the next UTC day, or the owner raises `maxPerDay`. |
| `PoolNotFound(tokenA, tokenB, fee)` | the factory has no pool for that pair and fee tier | Check the fee tiers in the path. |
| `PoolNotAllowed(pool)` | the pool is not on the owner's list | The owner adds it with `setPools` (deep pools only), or route through allowed pools. |
| `OracleUnavailable(pool)` | too little oracle history for `twapWindow`, or a nonsense answer | Use a pool with enough history, or try again later. Swaps through it fail until then. |
| `MinOutBelowTwapFloor(minOut, floor)` | the operator's `minOut` is below the TWAP floor | Pass at least the floor from `quoteV3`. If the pool pays less than that, the market is off its average: skip the trade. |
| `InsufficientOutput(received, minOut)` | the vault received less than `minOut` | The price moved; quote again and retry later. |
| `DestinationNotAllowed(to)` | `forward` to an address that is neither the owner nor registered | Forward to the owner, or the owner registers the address with `setDestination`. |
| `WrapMismatch(expected, received)` | wrapping minted a different amount | The wrapped native token misbehaves. It is fixed at creation: withdraw and use a new vault. |
| `GasRefundFailed` | the operator cannot receive the native refund | Use an operator address that accepts native coin, or the owner sets the refund caps to 0. |
| `NativeTransferFailed` | a native withdrawal could not be delivered | Withdraw to an address that accepts native coin. |
| Factory: `NotVaultOwner` | `create` by someone other than the owner | Call `create` from the owner's wallet. |
| Factory: `VaultAlreadyDeployed(vault)` | a vault already exists at that address | Use the existing vault, or another salt. |
| Deploy script: `ChainNotAllowed(chainId)` | deploying anywhere but anvil, Sepolia or BSC testnet | Deploy only to those networks. |

## Build and test

Foundry 1.x (CI uses v1.10.1), Solidity 0.8.28 (shanghai). Dependencies are git submodules pinned to release tags:
OpenZeppelin Contracts v5.7.0 and forge-std v1.17.0 (`foundry.lock` records the tags).

```bash
git clone --recursive https://github.com/hlibsuslov/diversify-vaults.git
cd diversify-vaults
forge build
forge test --no-match-path 'test/*.fork.t.sol'   # unit, fuzz and invariant tests: 102
forge coverage --no-match-path 'test/*.fork.t.sol' --report summary
forge fmt --check
python3 scripts/diagrams.py                        # redraws docs/media/; CI checks the result matches
```

In an existing clone without the submodules: `git submodule update --init --recursive`.

| Suite | What it covers |
|---|---|
| `test/DiversifyVault.t.sol` | Every authorization path (operator, guardian, stranger, owner), pause, revoke, two-step ownership, initialize-once and validation, the pool list (another fee tier, a rigged pool, a removed pool, every hop), oracle failures, caps and the UTC day rollover, TWAP floor boundaries (one wei below reverts), multi-hop, fee, gas refund, V2, fee-on-transfer output, USDT-style approvals, the forward list, withdrawals, reentrancy. |
| `test/DiversifyVaultFactory.t.sol` | Predicted address equals deployed address (fuzzed), owner-only creation, deposits before deployment survive, clone bytecode, locked implementation. |
| `test/DiversifyVault.invariant.t.sol` | Random sequences of operator calls, owner-only attempts, pauses, price moves and time: no policy violation, no token reaches an address off the list, value leaves only through guarded swaps, the policy never changes under operator calls, daily caps hold, no standing approvals. |
| `test/TickMath.t.sol` | Reference values computed with 120-digit decimals, bounds, monotonicity. |
| `test/Deploy.t.sol` | The deploy script refuses mainnets. |
| `test/DiversifyVault.fork.t.sol` | Real swaps on live pools (below). |

Coverage (`forge coverage`, without the fork tests):

| File | Lines | Statements | Branches | Functions |
|---|---|---|---|---|
| `src/DiversifyVault.sol` | 98.96% (285/288) | 97.67% (378/387) | 92.21% (71/77) | 100% (46/46) |
| `src/DiversifyVaultFactory.sol` | 100% (13/13) | 100% (13/13) | 100% (2/2) | 100% (4/4) |
| `src/libraries/TickMath.sol` | 100% (29/29) | 100% (68/68) | 100% (22/22) | 100% (1/1) |

**Fork tests** run real swaps on BSC (PancakeSwap V3 SwapRouter and SmartRouter, USDT to CAKE, USDT to WBNB to CAKE) and
Ethereum (Uniswap SwapRouter02, USDC to WETH) with `minOut` from the on-chain quoter. Sandwichable `minOut` values revert
with the guard error; a liquid pool of the same pair at another fee tier reverts `PoolNotAllowed` until the owner allows
it. The TWAP expectation agrees with the quoter within 2%. The tests read RPC endpoints from the environment and skip
without them:

```bash
FORK_BSC_RPC=https://bsc-rpc.publicnode.com FORK_ETH_RPC=https://ethereum-rpc.publicnode.com \
  forge test --match-path test/DiversifyVault.fork.t.sol -vv
# optional: FORK_BSC_BLOCK / FORK_ETH_BLOCK pin a block (needs an archive endpoint)
```

In CI the `fork` job runs only when the repository has the `FORK_ETH_RPC` or `FORK_BSC_RPC` secret.

Gas, from `forge test --gas-report` and the fork tests (fork numbers include the real router and pools):

| Operation | Gas |
|---|---|
| `DiversifyVault` implementation size (`forge build --sizes`) | runtime 19,676 bytes (limit 24,576) |
| Deploy the factory (it also deploys the implementation) | 4.89M |
| `factory.create` with 7 token policies, 3 routers, 1 destination, 5 pools | about 741k |
| `swapV3`, BSC, PancakeSwap `SwapRouter`, 1 hop | about 270-345k; the same swap straight on the router costs about 110-150k less |
| `swapV3`, BSC, 2 hops | about 580k |
| `swapV3`, Ethereum, Uniswap `SwapRouter02`, 1 hop | about 320-350k |

Most of the overhead is one `observe` call per hop, setting and resetting the exact allowance, the output balance check,
the pool list read and the cap bookkeeping.

## ABI artifacts

`abi/` is committed, and CI checks that `node script/export-abi.mjs` after `forge build` reproduces it byte for byte.

| File | Content |
|---|---|
| `abi/DiversifyVault.json`, `abi/DiversifyVaultFactory.json` | Functions, events, errors and `receive`, without constructors and `internalType`, sorted by kind and name. |
| `abi/vault-abi.ts` | The same ABIs as TypeScript (`diversifyVaultAbi`, `diversifyVaultFactoryAbi` as `as const` arrays) plus `VAULT_ROUTER_KIND`. |
| `abi/manifest.json` | `name`, `version` (from `VERSION`), `commit`, `solc`, `evmVersion`, `optimizerRuns` and the sha256 of each file above. |

A committed file cannot name its own commit, so `commit` is `null` in `abi/`. Every release attaches the same files
regenerated on the tagged commit with `--release`, which stamps the commit into the manifest and the `vault-abi.ts`
header. The diversify server pins `vault-abi.ts` from a release and checks it against the manifest
(`pnpm sync:vault-abi v0.1.0` in the diversify repository).

## Deploying

Local anvil and testnets only; `script/Deploy.s.sol` reverts `ChainNotAllowed` on every other chain.

```bash
anvil
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil dev key>

# Sepolia or BSC testnet: a keystore account, never a key on the command line
forge script script/Deploy.s.sol --rpc-url <testnet RPC URL> --broadcast --account <keystore name>
```

Then, from the owner's wallet: `factory.create(owner, salt, params)`. The deposit address is `factory.predict(owner, salt)`.

## Security

No audit yet: the contracts have only been reviewed by their authors and tested as described above. Report
vulnerabilities privately through [GitHub's private reporting](https://github.com/hlibsuslov/diversify-vaults/security/advisories/new),
never in a public issue; see [SECURITY.md](SECURITY.md).

What stops a stolen operator key:

| Attack | Stopped by |
|---|---|
| Send funds to the attacker | Only `forward`, only `allowOut` tokens, only to the owner or a registered destination. Swaps pay the vault itself, and the vault checks its own balance. |
| "Buy" a token the attacker controls | The last token must be `allowOut`; every middle token must be listed by the owner. |
| Sandwich with `minOut = 0` | `minOut` must pass the TWAP floor (`MinOutBelowTwapFloor`). |
| Route through a thin or self-seeded pool whose TWAP it moved | Every hop's pool must be on the owner's list (`PoolNotAllowed`). |
| Drain through many swaps | `maxPerTrade` and `maxPerDay` per input token. The worst case is the caps times the slippage the owner allowed. |
| A router that pays someone else or short-changes | The output balance check; an exact allowance, reset to 0 after each swap. |
| Re-enter the vault from a router or a token | `nonReentrant` on every state-changing function. |
| Unpause after the owner paused, or change the policy | `unpause` and every setter are owner-only; an invariant test checks the policy never changes under operator calls. |
| Drain native coin | Only through the gas refund: per-transaction and per-day caps, 0 by default. |
| A wrapped-native token that mints a different amount | `wrapNative` requires the wrapped balance to grow by exactly `amount`. |

### Before mainnet

- [ ] An external audit of `DiversifyVault`, `DiversifyVaultFactory` and `TickMath`, with every finding fixed or accepted
      in writing.
- [ ] A public testnet deployment used end to end by diversify for several weeks.
- [ ] Fork tests green against current blocks on every chain to be supported.
- [ ] Conservative default caps, a TWAP window of 30 minutes or more and a reviewed pool list per chain.
- [ ] Verified factory source on every explorer, and the implementation address published.
- [ ] A hardware wallet as owner, and a guardian that can pause.
- [ ] The owner's explicit decision to deploy. The deploy script refuses mainnets until it is changed on purpose.

## History

The contracts were developed in `contracts/` of [hlibsuslov/diversify](https://github.com/hlibsuslov/diversify) and moved
here with their history (`git filter-repo --subdirectory-filter contracts`). The libraries were vendored as files there;
they were cut out of the imported history and are submodules from "Use OpenZeppelin and forge-std as pinned submodules"
on. Commits before that one do not build as they are: to build one, copy `contracts/lib` from the diversify commit of the
same date. The contracts were renamed from `AccrueVault` and `AccrueVaultFactory` (the project's former name) with
identical bytecode. Changes per release: [CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE). OpenZeppelin Contracts and forge-std are MIT (forge-std dual MIT/Apache-2.0); the TickMath port keeps
Uniswap v4-core's MIT header. The price-at-tick quote is the same arithmetic as Uniswap's `OracleLibrary.getQuoteAtTick`,
written here with a 512-bit `mulDiv`.
