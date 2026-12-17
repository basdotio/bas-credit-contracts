# bas-credit-contracts

Credit lines for ERC-8004 agents on BNB Smart Chain, settled in one 18-decimal stablecoin: Binance-Peg USDC on
mainnet (amounts below are written in U, one whole unit of it). Every line is 100% backed by a
sponsor's locked pool shares; lenders never take a loan loss. Ported from Priors (see NOTICE) with
the changes listed in the BAS Credit design spec (§4; the spec is not part of this repository).

**Not audited.** These contracts have had no third-party audit. Comments that cite an audit or a review
(for example "upstream audit 2026-10-10 H1") refer to the upstream pool's, kept next to the logic they describe.

| Contract | Upgradeable | Role |
|---|---|---|
| `CreditPool` | yes (transparent proxy) | pool, sponsorships, loans, defaults |
| `TreasurySponsor` | yes (transparent proxy) | our sponsor: invite-based first lines, raises, trims, reclaims |
| `InviteBond` | no | 5 U refundable bonds for the bonded lane |
| `CreditLens` | no | read-only views and the on-chain score |

## Build and test

```bash
forge build
forge test                                # unit, ported upstream suites, invariants (fork test skipped)
python3 tools/check.py sizes              # CreditPool under 24,576 bytes (CT-23)
python3 tools/check.py layout             # upgradeable storage only appends to storage-layout/*.json (CT-20)
python3 tools/check.py abi                # abi/*.json equals the compiled ABI (frozen at tag abi-v1)
python3 -m unittest discover -s tools -p 'test_*.py'                    # unit tests of tools/check.py
BSC_RPC_URL=<rpc> forge test --match-path test/fork/ForkGas.t.sol -vv   # gas on a BSC fork (CT-24)
BSC_RPC_URL=<rpc> forge test --match-path test/fork/ForkGasLimits.t.sol -vv   # suggested gas limits, per transaction
```

`ForkGasLimits.t.sol` runs every call as its own transaction (inline config `isolate`), so the logged gas used and the
bisected lowest gas limit are what a transaction on chain needs. Paths that call the treasury's hook (borrow, repay of
a frozen or defaulted agent, markDefault, trim, closeTransferred, reclaim) need far more limit than they use: the pool
wants 300,000 gas left before each hook call and reverts with `HookStarved` otherwise.

`abi/` holds the ABI of the four contracts that the backend's Go bindings are generated from. It is frozen:
`check.py abi` fails, listing each entry added, removed or changed, as soon as the source's external functions,
events or errors differ from it.

After an intended storage change (appending variables), refresh the snapshots with
`python3 tools/check.py layout --update` and commit them with the change.

Tests compile in the pool's via-IR job, where `block.timestamp` can be cached across `vm.warp` within one
function: read time with `vm.getBlockTimestamp()`. A view call placed between `vm.prank`/`vm.expectRevert` and
the target call uses up the cheatcode: read values first.

| Suite | Tests |
|---|---|
| `test/Credit.t.sol`, `test/Spec.t.sol` | our changes and the spec's CT items |
| `test/invariant/` | I-1 to I-11 on our system |
| `test/upstream/` | Priors' pool, pool invariant, bond, treasury and treasury invariant suites, ported |
| `test/fork/` | gas and suggested gas limits on a BSC mainnet fork with the real USDC and ERC-8004 registry |
| `test/DeployScript.t.sol` | `script/Deploy.s.sol`: profiles by chain id, the order of spec §4.6, `predict()`, `record()` |
| `test/HandoverScript.t.sol` | `script/Handover.s.sol`: the Safe's `acceptOwnership` calls through the timelock, and the delay-0 batch |
| `test/VerifyScript.t.sol` | `script/Verify.s.sol`: the state and event checks, and what each of them catches |
| `test/UpgradeScript.t.sol` | `script/Deploy.s.sol`, then `script/Upgrade.s.sol` and the Safe's timelock calls |

## Deployment (spec §4.6)

The order is **deploy and configure → hand-over completed → verify → fund**. Until the timelock has accepted
ownership the deployer key owns the pool and the treasury: it can replace the treasury's guardian, and the guardian
can take the idle stake. So the deployer stakes the 100 U minimum itself, and the other 1,900 U go in only after
`script/Verify.s.sol` has passed, sent by someone else.

The chain decides the parameters: 56 gets spec §4.5 (48-hour timelock, 4-day bond window, USDC, the mainnet
registry), 97 gets spec §12.3, any other chain id is a local chain with mocks. `PROFILE` only confirms it and must
be `mainnet` on 56 and `testnet` on 97; anything else reverts before a transaction is made.

