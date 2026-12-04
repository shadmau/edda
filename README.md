# edda

Low-gas quoting hook for Uniswap v4.

The operator posts a bid and an ask on-chain. The hook sets the swap fee so that a swap executes at that price.

Updating the quote is one storage write. The liquidity does not move. For 9 pools that takes about 98 % less gas than removing and re-adding liquidity.

Example: the bid is 99.50 and the liquidity is parked at 100.00. The hook returns a 0.5 % fee, and a seller receives 99.50, exactly the bid. The fee is the gap between the parked price and the quote, not a cost on top of it.

## Gas

| Quoting 9 pairs | Gas |
|---|---|
| with edda hook: one price word | about 27k |
| without hook: remove and re-add liquidity in 9 pools | about 1.2M |

See `test_update_gas` and `test_gas_requoteWithoutHook`.

## What the hook does

| Permission | Used for |
|---|---|
| `beforeInitialize` | only the owner or an approved liquidity manager can create a pool |
| `beforeAddLiquidity` | only approved liquidity managers can add liquidity |
| `beforeSwap` | returns the fee for the swap |

- Fee override only, no delta flags. The hook does not change swap amounts and holds no funds.
- It sets only the LP fee. The protocol fee is untouched.
- `beforeSwap` is a `view` function. It reads the pool price, the block time and the hook's own storage (the quote and the owner's parameters). It does not read the caller, `tx.origin`, the gas price or `hookData`, so `V4Quoter` returns what the swap delivers (`test_quoter_matchesTheSwap`, `testFuzz_swap_ignoresOriginAndGasPrice`).
- The fee is capped at `MAX_FEE`, a constant (10 %).
- The fee calculation does not revert. A pair without a feed pays the cap, a stale quote pays at least `staleFee`.
- No proxy, not upgradeable.

## How a quote is stored

A quote is a 24-bit field: the mid as an index in 0.1 bp steps around a base price, and the half spread. Nine pairs fit into one storage word, and the top 32 bits of a word hold the time it was written.

An update is raw calldata sent to the hook, `[1 byte word index][32 byte word]` repeated. Every address writes only into its own bank of 256 words, and the hook reads the bank of the current updater. Word 0 is the heartbeat: once it is older than `maxAge` seconds, every pool is stale.

## Trust model

| Role | Can | Limits |
|---|---|---|
| hook owner | set the updater, `minFee`, `staleFee`, `maxAge`, the feed of a pair, liquidity managers | fees at most `MAX_FEE` |
| updater | write price words, move a pair's base price | the resulting fee stays within `MAX_FEE` |
| liquidity owner | withdraw funds, add pools, set keepers and the emergency address | |
| keeper | move funds between `EddaLiquidity` and its positions | cannot withdraw, only into ranges the fee cap still covers |
| emergency | pull positions back into `EddaLiquidity` | funds stay in the contract |

## Layout

```
src/EddaHook.sol        the hook
src/EddaLiquidity.sol   holds the operator's funds and positions
src/EddaDeployer.sol    CREATE2 deployer, same hook address on every chain
src/EddaMath.sol        price math shared by the two
test/
```

## Build

```
git clone --recurse-submodules https://github.com/shadmau/edda.git
cd edda
forge test
```

Solidity 0.8.26, Foundry. `v4-periphery` and `forge-std` are pinned as submodules.

## Status

Not deployed yet. Not audited.

## Security

Please report security issues privately through the Security tab of this repository.

## License

MIT
