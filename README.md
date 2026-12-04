# bas-credit-contracts

Credit lines for ERC-8004 agents on BNB Smart Chain, settled in $U. Every line is 100% backed by a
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
| `test/fork/` | gas and suggested gas limits on a BSC mainnet fork with the real $U and ERC-8004 registry |
| `test/UpgradeScript.t.sol` | `script/Deploy.s.sol`, then `script/Upgrade.s.sol` and the Safe's timelock calls |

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