`--rpc-url bsc` is the `bsc` entry of `[rpc_endpoints]` in `foundry.toml`, which reads `BSC_RPC_URL` from the
environment: `export BSC_RPC_URL=<endpoint>` before step 1 (without it forge stops with "environment variable
`BSC_RPC_URL` not found"). Use a reliable, paid endpoint, at least for the broadcast of step 4: with `--slow` forge
stops at the first transaction that fails or is not confirmed, and a broadcast that stopped half way means starting
again from step 1 with a new identity (see below). Step 9 also needs an endpoint that serves `eth_getLogs`.

| | Who | Command or action | Then check |
|---|---|---|---|
| 0 | anyone | Register a fresh ERC-8004 identity for the treasury. `git status --porcelain` prints nothing; note `git rev-parse HEAD` | CI passed on that commit |
| 1 | deployer (read-only) | `PROFILE=mainnet DEPLOYER=<deployer> forge script script/Deploy.s.sol --sig "predict()" --rpc-url bsc --sender <deployer>` (no `--broadcast`) | It prints the treasury proxy's future address (and a deployer nonce one above the chain's, see below) |
| 2 | identity holder | Transfer the identity to that address. The deployer key sends no other transaction until step 4 | `ownerOf(ROOT_ID)` is the predicted address |
| 3 | deployer (dry run) | The command of step 4 without `--broadcast` | It prints "Staked by the deployer: 100 units" and the gas estimate; no file is written |
| 4 | deployer | `forge script script/Deploy.s.sol --rpc-url bsc --broadcast --slow --account <deployer keystore> --sender <deployer>` with the variables below | "ONCHAIN EXECUTION COMPLETE"; `deployments/56.draft.json` exists |
| 5 | anyone (read-only) | `forge script script/Deploy.s.sol --sig "record()" --rpc-url bsc` | `deployments/56.json` written, the draft gone. Commit the record |
| 6 | anyone (read-only) | `forge script script/Handover.s.sol --rpc-url bsc` | It prints and writes `deployments/56-handover-<timestamp>.json`: `poolOperation` and `treasuryOperation` (on the zero-delay path one `batchOperation`, see below), each with a `schedule` and an `execute` transaction `{to: timelock, value: 0, data}`. The file is the signers' working copy and is not committed (`.gitignore`); the record and the timelock's events are what stays |
| 7 | Safe | Send both `schedule` transactions to the timelock, and nothing else to it until step 9 has passed (`Verify` fails on any other operation that was not cancelled before it ran). Each signer decodes the data: `schedule(target, 0, acceptOwnership(), 0, salt, 172800)` with the pool and the treasury as targets | Two `CallScheduled` events on the timelock (zero-delay path: see below) |
| 8 | Safe, 48 hours later | Send both `execute` transactions | Two `CallExecuted` events; `forge script script/Handover.s.sol --sig "check()" --rpc-url bsc` prints "hand-over complete" |
| 9 | anyone (read-only) | On the record's `commit` (the record itself may be newer): `forge script script/Verify.s.sol --rpc-url bsc` with `SAFE`, `INVITER`, `KEEPER`, `SAFE_OWNERS=<a>,<b>,<c>` and `BACKING=100`, and the `SALT` of step 6 if it had one (leave `PREDECESSOR` unset for the hand-over: a non-zero one can never pass) | Every line `ok`, "0 failed". **Do not fund before this passes** |
| 10 | funding wallet or Safe | Transfer 1,900 USDC to the treasury proxy. Anyone: `cast send <treasury> "sweep()"` | The command of step 9 with `BACKING=2000` passes |

The "deployer nonce incl. PoolLib" of step 1 is the nonce inside forge's simulation, after forge has deployed
`PoolLib` from the deployer (one transaction through the CREATE2 deployer, which step 4 sends first as well). So it
is one above `cast nonce <deployer> --rpc-url bsc`, and the predicted address counts that transaction. Once `PoolLib`
is on chain, deployed by anyone, forge skips it and the two are equal (see "`ROOT_ID is not held…`" below).

Variables of step 4:

| Variable | |
|---|---|
| `PROFILE` | `mainnet` on chain 56, `testnet` on chain 97; the default `local` is refused there |
| `SAFE` | the Safe: guardian of both contracts, fee sink, bond beneficiary, the timelock's only proposer, executor and canceller. Must be a contract, not the deployer, not an EIP-7702 delegated account. For step 9: a Safe 1.3.0 or 1.4.1 on a canonical singleton, with no module, no guard, and no fallback handler other than the canonical one |
| `INVITER`, `KEEPER` | the invite key's and the keeper key's addresses: set, different from each other, neither of them the deployer |
| `ROOT_ID` | the identity of steps 0 to 2 |
| `COMMIT` | `git rev-parse HEAD`, 40 hex characters; it goes into the record |
| `ASSET`, `REGISTRY` | chain 97 only: the asset (required) and another registry (optional). Chain 56 uses USDC `0x8AC7…580d` and registry `0x8004…a432` and checks `name()`, `symbol()` and `decimals()` |
| `FUND` | leave unset: 56 and 97 accept only the 100 U minimum stake |
| `ZERO_DELAY_HANDOVER` | chain 56 only, optional, see below |

