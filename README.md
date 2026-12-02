# bas-credit-contracts

Credit lines for ERC-8004 agents on BNB Smart Chain, settled in $U. Every line is 100% backed by a
sponsor's locked pool shares; lenders never take a loan loss. Ported from Priors (see NOTICE) with
the changes listed in the spec (`doc/20261201_bsc-agent-credit-spec.md` in the dai workspace, §4).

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
```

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
| `test/fork/` | gas on a BSC mainnet fork with the real $U and ERC-8004 registry |

Dependencies are vendored under `lib/`. Solidity 0.8.26 is required; with a local binary,
add `--use /path/to/solc-0.8.26 --offline`.
