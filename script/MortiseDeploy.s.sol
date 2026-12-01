// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";
import {UniswapV3Adapter} from "../src/adapters/UniswapV3Adapter.sol";
import {UniswapV3LiquidityAdapter} from "../src/adapters/UniswapV3LiquidityAdapter.sol";
import {UniswapV4Adapter} from "../src/adapters/UniswapV4Adapter.sol";
import {UniswapV4LiquidityAdapter} from "../src/adapters/UniswapV4LiquidityAdapter.sol";
import {PonsV2Adapter, PonsV2Trader} from "../src/adapters/PonsV2Adapter.sol";
import {FlapAdapter} from "../src/adapters/FlapAdapter.sol";
import {MorphoBlueAdapter} from "../src/adapters/MorphoBlueAdapter.sol";
import {Erc4626Adapter} from "../src/adapters/Erc4626Adapter.sol";
import {TransferAdapter} from "../src/adapters/TransferAdapter.sol";
import {WethAdapter} from "../src/adapters/WethAdapter.sol";
import {AcrossAdapter} from "../src/adapters/AcrossAdapter.sol";
import {FamilyTransferAdapter} from "../src/adapters/FamilyTransferAdapter.sol";
import {DcaModule} from "../src/modules/DcaModule.sol";
import {AutomationModule} from "../src/modules/AutomationModule.sol";
import {RebalanceModule} from "../src/modules/RebalanceModule.sol";
import {Feeds} from "./Feeds.sol";