What the scripts refuse, and what to do then:

- **`ROOT_ID is not held by the treasury's future address`**: the deployer's nonce moved since `predict()`, or forge
  no longer has to deploy `PoolLib` (it goes through the CREATE2 deployer, so anyone can deploy the same code first,
  which takes one transaction off the deployer's count). Run `predict()` again; if the identity already sits at the
  old address, register another one, or send one empty transaction from the deployer so that the addresses line up.
- **The broadcast stops half way** (for example someone called `seed()` between the pool's deployment and the
  script's own `seed()`; `--slow` stops at the first failed transaction): `record()` refuses a draft whose contracts
  are not all on chain, so no record appears. Register another identity and start again from step 1. Nothing was
  funded; the half-deployed contracts are abandoned.
- **`Deploy: backing`**: the root's backing is below the 100 U the deployer staked, or a whole unit or more above
  it. `sweep()` stakes whatever the treasury holds, and anyone can send the asset to the treasury's future address
  once step 2 has made it public. Less than 1 U of that is let through: the deployment goes on, and a line under
  "Staked by the deployer" says how many wei the backing is higher. 1 U or more is not dust but money that arrived
  before the hand-over: the run stops in its simulation, before anything is sent. Find out who sent it, then
  register another identity and start again from step 1 (the deployer sends one empty transaction first, so that
  the address is a new one).
- **`BACKING` in `Verify`** follows the same rule: `pool.freeBacking(root)` has to be `BACKING` whole units, or above
  that by less than 1 U (the line then prints by how many wei). A wei short fails, and so does 1 U or more above;
  the failed line prints `got` and the range it wanted.
- **`deployments/<chainid>.json already exists`**: a record of chain 56 or 97 is never replaced. To redeploy on
  testnet, move the old record away first (and with it the upgrade history it carries).
- `Verify` reads the events from the record's `startBlock` with `eth_getLogs`, `LOG_CHUNK` blocks per request
  (default 5,000): 48 hours of chain 56 are several hundred requests, so use an endpoint that serves logs. A failed
  request is repeated up to 8 times. A deployment recorded before this script existed (`deployments/97.json`) lacks
  `deployer`, `poolLib` and `codehash` and fails those lines; its timelock also ran the CT-20 upgrades, so it fails
  the operation lines as well.

`Verify` checks what spec §4.6 step 14 and the security design list: both owners and pending owners, both
ProxyAdmins and implementation slots, the timelock's delay and roles, the Safe's threshold and signers, guardians,
fee sink, every parameter, rule and cap, the deposit cap and allowlist, the seed, the root, the bond, the lens, that
both implementations have their initializers disabled, that the pool is not paused, that the keeper is not the
deployer, and that the record's `poolLib` and code hashes match the chain.

The Safe is more than its signers (`script/SafeChecks.sol`): no module is enabled (a module sends transactions
without a signature), no transaction guard is set, the singleton in slot 0 is a canonical Safe 1.3.0 or 1.4.1 (Safe
or SafeL2), and the fallback handler is none or the canonical CompatibilityFallbackHandler of either version. The
addresses are chain 56's in safe-global/safe-deployments, both the canonical and the eip155 deployment of 1.3.0. On a
local chain only the modules and the guard are checked.

Then the code (`script/Build.sol`): it builds every contract again in its own simulation, with the same
constructor arguments, and compares the runtime code with the chain's: the library, both implementations, both
proxies (with the recorded ProxyAdmin in the place of their own), both ProxyAdmins, the timelock, the bond and the
lens. The record's code hashes are read from the chain, so on their own they cannot tell our contracts from
something else deployed at the same addresses; this can. It needs the sources the deployment was built from:
check out the record's `commit` (the same `src/`, `lib/` and `foundry.toml`), or every `build:` line fails.

Then it replays the events: `DepositorSet` exactly once (the treasury); no `CustodianSet`, `OpenDepositsSet` or pool
`GuardianSet`; `InviterSet`, `KeeperSet` and the treasury's `GuardianSet` exactly once each;
`OwnershipTransferStarted` once per contract, deployer to timelock; `RoleGranted` exactly four times. The allowlist,
the custodians and the invite keys are mappings: an address added before the hand-over shows only there.

Last, the timelock's operations. Both ProxyAdmins belong to the timelock from deployment, so an `upgradeAndCall` the
Safe scheduled next to the hand-over would mature with it, and no state check sees it while it waits; on the
zero-delay path an operation scheduled with delay 0 before the batch can run at once whatever the delay becomes, and
operations never expire. So: `MinDelayChange` is the constructor's (on the zero-delay path, and the batch's); every
`CallScheduled` is one of the hand-over's operations, their ids computed as `Handover.s.sol` computes them (hence the
same `SALT` and `PREDECESSOR`), or was cancelled and never executed; each of the hand-over's has been executed; and no
other operation is pending, ready or executed. A cancelled extra is a corrected mistake: `Verify` prints it, with its
target and data, and passes. Any operation executed after the hand-over, an upgrade included, fails: `Verify` checks
the system as it is right after the hand-over.

