## Foundry

**Foundry is a blazing fast, portable and modular toolkit for Ethereum application development written in Rust.**

Foundry consists of:

- **Forge**: Ethereum testing framework (like Truffle, Hardhat and DappTools).
- **Cast**: Swiss army knife for interacting with EVM smart contracts, sending transactions and getting chain data.
- **Anvil**: Local Ethereum node, akin to Ganache, Hardhat Network.
- **Chisel**: Fast, utilitarian, and verbose solidity REPL.

## Documentation

https://book.getfoundry.sh/

## Usage

### Build

```shell
$ forge build
```

### Test

```shell
$ forge test
```

### Format

```shell
$ forge fmt
```

### Gas Snapshots

```shell
$ forge snapshot
```

### Anvil

```shell
$ anvil
```

### Deploy

Deployment inputs and outputs live in `deploy/`, and both are committed:

```
deploy/
  config/
    hub.toml        # the hub chain ID and hub-only values, read by every deploy
    <chainId>.toml  # each chain's own spoke configuration, including the hub chain
  hub.json          # written by the hub deploy: the hub's chain ID and the hub-only contracts
  <chainId>.json    # written by the deploy on that chain, hub or spoke: that chain's contracts, the same keys on every chain
```

Zero values in the configs are placeholders, and the deploy reverts on them. Outputs are written only on broadcast, and a deploy reverts if its outputs already exist; resume a partial deploy with `--resume`.

`script/Deploy.s.sol` deploys the hub on the hub chain set in `deploy/config/hub.toml`, and a spoke on any other chain. Deploy the hub first, since each spoke peers to the hub recorded in `deploy/hub.json`:

```shell
$ forge script script/Deploy.s.sol --rpc-url <hub_rpc_url> --broadcast
$ forge script script/Deploy.s.sol --rpc-url <spoke_rpc_url> --broadcast
```

A spoke deploy ends by moving ADMIN from the deployer to the chain's `admin_multisig`, with `admin_delay`, and reverts before broadcasting if the multisig address has no code. On the hub the deployer keeps ADMIN until every spoke is deployed. `script/FinalizeHub.s.sol` then peers the hub to every spoke in `deploy/config/`, using each spoke's adapter from its output and its `ccip_selector` and gas bounds from its config, and moves the hub's ADMIN to the multisig, in one broadcast. It reverts if a configured spoke is not deployed yet:

```shell
$ forge script script/FinalizeHub.s.sol --rpc-url <hub_rpc_url> --broadcast
```

The scripts are tested in `test/script/` through their struct entry points (`Deploy.deploy`, `FinalizeHub.finalize`), with configs built in memory and artifacts written under `cache/`; `run()` only reads the TOML configs.

### Cast

```shell
$ cast <subcommand>
```

### Help

```shell
$ forge --help
$ anvil --help
$ cast --help
```