/// @title MortiseDeploy
/// @notice Deploys Safe7579 v2.0.0 and every Mortise contract on Robinhood Chain through the Safe singleton
/// factory. Each address depends only on the code, its constructor arguments and the salt, not on who sends the
/// transactions, and a contract that already exists is skipped, so a run that stops halfway can be repeated.
/// @dev From the repository root: forge script script/MortiseDeploy.s.sol --rpc-url <url> --broadcast, with
/// MORTISE_ROUTER_OWNER and MORTISE_FEE_RECIPIENT set; both are part of the router's address. The router starts
/// with a 10 bps fee and a $10,000 limit per vault.
contract MortiseDeploy is Script {
    address public constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    /// @notice The salt of the official Safe7579 v2.0.0 deployment, which gives its canonical address.
    bytes32 public constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    bytes32 public constant SALT = keccak256("mortise.v1");
    uint256 public constant FEE_BPS = 10;
    uint256 public constant CAP_USD = 10_000e18;

    struct Deployment {
        address rootValidator;
        address gate;
        address setup;
        address factory;
        address subVaults;
        address signer;
        address timelock;
        address router;
        address uniswapV3;
        address uniswapV3Liquidity;
        address uniswapV4;
        address uniswapV4Liquidity;
        address ponsTrader;
        address pons;
        address flap;
        address morphoBlue;
        address erc4626;
        address transfer;
        address weth;
        address across;
        address familyTransfer;
        address dca;
        address automation;
        address rebalance;
    }

    error DeployFailed(address expected);
    error WrongSafe7579();
    error WrongChain(uint256 chainId);

    function run() external returns (Deployment memory d) {
        // Every external address the contracts hold is Robinhood Chain's.
        if (block.chainid != 4663) revert WrongChain(block.chainid);
        address owner = vm.envAddress("MORTISE_ROUTER_OWNER");
        address feeRecipient = vm.envAddress("MORTISE_FEE_RECIPIENT");
        console2.log("router owner", owner);
        console2.log("fee recipient", feeRecipient);
        vm.startBroadcast();
        d = deploy(owner, feeRecipient);
        vm.stopBroadcast();
    }

    function deploy(address routerOwner, address feeRecipient) public returns (Deployment memory d) {
        _deploySafe7579();
        d.rootValidator = _create2(type(MortiseRootValidator).creationCode);
        d.gate = _create2(type(MortiseGate).creationCode);
        d.setup = _create2(abi.encodePacked(type(MortiseSetup).creationCode, abi.encode(d.rootValidator, d.gate)));
        d.factory = _create2(abi.encodePacked(type(MortiseFactory).creationCode, abi.encode(d.setup)));
        d.subVaults = _create2(abi.encodePacked(type(MortiseSubVaults).creationCode, abi.encode(d.gate)));
        d.signer = _create2(abi.encodePacked(type(MortiseSigner).creationCode, abi.encode(d.rootValidator)));
        d.timelock = _create2(
            abi.encodePacked(
                type(MortiseTimelock).creationCode, abi.encode(d.gate, d.rootValidator, d.subVaults, d.signer)
            )
        );
        d.router = _create2(_routerCode(d.gate, routerOwner, feeRecipient));
        _deployAdapters(d);
        d.dca = _create2(type(DcaModule).creationCode);
        d.automation = _create2(abi.encodePacked(type(AutomationModule).creationCode, abi.encode(d.gate)));
        d.rebalance = _create2(abi.encodePacked(type(RebalanceModule).creationCode, abi.encode(d.gate)));
    }

    function _deployAdapters(Deployment memory d) internal {
        bytes memory gate = abi.encode(d.gate);
        d.uniswapV3 = _create2(abi.encodePacked(type(UniswapV3Adapter).creationCode, gate));
        d.uniswapV3Liquidity = _create2(abi.encodePacked(type(UniswapV3LiquidityAdapter).creationCode, gate));
        d.uniswapV4 = _create2(abi.encodePacked(type(UniswapV4Adapter).creationCode, gate));
        d.uniswapV4Liquidity = _create2(abi.encodePacked(type(UniswapV4LiquidityAdapter).creationCode, gate));
        d.ponsTrader = _create2(type(PonsV2Trader).creationCode);
        d.pons = _create2(abi.encodePacked(type(PonsV2Adapter).creationCode, abi.encode(d.gate, d.ponsTrader)));
        d.flap = _create2(abi.encodePacked(type(FlapAdapter).creationCode, gate));
        d.morphoBlue = _create2(type(MorphoBlueAdapter).creationCode);
        d.erc4626 = _create2(abi.encodePacked(type(Erc4626Adapter).creationCode, gate));
        d.transfer = _create2(abi.encodePacked(type(TransferAdapter).creationCode, gate));
        d.weth = _create2(type(WethAdapter).creationCode);
        d.across = _create2(abi.encodePacked(type(AcrossAdapter).creationCode, gate));
        d.familyTransfer = _create2(abi.encodePacked(type(FamilyTransferAdapter).creationCode, gate));
    }

    function _routerCode(address gate, address owner, address feeRecipient) internal pure returns (bytes memory) {
        (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) = Feeds.list();
        return abi.encodePacked(
            type(MortiseDepositRouter).creationCode,
            abi.encode(gate, owner, feeRecipient, FEE_BPS, CAP_USD, tokens, feeds)
        );
    }

    /// @dev Safe7579 v2.0.0 from the artifact pinned in lib/safe7579, at its canonical address.
    function _deploySafe7579() internal {
        if (SAFE7579.code.length != 0) return;
        string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
        bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
        if (_predict(SAFE7579_SALT, initCode) != SAFE7579) revert WrongSafe7579();
        _deployOnce(SAFE7579_SALT, initCode);
    }

    function _create2(bytes memory initCode) internal returns (address) {
        return _deployOnce(SALT, initCode);
    }

    function _deployOnce(bytes32 salt, bytes memory initCode) internal returns (address addr) {
        addr = _predict(salt, initCode);
        if (addr.code.length != 0) return addr;
        (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(salt, initCode));
        if (!ok || addr.code.length == 0) revert DeployFailed(addr);
    }

    function _predict(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), SINGLETON_FACTORY, salt, keccak256(initCode)))))
        );
    }
}