**Shortening the 48 hours (optional, spec §4.6).** With `ZERO_DELAY_HANDOVER=true` in step 4 the timelock is
deployed with delay 0. `script/Handover.s.sol` then writes one batch instead: `pool.acceptOwnership()`,
`treasury.acceptOwnership()` and `timelock.updateDelay(172800)`, as a `scheduleBatch` and an `executeBatch`
(`batchOperation.schedule` and `batchOperation.execute` in the file). Steps 7 and 8 become one Safe transaction that
carries both, the schedule first:

- Safe{Wallet}'s Transaction Builder: add two transactions, each to the timelock with value 0 and the file's `data`
  as custom data, `schedule` then `execute`, and send them as one batch. The Transaction Builder sends a batch as a
  delegatecall to MultiSendCallOnly.
- By hand: one Safe transaction to MultiSendCallOnly 1.4.1, `0x9641d764fc13c8B624c04430C7356C1C7C8102e2` on chain 56
  (safe-global/safe-deployments, `src/assets/v1.4.1/multi_send_call_only.json`), with operation 1 (delegatecall),
  value 0 and the data `multiSend(bytes)` of the two calls, each packed as `uint8` 0 (a call), the timelock's
  `address`, `uint256` 0 (the value), the `uint256` length of the data, then the data.

If the execute reverts, the whole batch reverts and nothing stays scheduled. Then check: three `CallScheduled` and
three `CallExecuted` events on the timelock (indexes 0, 1 and 2 of the batch's operation id), one more
`MinDelayChange` (0 to 172800), and `check()` prints "hand-over complete". If the Safe accepts ownership any other
way and leaves the delay at 0, `check()` and `Verify` both fail on `timelock.getMinDelay()`.

On a local chain (`anvil`) `SAFE`, `INVITER` and `KEEPER` are enough: the script deploys a mock asset and registry,
mints to the deployer, and starts the hand-over only with `TRANSFER_OWNERSHIP=true`.

## Upgrades (spec F-12)

The pool and the treasury sit behind OZ 5 transparent proxies. Each proxy created its own `ProxyAdmin`, owned by
the 48-hour `TimelockController`, whose only proposer and executor is the Safe. `script/Upgrade.s.sol` deploys the
new implementation and writes the Safe's two timelock calls; it sends nothing on the Safe's behalf.

1. On the commit to deploy, check that storage only appends (CT-20, CT-20b), and for the pool that `getAgent` only
   gained fields at the end (P-0: the bond and the lens are not upgradeable and decode it):

   ```bash
   python3 tools/check.py layout   # compares `forge inspect` with storage-layout/<Contract>.json, the deployed layout
   ```

2. Deploy the implementation and generate the calls (the key only pays for the implementation):

   ```bash
   TARGET=pool forge script script/Upgrade.s.sol --rpc-url bsc --broadcast --account <deployer keystore>
   ```

   | Variable | |
   |---|---|
   | `TARGET` | `pool` or `treasury` (required) |
   | `INIT_DATA` | calldata for `upgradeAndCall`, for example a reinitializer; default empty |
   | `SALT` | timelock salt (bytes32), default 0; change it to schedule the same call again |
   | `PREDECESSOR` | timelock operation that must execute first (bytes32), default 0 |

   The script reads `deployments/<chainid>.json`, takes the `ProxyAdmin` from the proxy's ERC-1967 admin slot and
   refuses unless the timelock owns it, and takes the delay from the timelock's `getMinDelay()`. It prints the plan
   and writes it to `deployments/<chainid>-upgrade-<target>-<timestamp>.json`: proxy, ProxyAdmin, old and new
   implementation, `upgradeCall` (`upgradeAndCall(proxy, newImpl, initData)`), predecessor, salt, delay,
   `operationId`, and the two transactions `schedule` and `execute`, each `{to: timelock, value: 0, data}`.

3. The Safe sends `schedule` to the timelock, and publishes the new implementation's source, the layout check and
   the change notes. To fix a bug, the Safe pauses the pool first.
4. Once `delay` has passed (48 hours on mainnet), the Safe sends `execute`. Then refresh the snapshots with
   `python3 tools/check.py layout --update` and commit them with the deployment record.

Dependencies are vendored under `lib/`. Solidity 0.8.26 is required; with a local binary,
add `--use /path/to/solc-0.8.26 --offline`.
